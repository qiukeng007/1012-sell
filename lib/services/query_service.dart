import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute;
import '../models/store_config.dart';
import '../models/product_result.dart';
import '../models/query_log.dart';
import '../models/stock_history.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'session_manager.dart';
import 'query_logger.dart';
import '../utils/image_quality.dart';

/// 在后台 isolate 里检查上传后的图片是否正常（空图/纯色图），
/// 避免在主线程解码大图导致界面卡顿。
String? _blankReasonUploadedIsolate(Uint8List bytes) {
  return ImageQuality.blankReason(bytes, label: '上传后的图片');
}

/// 条码查询服务
///
/// 银豹新版查询 API（2025年）：
/// 旧的查询接口（/Product/QueryProducts, /Product/QueryProductByBarcode 等）已废弃，
/// 全部返回 302 重定向到 /?error=404。
///
/// 新的查询流程：
/// 1. GET /Product/Manage 获取页面，提取 currentUserId（门店ID）
/// 2. POST /Product/LoadProductsByPage 提交查询参数（form-encoded）
///    参数：userId, enable, productTagUidsJson, keyword, groupBySpu,
///          categorysJson, supplierUid, categoryType, pageIndex, pageSize
/// 3. 解析返回的 HTML 表格提取商品数据
///
/// 也可先调用 /Product/LoadProductSummary 获取匹配数量。
class QueryService {
  final SessionManager _sessionManager;
  late final HttpClient _httpClient;

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  /// 已预热（切换到目标门店会话）的门店ID集合，避免每次查询重复切店
  final Set<String> _warmedStores = {};

  /// 供货商名称→uid 缓存（storeKey → map），内存 + SharedPreferences 持久化
  final Map<String, Map<String, String>> _supplierUidCache = {};

  /// 门店→条码→商品ID 内存缓存（同步照片时跳过重新搜索定位）
  final Map<String, String> _productIdCache = {};

  static const String _supplierUidCachePrefix = 'supplier_uid_map_';


  QueryService(this._sessionManager) {
    _httpClient = HttpClient();
    _httpClient.autoUncompress = true;
    _httpClient.connectionTimeout = const Duration(seconds: 15);
  }

  /// 通过 GET Product/Manage?userId= 把账号会话切换到目标门店（网页端切店方式）
  Future<void> _warmStoreSession(
    String baseUrl,
    String storeId,
    String cookie,
  ) async {
    try {
      final uri = Uri.parse('$baseUrl/Product/Manage?userId=$storeId');
      final request = await _httpClient.getUrl(uri);
      request.headers.set('User-Agent', _ua);
      request.headers.set('Accept', 'text/html,application/xhtml+xml');
      request.headers.set('Cookie', cookie);
      request.followRedirects = false;
      final response = await request.close().timeout(const Duration(seconds: 8));
      await _readBody(response);
    } catch (_) {}
  }

  /// 总账号模式直接使用门店ID（并切店预热），旧工号模式回退 _getUserId
  Future<String?> _resolveStoreUserId(StoreConfig store, String cookie) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final userId = store.storeId.isNotEmpty
        ? store.storeId
        : await _getUserId(baseUrl, store.storeKey, cookie);
    if (store.storeId.isNotEmpty && !_warmedStores.contains(store.storeId)) {
      _warmedStores.add(store.storeId);
      await _warmStoreSession(baseUrl, store.storeId, cookie);
    }
    return userId;
  }


  /// 读取缓存的 门店→条码→商品ID（先按 uid 精确匹配，再按条码兜底）
  String? getCachedProductId(StoreConfig store, String barcode, dynamic uid) {
    final code = barcode.trim();
    if (uid != null) {
      final exact = _productIdCache['${store.storeKey}|$code|$uid'];
      if (exact != null && exact.isNotEmpty) return exact;
    }
    final fallback = _productIdCache['${store.storeKey}|$code|'];
    return (fallback == null || fallback.isEmpty) ? null : fallback;
  }

  /// 释放 HttpClient 资源
  void dispose() {
    _httpClient.close();
  }

  /// 查询单个门店的条码
  /// [timer] 可选，用于记录每步耗时诊断
  Future<ProductResult> queryByBarcode(
    StoreConfig store,
    String barcode, {
    QueryStepTimer? timer,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) {
      timer?.record('参数校验', detail: '条码为空');
      return const ProductResult(ok: false, error: '请输入商品条码');
    }

    timer?.record('加载Cookie');
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) {
      timer?.record('加载Cookie', detail: '未找到cookie');
      return const ProductResult(ok: false, error: '未登录，请先在设置里登录（工号/账号密码）');
    }

    try {
      // Step 1: 获取 userId——总账号同步模式直接使用门店ID，缓存仅在缺失时兜底
      final userId = store.storeId.isNotEmpty
          ? store.storeId
          : await _getUserId(baseUrl, store.storeKey, cookie, timer: timer);
      if (userId == null) {
        timer?.record('获取userId', detail: '失败');
        return ProductResult(
          ok: false,
          error: '${store.name} 无法获取门店信息，请重新登录',
        );
      }

      // Step 2: 先切到目标门店会话（微信扫码后会话默认停在总店，需切店后查询才返回该店库存）
      if (store.storeId.isNotEmpty && !_warmedStores.contains(store.storeId)) {
        _warmedStores.add(store.storeId);
        await _warmStoreSession(baseUrl, store.storeId, cookie);
      }

      // Step 3: 调用 LoadProductsByPage 搜索条码
      final referer = '$baseUrl/Product/Manage';
      // 银豹这个接口一页最多 20 条（pageSize=20）。以前只取第 1 页，所以
      // 匹配超过 20 个商品时永远只看到 20 个。这里逐页拉，直到不满一页为止。
      final uri = Uri.parse('$baseUrl/Product/LoadProductsByPage');

      Future<(int, String, String)> loadPage(int pageIndex) async {
        final pageData = _encodeForm({
          'userId': userId,
          'enable': '1',
          'productTagUidsJson': '[]',
          'keyword': code,
          'groupBySpu': 'false',
          'categorysJson': '[]',
          'supplierUid': '',
          'categoryType': '',
          'pageIndex': '$pageIndex',
          'pageSize': '20',
          'orderColumn': '',
          'asc': 'true',
        });
        final request = await _httpClient.postUrl(uri);
        request.headers.set('User-Agent', _ua);
        request.headers.set('Accept', 'application/json, text/javascript, */*');
        request.headers.set('Referer', referer);
        request.headers.set('Origin', baseUrl);
        request.headers.set('X-Requested-With', 'XMLHttpRequest');
        request.headers.set('Content-Type',
            'application/x-www-form-urlencoded; charset=UTF-8');
        request.headers.set('Cookie', cookie);
        request.followRedirects = false;
        request.write(pageData);
        final response =
            await request.close().timeout(const Duration(seconds: 15));
        final body = await _readBody(response);
        return (
          response.statusCode,
          body,
          response.headers.value('location') ?? '',
        );
      }

      const pageSize = 20;
      final products = <Map<String, dynamic>>[];
      final seen = <String>{};
      var pageIndex = 1;
      while (true) {
        final (statusCode, body, location) = await loadPage(pageIndex);
        timer?.record('POST搜索',
            detail: '第$pageIndex页 HTTP $statusCode, 响应${body.length}字节');

        // 检查是否登录失效
        if (statusCode == 302 || statusCode == 301) {
          if (RegExp(r'signin|login', caseSensitive: false)
              .hasMatch(location)) {
            timer?.record('会话检查', detail: 'cookie过期需重登');
            await _sessionManager.deleteCookie(store.storeKey);
            return ProductResult(
              ok: false,
              error: '${store.name} 登录已失效，请重新登录',
            );
          }
        }

        if (statusCode != 200) {
          timer?.record('HTTP状态', detail: '非200: $statusCode');
          return ProductResult(
            ok: false,
            error: '${store.name} 查询失败 (HTTP $statusCode)',
          );
        }

        Map<String, dynamic> data;
        try {
          data = jsonDecode(body) as Map<String, dynamic>;
        } catch (_) {
          timer?.record('JSON解析', detail: '格式异常');
          return ProductResult(
            ok: false,
            error: '${store.name} 查询返回格式异常',
          );
        }

        if (data['successed'] != true) {
          timer?.record('查询结果', detail: 'successed!=true');
          return ProductResult(
            ok: false,
            error: '${store.name} 查询失败',
          );
        }

        final contentView = data['contentView'] as String? ?? '';
        final pageProducts = contentView.isEmpty
            ? <Map<String, dynamic>>[]
            : _parseProductTable(contentView);
        timer?.record('HTML解析',
            detail: '第$pageIndex页 ${contentView.length}字节→${pageProducts.length}条商品');

        var added = 0;
        for (final p in pageProducts) {
          final key = '${p['uid'] ?? ''}\u0000${p['productId'] ?? ''}'
              '\u0000${p['barcode'] ?? ''}\u0000${p['name'] ?? ''}'
              '\u0000${p['specification'] ?? ''}';
          if (seen.add(key)) {
            products.add(p);
            added++;
          }
        }

        // 不满一页 = 没有下一页
        // 已经命中精确条码：不用再往后翻页，避免关键字命中很多时一页页慢慢拉
        if (pageProducts.any((p) => rowMatchesCode(p, code))) break;
        if (pageProducts.length < pageSize) break;
        // 服务器忽略 pageIndex 时会一直返回第一页：没有新商品就停，防死循环
        if (added == 0) break;
        // 最多 25 页（500 条），够用且不会把查询拖死
        if (pageIndex >= 25) break;
        pageIndex++;
      }

      if (products.isEmpty) {
        timer?.record('HTML解析', detail: '没有商品');
        return ProductResult(
          ok: false,
          error: '未找到该条码商品',
        );
      }

      // 查找匹配条码的商品（精确匹配优先；无精确匹配时用整页结果兜底）。
      // 注意：一个条码可能「是 A 的主条码，同时是 B 的扩展条码」（一品多码），
      // 这种情况两件商品都要列出来；以前只比主条码，会把 B 过滤掉，
      // 看起来就像「只搜到主条码那一件」。
      var matched = products.where((p) => rowMatchesCode(p, code)).toList();

      // 有的门店在列表里不写扩展条码（或只显示个图标），上面的对比就匹不出来。
      // 这种时候（搜的确实是条码、这一页商品也不多）逐行读一次商品详情核对，
      // 看是谁把这条码当扩展条码用；查失败就当没匹配，不影响正常结果。
      if (matched.isEmpty && looksLikeBarcode(code) && products.length <= 8) {
        final others =
            products.take(5).toList();
        if (others.isNotEmpty) {
          final hits = await _rowsUsingExtBarcode(store, others, code);
          if (hits.isNotEmpty) matched = [...matched, ...hits];
        }
      }

      final pool = matched.isNotEmpty ? matched : products;
      if (pool.isEmpty) {
        return ProductResult(ok: false, error: '未找到该条码商品');
      }

      // 构建候选商品列表（多条匹配时供用户弹窗选择）
      final candidateProducts = pool.map((raw) {
        return ProductData(
          barcode: raw['barcode'] ?? code,
          name: raw['name'] ?? '',
          specification: raw['specification'] ?? '',
          category: raw['category'] ?? '',
          stock: raw['stock'],
          unit: raw['unit'] ?? '—',
          supplier: raw['supplier'] ?? '',
          sellPrice: raw['sellPrice'],
          buyPrice: raw['buyPrice'],
          uid: raw['uid'],
          productId: raw['productId'],
          imageUrl: raw['imageUrl'] ?? '',
          extBarcodeRaw: (raw['extBarcode'] ?? '').toString(),
          createDate: (raw['createdDatetime'] ?? '').toString(),
          allColumns: raw['_allColumns'] as String?,
        );
      }).toList();

      // 缓存该门店的 条码→商品ID（同步照片时跳过重新搜索；uid 精确 + 条码兜底）
      for (final p in candidateProducts) {
        final pid = p.productId;
        if (pid != null && pid.isNotEmpty) {
          _productIdCache['${store.storeKey}|$code|${p.uid}'] = pid;
        }
      }
      if (candidateProducts.isNotEmpty) {
        final firstPid = candidateProducts.first.productId;
        if (firstPid != null && firstPid.isNotEmpty) {
          _productIdCache['${store.storeKey}|$code|'] = firstPid;
        }
      }

      // 诊断：库存为 0/缺失时记录原始列数据，便于确认是否查错门店或列错位
      final primaryCols = candidateProducts.first.allColumns;
      if ((candidateProducts.first.stock == null || candidateProducts.first.stock == 0) &&
          primaryCols != null &&
          primaryCols.isNotEmpty) {
        timer?.record('库存明细', detail: primaryCols);
      }

      final product = candidateProducts.first.copyWith(
        multipleMatches: candidateProducts.length > 1 ? candidateProducts.length : null,
        candidates: candidateProducts.length > 1 ? candidateProducts : null,
      );

      return ProductResult(ok: true, data: product);
    } catch (e) {
      timer?.record('异常', detail: e.toString());
      return ProductResult(
        ok: false,
        error: '${store.name} 查询异常：${e.toString()}',
      );
    }
  }

  /// 获取 userId：优先从 SessionManager 缓存读取，缓存 miss 时才发 HTTP
  Future<String?> _getUserId(String baseUrl, String storeKey, String cookie, {QueryStepTimer? timer}) async {
    // 1. 尝试缓存
    final cached = await _sessionManager.getUserId(storeKey);
    if (cached != null && cached.isNotEmpty) {
      timer?.record('获取userId', detail: '缓存命中');
      return cached;
    }

    // 2. 缓存 miss → 发 HTTP 提取
    timer?.record('获取userId', detail: '缓存未命中，发起HTTP');
    final userId = await _fetchUserId(baseUrl, cookie, _httpClient);
    if (userId != null) {
      timer?.record('提取userId', detail: 'userId=$userId');
      await _sessionManager.saveUserId(storeKey, userId);
    }
    return userId;
  }

  /// 保活：静默 GET /Product/Manage，刷新 session 并更新 userId 缓存
  /// 返回 true = Cookie 有效，false = 已过期需重登
  Future<bool> keepAlive(StoreConfig store) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
        final cookie = await _sessionManager.getCookie(store.storeKey);
        if (cookie == null || cookie.isEmpty) return false;

        final uri = Uri.parse('$baseUrl/Product/Manage');
        final request = await _httpClient.getUrl(uri);
        request.headers.set('User-Agent', _ua);
        request.headers.set('Accept', 'text/html,application/xhtml+xml');
        request.headers.set('Cookie', cookie);
        request.followRedirects = false;

        final response = await request.close().timeout(const Duration(seconds: 10));
        final body = await _readBody(response);

        if (response.statusCode != 200) return false;

        // ??????????
        if (response.headers.value('location') != null &&
            RegExp(r'signin|login', caseSensitive: false).hasMatch(response.headers.value('location')!)) {
          return false; // Cookie ???
        }

        // ?? userId ??
        final userId = _extractUserIdFromBody(body);
        if (userId != null) {
          await _sessionManager.saveUserId(store.storeKey, userId);
        }
        return true;
      } catch (_) {
        if (attempt == 0) {
          await Future.delayed(const Duration(seconds: 2));
        }
      }
    }
    return false; // ??????????
  }

  /// 从 Product/Manage 页面 HTML 提取 currentUserId
  String? _extractUserIdFromBody(String body) {
    final m1 = RegExp(r'var\s+currentUserId\s*=\s*(\d+)\s*;', caseSensitive: false).firstMatch(body);
    if (m1 != null) return m1.group(1);
    final m2 = RegExp(r'''currentUserId['"]?\s*[:=]\s*['"]?(\d+)['"]?''', caseSensitive: false).firstMatch(body);
    if (m2 != null) return m2.group(1);
    final m3 = RegExp(r'id="hf_storeId"\s+value="(\d+)"', caseSensitive: false).firstMatch(body);
    if (m3 != null) return m3.group(1);
    final m4 = RegExp(r'''data-storeid\s*=\s*['"](\d+)['"]''', caseSensitive: false).firstMatch(body);
    if (m4 != null) return m4.group(1);
    return null;
  }

  /// 从商品管理页提取 currentUserId（HTTP 请求，仅在缓存 miss 时使用）
  Future<String?> _fetchUserId(
    String baseUrl,
    String cookie,
    HttpClient httpClient,
  ) async {
    try {
      final uri = Uri.parse('$baseUrl/Product/Manage');
      final request = await httpClient.getUrl(uri);
      request.headers.set('User-Agent', _ua);
      request.headers.set('Accept', 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      request.headers.set('Accept-Language', 'zh-CN,zh;q=0.9');
      request.headers.set('Cookie', cookie);
      request.followRedirects = false;

      final response = await request.close().timeout(const Duration(seconds: 10));
      final body = await _readBody(response);

      if (response.statusCode != 200) return null;

      // 检查是否被重定向到登录页
      if (response.headers.value('location') != null &&
          RegExp(r'signin|login', caseSensitive: false)
              .hasMatch(response.headers.value('location')!)) {
        return null;
      }

      // 提取 currentUserId (多种格式)
      // 格式1: var currentUserId = 12345;
      final userIdMatch = RegExp(
        r'var\s+currentUserId\s*=\s*(\d+)\s*;',
        caseSensitive: false,
      ).firstMatch(body);
      if (userIdMatch != null) {
        return userIdMatch.group(1);
      }

      // 格式2: currentUserId: 12345 (JSON格式)
      // 使用 [\\'\"] 匹配引号，避免 Dart raw string 转义问题
      final userIdMatch2 = RegExp(
        r'''currentUserId['"]?\s*[:=]\s*['"]?(\d+)['"]?''',
        caseSensitive: false,
      ).firstMatch(body);
      if (userIdMatch2 != null) {
        return userIdMatch2.group(1);
      }

      // 备选：从 hf_storeId 提取
      final storeIdMatch = RegExp(
        r'id="hf_storeId"\s+value="(\d+)"',
        caseSensitive: false,
      ).firstMatch(body);
      if (storeIdMatch != null) {
        return storeIdMatch.group(1);
      }

      // 备选：从 data-storeid 属性提取
      final dataStoreIdMatch = RegExp(
        r'''data-storeid\s*=\s*['"](\d+)['"]''',
        caseSensitive: false,
      ).firstMatch(body);
      if (dataStoreIdMatch != null) {
        return dataStoreIdMatch.group(1);
      }

      return null;
    } catch (_) {
      return null;
    }
  }

  /// 解析 LoadProductsByPage 返回的 HTML 表格
  ///
  /// 使用 `<thead>` 中 `<th>` 的 `data` 属性动态建立列名→索引映射，
  /// 避免不同门店因列配置不同（启用/禁用自定义列）导致的索引偏移问题。
  ///
  /// 常见列名（data 属性值）：
  ///   name, barcode, attribute4(货号), extBarcode(扩展码), brandName(品牌),
  ///   attribute6(规格), pinyin(拼音码), categoryName(分类),
  ///   stock(库存), baseUnitName(主单位),
  ///   sellPrice(销售价), buyPrice(进货价), wholeSalePrice(批发价),
  ///   memberPrice(会员价), isCustomerDiscount(会员折扣),
  ///   supplierName(供货商), produceDate(生产日期), shelfLife(保质期),
  ///   createDate(创建日期), customField1/2/3(自定义字段)
  List<Map<String, dynamic>> _parseProductTable(String html) {
    final products = <Map<String, dynamic>>[];

    // Step 1: 解析表头，建立列名→索引映射
    final colMap = _parseTableHeader(html);
    if (colMap.isEmpty) {
      // 如果表头解析失败，回退到旧逻辑
      return _parseProductTableLegacy(html);
    }

    // 辅助函数：按列名取值
    String? colVal(List<String> tds, String name) {
      final idx = colMap[name];
      if (idx == null || idx >= tds.length) return null;
      return tds[idx];
    }

    // 按列名取原始（未去标签）HTML，名称列需要读取属性
    String? colValRaw(List<String> rawTds, String name) {
      final idx = colMap[name];
      if (idx == null || idx >= rawTds.length) return null;
      return rawTds[idx];
    }

    // Step 2: 匹配每个商品行 <tr data="..." data-uid="...">
    final rowRegex = RegExp(
      r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>([\s\S]*?)</tr>',
      caseSensitive: false,
    );

    for (final rowMatch in rowRegex.allMatches(html)) {
      final uid = rowMatch.group(2);
      final rowHtml = rowMatch.group(3) ?? '';

      // 提取所有 <td> 内容（保留原始HTML，名称列需读取 title/data-name 完整名称）
      final tdRegex = RegExp(
        r'<td[^>]*>([\s\S]*?)</td>',
        caseSensitive: false,
      );
      final rawTds = tdRegex.allMatches(rowHtml).map((m) =>
          m.group(1)?.trim() ?? '').toList();
      final tds = rawTds.map(_stripHtml).toList();

      if (tds.length < 10) continue;

      // 构建所有列原始数据（用于调试列索引偏移）
      final allColsBuf = StringBuffer();
      for (var i = 0; i < tds.length; i++) {
        if (i > 0) allColsBuf.write(' | ');
        // 尝试查找该索引对应的列名
        String? colName;
        for (final entry in colMap.entries) {
          if (entry.value == i) {
            colName = entry.key;
            break;
          }
        }
        if (colName != null) {
          allColsBuf.write('[$i:$colName]${tds[i]}');
        } else {
          allColsBuf.write('[$i]${tds[i]}');
        }
      }

      final product = <String, dynamic>{
        'uid': uid,
        'productId': rowMatch.group(1),
        'name': _extractFullName(colValRaw(rawTds, 'name') ?? ''),
        'barcode': colVal(tds, 'barcode') ?? '',
        'attribute4': colVal(tds, 'attribute4') ?? '', // 货号
        'extBarcode': colVal(tds, 'extBarcode') ?? '',
        'brandName': colVal(tds, 'brandName') ?? '',
        'specification': colVal(tds, 'attribute6') ?? '', // 规格
        'pinyin': colVal(tds, 'pinyin') ?? '',
        'category': colVal(tds, 'categoryName') ?? '',
        'stock': _parseNum(colVal(tds, 'stock') ?? ''),
        'unit': colVal(tds, 'baseUnitName') ?? '—',
        'sellPrice': _parseNum(colVal(tds, 'sellPrice') ?? ''),
        'buyPrice': _parseNum(colVal(tds, 'buyPrice') ?? ''),
        'wholeSalePrice': _parseNum(colVal(tds, 'wholeSalePrice') ?? ''),
        'memberPrice': _parseNum(colVal(tds, 'memberPrice') ?? ''),
        'supplier': colVal(tds, 'supplierName') ?? '',
        'createdDatetime': _pickCreateDate(colMap, tds, colVal),
        'imageUrl': _extractImageUrl(rowHtml),
        '_allColumns': allColsBuf.toString(),
      };

      products.add(product);
    }

    return products;
  }

  /// 创建日期这一列的 data 名字各门店/各版本不一样（createDate / createdDatetime /
  /// creationDate / createTime…），所以按关键字宽松挑一个「看起来是日期」的值。
  static String _pickCreateDate(
    Map<String, int> colMap,
    List<String> tds,
    String? Function(List<String>, String) colVal,
  ) {
    final direct = colVal(tds, 'createDate') ?? '';
    if (direct.trim().isNotEmpty) return direct;
    final dateRe = RegExp(r'\d{4}\s*[-/.]\s*\d{1,2}\s*[-/.]\s*\d{1,2}');
    for (final entry in colMap.entries) {
      final k = entry.key.toLowerCase();
      if (!k.contains('create') && !k.contains('creation')) continue;
      final v = (colVal(tds, entry.key) ?? '').trim();
      if (v.isNotEmpty && dateRe.hasMatch(v)) return v;
    }
    return '';
  }

  /// 解析 HTML 表头 `<thead>` 中的 `<th>` 元素，
  /// 提取 `data` 属性值作为列名，建立 列名→索引 映射。
  ///
  /// 注意：必须匹配 ALL `<th>` 元素（包括没有 data 属性的），
  /// 因为 idx 需要对应 <td> 在行中的实际位置。
  /// 例如：<th>序号</th>（无 data, idx=0）, <th>操作</th>（无 data, idx=1）,
  ///       <th data="name">商品名称</th>（idx=2）
  /// 对应的 <td> 列表：tds[0]=序号, tds[1]=操作, tds[2]=商品名称
  Map<String, int> _parseTableHeader(String html) {
    final colMap = <String, int>{};

    // 匹配 <thead> 中的 <th> 元素
    final theadMatch = RegExp(
      r'<thead[^>]*>([\s\S]*?)</thead>',
      caseSensitive: false,
    ).firstMatch(html);
    if (theadMatch == null) return colMap;

    final theadHtml = theadMatch.group(1) ?? '';

    // 匹配 ALL <th> 元素（包括没有 data 属性的），记录索引
    // 使用 <th\b 来匹配所有 <th 开头的标签
    final thRegex = RegExp(
      r'<th\b',
      caseSensitive: false,
    );
    // 同时提取 data 属性值
    final dataRegex = RegExp(
      r'data="([^"]*)"',
      caseSensitive: false,
    );

    var idx = 0;
    int searchStart = 0;
    while (true) {
      final thMatch = thRegex.firstMatch(theadHtml.substring(searchStart));
      if (thMatch == null) break;

      // 从当前 <th 开始，查找该 <th> 标签内的 data 属性
      final thTagStart = searchStart + thMatch.start;
      final thTagEnd = theadHtml.indexOf('>', thTagStart);
      if (thTagEnd == -1) break;

      final thTag = theadHtml.substring(thTagStart, thTagEnd + 1);
      final dataMatch = dataRegex.firstMatch(thTag);
      if (dataMatch != null) {
        final colName = dataMatch.group(1)?.trim();
        if (colName != null && colName.isNotEmpty) {
          colMap[colName] = idx;
        }
      }

      idx++;
      searchStart = thTagEnd + 1;
    }

    return colMap;
  }

  /// 旧版解析逻辑（固定列索引），作为表头解析失败时的回退方案
  List<Map<String, dynamic>> _parseProductTableLegacy(String html) {
    final products = <Map<String, dynamic>>[];

    final rowRegex = RegExp(
      r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>([\s\S]*?)</tr>',
      caseSensitive: false,
    );

    for (final rowMatch in rowRegex.allMatches(html)) {
      final uid = rowMatch.group(2);
      final rowHtml = rowMatch.group(3) ?? '';

      final tdRegex = RegExp(
        r'<td[^>]*>([\s\S]*?)</td>',
        caseSensitive: false,
      );
      final rawTds = tdRegex.allMatches(rowHtml).map((m) =>
          m.group(1)?.trim() ?? '').toList();
      final tds = rawTds.map(_stripHtml).toList();

      if (tds.length < 15) continue;

      final allColsBuf = StringBuffer();
      for (var i = 0; i < tds.length; i++) {
        if (i > 0) allColsBuf.write(' | ');
        allColsBuf.write('[$i]${tds[i]}');
      }

      final product = <String, dynamic>{
        'uid': uid,
        'productId': rowMatch.group(1),
        'name': _extractFullName(_getTd(rawTds, 3)),
        'barcode': _getTd(tds, 4),
        'attribute4': _getTd(tds, 5),
        'extBarcode': _getTd(tds, 6),
        'brandName': _getTd(tds, 7),
        'specification': _getTd(tds, 8),
        'pinyin': _getTd(tds, 9),
        'category': _getTd(tds, 10),
        'stock': _parseNum(_getTd(tds, 11)),
        'unit': _getTd(tds, 12),
        'sellPrice': _parseNum(_getTd(tds, 13)),
        'sellPrice2': _parseNum(_getTd(tds, 14)),
        'customerPrice': _parseNum(_getTd(tds, 15)),
        'isCustomerDiscount': _getTd(tds, 16),
        'supplier': _getTd(tds, 17),
        'createdDatetime': _getTd(tds, 20),
        'imageUrl': _extractImageUrl(rowHtml),
        '_allColumns': allColsBuf.toString(),
      };

      products.add(product);
    }

    return products;
  }

  /// 安全获取 td 列表中的值
  String _getTd(List<String> tds, int index) {
    if (index >= tds.length) return '';
    return tds[index];
  }

  /// 去除 HTML 标签并反转义 HTML 实体，保留文本内容
  /// 名称单元格可能只显示截断文本，完整名称通常在 title / data-name 属性中。
  /// 收集所有候选（title / data-original-title / data-name / 单元格文本），取最长者。
  String _extractFullName(String rawHtml) {
    if (rawHtml.isEmpty) return '';
    // 收集所有可能的完整名称候选，最后取最长的一个：
    // 银豹名称列通常用 title / data-name 属性保存完整名称，单元格文本可能被截断。
    final candidates = <String>[];
    void addCandidate(String? s) {
      if (s == null) return;
      final t = _htmlUnescape(s.trim());
      if (t.isNotEmpty) candidates.add(t);
    }

    // 1) <a> 超链接上的 title（支持单引号/双引号）
    final aTitleM = RegExp(
      '<a[^>]*title\\s*=\\s*["\\\']([^"\\\']*)["\\\']',
      caseSensitive: false,
    ).firstMatch(rawHtml);
    addCandidate(aTitleM?.group(1));

    // 2) 任意标签上的 title / data-original-title / data-name
    for (final attr in ['title', 'data-original-title', 'data-name']) {
      final m = RegExp(
        '$attr\\s*=\\s*["\\\']([^"\\\']*)["\\\']',
        caseSensitive: false,
      ).firstMatch(rawHtml);
      addCandidate(m?.group(1));
    }

    // 3) 单元格文本
    addCandidate(_stripHtml(rawHtml));

    if (candidates.isEmpty) return '';
    candidates.sort((a, b) => b.length.compareTo(a.length));
    return candidates.first;
  }

  String _stripHtml(String html) {
    return _htmlUnescape(html)
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// 从商品行HTML提取商品图片URL
  String? _extractImageUrl(String rowHtml) {
    final imgMatch = RegExp(r'<img[^>]+src="([^"]+)"', caseSensitive: false).firstMatch(rowHtml);
    if (imgMatch != null) {
      final src = imgMatch.group(1)!;
      if (src.startsWith('http')) return src;
      if (src.startsWith('/')) return src;
    }
    return null;
  }

  /// 解析数字（处理 "-" 和空值）
  double? _parseNum(String value) {
    if (value.isEmpty || value == '-' || value == '—') return null;
    return double.tryParse(value);
  }

  /// 读取响应体
  Future<String> _readBody(HttpClientResponse response) async {
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }

  /// 获取门店会话 Cookie（供详情页 WebView 注入，保持登录状态）
  Future<String?> getCookie(String storeKey) =>
      _sessionManager.getCookie(storeKey);

  /// 高级搜索里「图片」这一项的标签文字
  static const String _imageFilterLabel = '商品图片';

  /// 统计该门店「商品图片：已设置」的商品种数（首页右上角图片数量）。
  ///
  /// 对应银豹后台操作：门店切到该店 → 商品管理 → 高级搜索 →
  /// 商品图片：已设置 → 底部“共 N 种商品”。
  /// 高级搜索的统计接口是 POST /Product/LoadAddvancedProductSummary
  /// （银豹自身拼写如此），返回 {successed:true,totalRecord:N}；
  /// 旧版统计接口 /Product/LoadProductSummary 参数一致，前者不可用时回退。
  ///
  /// 「商品图片」筛选项在页面上是带 data-type 的选项列表，参数名会随银豹版本
  /// 变化，所以这里从商品管理页 HTML 现场解析，不写死。
  Future<ImageCountResult> fetchImageProductCount(StoreConfig store) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final diag = StringBuffer('门店：${store.name}');
    try {
      final cookie = await _sessionManager.getCookie(store.storeKey);
      if (cookie == null || cookie.isEmpty) {
        return const ImageCountResult(error: '未登录，请先在设置里登录这个门店');
      }
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) {
        return const ImageCountResult(error: '无法获取门店信息，请重新登录');
      }
      diag.write('，userId=$userId');

      // 1. 取商品管理页 HTML，解析「商品图片」筛选项的参数名与取值
      final pageUri = Uri.parse('$baseUrl/Product/Manage?userId=$userId');
      final pageReq = await _httpClient.getUrl(pageUri);
      pageReq.headers.set('User-Agent', _ua);
      pageReq.headers.set('Accept', 'text/html,application/xhtml+xml');
      pageReq.headers.set('Referer', '$baseUrl/Product/Manage');
      pageReq.headers.set('Cookie', cookie);
      pageReq.followRedirects = false;
      final pageResp =
          await pageReq.close().timeout(const Duration(seconds: 20));
      diag.write('\nGET $pageUri → HTTP ${pageResp.statusCode}');
      final pageHtml = await _readBody(pageResp);
      if (pageResp.statusCode == 301 || pageResp.statusCode == 302) {
        return ImageCountResult(
          error: '登录已过期，请重新登录该门店（HTTP ${pageResp.statusCode}）',
          diagnostic: diag.toString(),
        );
      }

      final filter = _parseImageFilterOption(pageHtml);
      if (filter == null) {
        return ImageCountResult(
          error: '没能从商品管理页找到「商品图片」筛选项（页面可能已改版）',
          diagnostic: '$diag\n${_imageLabelHint(pageHtml)}',
        );
      }
      diag.write('\n筛选项：${filter.name}=${filter.value}');

      // 2. 用高级搜索的统计接口取「共 N 种商品」
      // 注意：不要把「商品状态/启用」当默认条件发出去。
      // 银豹的高级搜索面板里，商品状态是单选项，用户没点选时请求里就
      // 不带 enable 参数（见 _wpm.js buildBaseQueryCriterias / .cp-ul.singer）。
      // 我们之前固定发 enable=1（在售），会把已停用但仍有图片的商品排除掉，
      // 结果就比电脑端少（实测 8510 vs 8511）。所以这里跟电脑端保持一致：不发 enable。
      final criteria = <String, String>{
        'userId': userId,
        'productTagUidsJson': '[]',
        'keyword': '',
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        filter.name: filter.value,
      };
      for (final path in const [
        '/Product/LoadAddvancedProductSummary',
        '/Product/LoadProductSummary',
      ]) {
        final r = await _postProductSummary(
            '$baseUrl$path', baseUrl, cookie, criteria);
        diag.write('\nPOST $path → HTTP ${r.status}，totalRecord='
            '${r.count ?? '—'}：${_brief(r.body)}');
        if (r.count != null) {
          return ImageCountResult(count: r.count, diagnostic: diag.toString());
        }
        if (r.status == 301 || r.status == 302) {
          return ImageCountResult(
            error: '登录已过期，请重新登录该门店（HTTP ${r.status}）',
            diagnostic: diag.toString(),
          );
        }
      }
      return ImageCountResult(
        error: '银豹没有返回统计数量',
        diagnostic: diag.toString(),
      );
    } catch (e) {
      return ImageCountResult(
        error: '获取图片数量失败：${e.toString()}',
        diagnostic: diag.toString(),
      );
    }
  }

  /// POST 商品统计接口，返回 (数量, HTTP 状态, 响应体)
  Future<({int? count, int status, String body})> _postProductSummary(
    String url,
    String baseUrl,
    String cookie,
    Map<String, String> criteria,
  ) async {
    final req = await _httpClient.postUrl(Uri.parse(url));
    req.headers.set('User-Agent', _ua);
    req.headers.set('Accept', 'application/json, text/javascript, */*');
    req.headers.set('Referer', '$baseUrl/Product/Manage');
    req.headers.set('Origin', baseUrl);
    req.headers.set('X-Requested-With', 'XMLHttpRequest');
    req.headers.set('Content-Type',
        'application/x-www-form-urlencoded; charset=UTF-8');
    req.headers.set('Cookie', cookie);
    req.followRedirects = false;
    req.write(_encodeForm(criteria));
    final resp = await req.close().timeout(const Duration(seconds: 20));
    final body = await _readBody(resp);
    return (count: _pickTotalRecord(body), status: resp.statusCode, body: body);
  }

  /// 从统计接口响应里取数量（{successed:true,totalRecord:N}）
  static int? _pickTotalRecord(String body) {
    try {
      final data = jsonDecode(body);
      if (data is! Map) return null;
      final fromTop = _pickCount(data);
      if (fromTop != null) return fromTop;
      final result = data['result'];
      if (result is Map) return _pickCount(result);
    } catch (_) {}
    return null;
  }

  static int? _pickCount(Map data) {
    for (final key in const ['totalRecord', 'totalCount', 'total']) {
      final v = data[key];
      if (v is int) return v;
      if (v is String) {
        final n = int.tryParse(v.trim());
        if (n != null) return n;
      }
    }
    return null;
  }

  /// 从商品管理页 HTML 里解析「商品图片」筛选项：
  /// 返回 (data-type 参数名, “已设置”对应的 data 取值)，找不到返回 null
  ({String name, String value})? _parseImageFilterOption(String html) {
    var from = 0;
    while (true) {
      final labelIdx = html.indexOf(_imageFilterLabel, from);
      if (labelIdx < 0) return null;
      from = labelIdx + _imageFilterLabel.length;
      final found = _parseImageFilterAt(html, labelIdx);
      if (found != null) return found;
    }
  }

  ({String name, String value})? _parseImageFilterAt(String html, int labelIdx) {
    const span = 3000;
    final winStart = labelIdx - span < 0 ? 0 : labelIdx - span;
    final winEnd = labelIdx + span > html.length ? html.length : labelIdx + span;
    final window = html.substring(winStart, winEnd);
    // 离标签最近的一个 data-type 就是「商品图片」这一组
    final typeRe = RegExp(r'data-type="([A-Za-z0-9_]+)"');
    String? name;
    var typeIdx = -1;
    var best = span * 2;
    for (final m in typeRe.allMatches(window)) {
      final abs = winStart + m.start;
      final dist = (abs - labelIdx).abs();
      if (dist < best) {
        best = dist;
        name = m.group(1);
        typeIdx = abs;
      }
    }
    if (name == null || typeIdx < 0) return null;

    // 同一组里找文本为“已设置”的选项，取它的 data 取值
    final segStart = typeIdx - 1200 < 0 ? 0 : typeIdx - 1200;
    final segEnd = typeIdx + 4000 > html.length ? html.length : typeIdx + 4000;
    final seg = html.substring(segStart, segEnd);
    final liRe = RegExp(r'<li[^>]*data="([^"]*)"[^>]*>(.*?)</li>',
        caseSensitive: false, dotAll: true);
    for (final m in liRe.allMatches(seg)) {
      final text = m.group(2)!.replaceAll(RegExp(r'<[^>]+>'), '').trim();
      if (text.endsWith('已设置')) {
        return (name: name, value: m.group(1)!);
      }
    }
    // 兜底：取“已设置”文本前面最近的一个 data 取值
    final setIdx = seg.indexOf('已设置');
    if (setIdx > 0) {
      final before = seg.substring(0, setIdx);
      final dms = RegExp(r'data="([^"]*)"').allMatches(before).toList();
      if (dms.isNotEmpty) return (name: name, value: dms.last.group(1)!);
    }
    return null;
  }

  /// 诊断用：截取「商品图片」标签附近的原文，便于定位页面结构变化
  static String _imageLabelHint(String html) {
    final i = html.indexOf(_imageFilterLabel);
    if (i < 0) {
      return '页面里没有「$_imageFilterLabel」这几个字（页面 ${html.length} 字符）';
    }
    final s = i - 500 < 0 ? 0 : i - 500;
    final e = i + 500 > html.length ? html.length : i + 500;
    return '「$_imageFilterLabel」附近原文：\n${html.substring(s, e)}';
  }

  /// 诊断用：响应体压成一行并截断
  static String _brief(String s) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length <= 300 ? t : '${t.substring(0, 300)}…';
  }

  /// 查询商品库存变动明细（银豹 /Inventory/LoadStockChangeHistory）
  /// 按门店查询：内部用总账号 storeId（或工号回退）定位门店，cookie 走本地会话
  Future<StockHistoryResult> fetchStockHistory(
    StoreConfig store,
    String barcode, {
    String? startTime,
    String? endTime,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) {
      return StockHistoryResult(storeId: '', storeName: store.name, error: '条码为空');
    }
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) {
      return StockHistoryResult(storeId: '', storeName: store.name, error: '未登录');
    }
    try {
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) {
        return StockHistoryResult(storeId: '', storeName: store.name, error: '无法获取门店信息');
      }
      final params = <String, String>{
        'userId': userId,
        'barcode': code,
        'changeType': 'allStockChange',
      };
      if (startTime != null) params['beginDateTime'] = startTime;
      if (endTime != null) params['endDateTime'] = endTime;
      final pageData = _encodeForm(params);

      final uri = Uri.parse('$baseUrl/Inventory/LoadStockChangeHistory');
      final req = await _httpClient.postUrl(uri);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*');
      req.headers.set('Referer', '$baseUrl/Product/Manage');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      req.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      req.write(pageData);
      final resp = await req.close().timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) {
        return StockHistoryResult(
            storeId: userId, storeName: store.name, error: 'HTTP ${resp.statusCode}');
      }
      final body = await _readBody(resp);
      Map<String, dynamic> data;
      try {
        data = jsonDecode(body) as Map<String, dynamic>;
      } catch (_) {
        return StockHistoryResult(
            storeId: userId, storeName: store.name, error: '响应解析失败');
      }
      if (data['successed'] != true) {
        return StockHistoryResult(
            storeId: userId,
            storeName: store.name,
            error: data['msg']?.toString() ?? '查询失败');
      }
      final logs = data['stockChangeLogs'] as List? ?? const [];
      final records = <StockChangeRecord>[];
      double? prevStock;
      for (var i = 0; i < logs.length; i++) {
        final log = logs[i];
        if (log is! Map<String, dynamic>) continue;
        final exactStock = (log['exactStock'] as num?)?.toDouble();
        final reduce = (log['reduceQuantity'] as num?)?.toDouble() ?? 0;
        final increment = (log['incrementQuantity'] as num?)?.toDouble() ?? 0;
        final update = (log['updateQuantity'] as num?)?.toDouble() ?? 0;
        final remark = log['remark']?.toString() ?? '';
        final sn = (log['sn'] ??
                log['orderSn'] ??
                log['ticketId'] ??
                log['orderNo'] ??
                log['flowId'] ??
                log['stockFlowId'] ??
                '')
            .toString();
        // 银豹后台的备注列可能是服务端生成的：原始 remark 为空时，
        // 用单据流水号补齐，跟后台看到的一致
        final remarkText = remark.trim().isNotEmpty
            ? remark
            : (sn.trim().isNotEmpty ? '单据流水号：${sn.trim()}' : '');
        final operator =
            (log['CashierNameNumber'] ?? log['operatorName'] ?? log['operator'] ?? '-')
                .toString();

        // 计算本次变动数量
        // 银豹部分出库类型（如货流调出 stockout）只返回 incrementQuantity，
        // 方向需按 changeType 判定，否则会显示成 +N 而实际是 -N
        final ct = (log['changeType'] as String? ?? '').toLowerCase();
        final ctNorm = ct.replaceAll(RegExp(r'[^a-z]'), '');
        // 反结账 = 把已结账的销售撤回来，库存是加回去的。
        // 银豹后台显示「商品销售反结账 +1」，不能因为带 sell/sale 就算成减。
        final isReverse = ctNorm.contains('reverse') ||
            ctNorm.contains('anticheckout') ||
            ctNorm.contains('uncheckout');
        const reduceTypes = {
          'sale', 'sell', 'stocksell', 'stockout', 'loss',
        };
        final isReduceType = !isReverse &&
            (reduceTypes.contains(ct) ||
                ct.contains('sell') ||
                ct.contains('sale'));
        double? stockChange;
        if (reduce != 0) {
          stockChange = isReverse ? reduce : -reduce;
        } else if (increment != 0) {
          stockChange = isReduceType ? -increment : increment;
        } else if (update != 0) {
          stockChange = isReduceType ? -update : update;
        } else if (exactStock != null && prevStock != null) {
          stockChange = exactStock - prevStock;
        } else if (exactStock != null) {
          final prevMatch =
              RegExp(r'修改前库存[：:]?\s*([\d.]+)').firstMatch(remark);
          if (prevMatch != null) {
            final prev = double.tryParse(prevMatch.group(1)!);
            if (prev != null) stockChange = exactStock - prev;
          }
        }

        records.add(StockChangeRecord(
          index: i + 1,
          time: log['dateTime']?.toString() ?? '',
          operator: operator,
          changeType: _mapStockChangeType(
            log['changeType']?.toString() ?? '',
            remark: remark,
          ),
          stockChange: stockChange,
          correctedStock: exactStock,
          remark: remarkText,
          sn: sn.isEmpty ? null : sn,
        ));
        if (exactStock != null) prevStock = exactStock;
      }
      // 最新记录显示在最上面（银豹接口默认旧记录在前，序号同步反转）
      final sortedRecords = <StockChangeRecord>[];
      for (var i = 0; i < records.length; i++) {
        final rec = records[records.length - 1 - i];
        sortedRecords.add(StockChangeRecord(
          index: i + 1,
          time: rec.time,
          operator: rec.operator,
          changeType: rec.changeType,
          stockChange: rec.stockChange,
          correctedStock: rec.correctedStock,
          remark: rec.remark,
          sn: rec.sn,
        ));
      }
      return StockHistoryResult(
          storeId: userId, storeName: store.name, records: sortedRecords);
    } catch (e) {
      final msg = e is TimeoutException
          ? '查询超时：服务器响应较慢，请稍后重试或缩短查询时间范围'
          : '查询异常：$e';
      return StockHistoryResult(
          storeId: '', storeName: store.name, error: msg);
    }
  }

  /// 银豹变动类型编码 → 中文
  String _mapStockChangeType(String code, {String remark = ''}) {
    // 编码可能带下划线/空格/后缀（如 antiCheckoutOrder），先归一化再比
    final c = code.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
    // 反结账：银豹后台的显示名是「商品销售反结账」（不是笼统的「反结账」）
    if (c.contains('reverse') ||
        c.contains('anticheckout') ||
        c.contains('uncheckout')) {
      if (c.contains('wholesale')) return '大客户销售作废';
      return '商品销售反结账';
    }
    switch (c) {
      case 'editstock': return '编辑库存';
      case 'sale': case 'stocksell': return '商品销售';
      case 'return': case 'stockreturn': return '客户退货';
      case 'stockin': return '货流进货';
      case 'stockout': return '货流调出';
      case 'loss': return '商品报损';
      case 'unpack': return '组装拆分';
      case 'anticheckout':
      case 'anticheckoutorder':
      case 'uncheckout':
      case 'cancelcheckout':
      case 'voidcheckout':
        return '商品销售反结账';
      case 'newproduct': return '初始库存';
      default:
        // 接口没给类型编码、但备注写了反结账的，也归到反结账
        if (remark.contains('反结账') || remark.contains('取消结账')) {
          return '商品销售反结账';
        }
        return code;
    }
  }

  /// 并发查询所有门店
  Future<MultiStoreResult> queryAllStores(
    List<StoreConfig> stores,
    String barcode, {
    void Function(MultiStoreResult partial)? onPartial,
  }) async {
    final startTime = DateTime.now();
    final results = <String, StoreStockResult>{};

    // 为每个门店创建独立的计时器
    final storeTimers = <String, QueryStepTimer>{};
    for (int i = 0; i < stores.length; i++) {
      storeTimers['store${i + 1}'] = QueryStepTimer(stores[i].name);
    }

    // 并发查询所有门店
    final futures = <Future<void>>[];
    for (int i = 0; i < stores.length; i++) {
      final store = stores[i];
      final key = 'store${i + 1}';
      final timer = storeTimers[key]!;
      futures.add(_querySingleStore(store, barcode, key, results, timer: timer)
          .then((_) {
        if (onPartial == null) return;
        final partialStores = <String, StoreStockResult>{};
        for (int j = 0; j < stores.length; j++) {
          final k = 'store${j + 1}';
          partialStores[k] = results[k] ??
              StoreStockResult(
                storeName: stores[j].name,
                ok: false,
                loading: true,
              );
        }
        onPartial(MultiStoreResult(
          barcode: barcode,
          stores: partialStores,
          elapsedSeconds:
              DateTime.now().difference(startTime).inMilliseconds / 1000.0,
          diagnostics: const [],
        ));
      }));
    }

    await Future.wait(futures);

    final elapsed = DateTime.now().difference(startTime).inMilliseconds;
    final totalElapsedMs = elapsed;

    // 收集诊断数据（由上层 _query() 统一保存日志）
    final storeDiags = <StoreQueryDiagnostics>[];

    for (int i = 0; i < stores.length; i++) {
      final key = 'store${i + 1}';
      final storeResult = results[key];
      if (storeResult == null) continue;

      final timer = storeTimers[key]!;
      final diag = timer.done(
        success: storeResult.ok,
        error: storeResult.error,
      );
      storeDiags.add(diag);
    }

    return MultiStoreResult(
      barcode: barcode,
      stores: results,
      elapsedSeconds: totalElapsedMs / 1000.0,
      diagnostics: storeDiags,
    );
  }

  Future<void> _querySingleStore(
    StoreConfig store,
    String barcode,
    String key,
    Map<String, StoreStockResult> results, {
    QueryStepTimer? timer,
  }) async {
    try {
      final result = await queryByBarcode(store, barcode, timer: timer);
      results[key] = StoreStockResult(
        storeName: store.name,
        data: result.data,
        error: result.error,
        ok: result.ok,
      );
    } catch (e) {
      timer?.record('异常', detail: e.toString());
      results[key] = StoreStockResult(
        storeName: store.name,
        error: e.toString(),
        ok: false,
      );
    }
  }

  /// 银豹调货：创建货流调出单（数量加减，自动生成货单号）
  ///
  /// 与直接修改库存不同，调货在银豹变动记录中体现为
  /// 「货流调出 -N」（调出门店）和「货流进货 +N」（调入门店）。
  ///
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> transferStock(
    StoreConfig fromStore,
    StoreConfig toStore,
    String barcode,
    int quantity,
  ) async {
    final baseUrl = fromStore.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';
    if (quantity <= 0) return '调货数量必须大于0';

    final cookie = await _sessionManager.getCookie(fromStore.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      final fromUserId = await _resolveStoreUserId(fromStore, cookie);
      if (fromUserId == null) return '无法获取调出门店信息';
      final toUserId = toStore.storeId;
      if (toUserId.isEmpty) return '无法获取调入门店信息';

      // 19位 uid：13位毫秒时间戳 + 6位随机数字
      final uid19 = StringBuffer(
          DateTime.now().millisecondsSinceEpoch.toString());
      final random = Random();
      for (var i = 0; i < 6; i++) {
        uid19.write(random.nextInt(10));
      }

      final order = <String, dynamic>{
        'stockflowTypeNumber': '13',
        'fromUserId': fromUserId,
        'toUserId': toUserId,
        'items': [
          {'barcode': code, 'quantity': quantity.toString()},
        ],
        'rationPriceType': '3',
        'remarks': '',
        'needCorfirm': '0',
        'nextNeedCorfirm': '0',
        'uid': uid19.toString(),
      };
      final body = 'stockOrderJson=${Uri.encodeComponent(jsonEncode(order))}';

      final uri = Uri.parse('$baseUrl/StockFlow/CreateStockFlowOut');
      final req = await _httpClient.postUrl(uri);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*');
      req.headers.set('Referer', '$baseUrl/StockFlow/StockFlowList');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      req.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      req.write(body);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final respBody = await _readBody(resp);

      if (resp.statusCode != 200) {
        return '调货失败 (HTTP ${resp.statusCode})';
      }
      Map<String, dynamic> data;
      try {
        data = jsonDecode(respBody) as Map<String, dynamic>;
      } catch (_) {
        return '调货返回格式异常';
      }
      if (data['successed'] == true) {
        final sn = data['sn']?.toString() ?? '';
        // 银豹调货分两步：调出单创建后（调出门店 -N），
        // 调入门店还需确认收货（ConfirmStockFlowIn）库存才会 +N
        if (sn.isNotEmpty) {
          // 创建响应里若能直接拿到调货单 id，优先使用，避免查询列表失败
          final directFlowId = (data['flowId'] ??
                  data['stockFlowId'] ??
                  data['id'] ??
                  data['stockFlowIdValue'] ??
                  '')
              .toString();
          final confirmErr = await _confirmStockFlowIn(
            toStore,
            fromStore,
            sn,
            directFlowId: directFlowId,
          );
          if (confirmErr != null) {
            return '调出成功（货单 $sn），确认收货失败：$confirmErr；'
                '创建响应：${jsonEncode(data)}';
          }
        }
        return null;
      }
      final msg = data['message'] ?? data['msg'] ?? '';
      return msg.toString().isNotEmpty ? '调货失败：$msg' : '调货失败';
    } catch (e) {
      return '调货异常：$e';
    }
  }

  /// 调入门店确认收货：按货单号查询调货单 id 后调用 ConfirmStockFlowIn
  /// 返回 null 表示成功，否则返回错误信息
  Future<String?> _confirmStockFlowIn(
    StoreConfig toStore,
    StoreConfig fromStore,
    String sn, {
    String directFlowId = '',
  }) async {
    final baseUrl = toStore.baseUrl.replaceAll(RegExp(r'/$'), '');
    final cookie = await _sessionManager.getCookie(toStore.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';
    final toUserId = await _resolveStoreUserId(toStore, cookie);
    if (toUserId == null) return '无法获取调入门店信息';
    try {
      // 1. 定位调货单 id：查询门店货单列表按单号匹配（同时读取单据状态），
      //    查询失败时兜底使用创建响应中的 id
      String? flowId;
      String rowState = '';
      String lastListBody = '';
      // 银豹货单查询要求日期参数非空且格式与网页版一致：
      // YYYY.MM.DD HH:mm:ss（空格分隔，表单编码后为 %20）
      String fmtDate(DateTime dt) {
        String p2(int v) => v.toString().padLeft(2, '0');
        return '${dt.year}.${p2(dt.month)}.${p2(dt.day)}'
            ' ${p2(dt.hour)}:${p2(dt.minute)}:${p2(dt.second)}';
      }

      final now = DateTime.now();
      final beginTime = fmtDate(now.subtract(const Duration(days: 7)));
      final endTime = fmtDate(now.add(const Duration(days: 1)));
      // 先查调入（收货）方列表，找不到再查调出方列表兜底
      for (final store in [toStore, fromStore]) {
        final storeCookie = await _sessionManager.getCookie(store.storeKey);
        if (storeCookie == null || storeCookie.isEmpty) continue;
        final storeUserId = await _resolveStoreUserId(store, storeCookie);
        if (storeUserId == null) continue;
        final params = <String, String>{
          'userId': storeUserId,
          'stockFlowType': '',
          'beginTime': beginTime,
          'endTime': endTime,
          'stockFlowState': '',
          'supplierUid': '',
          'cashierUid': '',
          'timeType': '0',
          'sn': '',
          'pageIndex': '1',
          'pageSize': '1000',
          'orderColumn': '',
          'asc': 'false',
        };
        final listUri = Uri.parse('$baseUrl/StockFlow/LoadStockFlowByPage');
        final listReq = await _httpClient.postUrl(listUri);
        // 与银豹网页版请求保持一致：仅 Content-Type + Cookie
        listReq.headers.set('Content-Type',
            'application/x-www-form-urlencoded; charset=UTF-8');
        listReq.headers.set('Cookie', storeCookie);
        listReq.followRedirects = false;
        listReq.write(_encodeForm(params));
        final listResp =
            await listReq.close().timeout(const Duration(seconds: 15));
        final listBody = await _readBody(listResp);
        lastListBody = listBody;
        if (listResp.statusCode != 200) {
          final snippet = listBody.length > 300
              ? listBody.substring(0, 300)
              : listBody;
          return '查询货单失败 (HTTP ${listResp.statusCode})：$snippet';
        }
        Map<String, dynamic> listData;
        try {
          listData = jsonDecode(listBody) as Map<String, dynamic>;
        } catch (_) {
          final snippet = listBody.length > 400
              ? listBody.substring(0, 400)
              : listBody;
          return '查询货单返回格式异常：$snippet';
        }
        if (listData['successed'] != true) {
          final snippet = listBody.length > 400
              ? listBody.substring(0, 400)
              : listBody;
          return '查询货单未成功：${listData['msg'] ?? ''}；响应：$snippet';
        }
        final contentView = listData['contentView']?.toString() ?? '';
        final flowIdRegex =
            RegExp(r'<tr[^>]*\bdata="(\d+)"[^>]*>(.*?)</tr>',
                dotAll: true);
        for (final m in flowIdRegex.allMatches(contentView)) {
          final row = m.group(2) ?? '';
          if (row.contains(sn)) {
            flowId = m.group(1);
            rowState = row;
            break;
          }
        }
        if (flowId != null) break;
      }
      if (flowId == null && directFlowId.isNotEmpty) {
        flowId = directFlowId;
      }
      if (flowId == null) {
        final snippet = lastListBody.length > 400
            ? lastListBody.substring(0, 400)
            : lastListBody;
        return '未找到货单 $sn（已尝试调入方与调出方门店的货单列表）；'
            '列表响应：$snippet';
      }

      // 2. 创建时若已自动完成收货（nextNeedCorfirm=0，即网页版「提交完成」），
      //    无需再调用确认接口，直接视为成功
      if (rowState.contains('已完成收货')) {
        return null;
      }

      // 3. 确认收货（调入单 id 与货流单 id 相邻，+1 取调入单）
      final stockFlowId = (int.tryParse(flowId) ?? 0) + 1;
      final confirmUri = Uri.parse('$baseUrl/StockFlow/ConfirmStockFlowIn');
      final confirmReq = await _httpClient.postUrl(confirmUri);
      confirmReq.headers.set('User-Agent', _ua);
      confirmReq.headers.set('Accept', 'application/json, text/javascript, */*');
      confirmReq.headers.set('Referer', '$baseUrl/StockFlow/StockFlowList');
      confirmReq.headers.set('Origin', baseUrl);
      confirmReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      confirmReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      confirmReq.headers.set('Cookie', cookie);
      confirmReq.followRedirects = false;
      confirmReq.write('stockFlowId=$stockFlowId');
      final confirmResp =
          await confirmReq.close().timeout(const Duration(seconds: 15));
      final confirmBody = await _readBody(confirmResp);
      if (confirmResp.statusCode != 200) {
        final snippet = confirmBody.length > 400
            ? confirmBody.substring(0, 400)
            : confirmBody;
        return '确认收货失败 (HTTP ${confirmResp.statusCode})：$snippet';
      }
      Map<String, dynamic> confirmData;
      try {
        confirmData = jsonDecode(confirmBody) as Map<String, dynamic>;
      } catch (_) {
        final snippet = confirmBody.length > 400
            ? confirmBody.substring(0, 400)
            : confirmBody;
        return '确认收货返回格式异常：$snippet';
      }
      if (confirmData['successed'] == true) {
        return null;
      }
      final msg = confirmData['message'] ?? confirmData['msg'] ?? '';
      if (msg.toString().contains('无权操作')) {
        return '无权操作：总部账号无法直接代老店确认收货。'
            '调出单已创建，若老店已开启自动接收，其收银端上线后会自动确认收货；'
            '也可在老店后台手动确认。';
      }
      final snippet = confirmBody.length > 400
          ? confirmBody.substring(0, 400)
          : confirmBody;
      return msg.toString().isNotEmpty
          ? '$msg；响应：$snippet'
          : '确认收货未成功；响应：$snippet';
    } catch (e) {
      return '确认收货异常：$e';
    }
  }


  /// 修改商品库存
  ///
  /// 流程：搜索条码→提取 productId→FindProduct 获取完整数据→修改 stock→SaveProduct 保存
  ///
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductStock(
    StoreConfig store,
    String barcode,
    double newStock, {
    String? productUid,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';

      // 2. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }

      final contentView = searchData['contentView'] as String? ?? '';
      // 优先按商品 uid 精准定位（同一条码多个商品时更新用户选中的那一个）
      String? productId;
      if (productUid != null && productUid.isNotEmpty) {
        final uidRowRegex = RegExp(
            r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == productUid) {
            productId = m.group(1);
            break;
          }
        }
      }
      productId ??=
          RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      if (productId == null) return '未找到该商品';

      // 3. FindProduct 获取完整数据
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);

      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }

      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }

      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';

      // 4. 修改库存
      product['stock'] = newStock;
      product['stockQuantity'] = newStock;

      // 5. SaveProduct 保存
      final productJson = jsonEncode(product);
      final saveData = 'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';

      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);

      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }

      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] == true) {
          return null; // 成功
        }
        return saveResult['msg'] as String? ?? '保存失败';
      } catch (_) {
        return '保存响应异常';
      }
    } catch (e) {
      return '${store.name} 修改库存异常：${e.toString()}';
    }
  }

  /// 解析供货商名对应的银豹供货商 uid（缓存优先，未命中实时拉取并重试 1 次）
  Future<({String? uid, String? error})> _resolveSupplierUid(
    StoreConfig store,
    String baseUrl,
    String cookie,
    String userId,
    String supplierName,
  ) async {
    final cachedUidMap = _supplierUidCache[store.storeKey] ??
        await _loadSupplierUidCache(store.storeKey);
    if (cachedUidMap.isNotEmpty) {
      _supplierUidCache[store.storeKey] = cachedUidMap;
      final hit = _matchSupplierUid(supplierName, cachedUidMap);
      if (hit != null) return (uid: hit, error: null);
    }
    Map<String, String> uidMap = const {};
    String errorDiag = '无法获取银豹供货商列表';
    for (var attempt = 0; attempt < 2; attempt++) {
      final fetched = await _fetchSupplierUidMap(baseUrl, cookie, userId);
      if (fetched.uidMap.isNotEmpty) {
        uidMap = fetched.uidMap;
        _supplierUidCache[store.storeKey] = uidMap;
        await _saveSupplierUidCache(store.storeKey, uidMap);
        break;
      }
      errorDiag = '无法获取银豹供货商列表（${fetched.error}）';
    }
    if (uidMap.isEmpty) return (uid: null, error: errorDiag);
    final uid = _matchSupplierUid(supplierName, uidMap);
    if (uid == null) {
      final sample = uidMap.keys.take(8).join('、');
      return (
        uid: null,
        error: '银豹供货商列表中未找到「$supplierName」'
            '（当前共 ${uidMap.length} 个：$sample…）'
      );
    }
    return (uid: uid, error: null);
  }

  /// 修改商品供货商（与修改库存同一流程：搜索→FindProduct→改字段→SaveProduct）
  /// 新供货商设为商品默认供货商（替换原绑定列表）
  ///
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductSupplier(
    StoreConfig store,
    String barcode,
    String newSupplierName, {
    String? productUid,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';

      // 2. 获取供货商 uid（缓存优先 → 未命中实时拉取并自动重试 1 次）
      final uidRes = await _resolveSupplierUid(
          store, baseUrl, cookie, userId, newSupplierName);
      if (uidRes.error != null) return uidRes.error;
      final newSupplierUid = uidRes.uid!;

      // 3. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }

      final contentView = searchData['contentView'] as String? ?? '';
      // 优先按商品 uid 精准定位（同一条码多个商品时更新用户选中的那一个）
      String? productId;
      if (productUid != null && productUid.isNotEmpty) {
        final uidRowRegex = RegExp(
            r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == productUid) {
            productId = m.group(1);
            break;
          }
        }
      }
      productId ??=
          RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      if (productId == null) return '未找到该商品';


      // 4. FindProduct 获取完整数据
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);

      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }

      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }

      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';

      // 5. 修改供货商字段（新供货商设为默认，替换原绑定列表）
      product['supplierUid'] = newSupplierUid;
      product['supplierName'] = newSupplierName;
      product['supplierRangeList'] = [
        {
          'supplierUid': newSupplierUid,
          'supplierName': newSupplierName,
          'isDefault': '1',
        },
      ];

      // 6. SaveProduct 保存
      final productJson = jsonEncode(product);
      final saveData = 'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';

      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);

      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }

      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] == true) {
          return null; // 成功
        }
        return saveResult['msg'] as String? ?? '保存失败';
      } catch (_) {
        return '保存响应异常';
      }
    } catch (e) {
      return '${store.name} 修改供货商异常：${e.toString()}';
    }
  }

  /// 读取门店的「商品分类」列表（/Category/LoadCategoryDDLJson）
  /// 每个门店的分类 UID 都不一样，同步时必须按门店各自解析。
  /// 分类可能是多级的（parentUid 指向父分类）。
  Future<({List<StoreCategory> categories, String? error, String debug})>
      fetchStoreCategories(StoreConfig store) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) {
      return (categories: const <StoreCategory>[], error: '未登录', debug: '');
    }
    String clip(String s) => s.length > 800 ? s.substring(0, 800) : s;
    try {
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) {
        return (categories: const <StoreCategory>[], error: '无法获取门店信息', debug: '');
      }
      final uri = Uri.parse('$baseUrl/Category/LoadCategoryDDLJson');
      final req = await _httpClient.postUrl(uri);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*');
      req.headers.set('Referer', '$baseUrl/Product/Manage');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      req.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      req.write(_encodeForm({
        'userId': userId,
        'withMnemonicCode': 'true',
        'withCashierCategoryDisable': 'true',
      }));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final body = await _readBody(resp);
      if (resp.statusCode != 200) {
        return (
          categories: const <StoreCategory>[],
          error: '读取分类失败 (HTTP ${resp.statusCode})',
          debug: clip(body)
        );
      }
      final parsed = jsonDecode(body);
      if (parsed is! Map || parsed['successed'] != true) {
        return (
          categories: const <StoreCategory>[],
          error: '读取分类失败（返回 successed=false）',
          debug: clip(body)
        );
      }
      final raw = (parsed['categorys'] as List?) ?? const [];
      final out = <StoreCategory>[];
      final seen = <String>{};
      for (final e in raw) {
        if (e is! Map) continue;
        final id = (e['txtUid'] ?? e['uid'] ?? e['id'] ?? '').toString().trim();
        final name =
            (e['name'] ?? e['categoryName'] ?? e['text'] ?? '').toString().trim();
        if (id.isEmpty || name.isEmpty || !seen.add(id)) continue;
        final parent =
            (e['parentUid'] ?? e['parentCategoryUid'] ?? '').toString().trim();
        final tier = int.tryParse((e['tier'] ?? '').toString().trim()) ?? 0;
        out.add(StoreCategory(
          id: id,
          name: name,
          parentId: parent == '0' ? '' : parent,
          tier: tier,
        ));
      }
      if (out.isEmpty) {
        return (
          categories: const <StoreCategory>[],
          error: '该门店还没有商品分类',
          debug: clip(body)
        );
      }
      return (categories: out, error: null, debug: '');
    } catch (e) {
      return (
        categories: const <StoreCategory>[],
        error: '读取分类异常：$e',
        debug: ''
      );
    }
  }
  /// 修改商品分类（搜索→FindProduct→改 categoryUid→SaveProduct）
  /// [categoryUid] 必须是该门店自己的分类 UID（各门店不一样）。
  Future<String?> updateProductCategory(
    StoreConfig store,
    String barcode, {
    required String categoryUid,
    String categoryName = '',
    String? productUid,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';
    if (categoryUid.isEmpty) return '分类为空';
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';
    try {
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });
      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp =
          await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);
      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }
      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }
      final contentView = searchData['contentView'] as String? ?? '';
      String? productId;
      if (productUid != null && productUid.isNotEmpty) {
        final uidRowRegex =
            RegExp(r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == productUid) {
            productId = m.group(1);
            break;
          }
        }
      }
      productId ??=
          RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      if (productId == null) return '未找到该商品';
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);
      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }
      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }
      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';
      // 5. 写分类字段（银豹前端就是写 categoryUid + categoryName）
      product['categoryUid'] = categoryUid;
      if (categoryName.isNotEmpty) product['categoryName'] = categoryName;
      for (final k in const ['productCategoryUid', 'productCategoryId', 'categoryId']) {
        if (product.containsKey(k)) product[k] = categoryUid;
      }
      if (categoryName.isNotEmpty) {
        for (final k in const ['productCategoryName']) {
          if (product.containsKey(k)) product[k] = categoryName;
        }
      }
      final productJson = jsonEncode(product);
      final saveData =
          'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';
      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);
      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }
      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] != true) {
          return saveResult['msg'] as String? ?? '保存失败';
        }
      } catch (_) {
        return '保存响应异常';
      }

      // 6. 回读校验：分类真的变了才算成功（防止服务器忽略字段还回 successed=true）
      final verifyReq = await _httpClient.postUrl(findUri);
      verifyReq.headers.set('User-Agent', _ua);
      verifyReq.headers.set('Accept', 'application/json, text/javascript, */*');
      verifyReq.headers.set('Referer', '$baseUrl/Product/Manage');
      verifyReq.headers.set('Origin', baseUrl);
      verifyReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      verifyReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      verifyReq.headers.set('Cookie', cookie);
      verifyReq.followRedirects = false;
      verifyReq.write('productId=$productId');
      final verifyResp =
          await verifyReq.close().timeout(const Duration(seconds: 15));
      final verifyBody = await _readBody(verifyResp);
      try {
        final vData = jsonDecode(verifyBody) as Map<String, dynamic>;
        final vp = vData['product'] as Map<String, dynamic>?;
        if (vp == null) return '保存成功，但回读不到商品数据';
        final gotUid = (vp['categoryUid'] ??
                vp['productCategoryUid'] ??
                vp['categoryId'] ??
                '')
            .toString()
            .trim();
        final gotName = (vp['categoryName'] ?? vp['productCategoryName'] ?? '')
            .toString()
            .trim();
        if (gotUid.isEmpty) {
          final keys = vp.keys
              .where((k) => k.toString().toLowerCase().contains('categor'))
              .map((k) => '$k=${vp[k]}')
              .join(', ');
          return '保存后分类为空（商品里分类字段：${keys.isEmpty ? '一个都没有' : keys}）';
        }
        if (gotUid != categoryUid) {
          return '保存后分类没变（服务器仍是 $gotUid / $gotName，期望 $categoryUid / $categoryName）';
        }
      } catch (_) {
        return '保存成功，但回读校验失败';
      }
      return null;
    } catch (e) {
      return '${store.name} 修改分类异常：$e';
    }
  }

  /// 修改商品名称（与修改库存同一流程：搜索→FindProduct→改字段→SaveProduct）
  ///
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductName(
    StoreConfig store,
    String barcode,
    String newName, {
    String? productUid,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';
    final newNameTrim = newName.trim();
    if (newNameTrim.isEmpty) return '商品名称不能为空';

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';

      // 2. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }

      final contentView = searchData['contentView'] as String? ?? '';
      // 优先按商品 uid 精准定位（同一条码多个商品时更新用户选中的那一个）
      String? productId;
      if (productUid != null && productUid.isNotEmpty) {
        final uidRowRegex = RegExp(
            r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == productUid) {
            productId = m.group(1);
            break;
          }
        }
      }
      productId ??=
          RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      if (productId == null) return '未找到该商品';

      // 3. FindProduct 获取完整数据
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);

      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }

      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }

      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';

      // 4. 修改名称字段
      product['name'] = newNameTrim;
      if (product.containsKey('productName')) {
        product['productName'] = newNameTrim;
      }

      // 5. SaveProduct 保存
      final productJson = jsonEncode(product);
      final saveData = 'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';

      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);

      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }

      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] == true) {
          return null; // 成功
        }
        return saveResult['msg'] as String? ?? '保存失败';
      } catch (_) {
        return '保存响应异常';
      }
    } catch (e) {
      return '${store.name} 修改名称异常：${e.toString()}';
    }
  }
  /// 修改商品价格（售价 sellPrice / 进价 buyPrice，传哪个改哪个）并同步到银豹该门店。
  /// 流程与 updateProductName 一致：搜条码 → FindProduct → 改字段 → SaveProduct。
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductPrice(
    StoreConfig store,
    String barcode, {
    double? sellPrice,
    double? buyPrice,
    String? productUid,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';
    if (sellPrice == null && buyPrice == null) return '没有要修改的价格';
    for (final v in [sellPrice, buyPrice]) {
      if (v == null) continue;
      if (v.isNaN || v.isInfinite) return '价格格式不对';
      if (v < 0) return '价格不能为负数';
      if (v > 99999999.99) return '价格超出银豹允许的上限';
    }
    final sellText = sellPrice?.toStringAsFixed(2);
    final buyText = buyPrice?.toStringAsFixed(2);

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';

      // 2. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp =
          await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }

      final contentView = searchData['contentView'] as String? ?? '';
      // 优先按商品 uid 精准定位（同一条码多个商品时更新用户选中的那一个）
      String? productId;
      if (productUid != null && productUid.isNotEmpty) {
        final uidRowRegex = RegExp(
            r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == productUid) {
            productId = m.group(1);
            break;
          }
        }
      }
      productId ??=
          RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      if (productId == null) return '未找到该商品';

      // 3. FindProduct 获取完整数据
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);

      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }

      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }

      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';

      // 4. 修改价格字段
      if (sellText != null) product['sellPrice'] = sellText;
      if (buyText != null) product['buyPrice'] = buyText;

      // 5. SaveProduct 保存
      final productJson = jsonEncode(product);
      final saveData = 'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';

      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);

      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }

      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] == true) {
          return null; // 成功
        }
        return saveResult['msg'] as String? ?? '保存失败';
      } catch (_) {
        return '保存响应异常';
      }
    } catch (e) {
      return '${store.name} 修改价格异常：${e.toString()}';
    }
  }

  /// 总部模式专用：把改好的商品字段用官方「同步商品到门店」一次推给所有门店，
  /// 比逐店 FindProduct+SaveProduct 快得多（和同步图片同一个接口）。
  /// [apply] 在源店商品 JSON 上改字段；[attributes] 是要同步给目标门店的字段名
  /// （如 sellPrice / buyPrice / productName / supplier，remarks=商品描述）。
  /// 传入 note* 时可顺带把一条操作记录合并进商品描述并一起下发。
  /// 返回 (全局错误, 逐店结果(store, error, 耗时ms))，error 为 null 表示成功。
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductFieldsToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    required void Function(Map<String, dynamic> product) apply,
    required List<String> attributes,
    Map<String, dynamic>? product,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    final code = barcode.trim();
    if (code.isEmpty) {
      return ('条码为空', const <(StoreConfig, String?, int)>[]);
    }

    // 1. 取源店商品 JSON（调用方已读好时可传入，省一次请求）
    Map<String, dynamic> src;
    if (product != null) {
      src = product;
    } else {
      final (pErr, p) =
          await fetchProductForSync(source, code, productUid: productUid);
      if (pErr != null) {
        return (pErr, const <(StoreConfig, String?, int)>[]);
      }
      if (p == null) {
        return ('源商品数据为空', const <(StoreConfig, String?, int)>[]);
      }
      src = p;
    }

    // 2. 改字段（可选：同时把操作记录合并进商品描述）并保存回源店
    apply(src);
    var noteWritten = false;
    if (noteOperatorName != null &&
        noteOperatorName.trim().isNotEmpty &&
        noteActionLabel != null &&
        noteActionLabel.isNotEmpty) {
      src['description'] = mergeOperationNoteLine(
        src['description'] as String?,
        buildOperationNote(noteOperatorName, noteActionLabel),
        noteMatchLabel ?? noteActionLabel,
      );
      noteWritten = true;
    }
    final saveErr = await _saveProductRaw(source, src);
    if (saveErr != null) return (saveErr, const <(StoreConfig, String?, int)>[]);

    // 3. 官方同步指定字段（含商品描述 remarks）到其余门店
    final attrs = <String>[
      ...attributes,
      if (noteWritten) 'remarks',
    ];
    return syncProductToStores(
      source: source,
      targets: targets,
      barcode: code,
      productUid: productUid,
      product: src,
      attributes: attrs,
    );
  }

  /// 总部模式改价：价格字段（+可选操作记录）一次同步到所有门店
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductPriceToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    double? sellPrice,
    double? buyPrice,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    if (sellPrice == null && buyPrice == null) {
      return ('没有要修改的价格', const <(StoreConfig, String?, int)>[]);
    }
    for (final v in [sellPrice, buyPrice]) {
      if (v == null) continue;
      if (v.isNaN || v.isInfinite) {
        return ('价格格式不对', const <(StoreConfig, String?, int)>[]);
      }
      if (v < 0) {
        return ('价格不能为负数', const <(StoreConfig, String?, int)>[]);
      }
      if (v > 99999999.99) {
        return ('价格超出银豹允许的上限', const <(StoreConfig, String?, int)>[]);
      }
    }
    return syncProductFieldsToStores(
      source: source,
      targets: targets,
      barcode: barcode,
      productUid: productUid,
      attributes: [
        if (sellPrice != null) 'sellPrice',
        if (buyPrice != null) 'buyPrice',
      ],
      apply: (product) {
        if (sellPrice != null) {
          product['sellPrice'] = sellPrice.toStringAsFixed(2);
        }
        if (buyPrice != null) {
          product['buyPrice'] = buyPrice.toStringAsFixed(2);
        }
      },
      noteOperatorName: noteOperatorName,
      noteActionLabel: noteActionLabel,
      noteMatchLabel: noteMatchLabel,
    );
  }

  /// 总部模式改商品名称：一次同步到所有门店
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductNameToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    required String newName,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    final name = newName.trim();
    if (name.isEmpty) {
      return ('商品名称不能为空', const <(StoreConfig, String?, int)>[]);
    }
    return syncProductFieldsToStores(
      source: source,
      targets: targets,
      barcode: barcode,
      productUid: productUid,
      attributes: const ['productName'],
      apply: (product) {
        product['name'] = name;
        if (product.containsKey('productName')) product['productName'] = name;
      },
      noteOperatorName: noteOperatorName,
      noteActionLabel: noteActionLabel,
      noteMatchLabel: noteMatchLabel,
    );
  }

  /// 总部模式改供货商：解析供货商 uid 后一次同步到所有门店
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductSupplierToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    required String newSupplierName,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    final baseUrl = source.baseUrl.replaceAll(RegExp(r'/$'), '');
    final cookie = await _sessionManager.getCookie(source.storeKey);
    if (cookie == null || cookie.isEmpty) {
      return ('未登录', const <(StoreConfig, String?, int)>[]);
    }
    final userId = await _resolveStoreUserId(source, cookie);
    if (userId == null) {
      return ('无法获取门店信息', const <(StoreConfig, String?, int)>[]);
    }
    final uidRes =
        await _resolveSupplierUid(source, baseUrl, cookie, userId, newSupplierName);
    if (uidRes.error != null) {
      return (uidRes.error, const <(StoreConfig, String?, int)>[]);
    }
    final supplierUid = uidRes.uid!;
    return syncProductFieldsToStores(
      source: source,
      targets: targets,
      barcode: barcode,
      productUid: productUid,
      attributes: const ['supplier'],
      apply: (product) {
        product['supplierUid'] = supplierUid;
        product['supplierName'] = newSupplierName;
        product['supplierRangeList'] = [
          {
            'supplierUid': supplierUid,
            'supplierName': newSupplierName,
            'isDefault': '1',
          },
        ];
      },
      noteOperatorName: noteOperatorName,
      noteActionLabel: noteActionLabel,
      noteMatchLabel: noteMatchLabel,
    );
  }

  /// 读取门店的「商品单位」列表（/Product/LoadStoreProductUnits）
  /// 网页用 GET，部分门店/网关只认 POST，两种都试一遍
  /// 返回 (units, error, debug)：units 非空即成功，debug 是原始行（诊断用）
  Future<({List<(String id, String name)> units, String? error, String debug})>
      fetchStoreUnits(StoreConfig store) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) {
      return (units: const <(String, String)>[], error: '未登录', debug: '');
    }
    try {
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) {
        return (
          units: const <(String, String)>[],
          error: '无法获取门店信息',
          debug: ''
        );
      }
      String lastErr = '';
      String lastDebug = '';
      for (final useGet in const [true, false]) {
        final res =
            await _loadUnitsOnce(baseUrl, cookie, userId, useGet: useGet);
        if (res.units.isNotEmpty) {
          return (units: res.units, error: null, debug: res.debug);
        }
        lastErr = res.error ?? '未知原因';
        lastDebug = res.debug;
      }
      return (
        units: const <(String, String)>[],
        error: '读取单位列表失败：$lastErr',
        debug: lastDebug
      );
    } catch (e) {
      return (
        units: const <(String, String)>[],
        error: '获取单位列表异常：$e',
        debug: ''
      );
    }
  }

  /// 单位行里真正用于商品的编号：商品里存的是行里的 txtUid（不是内部行号 id），
  /// 老版本/异常返回时依次退回 uid、id
  static String _unitRowId(Map<dynamic, dynamic> row) {
    for (final key in const ['txtUid', 'uid', 'id']) {
      final v = (row[key] ?? '').toString().trim();
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  /// 单位行原文（只留跟编号/名称有关的键，诊断用，最多 [maxRows] 行）
  static String _unitRowDebug(List<dynamic> raw, int maxRows) {
    final rows = <String>[];
    for (final e in raw) {
      if (rows.length >= maxRows) break;
      if (e is! Map) continue;
      final picked = <String, dynamic>{};
      for (final k in e.keys) {
        final lk = k.toString().toLowerCase();
        if (lk == 'id' || lk.contains('name') || lk.contains('unit')) {
          picked[k.toString()] = e[k];
        }
      }
      picked['_used'] = _unitRowId(e);
      rows.add(jsonEncode(picked));
    }
    return rows.join('\n');
  }

  /// 单次请求银豹单位列表：[useGet] true 走 GET 查询串，false 走 POST 表单
  Future<
      ({
        List<(String id, String name)> units,
        String? error,
        String debug
      })> _loadUnitsOnce(
    String baseUrl,
    String cookie,
    String userId, {
    required bool useGet,
  }) async {
    final method = useGet ? 'GET' : 'POST';
    try {
      final uri = Uri.parse(useGet
          ? '$baseUrl/Product/LoadStoreProductUnits'
              '?userId=${Uri.encodeComponent(userId)}'
          : '$baseUrl/Product/LoadStoreProductUnits');
      final req = useGet
          ? await _httpClient.getUrl(uri)
          : await _httpClient.postUrl(uri);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*');
      req.headers.set('Referer', '$baseUrl/Product/Manage');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      if (!useGet) {
        req.headers.set('Content-Type',
            'application/x-www-form-urlencoded; charset=UTF-8');
      }
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      if (!useGet) req.write(_encodeForm({'userId': userId}));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final body = await _readBody(resp);
      if (resp.statusCode != 200) {
        return (
          units: const <(String, String)>[],
          error: '$method HTTP ${resp.statusCode}',
          debug: ''
        );
      }
      final data = jsonDecode(body) as Map<String, dynamic>;
      final raw = data['productunits'];
      final units = <(String, String)>[];
      var debug = '';
      if (raw is List) {
        debug = _unitRowDebug(raw, 8);
        for (final e in raw) {
          if (e is! Map) continue;
          final id = _unitRowId(e);
          final name = (e['name'] ?? '').toString().trim();
          if (name.isEmpty || id.isEmpty) continue;
          units.add((id, name));
        }
      }
      if (units.isEmpty) {
        return (
          units: units,
          error: '$method 返回里没有单位，'
              '请先在银豹后台「商品单位」给该门店新增单位',
          debug: debug
        );
      }
      return (units: units, error: null, debug: debug);
    } catch (e) {
      return (
        units: const <(String, String)>[],
        error: '$method 请求异常：$e',
        debug: ''
      );
    }
  }
  /// 单位名 → 单位 uid（按门店单位列表匹配，精确优先，忽略大小写兜底）
  Future<({String? uid, String? name, String? error})> resolveUnit(
    StoreConfig store,
    String unitName,
  ) async {
    final name = unitName.trim();
    if (name.isEmpty) return (uid: null, name: null, error: '单位不能为空');
    final res = await fetchStoreUnits(store);
    if (res.units.isEmpty) {
      return (uid: null, name: null, error: res.error ?? '无法获取单位列表');
    }
    for (final u in res.units) {
      if (u.$2 == name) return (uid: u.$1, name: u.$2, error: null);
    }
    final lower = name.toLowerCase();
    for (final u in res.units) {
      if (u.$2.toLowerCase() == lower) {
        return (uid: u.$1, name: u.$2, error: null);
      }
    }
    final sample = res.units.take(10).map((u) => u.$2).join('、');
    return (
      uid: null,
      name: null,
      error: '该门店单位列表里没有「$name」'
          '（现有 ${res.units.length} 个：$sample…），请先在银豹后台新增该单位'
    );
  }

  /// 判断单位换算表里的某一条是不是「主单位」
  /// 银豹不同门店可能写 isBase=1 / "1" / true / "true"，也可能整表缺这个标记
  static bool isBaseUnitEntry(Object? entry) {
    if (entry is! Map) return false;
    final v = entry['isBase'];
    if (v == null) return false;
    final s = v.toString().trim().toLowerCase();
    return s == '1' || s == 'true';
  }

  /// 读取商品 JSON 里的主单位名（FindProduct 数据）
  static String readProductUnitName(Map<String, dynamic> product) {
    for (final key in const ['baseUnitName', 'unitName', 'productUnitName']) {
      final v = (product[key] ?? '').toString().trim();
      if (v.isNotEmpty) return v;
    }
    final raw = product['productUnitExchangeList'];
    if (raw is List) {
      for (final e in raw) {
        if (isBaseUnitEntry(e) && e is Map) {
          final v = (e['productUnitName'] ?? '').toString().trim();
          if (v.isNotEmpty) return v;
        }
      }
    }
    return '';
  }

  /// 读取商品 JSON 里主单位的 uid（读不到返回空串：说明这份 JSON 没带单位字段）
  static String readProductUnitUid(Map<String, dynamic> product) {
    for (final key in const ['baseUnitUid', 'unitUid', 'unit']) {
      final v = (product[key] ?? '').toString().trim();
      if (v.isNotEmpty) return v;
    }
    final raw = product['productUnitExchangeList'];
    if (raw is List) {
      for (final e in raw) {
        if (isBaseUnitEntry(e) && e is Map) {
          for (final key in const ['productUnitUid', 'productUnitTxtUid']) {
            final v = (e[key] ?? '').toString().trim();
            if (v.isNotEmpty) return v;
          }
        }
      }
    }
    return '';
  }

  /// 单位相关字段原文（诊断用：单位改不动时把这段复制出来看银豹的字段名）
  static String unitDebugJson(Map<String, dynamic> product) {
    final buf = StringBuffer();
    buf.writeln('商品字段名: ${product.keys.join(', ')}');
    final unitFields = <String, dynamic>{};
    for (final e in product.entries) {
      if (e.key == 'productUnitExchangeList') continue;
      if (e.key.toLowerCase().contains('unit')) {
        unitFields[e.key] = e.value;
      }
    }
    buf.writeln('单位相关字段: ${jsonEncode(unitFields)}');
    final raw = product['productUnitExchangeList'];
    buf.writeln('productUnitExchangeList: '
        '${raw == null ? '（无此字段）' : jsonEncode(raw)}');
    return buf.toString();
  }

  /// 回读校验：保存后再读一次商品，确认主单位真的变成了目标单位。
  /// 返回 null 表示确认成功，否则返回可复制的诊断文本。
  Future<String?> verifyProductUnit(
    StoreConfig store,
    String barcode, {
    required String wantUid,
    required String wantName,
    String beforeDebug = '',
    String? productUid,
  }) async {
    final (vErr, verify) =
        await fetchProductForSync(store, barcode, productUid: productUid);
    if (vErr != null || verify == null) {
      return '回读校验没拿到商品数据（${vErr ?? '未知原因'}）';
    }
    final afterUid = readProductUnitUid(verify);
    final afterName = readProductUnitName(verify);
    // 银豹不同门店 JSON 里单位既可能是编号也可能是名称，两种都算改成功
    final jsonOk = (afterUid.isNotEmpty &&
            (afterUid == wantUid || afterUid == wantName)) ||
        (afterName.isNotEmpty && afterName == wantName);
    if (jsonOk) {
      // 商品 JSON 变了不代表后台/收银看见的就是新单位，再用商品列表确认一次
      String listUnit = '';
      try {
        final res = await queryByBarcode(store, barcode);
        listUnit = res.data?.unit ?? '';
      } catch (_) {
        // 列表校验失败不影响判断
      }
      if (listUnit.isNotEmpty && listUnit != '—' && listUnit != wantName) {
        final unitRows = await fetchStoreUnits(store);
        return '保存接口返回成功，但银豹商品列表里显示的还是「$listUnit」'
            '（单位没真正改过去）\n'
            '目标单位：$wantName（本次写入的单位编号=$wantUid）\n'
            '商品列表里的单位显示：$listUnit\n'
            '${unitRows.debug.isEmpty ? '' : '该门店单位列表原始行：\n${unitRows.debug}\n'}\n'
            '${beforeDebug.isEmpty ? '' : '【修改前】\n$beforeDebug\n'}'
            '【保存后商品JSON】\n${unitDebugJson(verify)}';
      }
      return null;
    }
    final unitRows = await fetchStoreUnits(store);
    return '目标单位：$wantName（本次写入的单位编号=$wantUid）\n'
        '保存后回读：${afterName.isEmpty ? '（读不到单位名）' : afterName}'
        '${afterUid.isEmpty ? '' : '（单位编号=$afterUid）'}\n'
        '${unitRows.debug.isEmpty ? '' : '该门店单位列表原始行：\n${unitRows.debug}\n'}\n'
        '${beforeDebug.isEmpty ? '' : '【修改前】\n$beforeDebug\n'}'
        '【保存后】\n${unitDebugJson(verify)}';
  }
  /// 单位字段诊断文本：门店单位列表 + 商品里的单位字段原文 + 列表显示的单位
  /// 供用户一键复制发给管理员排查
  Future<String> buildUnitDiagnostic(
    StoreConfig store,
    String barcode, {
    String? productUid,
  }) async {
    final buf = StringBuffer();
    buf.writeln('门店：${store.name}');
    buf.writeln('条码：$barcode');
    buf.writeln();
    final unitList = await fetchStoreUnits(store);
    if (unitList.units.isEmpty) {
      buf.writeln('门店单位列表：读取失败（${unitList.error ?? '空'}）');
    } else {
      buf.writeln('门店单位列表（${unitList.units.length} 个，ID=名称）：');
      buf.writeln(unitList.units.map((u) => '${u.$1}=${u.$2}').join('，'));
      if (unitList.debug.isNotEmpty) {
        buf.writeln('单位原始行（核对编号字段，_used 是本次会用到的编号）：');
        buf.writeln(unitList.debug);
      }
    }
    buf.writeln();
    final (err, product) =
        await fetchProductForSync(store, barcode, productUid: productUid);
    if (err != null || product == null) {
      buf.writeln('商品数据读取失败：${err ?? '无数据'}');
      return buf.toString();
    }
    buf.writeln('【商品 JSON 单位字段】');
    buf.write(unitDebugJson(product));
    try {
      final res = await queryByBarcode(store, barcode);
      buf.writeln();
      buf.writeln('商品列表里显示的单位：${res.data?.unit ?? '（查不到）'}');
    } catch (_) {
      // 忽略
    }
    return buf.toString();
  }

  /// 把主单位写进商品 JSON。
  /// 银豹保存时：顶层 baseUnitName 写「单位名称」，
  /// 商品引用的单位编号写进 productUnitExchangeList（productUnitUid/productUnitTxtUid + isBase=1）。
  static void applyBaseUnit(
    Map<String, dynamic> product,
    String unitUid,
    String unitName,
  ) {
    product['baseUnitName'] = unitName;
    for (final key in const ['baseUnitUid', 'unitUid']) {
      if (product.containsKey(key)) product[key] = unitUid;
    }
    for (final key in const ['unitName', 'productUnitName']) {
      if (product.containsKey(key)) product[key] = unitName;
    }
    if (product.containsKey('unit')) {
      // 这份 JSON 里的 unit 字段原本存的是名称还是编号，按原样跟写
      final oldUnitRaw = (product['unit'] ?? '').toString().trim();
      final oldName = readProductUnitName(product);
      product['unit'] = (oldUnitRaw.isNotEmpty && oldUnitRaw == oldName)
          ? unitName
          : unitUid;
    }
    final raw = product['productUnitExchangeList'];
    final list = raw is List ? List<dynamic>.of(raw) : <dynamic>[];
    var target = -1;
    for (var i = 0; i < list.length; i++) {
      if (isBaseUnitEntry(list[i])) {
        target = i;
        break;
      }
    }
    // 整表都没标主单位时，退回改第一条（银豹的主单位通常在第一条）
    if (target < 0 && list.isNotEmpty) target = 0;
    if (target >= 0 && list[target] is Map) {
      final m = Map<String, dynamic>.from(list[target] as Map);
      m['productUnitUid'] = unitUid;
      m['productUnitTxtUid'] = unitUid;
      m['productUnitName'] = unitName;
      m['isBase'] = 1;
      list[target] = m;
    } else {
      list.insert(0, <String, dynamic>{
        'productUnitUid': unitUid,
        'productUnitTxtUid': unitUid,
        'unitQuantity': 1,
        'baseUnitQuantity': 1,
        'isBase': 1,
        'isRequest': 0,
        'isTicket': -1,
        'isDiscard': -1,
        'productUnitName': unitName,
      });
    }
    product['productUnitExchangeList'] = list;
  }
  /// 修改商品主单位（仅该门店）：搜条码 → FindProduct → 改单位 → SaveProduct
  /// [unitUid] 已知该门店单位 uid 时传入，省一次单位列表请求；不传则按名称现查
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductUnit(
    StoreConfig store,
    String barcode, {
    required String unitName,
    String? unitUid,
    String? productUid,
  }) async {
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';
    String uid;
    String name;
    if (unitUid != null && unitUid.isNotEmpty) {
      uid = unitUid;
      name = unitName.trim();
    } else {
      final unitRes = await resolveUnit(store, unitName);
      if (unitRes.error != null) return unitRes.error;
      uid = unitRes.uid!;
      name = unitRes.name!;
    }
    final (pErr, product) =
        await fetchProductForSync(store, code, productUid: productUid);
    if (pErr != null) return pErr;
    if (product == null) return '未找到该商品';
    final beforeDebug = unitDebugJson(product);
    applyBaseUnit(product, uid, name);
    final saveErr = await _saveProductRaw(store, product);
    if (saveErr != null) return saveErr;
    // 回读校验：银豹对不认识的字段是静默忽略，这里确认单位真的改过去了
    final vMsg = await verifyProductUnit(
      store,
      code,
      wantUid: uid,
      wantName: name,
      beforeDebug: beforeDebug,
      productUid: productUid,
    );
    if (vMsg != null) {
      return '单位没能改成功（保存接口返回成功，但回读不一致）\n$vMsg';
    }
    return null;
  }

  /// 只看银豹商品列表里的「主单位」列，判断单位有没有真的改过去。
  /// true=已生效；false=没生效（列表里空着或还是别的单位）；null=列表没查到（无法判断）
  Future<bool?> isUnitAppliedOnList(
    StoreConfig store,
    String barcode,
    String wantName,
  ) async {
    final want = wantName.trim();
    if (want.isEmpty) return null;
    try {
      final res = await queryByBarcode(store, barcode);
      final shown = (res.data?.unit ?? '').trim();
      if (shown.isEmpty || shown == '—') return false;
      return shown == want;
    } catch (_) {
      return null;
    }
  }

  /// 总部模式改单位：只改一个门店（源店），再用官方「同步商品到门店」一键推给其他门店。
  /// 1) 源店：改单位 + 把操作记录写进商品描述（syncProductFieldsToStores 内部完成）
  /// 2) 官方同步：一次请求把商品单位换算表推给其他门店（很快）
  /// 3) 逐店回读：哪家没同步过去，就用该店自己的单位编号补写一次（各门店单位编号不同）
  /// 返回 repaired = 需要单独补写的门店（它的商品描述也要再写一次）。
  Future<
      ({
        String? globalErr,
        bool officialSync,
        List<(StoreConfig store, String? error, int ms)> results,
        List<StoreConfig> repaired,
      })> syncProductUnitToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    required String unitName,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    final srcUnit = await resolveUnit(source, unitName);
    if (srcUnit.error != null) {
      return (
        globalErr: '${source.name}：${srcUnit.error}',
        officialSync: false,
        results: const <(StoreConfig, String?, int)>[],
        repaired: const <StoreConfig>[],
      );
    }
    final wantName = srcUnit.name!;
    // 1+2：改源店（含写商品描述）+ 官方同步其他门店
    final (gErr, syncResults) = await syncProductFieldsToStores(
      source: source,
      targets: targets,
      barcode: barcode,
      productUid: productUid,
      attributes: const ['productUnitExchange'],
      apply: (product) => applyBaseUnit(product, srcUnit.uid!, wantName),
      noteOperatorName: noteOperatorName,
      noteActionLabel: noteActionLabel,
      noteMatchLabel: noteMatchLabel,
    );
    if (gErr != null) {
      return (
        globalErr: gErr,
        officialSync: true,
        results: syncResults,
        repaired: const <StoreConfig>[],
      );
    }
    String? syncErrOf(StoreConfig s) {
      for (final r in syncResults) {
        if (r.$1.storeKey == s.storeKey) return r.$2;
      }
      return null;
    }

    // 3：并发回读各家（源店也要确认），没生效的记下来单独补写
    final pending = <(StoreConfig, int)>[
      (source, 0),
      for (final r in syncResults) (r.$1, r.$3),
    ];
    final checks = await Future.wait(pending.map((p) async {
      final syncErr = syncErrOf(p.$1);
      if (syncErr != null) return (p.$1, syncErr, p.$2, false);
      final applied = await isUnitAppliedOnList(p.$1, barcode, wantName);
      // applied 为 null 表示没查到列表，按成功处理，不做多余写操作
      return (p.$1, null, p.$2, applied == false);
    }));
    final results = <(StoreConfig, String?, int)>[];
    final repaired = <StoreConfig>[];
    for (final c in checks) {
      if (!c.$4) {
        results.add((c.$1, c.$2, c.$3));
        continue;
      }
      // 该门店单位编号与源店不同 → 用该店自己的编号单独改一次
      final u = await resolveUnit(c.$1, unitName);
      if (u.uid == null) {
        results.add((
          c.$1,
          u.error ?? '该门店单位列表里没有「$unitName」',
          c.$3
        ));
        continue;
      }
      final sw = Stopwatch()..start();
      final err2 = await updateProductUnit(
        c.$1,
        barcode,
        unitName: u.name!,
        unitUid: u.uid,
        productUid: productUid,
      );
      results.add((c.$1, err2, c.$3 + sw.elapsedMilliseconds));
      if (err2 == null) repaired.add(c.$1);
    }
    return (
      globalErr: null,
      officialSync: true,
      results: results,
      repaired: repaired,
    );
  }
  /// 商品列表「扩展条码」列里的多个条码拆成一个个。
  /// 分隔符不确定（可能是逗号/顿号/分号/斜杠/空格），都当分隔符；
  /// 只保留「长得像条码」的片段，避免把「查看」这类文字当成一个扩展条码。
  static List<String> extBarcodeTokensFromList(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const <String>[];
    final out = <String>[];
    void remember(String s) {
      final v = s.trim();
      if (v.length < 3 || v.length > 32) return;
      if (!RegExp(r'^[0-9A-Za-z_\-*]+$').hasMatch(v)) return;
      if (!out.contains(v)) out.add(v);
    }

    for (final part in text.split(RegExp(r'[,，、;；|/\s]+'))) {
      final one = part.trim();
      if (one.isEmpty) continue;
      if (RegExp(r'^[0-9A-Za-z_\-*]+$').hasMatch(one)) {
        remember(one);
        continue;
      }
      // 段里混了别的字（例如「扩展码：69012345」）：把里面的条码抠出来
      for (final m in RegExp(r'[0-9A-Za-z_\-*]{3,32}').allMatches(one)) {
        if (RegExp(r'[0-9]').hasMatch(m.group(0)!)) remember(m.group(0)!);
      }
    }
    return out;
  }

  /// 列表里能看到几个扩展条码（商品信息栏条码后面那个橙色数字）
  static int extBarcodeCountFromList(String raw) =>
      extBarcodeTokensFromList(raw).length;

  /// 像条码的输入（数字/字母/_ - *，4~32 位，至少带一个数字）。
  /// 只有这种输入才值得为了「一品多码」去逐行核对商品详情。
  static bool looksLikeBarcode(String code) {
    final v = code.trim();
    if (v.length < 4 || v.length > 32) return false;
    if (!RegExp(r'^[0-9A-Za-z_\-*]+$').hasMatch(v)) return false;
    return RegExp(r'[0-9]').hasMatch(v);
  }

  /// 这一行商品是不是「这个条码」：主条码相同，或者这个条码是它的扩展条码。
  static bool rowMatchesCode(Map<String, dynamic> row, String code) {
    final target = code.trim();
    if (target.isEmpty) return false;
    final main = (row['barcode'] ?? '').toString().trim();
    if (main == target) return true;
    final ext = (row['extBarcode'] ?? '').toString();
    if (ext.trim().isEmpty) return false;
    if (extBarcodeTokensFromList(ext).contains(target)) return true;
    // 兜底：网页里多个条码可能被拼成一段（没有分隔符），用「前后不是条码字符」
    // 再确认一次，避免 123 命中 1234。
    final boundary = RegExp(
        '(^|[^0-9A-Za-z])' + RegExp.escape(target) + r'([^0-9A-Za-z]|$)');
    return boundary.hasMatch(ext);
  }

  /// 这些行里，谁的「扩展条码」正好是 [code]（列表看不出扩展条码时，
  /// 逐行读一次商品详情核对；失败就当没匹配，不影响别的结果）。
  Future<List<Map<String, dynamic>>> _rowsUsingExtBarcode(
    StoreConfig store,
    List<Map<String, dynamic>> rows,
    String code,
  ) async {
    final checked = await Future.wait(rows.map((row) async {
      try {
        final (err, product) = await fetchProductForSync(
          store,
          code,
          productUid: row['uid']?.toString(),
          productId: row['productId']?.toString(),
        );
        if (err != null || product == null) return null;
        return extBarcodesOf(product).contains(code) ? row : null;
      } catch (_) {
        return null;
      }
    }));
    final hits = <Map<String, dynamic>>[];
    for (final row in checked) {
      if (row != null) hits.add(row);
    }
    return hits;
  }

  /// 扩展条码（一品多码）：读取商品 JSON 里的 productExtBarcodes 数组
  static List<String> extBarcodesOf(Map<String, dynamic> product) {
    final raw = product['productExtBarcodes'];
    final out = <String>[];
    if (raw is! List) return out;
    for (final e in raw) {
      final v = e is Map
          ? (e['extBarcode'] ?? '').toString().trim()
          : e.toString().trim();
      if (v.isNotEmpty && !out.contains(v)) out.add(v);
    }
    return out;
  }

  /// 把扩展条码写回商品 JSON（网页保存时传的就是这个数组）
  static void applyExtBarcodes(
      Map<String, dynamic> product, List<String> extBarcodes) {
    product['productExtBarcodes'] = <Map<String, dynamic>>[
      for (final b in extBarcodes) <String, dynamic>{'extBarcode': b},
    ];
  }

  /// 扩展条码合法字符（与银豹一致）：数字、字母、_ - * /，最长 32 位
  static String? validateExtBarcode(String extBarcode) {
    final v = extBarcode.trim();
    if (v.isEmpty) return '扩展条码不能为空';
    if (v.length > 32) return '扩展条码最长 32 位';
    if (!RegExp(r'^[0-9A-Za-z_\-*/]+$').hasMatch(v)) {
      return '扩展条码只能由数字、字母、_ - * / 组成';
    }
    return null;
  }



  /// 操作记录文案：更新扩展条码A123（原条码无）
  static String extBarcodeNoteLabel(
      List<String> now, List<String> before) {
    final oldText = before.isEmpty ? '无' : before.join('、');
    final newText = now.isEmpty ? '无' : now.join('、');
    return '更新扩展条码$newText（原条码$oldText）';
  }

  /// 读取某个门店商品当前的扩展条码（商品 JSON 一并带回来，供总部模式同步复用）
  Future<(String? error, Map<String, dynamic>? product, List<String> existing)>
      fetchProductExtBarcodes(
    StoreConfig store,
    String barcode, {
    String? productUid,
  }) async {
    final (err, product) =
        await fetchProductForSync(store, barcode, productUid: productUid);
    if (err != null) return (err, null, const <String>[]);
    if (product == null) return ('未找到该商品', null, const <String>[]);
    return (null, product, extBarcodesOf(product));
  }

  /// 门店模式：给单个门店的商品写入扩展条码（FindProduct → 改 → SaveProduct）。
  /// [codes] 是最终要保存的完整列表（传空列表就是全部清空）。
  /// 返回 (错误信息, 修改前的扩展条码)。
  Future<(String?, List<String>)> updateProductExtBarcodes(
    StoreConfig store,
    String barcode, {
    required List<String> codes,
    String? productUid,
  }) async {
    final code = barcode.trim();
    if (code.isEmpty) return ('条码为空', const <String>[]);
    final (pErr, product) =
        await fetchProductForSync(store, code, productUid: productUid);
    if (pErr != null) return (pErr, const <String>[]);
    if (product == null) return ('未找到该商品', const <String>[]);
    final before = extBarcodesOf(product);
    applyExtBarcodes(product, codes);
    final saveErr = await _saveProductRaw(store, product);
    if (saveErr != null) return (saveErr, before);
    return (null, before);
  }

  /// 总部模式：只改源店（含写操作记录），再用官方「同步商品到门店」
  /// 把「扩展条码」推给所有门店（和同步图片同一个接口，很快）。
  /// [product] 传已读好的源店商品 JSON 可省一次请求。
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductExtBarcodesToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    required List<String> codes,
    Map<String, dynamic>? product,
    String? productUid,
    String? noteOperatorName,
    String? noteActionLabel,
    String? noteMatchLabel,
  }) async {
    Map<String, dynamic> src;
    if (product != null) {
      src = product;
    } else {
      final (pErr, p) =
          await fetchProductForSync(source, barcode, productUid: productUid);
      if (pErr != null) {
        return (pErr, const <(StoreConfig, String?, int)>[]);
      }
      if (p == null) {
        return ('源商品数据为空', const <(StoreConfig, String?, int)>[]);
      }
      src = p;
    }
    return syncProductFieldsToStores(
      source: source,
      targets: targets,
      barcode: barcode,
      productUid: productUid,
      product: src,
      attributes: const ['productExtBarcode'],
      apply: (p) => applyExtBarcodes(p, codes),
      noteOperatorName: noteOperatorName,
      noteActionLabel: noteActionLabel,
      noteMatchLabel: noteMatchLabel,
    );
  }

  /// 生成一行操作记录文本：`2026.09.11 张三：更新商品售价 R35.00`
  static String buildOperationNote(String operatorName, String actionLabel) {
    final now = DateTime.now();
    final dateStr = '${now.year}.'
        '${now.month.toString().padLeft(2, '0')}.'
        '${now.day.toString().padLeft(2, '0')}';
    return '$dateStr $operatorName：$actionLabel';
  }

  /// 把一行操作记录合并进商品描述：同类型行替换，其它行原样保留。
  /// [matchKey] 用于定位要替换的那一行（例如「更新商品售价」）。
  /// 「没有门店标识」的库存记录（旧版本或其它 App 写的），例如
  /// `2026.10.05 张三：更新库存93（原库存24）`。
  /// 这种行看不出属于哪家门店 —— 用户明确要求：写库存时把它们清掉，
  /// 换成带门店标识的（`更新C2库存93（原库存24）`）。
  /// 注意：带门店标识的行不含「更新库存」这四个连续字，所以不会被误判。
  static bool isUnlabeledStockNote(String line) {
    if (!line.contains('（原库存')) return false;
    return line.contains('更新库存') ||
        line.contains('修改商品库存') ||
        line.contains('编辑库存');
  }

  /// 商品描述里的操作记录按时间倒序（最新在前），没有日期的行放最后。
  static String sortDescriptionByTime(String description) {
    final lines = description
        .split('\n')
        .map((l) => l.trimRight())
        .where((l) => l.trim().isNotEmpty)
        .toList();
    if (lines.length <= 1) return lines.join('\n');
    final dateRe = RegExp(
        r'^(\d{4})[./-](\d{1,2})[./-](\d{1,2})(?:\s+(\d{1,2}):(\d{2})(?::(\d{2}))?)?');
    final dated = <({int idx, DateTime time, String line})>[];
    final undated = <({int idx, String line})>[];
    for (var i = 0; i < lines.length; i++) {
      final m = dateRe.firstMatch(lines[i].trim());
      if (m == null) {
        undated.add((idx: i, line: lines[i]));
        continue;
      }
      final dt = DateTime(
        int.parse(m.group(1)!),
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
        int.tryParse(m.group(4) ?? '') ?? 0,
        int.tryParse(m.group(5) ?? '') ?? 0,
        int.tryParse(m.group(6) ?? '') ?? 0,
      );
      dated.add((idx: i, time: dt, line: lines[i]));
    }
    dated.sort((a, b) {
      final c = b.time.compareTo(a.time);
      return c != 0 ? c : b.idx.compareTo(a.idx);
    });
    return [
      for (final d in dated) d.line,
      for (final u in undated) u.line,
    ].join('\n');
  }

  static String mergeOperationNoteLine(
    String? description,
    String newLine,
    String matchKey, {
    bool Function(String line)? alsoMatch,
    bool Function(String line)? dropMatcher,
  }) {
    final lines = (description ?? '')
        .split('\n')
        .map((l) => l.trimRight())
        .toList();
    // 兼容改名前的历史写法：命中任一写法即替换，避免同一类型堆成多行
    const legacyAliases = <String, List<String>>{
      '更新库存': ['修改商品库存', '编辑库存'],
      '更新售价': ['更新商品售价'],
      '更新进价': ['更新商品进价'],
      '更新图片': ['更新照片'],
    };
    final keys = <String>[matchKey, ...?legacyAliases[matchKey]];
    var idx = lines.indexWhere((l) => keys.any(l.contains));
    // 带门店标签的新写法（例如「更新C2库存…」）跟老的无标签写法
    // （「更新库存24（原库存74）」）互不包含，老行会永远留着变成假信息 ——
    // 调用方用 alsoMatch 把这类老行一并顶掉。
    if (idx < 0 && alsoMatch != null) {
      idx = lines.indexWhere(alsoMatch);
    }
    if (idx >= 0) {
      // 只替换命中的这一行。注意：绝不删别的行 ——
      // 每家门店的库存记录要能同时存在（曾经因为「同类只留一条」把别家店的记录删掉过）。
      lines[idx] = newLine;
    } else {
      lines.add(newLine);
    }
    // dropMatcher：只用来清掉「明确不再需要」的写法（目前只用于清掉
    // 曾经误写成「更新全部库存…」的那一行），匹配面很窄，不会误删别家店的记录。
    if (dropMatcher != null) {
      lines.removeWhere(dropMatcher);
    }
    return sortDescriptionByTime(
        lines.where((l) => l.trim().isNotEmpty).join('\n'));
  }

  /// 更新商品操作记录，统一写入商品描述（description）：
  /// 更新图片 / 更新库存 / 更新供货商 三行，各类型更新时只替换对应行，保持三行。
  /// 返回 null 表示成功，否则返回错误信息。
  Future<String?> updateProductOperationNote(
    StoreConfig store,
    String barcode,
    String operatorName,
    String actionLabel, {
    String? productUid,
    String? matchLabel,
    bool Function(String line)? alsoMatch,
    bool Function(String line)? dropMatcher,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return '条码为空';

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return '无法获取门店信息';

      // 2. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return '搜索失败 (HTTP ${searchResp.statusCode})';
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return '搜索返回格式异常';
      }

      final contentView = searchData['contentView'] as String? ?? '';
      // 定位商品：给了 uid 就只认 uid。
      // 以前 uid 没命中会兜底取搜索结果的「第一行」—— 同一条码搜出多个商品、
      // 或那家门店的条码不一样时，记录就会写到别的商品上，甚至把那个商品的
      // 商品描述整个覆盖掉（真实事故：门店描述里原有的「编辑库存」被写没了）。
      // 现在宁可这一步失败（队列日志里能看到原因），也不写错商品。
      String? productId;
      final wantUid = (productUid ?? '').trim();
      if (wantUid.isNotEmpty) {
        final uidRowRegex = RegExp(
            r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
        for (final m in uidRowRegex.allMatches(contentView)) {
          if (m.group(2) == wantUid) {
            productId = m.group(1);
            break;
          }
        }
        if (productId == null) {
          return '未找到该商品（uid $wantUid 在该门店没匹配到，已跳过，未改动描述）';
        }
      } else {
        productId =
            RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
      }
      if (productId == null) return '未找到该商品';

      // 3. FindProduct 获取完整数据
      final findUri = Uri.parse('$baseUrl/Product/FindProduct');
      final findReq = await _httpClient.postUrl(findUri);
      findReq.headers.set('User-Agent', _ua);
      findReq.headers.set('Accept', 'application/json, text/javascript, */*');
      findReq.headers.set('Referer', '$baseUrl/Product/Manage');
      findReq.headers.set('Origin', baseUrl);
      findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      findReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      findReq.headers.set('Cookie', cookie);
      findReq.followRedirects = false;
      findReq.write('productId=$productId');
      final findResp = await findReq.close().timeout(const Duration(seconds: 15));
      final findBody = await _readBody(findResp);

      if (findResp.statusCode != 200) {
        return '获取商品数据失败 (HTTP ${findResp.statusCode})';
      }

      Map<String, dynamic> findData;
      try {
        findData = jsonDecode(findBody) as Map<String, dynamic>;
      } catch (_) {
        return '商品数据解析失败';
      }

      final product = findData['product'] as Map<String, dynamic>?;
      if (product == null) return '商品数据为空';

      // 4. 合并记录：统一写入商品描述，同类型记录替换一行，无则追加，保持三行
      const fieldName = 'description';
      final newLine = buildOperationNote(operatorName, actionLabel);
      product[fieldName] = mergeOperationNoteLine(
        product[fieldName] as String?,
        newLine,
        matchLabel ?? actionLabel,
        alsoMatch: alsoMatch,
        dropMatcher: dropMatcher,
      );

      // 5. SaveProduct 保存
      final productJson = jsonEncode(product);
      final saveData = 'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';

      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp = await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);

      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }

      try {
        final saveResult = jsonDecode(saveBody) as Map<String, dynamic>;
        if (saveResult['successed'] == true) {
          return null; // 成功
        }
        return saveResult['msg'] as String? ?? '保存失败';
      } catch (_) {
        return '保存响应异常';
      }
    } catch (e) {
      return '${store.name} 更新描述异常：${e.toString()}';
    }
  }

  // ==================== 供货商 UID 缓存（静默获取） ====================

  /// 仅本地判断某门店当前是否有可用 Cookie（不发 HTTP 请求），
  /// 供照片队列在“等待登录”状态下检测登录恢复。
  Future<bool> hasSessionCookie(StoreConfig store) async {
    try {
      final cookie = await _sessionManager.getCookie(store.storeKey);
      return cookie != null && cookie.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, String>> _loadSupplierUidCache(String storeKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_supplierUidCachePrefix$storeKey');
      if (raw == null || raw.isEmpty) return const {};
      final data = jsonDecode(raw) as Map<String, dynamic>;
      return data.map((k, v) => MapEntry(k, v.toString()));
    } catch (_) {
      return const {};
    }
  }

  Future<void> _saveSupplierUidCache(
      String storeKey, Map<String, String> uidMap) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          '$_supplierUidCachePrefix$storeKey', jsonEncode(uidMap));
    } catch (_) {
      // 缓存失败不影响功能
    }
  }

  /// 静默刷新某门店供货商 UID 映射并缓存（失败静默忽略，供补货同步供货商使用）
  Future<void> silentRefreshSupplierUid(StoreConfig store) async {
    try {
      final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
      final cookie = await _sessionManager.getCookie(store.storeKey);
      if (cookie == null || cookie.isEmpty) return;
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return;
      final fetched = await _fetchSupplierUidMap(baseUrl, cookie, userId);
      if (fetched.uidMap.isEmpty) return;
      _supplierUidCache[store.storeKey] = fetched.uidMap;
      await _saveSupplierUidCache(store.storeKey, fetched.uidMap);
    } catch (_) {
      // 静默忽略
    }
  }

  /// 从银豹获取供货商名称→uid 映射
  /// 首选 LoadSuppliers 全量列表（含未授权供货商）；失败回退 LoadSupplierDDLJson
  /// 返回 (uidMap, error)：uidMap 非空即成功，error 为失败诊断信息
  Future<({Map<String, String> uidMap, String error})> _fetchSupplierUidMap(
    String baseUrl,
    String cookie,
    String userId,
  ) async {
    // 首选 LoadSuppliers 全量列表（与登录自动获取一致，含未授权供货商）；
    // LoadSupplierDDLJson 只返回「已授权」下拉项，会漏掉未授权供货商（如 E115）
    final primary = await _loadSupplierUidsFromView(baseUrl, cookie, userId);
    if (primary.uidMap.isNotEmpty) return primary;

    String diag = 'LoadSuppliers：${primary.error}';
    try {
      final req = await _httpClient
          .postUrl(Uri.parse('$baseUrl/Supplier/LoadSupplierDDLJson'));
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*');
      req.headers.set('Referer', '$baseUrl/Product/Manage');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      req.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      req.write(_encodeForm({'userId': userId, 'withNumber': 'true'}));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        diag = '$diag；LoadSupplierDDLJson HTTP ${resp.statusCode}';
      } else {
        final body = await _readBody(resp);
        final data = jsonDecode(body) as Map<String, dynamic>?;
        if (data == null) {
          diag = '$diag；LoadSupplierDDLJson 响应非 JSON';
        } else {
          final result = <String, String>{};
          // 优先解析 suppliersJson（纯名称列表）
          final suppliersJson = data['suppliersJson'];
          if (suppliersJson is String && suppliersJson.isNotEmpty) {
            try {
              final list = jsonDecode(suppliersJson) as List<dynamic>;
              for (final item in list) {
                if (item is Map<String, dynamic>) {
                  final name = (item['name'] ?? item['originalName'])?.toString();
                  final uid = (item['uid'] ?? item['value'])?.toString();
                  if (name != null && name.isNotEmpty && uid != null && uid.isNotEmpty) {
                    result[name] = uid;
                  }
                }
              }
            } catch (_) {}
          }
          // 回退解析 supplierDDL（text/value）
          if (result.isEmpty) {
            final ddl = data['supplierDDL'];
            if (ddl is List) {
              for (final item in ddl) {
                if (item is Map<String, dynamic>) {
                  final text = item['text']?.toString();
                  final value = item['value']?.toString();
                  if (text != null && value != null && value.isNotEmpty) {
                    result[_htmlUnescape(text)] = value;
                  }
                }
              }
            }
          }
          if (result.isNotEmpty) {
            return (uidMap: result, error: '');
          }
          diag = '$diag；LoadSupplierDDLJson 未解析到供货商';
        }
      }
    } catch (e) {
      diag = '$diag；LoadSupplierDDLJson 异常：$e';
    }
    return (uidMap: const <String, String>{}, error: diag);
  }

  /// 调用 LoadSuppliers 接口解析 data-name / data-uid 映射（全量，含未授权供货商）
  /// 注意：必须传 supplierEnable=1，否则接口返回 HTTP 500
  Future<({Map<String, String> uidMap, String error})> _loadSupplierUidsFromView(
    String baseUrl,
    String cookie,
    String userId,
  ) async {
    try {
      final req = await _httpClient.postUrl(Uri.parse('$baseUrl/Supplier/LoadSuppliers'));
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/javascript, */*; q=0.01');
      req.headers.set('Referer', '$baseUrl/Supplier/Manage');
      req.headers.set('Origin', baseUrl);
      req.headers.set('X-Requested-With', 'XMLHttpRequest');
      req.headers.set('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
      req.headers.set('Cookie', cookie);
      req.followRedirects = false;
      req.write(_encodeForm({
        'supplierEnable': '1',
        'businessMode': '',
        'keyword': '',
        'userId': userId,
      }));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        return (uidMap: const <String, String>{}, error: 'LoadSuppliers HTTP ${resp.statusCode}');
      }
      final body = await _readBody(resp);
      final Object? decoded;
      try {
        decoded = jsonDecode(body);
      } catch (_) {
        return (uidMap: const <String, String>{}, error: 'LoadSuppliers 响应非 JSON');
      }
      final data = decoded as Map<String, dynamic>?;
      final view = data?['view'] as String? ?? '';
      if (view.isEmpty) {
        return (uidMap: const <String, String>{}, error: 'LoadSuppliers view 为空');
      }
      final result = <String, String>{};
      // 逐行提取 data-name / data-uid（不依赖属性先后顺序）
      final trRegex = RegExp(r'<tr[^>]*>', caseSensitive: false);
      final nameAttr = RegExp(r'data-name="([^"]+)"', caseSensitive: false);
      final uidAttr = RegExp(r'data-uid="(\d+)"', caseSensitive: false);
      for (final tr in trRegex.allMatches(view)) {
        final tag = tr.group(0)!;
        final nameM = nameAttr.firstMatch(tag);
        final uidM = uidAttr.firstMatch(tag);
        if (nameM == null || uidM == null) continue;
        final name = nameM.group(1)!.trim();
        final uid = uidM.group(1)!;
        if (name.isNotEmpty && uid.isNotEmpty) {
          result[_htmlUnescape(name)] = uid;
        }
      }
      if (result.isEmpty) {
        return (uidMap: const <String, String>{}, error: 'LoadSuppliers 表格未解析到 data-name/data-uid');
      }
      return (uidMap: result, error: '');
    } catch (e) {
      return (uidMap: const <String, String>{}, error: 'LoadSuppliers 异常：$e');
    }
  }

  /// 供货商名称匹配：精确 → 规范化（忽略 &、空格、大小写）→ 词边界包含
  static String? _matchSupplierUid(String name, Map<String, String> uidMap) {
    final exact = uidMap[name];
    if (exact != null) return exact;
    final normalized = _normSupplierName(name);
    for (final entry in uidMap.entries) {
      if (_normSupplierName(entry.key) == normalized) {
        return entry.value;
      }
    }
    // 词边界包含匹配（如 "E115 - 某某"）
    if (normalized.length < 2) return null;
    final boundary = RegExp(r'[a-z0-9]');
    for (final entry in uidMap.entries) {
      final key = _normSupplierName(entry.key);
      final idx = key.indexOf(normalized);
      if (idx == -1) continue;
      final before = idx > 0 ? key.substring(idx - 1, idx) : '';
      final afterIdx = idx + normalized.length;
      final after = afterIdx < key.length ? key.substring(afterIdx, afterIdx + 1) : '';
      final boundaryOk = (before.isEmpty || !boundary.hasMatch(before)) &&
          (after.isEmpty || !boundary.hasMatch(after));
      if (boundaryOk && key.length - normalized.length <= 20) {
        return entry.value;
      }
    }
    return null;
  }

  /// 供货商名称规范化（用于容错匹配）
  static String _normSupplierName(String s) => s
      .replaceAll('&', '')
      .replaceAll(' ', '')
      .replaceAll('\u3000', '')
      .toLowerCase();

  /// 反转义常见 HTML 实体（供货商下拉文本、商品名称等）
  static String _htmlUnescape(String input) {
    return input
        .replaceAll('&amp;', '&')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
          final cp = int.parse(m.group(1)!, radix: 16);
          return String.fromCharCodes([cp]);
        })
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final cp = int.parse(m.group(1)!);
          return String.fromCharCodes([cp]);
        });
  }

/// 上传商品图片到银豹（独立接口 /Product/UploadProductImage，与修改库存不同）
/// 流程：搜索条码获取 productId → multipart 上传图片
/// 返回 (error, imageUrl)：error 为 null 表示成功，imageUrl 为完整可显示的图片地址
  Future<(String?, String?)> updateProductImage(
    StoreConfig store,
    String barcode,
    List<int> imageBytes,
    String imageName,
  ) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return ('条码为空', null);

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return ('未登录', null);

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return ('无法获取门店信息', null);

      // 2. 搜索条码获取 productId
      final pageData = _encodeForm({
        'userId': userId,
        'enable': '1',
        'productTagUidsJson': '[]',
        'keyword': code,
        'groupBySpu': 'false',
        'categorysJson': '[]',
        'supplierUid': '',
        'categoryType': '',
        'pageIndex': '1',
        'pageSize': '20',
        'orderColumn': '',
        'asc': 'true',
      });

      final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
      final searchReq = await _httpClient.postUrl(searchUri);
      searchReq.headers.set('User-Agent', _ua);
      searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
      searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
      searchReq.headers.set('Origin', baseUrl);
      searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      searchReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      searchReq.headers.set('Cookie', cookie);
      searchReq.followRedirects = false;
      searchReq.write(pageData);
      final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
      final searchBody = await _readBody(searchResp);

      if (searchResp.statusCode != 200) {
        return ('搜索失败 (HTTP ${searchResp.statusCode})', null);
      }

      Map<String, dynamic> searchData;
      try {
        searchData = jsonDecode(searchBody) as Map<String, dynamic>;
      } catch (_) {
        return ('搜索返回格式异常', null);
      }

      final contentView = searchData['contentView'] as String? ?? '';
      final productIdMatch = RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView);
      if (productIdMatch == null) return ('未找到该商品', null);

      final productId = productIdMatch.group(1)!;

      // 3. 上传图片到银豹\uff08独立上传接口\uff0c不需要 SaveProduct）
      final uploadUri = Uri.parse(
          '$baseUrl/Product/UploadProductImage?userId=$userId&productId=$productId&forMulColorSize=false');
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      final request = await client.postUrl(uploadUri);
      final boundary = '----ImgBoundary${DateTime.now().millisecondsSinceEpoch}';
      request.headers.set('User-Agent', _ua);
      request.headers.set('Accept', 'application/json, text/javascript, */*');
      request.headers.set('Referer', '$baseUrl/Product/Manage');
      request.headers.set('Origin', baseUrl);
      request.headers.set('X-Requested-With', 'XMLHttpRequest');
      request.headers.contentType = ContentType(
        'multipart',
        'form-data',
        parameters: {'boundary': boundary},
      );
      request.headers.set('Cookie', cookie);
      request.followRedirects = false;

      final body = <int>[];
      body.addAll(utf8.encode('--$boundary\r\n'));
      body.addAll(utf8.encode(
          'Content-Disposition: form-data; name="file"; filename="$imageName"\r\n'));
      body.addAll(utf8.encode('Content-Type: image/jpeg\r\n\r\n'));
      body.addAll(imageBytes);
      body.addAll(utf8.encode('\r\n--$boundary--\r\n'));
      request.add(body);
      final resp = await request.close().timeout(const Duration(seconds: 60));
      final respBody = await _readBody(resp);

      if (resp.statusCode != 200) {
        return ('上传失败 (HTTP ${resp.statusCode})', null);
      }

      Map<String, dynamic> result;
      try {
        result = jsonDecode(respBody) as Map<String, dynamic>;
      } catch (_) {
        return ('上传响应解析失败：$respBody', null);
      }
      if (result['successed'] != true) {
        return ('上传失败：$respBody', null);
      }
      final msg = result['msg']?.toString() ?? '';
      if (msg.isEmpty) return ('上传失败：未返回图片路径', null);
      final path = msg.startsWith('/') ? msg : '/$msg';
      final imageUrl = '$_imageDomain$path';
      return (null, imageUrl);
    } catch (e) {
      return ('上传图片异常：${e.toString()}', null);
    }
  }

  /// 按条码搜索定位该门店的商品ID（同一条码多商品时优先按 uid 精准匹配）
  Future<(String?, String?)> _locateProductId(
    String baseUrl,
    String cookie,
    String userId,
    String code,
    String? productUid,
  ) async {
    final pageData = _encodeForm({
      'userId': userId,
      'enable': '1',
      'productTagUidsJson': '[]',
      'keyword': code,
      'groupBySpu': 'false',
      'categorysJson': '[]',
      'supplierUid': '',
      'categoryType': '',
      'pageIndex': '1',
      'pageSize': '20',
      'orderColumn': '',
      'asc': 'true',
    });

    final searchUri = Uri.parse('$baseUrl/Product/LoadProductsByPage');
    final searchReq = await _httpClient.postUrl(searchUri);
    searchReq.headers.set('User-Agent', _ua);
    searchReq.headers.set('Accept', 'application/json, text/javascript, */*');
    searchReq.headers.set('Referer', '$baseUrl/Product/Manage');
    searchReq.headers.set('Origin', baseUrl);
    searchReq.headers.set('X-Requested-With', 'XMLHttpRequest');
    searchReq.headers.set('Content-Type',
        'application/x-www-form-urlencoded; charset=UTF-8');
    searchReq.headers.set('Cookie', cookie);
    searchReq.followRedirects = false;
    searchReq.write(pageData);
    final searchResp = await searchReq.close().timeout(const Duration(seconds: 15));
    final searchBody = await _readBody(searchResp);

    if (searchResp.statusCode != 200) {
      return ('搜索失败 (HTTP ${searchResp.statusCode})', null);
    }

    Map<String, dynamic> searchData;
    try {
      searchData = jsonDecode(searchBody) as Map<String, dynamic>;
    } catch (_) {
      return ('搜索返回格式异常', null);
    }

    final contentView = searchData['contentView'] as String? ?? '';
    // 优先按商品 uid 精准定位（同一条码多个商品时更新用户选中的那一个）
    String? locatedId;
    if (productUid != null && productUid.isNotEmpty) {
      final uidRowRegex = RegExp(
          r'<tr\s+data="(\d+)"\s+data-uid="(\d+)"[^>]*>');
      for (final m in uidRowRegex.allMatches(contentView)) {
        if (m.group(2) == productUid) {
          locatedId = m.group(1);
          break;
        }
      }
    }
    locatedId ??=
        RegExp(r'<tr\s+data="(\d+)"').firstMatch(contentView)?.group(1);
    if (locatedId == null) return ('未找到该商品', null);
    return (null, locatedId);
  }

  /// 按商品ID 获取银豹商品详情（含旧图片列表 productimages[].id）
  Future<(String?, Map<String, dynamic>?)> _findProductData(
    String baseUrl,
    String cookie,
    String pid,
  ) async {
    final findUri = Uri.parse('$baseUrl/Product/FindProduct');
    final findReq = await _httpClient.postUrl(findUri);
    findReq.headers.set('User-Agent', _ua);
    findReq.headers.set('Accept', 'application/json, text/javascript, */*');
    findReq.headers.set('Referer', '$baseUrl/Product/Manage');
    findReq.headers.set('Origin', baseUrl);
    findReq.headers.set('X-Requested-With', 'XMLHttpRequest');
    findReq.headers.set('Content-Type',
        'application/x-www-form-urlencoded; charset=UTF-8');
    findReq.headers.set('Cookie', cookie);
    findReq.followRedirects = false;
    findReq.write('productId=$pid');
    final findResp = await findReq.close().timeout(const Duration(seconds: 15));
    final findBody = await _readBody(findResp);

    if (findResp.statusCode != 200) {
      return ('获取商品数据失败 (HTTP ${findResp.statusCode})', null);
    }

    Map<String, dynamic> findData;
    try {
      findData = jsonDecode(findBody) as Map<String, dynamic>;
    } catch (_) {
      return ('商品数据解析失败', null);
    }
    final product = findData['product'] as Map<String, dynamic>?;
    return (null, product);
  }

  /// 替换商品图片：先删除银豹商品全部旧图，再上传新图
  /// 银豹支持一商品多张图片，仅上传新图不会优先显示，需先删除旧图再上传替换
  /// 返回 (error, imageUrl)：error 为 null 表示成功，imageUrl 为完整可显示的图片地址
  /// [onStep] 可选：上报各步骤耗时(name, 毫秒, detail)，供照片队列日志分析
  Future<(String?, String?)> replaceProductImage(
    StoreConfig store,
    String barcode,
    List<int> imageBytes,
    String imageName, {
    String? productUid,
    String? productId,
    void Function(String name, int ms, String? detail)? onStep,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return ('条码为空', null);

    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return ('未登录', null);

    final sw = Stopwatch()..start();
    void recordStep(String name, [String? detail]) {
      onStep?.call(name, sw.elapsedMilliseconds, detail);
      sw..reset()..start();
    }

    try {
      // 1. 获取 userId
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return ('无法获取门店信息', null);
      recordStep('切店/获取userId');

      // 2. 定位该门店的商品ID（同步照片时已缓存则跳过重新搜索，每家店省1个请求）
      var pid = productId;
      if (pid == null || pid.isEmpty) {
        final (locErr, locatedId) =
            await _locateProductId(baseUrl, cookie, userId, code, productUid);
        if (locErr != null) return (locErr, null);
        pid = locatedId;
        recordStep('定位商品ID');
      } else {
        recordStep('定位商品ID', '使用缓存');
      }

      // 3. FindProduct 获取商品旧图片列表（productimages[].id）
      var (findErr, product) = await _findProductData(baseUrl, cookie, pid!);
      if (findErr != null) return (findErr, null);
      if (product == null && productId != null && productId.isNotEmpty) {
        // 缓存定位可能已失效：重新搜索定位后再查一次
        final (locErr, locatedId) =
            await _locateProductId(baseUrl, cookie, userId, code, productUid);
        if (locErr != null) return (locErr, null);
        pid = locatedId;
        (findErr, product) = await _findProductData(baseUrl, cookie, pid!);
        if (findErr != null) return (findErr, null);
      }
      recordStep('查询商品详情');

      // 4. 先上传新图（独立上传接口，不需要 SaveProduct）。
      //    关键：上传成功并校验通过之前，绝不动旧图 —— 否则上传一旦失败
      //    （例如多规格商品银豹不接受这次上传），旧图已经被删掉，
      //    商品照片就变成空白（这就是「补货提交后照片空白」的根因）。
      final uploadUri = Uri.parse(
          '$baseUrl/Product/UploadProductImage?userId=$userId&productId=$pid&forMulColorSize=false');
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      final request = await client.postUrl(uploadUri);
      final boundary = '----ImgBoundary${DateTime.now().millisecondsSinceEpoch}';
      request.headers.set('User-Agent', _ua);
      request.headers.set('Accept', 'application/json, text/javascript, */*');
      request.headers.set('Referer', '$baseUrl/Product/Manage');
      request.headers.set('Origin', baseUrl);
      request.headers.set('X-Requested-With', 'XMLHttpRequest');
      request.headers.contentType = ContentType(
        'multipart',
        'form-data',
        parameters: {'boundary': boundary},
      );
      request.headers.set('Cookie', cookie);
      request.followRedirects = false;

      final body = <int>[];
      body.addAll(utf8.encode('--$boundary\r\n'));
      body.addAll(utf8.encode(
          'Content-Disposition: form-data; name="file"; filename="$imageName"\r\n'));
      body.addAll(utf8.encode('Content-Type: image/jpeg\r\n\r\n'));
      body.addAll(imageBytes);
      body.addAll(utf8.encode('\r\n--$boundary--\r\n'));
      request.add(body);
      final uploadKb = (imageBytes.length / 1024).ceil();
      // 上传分两段计时：发送请求(含等响应头) 与 读取响应体，定位慢在网络还是服务器
      final sendSw = Stopwatch()..start();
      String? sendFail;
      HttpClientResponse? resp;
      try {
        resp = await request.close().timeout(const Duration(seconds: 60));
      } catch (e) {
        sendFail = '${e.runtimeType}: $e';
      }
      onStep?.call('上传图片-发送请求', sendSw.elapsedMilliseconds,
          sendFail != null ? '失败: $sendFail' : '约${uploadKb}KB');
      if (sendFail != null) return ('上传失败: $sendFail', null);
      final readSw = Stopwatch()..start();
      String? readFail;
      String respBody = '';
      try {
        respBody = await _readBody(resp!);
      } catch (e) {
        readFail = '${e.runtimeType}: $e';
      }
      onStep?.call('上传图片-读取响应', readSw.elapsedMilliseconds,
          readFail != null ? '失败: $readFail' : null);
      if (readFail != null) return ('读取响应失败: $readFail', null);

      final uploadResp = resp!;
      if (uploadResp.statusCode != 200) {
        return ('上传失败 (HTTP ${uploadResp.statusCode})', null);
      }

      Map<String, dynamic> result;
      try {
        result = jsonDecode(respBody) as Map<String, dynamic>;
      } catch (_) {
        return ('上传响应解析失败：$respBody', null);
      }
      if (result['successed'] != true) {
        return ('上传失败：$respBody', null);
      }
      final msg = result['msg']?.toString() ?? '';
      if (msg.isEmpty) return ('上传失败：未返回图片路径', null);
      final path = msg.startsWith('/') ? msg : '/$msg';
      final imageUrl = '$_imageDomain$path';

      // 5. 从银豹 CDN 读回刚上传的图做校验：读不回或本身是空白图时，
      //    下面会跳过删旧图（宁可有旧图，也绝不让商品变成没照片）。
      final verifyErr = await _verifyUploadedImage(imageUrl);
      recordStep('校验新图', verifyErr);

      // 6. 重新读商品详情：确认新图已挂上，再删掉其它旧图；
      //    任何一步不确认就不删，保证商品照片永远不会被清空。
      if (verifyErr == null) {
        final rel = _relativeImgPath(imageUrl);
        final (vErr, latest) = await _findProductData(baseUrl, cookie, pid);
        if (vErr != null || latest == null) {
          recordStep('删除旧图',
              '已跳过（读取商品详情失败，旧图保留）：${vErr ?? '无数据'}');
        } else {
          final imgs = (latest['productimages'] as List?) ?? const <dynamic>[];
          var hasNew = false;
          for (final item in imgs) {
            if (item is! Map) continue;
            final ip = (item['path'] as String?) ?? '';
            if (rel != null &&
                ip.isNotEmpty &&
                (ip.endsWith(rel) || rel.endsWith(ip))) {
              hasNew = true;
            }
          }
          if (!hasNew) {
            recordStep('删除旧图', '已跳过（新图还没挂到商品上，旧图保留，稍后由保存步骤挂载）');
          } else {
            var failCount = 0;
            String? firstErr;
            for (final item in imgs) {
              if (item is! Map) continue;
              final ip = (item['path'] as String?) ?? '';
              if (rel != null &&
                  ip.isNotEmpty &&
                  (ip.endsWith(rel) || rel.endsWith(ip))) {
                continue; // 新图保留
              }
              final imgId = item['id']?.toString() ?? '';
              if (imgId.isEmpty || imgId == '0') continue;
              final delErr = await _deleteProductImage(baseUrl, cookie, imgId);
              if (delErr != null) {
                failCount++;
                firstErr ??= delErr;
              }
            }
            recordStep(
                '删除旧图',
                failCount == 0
                    ? null
                    : '部分旧图没删掉（新图已就位，商品不会空白）：$firstErr');
          }
        }
      } else {
        recordStep('删除旧图', '已跳过（$verifyErr）—— 旧图保留，商品不会变成空白');
      }
      return (null, imageUrl);
    } catch (e) {
      return ('替换图片异常：${e.toString()}', null);
    }
  }

  /// 读取门店商品详情（官方同步取源商品 JSON：按条码定位商品ID后 FindProduct）
  Future<(String?, Map<String, dynamic>?)> fetchProductForSync(
    StoreConfig store,
    String barcode, {
    String? productUid,
    String? productId,
  }) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    if (code.isEmpty) return ('条码为空', null);
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return ('未登录', null);
    try {
      final userId = await _resolveStoreUserId(store, cookie);
      if (userId == null) return ('无法获取门店信息', null);
      var pid = productId;
      if (pid == null || pid.isEmpty) {
        pid = getCachedProductId(store, code, productUid);
      }
      if (pid == null || pid.isEmpty) {
        final (locErr, locatedId) =
            await _locateProductId(baseUrl, cookie, userId, code, productUid);
        if (locErr != null) return (locErr, null);
        pid = locatedId;
      }
      return await _findProductData(baseUrl, cookie, pid!);
    } catch (e) {
      return ('获取商品详情异常：${e.toString()}', null);
    }
  }

  /// 官方“同步商品字段到门店”：POST /Product/SyncUpdateProductToStores
  /// 源店([source])与目标店([targets])同一总账号会话即可，目标店无需各自登录。
  /// [product] 传 null 时自动从源店读取商品 JSON。
  /// 返回 (全局错误, 逐店结果(store, error, 耗时ms))，error 为 null 表示成功。
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      syncProductToStores({
    required StoreConfig source,
    required List<StoreConfig> targets,
    required String barcode,
    String? productUid,
    Map<String, dynamic>? product,
    List<String> attributes =
        const ['productImages', 'attribute5', 'attribute7'],
  }) async {
    final baseUrl = source.baseUrl.replaceAll(RegExp(r'/$'), '');
    final code = barcode.trim();
    final results = <(StoreConfig, String?, int)>[];
    if (targets.isEmpty) return (null, results);
    final cookie = await _sessionManager.getCookie(source.storeKey);
    if (cookie == null || cookie.isEmpty) return ('未登录', results);
    try {
      final fromUserId = await _resolveStoreUserId(source, cookie);
      if (fromUserId == null) return ('无法获取来源门店信息', results);

      Map<String, dynamic>? productJson = product;
      if (productJson == null) {
        final (pErr, p) =
            await fetchProductForSync(source, code, productUid: productUid);
        if (pErr != null) return (pErr, results);
        productJson = p;
      }
      if (productJson == null) return ('源商品数据为空', results);

      // 网页同步时强制追加的内部结构字段（多规格/组合标记），不可取消
      final attrs = List<String>.of(attributes);
      if (!attrs.contains('attribute5')) attrs.add('attribute5');
      if (!attrs.contains('attribute7')) attrs.add('attribute7');
      if (productJson['attribute9'] != null &&
          !attrs.contains('attribute9')) {
        attrs.add('attribute9');
      }

      final productJsonStr = jsonEncode(productJson);
      final attributesJsonStr = jsonEncode(attrs);
      // 官方同步提速：逐店串行改为最多 4 店并发，单店失败互不影响，N家店总时耗接近单店时耗
      Future<void> syncOne(StoreConfig target) async {
        final sw = Stopwatch()..start();
        String? error;
        try {
          final toUserId = await _resolveStoreUserId(target, cookie);
          if (toUserId == null) {
            error = '无法获取目标门店信息';
          } else {
            final data = 'fromUserId=${Uri.encodeComponent(fromUserId)}'
                '&userId=${Uri.encodeComponent(toUserId)}'
                '&productJson=${Uri.encodeComponent(productJsonStr)}'
                '&attributesJson=${Uri.encodeComponent(attributesJsonStr)}';
            final uri =
                Uri.parse('$baseUrl/Product/SyncUpdateProductToStores');
            final req = await _httpClient.postUrl(uri);
            req.headers.set('User-Agent', _ua);
            req.headers.set('Accept', 'application/json, text/javascript, */*');
            req.headers.set('Referer', '$baseUrl/Product/Manage');
            req.headers.set('Origin', baseUrl);
            req.headers.set('X-Requested-With', 'XMLHttpRequest');
            req.headers.set('Content-Type',
                'application/x-www-form-urlencoded; charset=UTF-8');
            req.headers.set('Cookie', cookie);
            req.followRedirects = false;
            req.write(data);
            final resp =
                await req.close().timeout(const Duration(seconds: 20));
            final body = await _readBody(resp);
            if (resp.statusCode == 302) {
              error = '登录已过期，请重新登录';
            } else if (resp.statusCode != 200) {
              error = '同步失败 (HTTP ${resp.statusCode})';
            } else if (body.trim().startsWith('<')) {
              error = '同步失败：服务器返回异常页面';
            } else {
              try {
                final r = jsonDecode(body) as Map<String, dynamic>;
                if (r['successed'] == true) {
                  error = null;
                } else {
                  error = r['msg']?.toString() ?? '同步失败';
                }
              } catch (_) {
                error = '同步响应解析失败';
              }
            }
          }
        } catch (e) {
          error = '同步异常：${e.toString()}';
        }
        results.add((target, error, sw.elapsedMilliseconds));
      }
      const int maxSyncConcurrent = 4;
      var nextTargetIndex = 0;
      Future<void> syncWorker() async {
        while (true) {
          final i = nextTargetIndex++;
          if (i >= targets.length) return;
          await syncOne(targets[i]);
        }
      }
      final workerCount = targets.length < maxSyncConcurrent
          ? targets.length
          : maxSyncConcurrent;
      await Future.wait(
          List<Future<void>>.generate(workerCount, (_) => syncWorker()));

      return (null, results);
    } catch (e) {
      return ('同步商品字段异常：${e.toString()}', results);
    }
  }

  /// 图片专用官方同步（任意门店作源店，可同步给任意门店含总部）：
  /// - [newImageBytes] 非空：种子店删旧图 + 上传一次（必要时 SaveProduct 挂载单图），
  ///   再把种子店商品图片字段同步到 [targets]，每店一个轻量 JSON，不再重复传图。
  /// - [newImageBytes] 为空：种子店已有图，直接把其商品图片同步到 [targets]。
  /// 返回 (错误, 种子店新图URL, 逐店结果(store, error, ms))。
  Future<(String?, String?,
      List<(StoreConfig store, String? error, int ms)>)>
      officialSyncProductImages({
    required StoreConfig seed,
    required List<StoreConfig> targets,
    required String barcode,
    List<int>? newImageBytes,
    String imageName = 'IMG_sync.jpg',
    String? productUid,
    String? productId,
  }) async {
    final code = barcode.trim();
    final emptyResults = <(StoreConfig, String?, int)>[];
    String? imageUrl;

    // 1. 提供新图时：种子店先替换单图（删旧图 + 上传一次）
    if (newImageBytes != null && newImageBytes.isNotEmpty) {
      final (err, url) = await replaceProductImage(
        seed,
        code,
        newImageBytes,
        imageName,
        productUid: productUid,
        productId: productId,
      );
      if (err != null) return (err, null, emptyResults);
      imageUrl = url;
    }

    // 2. 读取种子店商品详情
    final (pErr, product) = await fetchProductForSync(
      seed,
      code,
      productUid: productUid,
      productId: productId,
    );
    if (pErr != null) return (pErr, imageUrl, emptyResults);
    if (product == null) return ('源商品数据为空', imageUrl, emptyResults);

    if (newImageBytes != null && newImageBytes.isNotEmpty) {
      // 2.5 上传接口不保证立即挂载：详情里若还没有新图，
      //     主动把商品图片列表置为单图并 SaveProduct（与网页“保存”一致）
      final images = (product['productimages'] as List?) ?? const <dynamic>[];
      final rel = _relativeImgPath(imageUrl ?? '');
      final hasNew = rel != null &&
          images.any((it) {
            if (it is! Map) return false;
            final p = (it['path'] as String?) ?? '';
            return p.isNotEmpty && (p.endsWith(rel) || rel.endsWith(p));
          });
      if (!hasNew && rel != null && rel.isNotEmpty) {
        product['productimages'] = <Map<String, dynamic>>[
          <String, dynamic>{'path': rel, 'isCover': true}
        ];
        final saveErr = await _saveProductRaw(seed, product);
        if (saveErr != null) return (saveErr, imageUrl, emptyResults);
        // 保存成功后本地 product 已含最新单图列表，直接用该 JSON 同步，省一次详情回读
      }
    } else {
      // 同步已有图：种子店必须真的有图
      final images = (product['productimages'] as List?) ?? const <dynamic>[];
      if (images.isEmpty) {
        return ('源门店商品没有图片可同步', imageUrl, emptyResults);
      }
    }

    // 3. 逐店官方同步图片字段（不再重复上传图片字节）
    final (syncErr, results) = await syncProductToStores(
      source: seed,
      targets: targets,
      barcode: code,
      productUid: productUid,
      product: product,
      attributes: const ['productImages', 'attribute5', 'attribute7'],
    );
    return (syncErr, imageUrl, results);
  }

  /// 把完整商品 JSON 保存到指定门店（SaveProduct，带 userId 定位门店）
  Future<String?> _saveProductRaw(
    StoreConfig store,
    Map<String, dynamic> product,
  ) async {
    final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
    final cookie = await _sessionManager.getCookie(store.storeKey);
    if (cookie == null || cookie.isEmpty) return '未登录';
    final userId = await _resolveStoreUserId(store, cookie);
    if (userId == null) return '无法获取门店信息';
    try {
      final productJson = jsonEncode(product);
      final saveData =
          'userId=$userId&productJson=${Uri.encodeComponent(productJson)}';
      final saveUri = Uri.parse('$baseUrl/Product/SaveProduct');
      final saveReq = await _httpClient.postUrl(saveUri);
      saveReq.headers.set('User-Agent', _ua);
      saveReq.headers.set('Accept', 'application/json, text/javascript, */*');
      saveReq.headers.set('Referer', '$baseUrl/Product/Manage');
      saveReq.headers.set('Origin', baseUrl);
      saveReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      saveReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      saveReq.headers.set('Cookie', cookie);
      saveReq.followRedirects = false;
      saveReq.write(saveData);
      final saveResp =
          await saveReq.close().timeout(const Duration(seconds: 15));
      final saveBody = await _readBody(saveResp);
      if (saveResp.statusCode != 200) {
        return '保存失败 (HTTP ${saveResp.statusCode})';
      }
      final result = jsonDecode(saveBody) as Map<String, dynamic>;
      if (result['successed'] == true) return null;
      return result['msg'] as String? ?? '保存失败';
    } catch (e) {
      return '保存商品异常：${e.toString()}';
    }
  }

  /// 从银豹 CDN 读回刚上传的图片做校验（读不到会短暂重试，等 CDN 生效）。
  /// 返回 null 表示图片正常；否则返回可读原因（调用方据此保留旧图，宁可多留也不清空）。
  Future<String?> _verifyUploadedImage(String url) async {
    if (url.isEmpty) return '上传没有返回图片地址';
    String? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 700 * attempt));
      }
      final err = await _fetchUploadedOnce(url);
      if (err == null) return null;
      lastErr = err;
      // 只有「读不到」值得重试（多半是 CDN 还没生效）；空白/损坏图不用重试
      if (!err.startsWith('读回校验失败')) return err;
    }
    return lastErr;
  }

  /// 读一次上传后的图片：返回 null 表示正常，否则返回异常原因
  Future<String?> _fetchUploadedOnce(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', _ua);
      req.followRedirects = true;
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        client.close(force: true);
        return '读回校验失败 (HTTP ${resp.statusCode})';
      }
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
      }
      client.close(force: true);
      if (bytes.length < 1024) {
        return '读回校验：图片只有 ${bytes.length} 字节，几乎是空图';
      }
      return await compute(
          _blankReasonUploadedIsolate, Uint8List.fromList(bytes));
    } catch (e) {
      client.close(force: true);
      return '读回校验失败：${e.runtimeType}';
    }
  }

  /// 删除银豹商品的一张图片；返回 null 表示成功，否则返回失败原因
  Future<String?> _deleteProductImage(
      String baseUrl, String cookie, String productImageId) async {
    try {
      final delUri = Uri.parse('$baseUrl/Product/DeleteProductImage');
      final delReq = await _httpClient.postUrl(delUri);
      delReq.headers.set('User-Agent', _ua);
      delReq.headers.set('Accept', 'application/json, text/javascript, */*');
      delReq.headers.set('Referer', '$baseUrl/Product/Manage');
      delReq.headers.set('Origin', baseUrl);
      delReq.headers.set('X-Requested-With', 'XMLHttpRequest');
      delReq.headers.set('Content-Type',
          'application/x-www-form-urlencoded; charset=UTF-8');
      delReq.headers.set('Cookie', cookie);
      delReq.followRedirects = false;
      delReq.write(_encodeForm({
        'productImageId': productImageId,
        'forMulColorSize': 'false',
      }));
      final delResp = await delReq.close().timeout(const Duration(seconds: 15));
      if (delResp.statusCode != 200) {
        return '删除失败 (HTTP ${delResp.statusCode})';
      }
      final delBody = await _readBody(delResp);
      try {
        final delResult = jsonDecode(delBody) as Map<String, dynamic>;
        if (delResult['successed'] == false) {
          return '删除失败：${delResult['msg'] ?? ''}';
        }
      } catch (_) {
        // 响应非 JSON 时按成功处理
      }
      return null;
    } catch (e) {
      return '删除异常：${e.toString()}';
    }
  }
  /// 从完整图片 URL 提取商品 JSON 里的相对路径（去掉域名与开头斜杠）
  /// 删除商品在选中门店的全部照片：逐店删除自己的图片并清空图片字段（不依赖同步空列表）。
  Future<(String?, List<(StoreConfig store, String? error, int ms)>)>
      deleteProductImages({
    required StoreConfig seed,
    required List<StoreConfig> targets,
    required String barcode,
    String? productUid,
    String? productId,
  }) async {
    final code = barcode.trim();
    if (code.isEmpty) return ('条码为空', const <(StoreConfig, String?, int)>[]);
    final stores = <StoreConfig>[seed];
    for (final t in targets) {
      if (t.storeKey != seed.storeKey) stores.add(t);
    }
    final results = <(StoreConfig, String?, int)>[];
    String? firstErr;
    for (final store in stores) {
      final sw = Stopwatch()..start();
      String? err;
      try {
        final baseUrl = store.baseUrl.replaceAll(RegExp(r'/$'), '');
        final cookie = await _sessionManager.getCookie(store.storeKey);
        if (cookie == null || cookie.isEmpty) {
          err = '未登录';
        } else {
          final userId = await _resolveStoreUserId(store, cookie);
          if (userId == null) {
            err = '无法获取门店信息';
          } else {
            var pid = store.storeKey == seed.storeKey ? productId : null;
            if (pid == null || pid.isEmpty) {
              final (locErr, locatedId) =
                  await _locateProductId(baseUrl, cookie, userId, code, productUid);
              if (locErr != null) {
                // 非源店找不到商品：视作该店本来就没有这个商品，跳过
                if (store.storeKey == seed.storeKey || !locErr.contains('未找到')) {
                  err = locErr;
                }
              } else {
                pid = locatedId;
              }
            }
            if (err == null && pid != null && pid.isNotEmpty) {
              final (findErr, product) = await _findProductData(baseUrl, cookie, pid);
              if (findErr != null) {
                err = findErr;
              } else if (product == null) {
                if (store.storeKey == seed.storeKey) err = '商品不存在';
              } else {
                final imgs = (product['productimages'] as List?) ?? const <dynamic>[];
                for (final item in imgs) {
                  if (item is! Map) continue;
                  final imgId = item['id']?.toString() ?? '';
                  if (imgId.isEmpty || imgId == '0') continue;
                  final delErr = await _deleteProductImage(baseUrl, cookie, imgId);
                  if (delErr != null) err ??= delErr;
                }
                product['productimages'] = <Map<String, dynamic>>[];
                final saveErr = await _saveProductRaw(store, product);
                if (saveErr != null) err ??= saveErr;
                if (err == null) {
                  final (vErr, latest) = await _findProductData(baseUrl, cookie, pid);
                  if (vErr == null && latest != null) {
                    final left = (latest['productimages'] as List?) ?? const <dynamic>[];
                    if (left.isNotEmpty) {
                      err = '删除后仍有 ${left.length} 张图片残留';
                    }
                  }
                }
              }
            }
          }
        }
      } catch (e) {
        err = '删除图片异常：$e';
      }
      sw.stop();
      results.add((store, err, sw.elapsedMilliseconds));
      if (err != null) firstErr ??= '${store.name}：$err';
    }
    return (firstErr, results);
  }
  static String? _relativeImgPath(String imageUrl) {
    if (imageUrl.isEmpty) return null;
    final u = Uri.tryParse(imageUrl);
    var p = (u != null && u.host.isNotEmpty) ? u.path : imageUrl;
    p = p.replaceFirst(RegExp(r'^/+'), '');
    return p.isEmpty ? null : p;
  }

// 银豹 CDN 图片域名（后台 #imageDomain）
  static const String _imageDomain = 'https://img.pospal.cn/';

  String _encodeForm(Map<String, String> data) {
    return data.entries
        .map((e) =>
            '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
  }
}
/// 门店商品分类（各门店 UID 不同，可能有父子层级）
class StoreCategory {
  final String id;
  final String name;
  final String parentId;
  final int tier;

  const StoreCategory({
    required this.id,
    required this.name,
    this.parentId = '',
    this.tier = 0,
  });
}
