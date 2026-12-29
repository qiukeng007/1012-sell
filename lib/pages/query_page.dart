import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageFilter;
import 'package:barcode/barcode.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:share_plus/share_plus.dart';
import 'package:gal/gal.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/store_config.dart';
import '../models/product_result.dart';
import '../models/restock_prefill_data.dart';
import '../services/login_service.dart';
import '../services/product_image_cache.dart';
import '../services/photo_queue_service.dart';
import '../services/config_service.dart';
import '../services/mode_service.dart';
import '../services/query_service.dart';
import '../services/session_manager.dart';
import '../services/query_logger.dart';
import '../services/operation_log_service.dart';
import '../services/restock_log_service.dart';
import '../services/usage_log_service.dart';
import '../services/advanced_settings_service.dart';
import '../utils/image_quality.dart';
import 'stock_history_page.dart';
import '../models/query_log.dart';
import '../widgets/barcode_icon.dart';
import '../widgets/crop_page.dart';
import '../widgets/printer_widgets.dart';
import '../widgets/transfer_store_card.dart';
import '../models/printer_config.dart';
import '../services/print_service.dart';
import '../widgets/scanner_view.dart';
import '../widgets/store_card.dart';
import '../utils/constants.dart';
import '../config/app_features.dart';

/// 数字转中文大写（一二三.五格式）
String _numberToChinese(double value) {
  const digits = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
  final parts = value.toStringAsFixed(2).split('.');
  final intPart = parts[0];
  final decPart = parts[1];

  final buffer = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    buffer.write(digits[intPart.codeUnitAt(i) - 0x30]);
  }
  buffer.write('.');
  for (var i = 0; i < decPart.length; i++) {
    buffer.write(digits[decPart.codeUnitAt(i) - 0x30]);
  }
  return buffer.toString();
}

/// 查询页面（条码输入 + 结果展示 + 登录状态）
class QueryPage extends StatefulWidget {
  final List<StoreConfig> configs;
  final List<PrinterConfig> printerConfigs;
  final QueryService queryService;
  final SessionManager sessionManager;
  final LoginService loginService;
  final void Function(RestockPrefillData data)? onNavigateToRestock;
  final Set<String> verifiedKeys;
  final bool verifying;
  final ValueNotifier<({String barcode, String imageUrl})?>?
      imageUpdateNotifier;
  final ValueNotifier<({String barcode, String supplier})?>?
      supplierUpdateNotifier;
  final List<String> supplierOptions;

  const QueryPage({
    super.key,
    required this.configs,
    this.printerConfigs = const [],
    required this.queryService,
    required this.sessionManager,
    required this.loginService,
    this.onNavigateToRestock,
    this.verifiedKeys = const {},
    this.verifying = false,
    this.imageUpdateNotifier,
    this.supplierUpdateNotifier,
    this.supplierOptions = const [],
  });

  @override
  State<QueryPage> createState() => _QueryPageState();
}

class _QueryPageState extends State<QueryPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  final TextEditingController _barcodeController = TextEditingController();
  final FocusNode _barcodeFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();
  bool _querying = false;

  /// 条码框默认数字键盘；点小键盘图标切成字母/中文键盘（条码里有字母时用）
  bool _barcodeLetters = false;
  String? _error;
  MultiStoreResult? _lastResult;

  /// 多条匹配时用户选择的商品（覆盖首页商品信息显示）
  ProductData? _chosenProduct;

  // 调货状态
  int _transferQty = 0;
  String? _transferTarget;
  String? _transferSource;

  // 一维码 PNG 缓存（按条码内容缓存，避免重复生成）
  final Map<String, Uint8List> _barcodeCache = {};

  // 用户上传的商品图片（条码 -> 图片URL）
  final Map<String, String> _productImageOverrides = {};
  bool _uploadingProductImage = false;
  StreamSubscription<PhotoJobEvent>? _photoQueueSub;
  String? _queueWatchBarcode;
  String? _queueWatchUid;

  /// 当前展示商品的照片是否已提交后台队列（处理完前显示“已提交”角标）
  bool _photoQueuedMark = false;

  /// 队列里还没传完的新照片（条码 → 本地字节）。
  /// 刚提交的照片先显示在图片框里，不用干等队列跑完；
  /// 队列跑完后本地文件没了，自动换回服务器上的新图。
  final Map<String, Uint8List> _localPhotoBytes = {};

  /// 供货商/商品名称等数据同步中：不遮全屏，仅禁用扫码/补货（打印不受影响）
  bool _syncingProductData = false;

  bool get _dataBusy => _uploadingProductImage || _syncingProductData;

  /// 连续点打印时排队：上一张发完再发下一张，避免并发连接被电脑端丢掉
  Future<void> _printChain = Future<void>.value();

  // 未勾选门店的商品数据（门店名 -> 查到的商品，含“有货但无图”的情况）
  final Map<String, ProductData> _uncheckedStoreProducts = {};
  bool _checkingUncheckedImages = false;

  /// 商品信息栏条码后面的橙色数字：这个商品有多少个扩展条码（一品多码）。
  /// 条码 → 条数；_extCountAsked 记已经去查过详情的条码（同一个条码只查一次）
  final Map<String, int> _extCounts = {};
  final Set<String> _extCountAsked = {};

  /// 当前条码照片是否已同步到全部门店（同步完成后不再自动重复入队）
  bool _imageSyncedToAll = false;

  // 查询页手动更换的供货商（条码 -> 新供货商名，仅本次展示覆盖）
  final Map<String, String> _supplierOverrides = {};
  final Map<String, String> _productNameOverrides = {};

  /// 商品详情补充信息（描述 / 创建日期）：商品列表接口没有这两项，
  /// 查到商品后按条码单独拉一次 FindProduct 补上，拿到就刷新显示
  final Map<String, ({String description, String createDate})> _detailInfo = {};
  final Set<String> _detailLoading = {};

  /// 详情拉过一次（含失败）就不再反复拉，免得每次重建都发请求；
  /// 重新搜索时清空，允许再试一次
  final Set<String> _detailTried = {};
  // 查询页手动修改的售价（商品身份键 -> 新售价，仅本次展示覆盖）
  final Map<String, double> _sellPriceOverrides = {};
  final Map<String, double> _buyPriceOverrides = {};
  // 查询页手动修改的单位（商品身份键 -> 新单位，仅本次展示覆盖）
  final Map<String, String> _unitOverrides = {};
  // 查询页手动修改的分类（商品身份键 -> 新分类名，仅本次展示覆盖）
  final Map<String, String> _categoryOverrides = {};

  // 库存编辑
  String? _editStockKey;
  final _editStockController = TextEditingController();
  bool _editingStock = false;

  // 操作员姓名（用于商品操作记录描述）
  String _operatorName = '';

  // 顶部通知横幅
  String? _bannerMsg;
  bool _bannerError = false;
  Timer? _bannerTimer;

  void _showBanner(String msg, {bool isError = false, bool sticky = false}) {
    _bannerTimer?.cancel();
    setState(() {
      _bannerMsg = msg;
      _bannerError = isError;
    });
    // sticky 表示长任务期间保持显示，任务结束时由最终提示替换；
    // 兜底：万一某个流程中途退出（弹窗被取消、抛异常等）没人替换它，
    // 最多也只挂 20 秒就自动消失，不会再出现「顶部一直提示…」消不掉的情况。
    _bannerTimer = Timer(Duration(seconds: sticky ? 20 : 2), () {
      if (mounted && _bannerMsg == msg) setState(() => _bannerMsg = null);
    });
  }

  /// 条码输入框：数字键盘 / 字母键盘互换（默认数字）
  void _toggleBarcodeKeyboard() {
    HapticFeedback.mediumImpact();
    setState(() => _barcodeLetters = !_barcodeLetters);
    // 已经聚焦时系统不会换键盘：先收起来，下一帧再聚焦
    _barcodeFocus.unfocus();
    Future<void>.delayed(const Duration(milliseconds: 80), () {
      if (!mounted) return;
      _barcodeFocus.requestFocus();
      _barcodeController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _barcodeController.text.length,
      );
    });
  }

  /// 英文键盘（密码类型）下有的输入法不给粘贴菜单，这里补一个粘贴按钮
  Future<void> _pasteIntoBarcode() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = (data?.text ?? '').trim();
    if (text.isEmpty) return;
    final cur = _barcodeController.text;
    final sel = _barcodeController.selection;
    final start =
        sel.isValid ? sel.start.clamp(0, cur.length).toInt() : cur.length;
    final end = sel.isValid ? sel.end.clamp(0, cur.length).toInt() : cur.length;
    final next = cur.replaceRange(start, end, text);
    _barcodeController.text = next;
    _barcodeController.selection = TextSelection.collapsed(
        offset: (start + text.length).clamp(0, next.length).toInt());
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _photoQueueSub =
        PhotoQueueService.instance.events.listen(_onPhotoQueueEvent);
    widget.imageUpdateNotifier?.addListener(_handleRestockImageUpdate);
    widget.supplierUpdateNotifier?.addListener(_handleRestockSupplierUpdate);
    RestockLogService.instance.revision.addListener(_onRestockLogChanged);
    _loadOperatorName();
    unawaited(_loadTransCache());
    _checkLoginStatuses();
    _startKeepAlive();
    AdvancedSettingsService.instance.addListener(_onAdvancedSettingsChanged);
  }

  /// 高级设置的开关一改，首页的修改图标（铅笔、加号等）要立刻跟着显示/隐藏
  void _onAdvancedSettingsChanged() {
    if (mounted) setState(() {});
  }

  /// 照片后台队列完成事件：回写图片URL；同步类全成功时隐藏同步按钮
  void _onPhotoQueueEvent(PhotoJobEvent e) {
    if (!mounted) return;
    final curBarcode = _lastResult?.barcode;
    if (curBarcode != null && e.barcode == curBarcode) {
      unawaited(_refreshPhotoQueuedMark());
    }
    if (curBarcode != null && e.barcode == curBarcode) {
      _refreshLocalPhotoForCurrent();
    }
    final isWatch = e.barcode == _queueWatchBarcode &&
        (_queueWatchUid == null ||
            e.productUid == null ||
            e.productUid == _queueWatchUid);
    if (e.imageUrl != null && e.imageUrl!.isNotEmpty) {
      setState(() {
        _productImageOverrides[e.barcode] = e.imageUrl!;
      });
    }
    if (e.type == PhotoJobType.sync &&
        isWatch &&
        e.fullSuccess &&
        e.successCount == e.totalStores) {
      setState(() => _imageSyncedToAll = true);
    }
    if (isWatch &&
        (e.status == PhotoJobStatus.partial ||
            e.status == PhotoJobStatus.failed)) {
      _showBanner(
          '照片${e.status.label}：成功 ${e.successCount}/${e.totalStores} 家店，可到设置页查看并重试',
          isError: true);
    }
  }

  /// 补货提交新图片后由 HomePage 通知：更新本地覆盖并刷新显示
  void _handleRestockImageUpdate() {
    final v = widget.imageUpdateNotifier?.value;
    if (v == null || !mounted) return;
    setState(() {
      _productImageOverrides[v.barcode] = v.imageUrl;
    });
    unawaited(_refreshPhotoQueuedMark());
  }

  /// 补货提交更换供货商后由 HomePage 通知：更新本地覆盖并刷新显示
  void _handleRestockSupplierUpdate() {
    final v = widget.supplierUpdateNotifier?.value;
    if (v == null || !mounted) return;
    setState(() {
      _supplierOverrides[v.barcode] = v.supplier;
    });
  }

  /// 补货时间记录变了（刚提交完补货 / 重新下载完）：立刻刷新按钮上的日期，
  /// 不用等 3 分钟缓存过期，切回查询页也能马上看到最新的补货时间。
  void _onRestockLogChanged() {
    if (mounted) setState(() {});
  }

  /// 条码后面的橙色数字：先按列表里的「扩展条码」列显示，再去查一次商品详情核对
  /// （列表那一列有时只显示第一条，详情里才是完整列表；同一个条码每次启动只查一次）。
  /// 没有扩展条码就不显示这个数字。
  void _requestExtCount(ProductData data, String barcode) {
    final code =
        data.barcode.trim().isNotEmpty ? data.barcode.trim() : barcode.trim();
    if (code.isEmpty) return;
    // 列表自带的条数先显示着（详情回来后覆盖成准确的）。
    // 以前这里是「查过就不再写」，但初次的详情请求慢/失败时数字就永远不出现；
    // 现在列表里能看到几条就先写进去。
    final fromList = QueryService.extBarcodeCountFromList(data.extBarcodeRaw);
    if (fromList > 0 && (_extCounts[code] ?? 0) < fromList) {
      _extCounts[code] = fromList;
    }
    if (_extCountAsked.contains(code)) return;
    _extCountAsked.add(code);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadExtCount(code, data.uid?.toString()));
    });
  }

  Future<void> _loadExtCount(String code, String? productUid) async {
    final store = widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
    if (store == null) return;
    try {
      final (err, _, list) = await widget.queryService
          .fetchProductExtBarcodes(store, code, productUid: productUid);
      // 查不到就保留列表里带的条数：这只是个提示，不打扰用户
      if (err != null || !mounted) return;
      // 详情没返回条目时不把已有的数字抹成 0（列表那一列偶尔只给主条码）
      if (list.isEmpty) return;
      setState(() => _extCounts[code] = list.length);
    } catch (_) {}
  }

  /// 条码后面的橙色小圆圈：这个商品有几个扩展条码（没有就不显示）
  Widget _extCountBadge(int count) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      constraints: const BoxConstraints(minWidth: 15),
      decoration: BoxDecoration(
        color: const Color(0xFFFF9800),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        count.toString(),
        textAlign: TextAlign.center,
        style: const TextStyle(
            color: Colors.white, fontSize: 9, fontWeight: FontWeight.bold),
      ),
    );
  }

  /// 条码右边那个橙色数字：这个商品有几个扩展条码（没有就不显示）。
  /// 顺带触发一次核对（同一个条码只查一次详情），数字先按列表里的显示。
  Widget? _extBarcodeBadge(ProductData data, String fallbackBarcode) {
    _requestExtCount(data, fallbackBarcode);
    final code = data.barcode.trim().isNotEmpty
        ? data.barcode.trim()
        : fallbackBarcode.trim();
    // 详情接口还没回来时，先用列表里的条数（否则网络慢就看不到这个数字）
    final fromList = QueryService.extBarcodeCountFromList(data.extBarcodeRaw);
    final count = _extCounts[code] ?? fromList;
    if (count <= 0) return null;
    return _extCountBadge(count);
  }

  /// 拉取「补货提交时间」共享记录（补货服务器 PIC 目录下的公共文件）。
  /// 用来在补货按钮上显示这个商品上次提交补货的日期：所有手机看到的是同一份。
  Future<void> _refreshRestockLog() async {
    // 销售版没有补货功能，不去请求补货服务器，避免无意义的 404 触发安全软件封 IP
    if (!AppFeatures.enableRestock) return;
    try {
      final raw = await ConfigService.readRestockJson();
      if (raw == null || raw.isEmpty) return;
      final cfg =
          RestockConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (cfg.serverUrl.trim().isEmpty) return;
      final changed =
          await RestockLogService.instance.ensureFresh(cfg.serverUrl);
      if (changed && mounted) setState(() {});
    } catch (_) {}
  }

  /// 补货按钮文字：带上这个商品上次提交补货的日期，例：补货（2026.09.14）。
  /// 没有记录、或者记录还没下载回来时，就是普通的「补货」。
  String _restockBtnLabel(MultiStoreResult r, ProductData? firstData) {
    final code = (firstData != null && firstData.barcode.trim().isNotEmpty)
        ? firstData.barcode.trim()
        : r.barcode.trim();
    final date = RestockLogService.instance.lastDate(code);
    if (date == null || date.isEmpty) return '补货';
    return '补货（$date）';
  }

  /// 从补货配置读取操作员姓名
  Future<void> _loadOperatorName() async {
    try {
      final raw = await ConfigService.readRestockJson();
      if (raw == null || raw.isEmpty) return;
      final cfg =
          RestockConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (mounted && cfg.operatorName.trim().isNotEmpty) {
        setState(() => _operatorName = cfg.operatorName.trim());
      }
    } catch (_) {}
  }

  /// 确保已设置操作员姓名；未设置时弹窗填写并保存，返回 null 表示仍未填写
  Future<String?> _ensureOperatorName() async {
    if (_operatorName.trim().isNotEmpty) return _operatorName.trim();
    final ctrl = TextEditingController();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('操作员姓名'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '请填写操作员姓名（用于商品操作记录）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (name.isEmpty) return null;
    try {
      final raw = await ConfigService.readRestockJson();
      var cfg = RestockConfig.fromJson((raw == null || raw.isEmpty)
          ? const {}
          : jsonDecode(raw) as Map<String, dynamic>);
      cfg = cfg.copyWith(operatorName: name);
      await ConfigService.writeRestockJson(jsonEncode(cfg.toJson()));
    } catch (_) {}
    if (mounted) setState(() => _operatorName = name);
    return name;
  }

  void _startKeepAlive() {
    _keepAliveTimer?.cancel();
    // 微信扫码登录可长期在线，无需频繁验证；改为 1 小时检查一次
    _keepAliveTimer = Timer.periodic(const Duration(minutes: 60), (_) {
      _doKeepAlive();
    });
  }

  /// 重置保活计时器（每次扫码或保活重登后调用，避免空闲时重复请求）
  void _restartKeepAliveTimer() {
    if (!mounted) return;
    _keepAliveTimer?.cancel();
    // 微信扫码登录可长期在线，无需频繁验证；改为 1 小时检查一次
    _keepAliveTimer = Timer.periodic(const Duration(minutes: 60), (_) {
      _doKeepAlive();
    });
  }

  Future<void> _doKeepAlive() async {
    final expiredConfigs = <StoreConfig>[];
    final needScan = <String>[];
    for (final config in widget.configs) {
      if (!config.enabled) continue; // 只保活勾选了搜索的门店
      final valid = await widget.queryService.keepAlive(config);
      if (!valid) {
        if (config.isValid) {
          expiredConfigs.add(config);
        } else {
          needScan.add(config.name);
        }
      }
    }
    if (needScan.isNotEmpty && mounted) {
      _showBanner('保活: ' + needScan.join('、') + ' 登录已过期，请到设置页重新登录',
          isError: true);
    }
    if (expiredConfigs.isNotEmpty) {
      final names = expiredConfigs.map((c) => c.name).join('、');
      _showBanner('保活: $names 已过期，正在重新登录…');
      // 并发重登所有过期门店
      final results = await Future.wait(expiredConfigs.map((c) => widget
          .loginService
          .login(c)
          .then((_) => null)
          .catchError((e) => e.toString())));
      final fails = results.whereType<String>().toList();
      if (mounted) {
        _checkLoginStatuses();
        if (fails.isEmpty) {
          _showBanner('保活: ${expiredConfigs.length} 个门店已重新连接 ✓');
        } else {
          _showBanner('保活: ${fails.length} 个门店重连失败', isError: true);
        }
      }
    }
    _restartKeepAliveTimer();
  }

  bool _hasIp(String id) =>
      widget.printerConfigs.any((p) => p.id == id && p.ip.isNotEmpty);

  // 实时计时器
  DateTime? _queryStartTime;
  String _elapsedText = '';
  bool _timerRunning = false;

  // 登录状态
  Map<String, bool> _loginStatuses = {};

  // 保活定时器：每 5 分钟静默刷新 session，防止掉线
  Timer? _keepAliveTimer;

  @override
  void didUpdateWidget(QueryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.configs != widget.configs ||
        oldWidget.verifiedKeys != widget.verifiedKeys) {
      _checkLoginStatuses();
    }
  }

  @override
  void dispose() {
    _timerRunning = false;
    _keepAliveTimer?.cancel();
    _bannerTimer?.cancel();
    _photoQueueSub?.cancel();
    widget.imageUpdateNotifier?.removeListener(_handleRestockImageUpdate);
    widget.supplierUpdateNotifier?.removeListener(_handleRestockSupplierUpdate);
    RestockLogService.instance.revision.removeListener(_onRestockLogChanged);
    AdvancedSettingsService.instance.removeListener(_onAdvancedSettingsChanged);
    _barcodeController.dispose();
    _barcodeFocus.dispose();
    _scrollController.dispose();
    _editStockController.dispose();
    super.dispose();
  }

  Future<void> _checkLoginStatuses() async {
    // 仅本地缓存快速检查，不发起 HTTP 请求
    // HTTP Cookie 验证开销大（每个门店一次 GET），改为在搜索时按需处理过期
    final statuses = <String, bool>{};
    for (final config in widget.configs) {
      if (!config.enabled) continue; // 只统计勾选了搜索的门店
      if (widget.verifiedKeys.contains(config.storeKey)) {
        statuses[config.storeKey] = true;
      } else {
        final cookie = await widget.sessionManager.getCookie(config.storeKey);
        statuses[config.storeKey] = cookie != null;
      }
    }
    if (mounted) setState(() => _loginStatuses = statuses);
  }

  Future<void> _query(String barcode) async {
    // 手动输入/扫码搜索都算一次（第 25 次触发上报）
    unawaited(UsageLogService.instance.reportScanUsage());
    HapticFeedback.mediumImpact();
    if (barcode.trim().isEmpty) return;
    _barcodeFocus.unfocus(); // 收起键盘
    _cancelTransfer(); // 新搜索清空调货状态
    _productImageOverrides.clear(); // 新搜索清空图片缓存，展示服务器最新图片
    _detailTried.clear(); // 新搜索允许重新补拉商品详情（描述/创建日期）
    _detailInfo.clear(); // 描述/创建日期也一起清：银豹那边改了要能立刻看到最新的
    _localPhotoBytes.clear(); // 本地队列照片也一起清，避免串到别的商品
    // 扩展条码条数也重新核对（上次超时/失败的，这次重新搜还能补上）
    _extCounts.clear();
    _extCountAsked.clear();

    setState(() {
      _querying = true;
      _error = null;
      _lastResult = null;
      _chosenProduct = null;
      _queryStartTime = DateTime.now();
      _elapsedText = '';
      _uncheckedStoreProducts.clear();
      _imageSyncedToAll = false;
      _photoQueuedMark = false;
    });

    _timerRunning = true;
    _startElapsedTimer();

    // 收集所有诊断数据（含重登）
    final allDiags = <StoreQueryDiagnostics>[];
    bool reLoginHappened = false;
    int reLoginMs = 0;

    try {
      final enabledConfigs = widget.configs.where((c) => c.enabled).toList();
      if (enabledConfigs.isEmpty) {
        setState(() {
          _querying = false;
          _error = '未勾选任何搜索门店，请在设置 → ID数据管理中勾选要搜索的门店';
        });
        return;
      }
      var result = await widget.queryService.queryAllStores(
        enabledConfigs,
        barcode.trim(),
        onPartial: (partial) {
          if (!mounted) return;
          if (!partial.stores.values.any((s) => s.data != null)) return;
          setState(() => _lastResult = partial);
        },
      );
      // iOS 扫码偶尔多带一个 0：全部门店都查不到时，去掉前导/尾随 0 再试一次
      if (result.stores.values.every((s) => s.data == null)) {
        final raw = barcode.trim();
        String? alt;
        if (raw.length > 7 && raw.startsWith('0')) {
          alt = raw.substring(1);
        } else if (raw.length > 7 && raw.endsWith('0')) {
          alt = raw.substring(0, raw.length - 1);
        }
        if (alt != null) {
          final retry = await widget.queryService
              .queryAllStores(enabledConfigs, alt);
          if (retry.stores.values.any((s) => s.data != null)) {
            result = retry;
            _barcodeController.text = alt;
          }
        }
      }
      if (result.diagnostics != null) {
        allDiags.addAll(result.diagnostics!);
      }

      // 检测是否需要自动重新登录（并发）
      if (mounted) {
        final needRelogin = result.stores.values.where((s) =>
            s.error != null &&
            (s.error!.contains('登录') || s.error!.contains('门店信息')));
        if (needRelogin.isNotEmpty) {
          final nameToConfig = <String, StoreConfig>{};
          for (final c in enabledConfigs) {
            nameToConfig[c.name] = c;
          }
          final expiredConfigs = needRelogin
              .map((s) => nameToConfig[s.storeName])
              .whereType<StoreConfig>()
              .toList();
          final reloginNames = expiredConfigs.map((c) => c.name).join('、');
          // 仅工号登录可自动重登；账号密码/微信扫码登录无工号 → 提示去设置页手动重登
          final reloginable = expiredConfigs
              .where((c) =>
                  c.password.isNotEmpty &&
                  (c.loginMethod == 'account'
                      ? c.account.isNotEmpty
                      : c.cashierJobNumber.isNotEmpty))
              .toList();
          if (reloginable.isEmpty) {
            setState(() => _elapsedText = '登录已失效');
            final manualTarget = expiredConfigs.any((c) => c.storeId.isEmpty)
                ? '请到 设置 → 门店 重新登录'
                : '请到 设置 → 总店账号 → 重新登录';
            _showBanner('$reloginNames 登录已失效，$manualTarget', isError: true);
          } else {
            reLoginHappened = true;
            final reloginStart = DateTime.now();
            setState(() => _elapsedText = '正在重新登录…');
            _showBanner('$reloginNames 登录过期，正在重新登录…');
            // 仅重登过期的门店
            await Future.wait(reloginable.map((c) => widget.loginService
                .login(c, useEmployee: c.loginMethod != 'account')
                .catchError((_) {})));
            reLoginMs = DateTime.now().difference(reloginStart).inMilliseconds;
            // 重新查询
            if (mounted) {
              setState(() => _elapsedText = '重新查询中…');
              _showBanner('重新登录完成，继续查询…');
              result = await widget.queryService.queryAllStores(
                enabledConfigs,
                barcode.trim(),
                onPartial: (partial) {
                  if (!mounted) return;
                  if (!partial.stores.values.any((s) => s.data != null)) return;
                  setState(() => _lastResult = partial);
                },
              );
              if (result.diagnostics != null) {
                allDiags.addAll(result.diagnostics!);
              }
            }
          }
        }
      }

      if (mounted) {
        _timerRunning = false;
        // 用 _queryStartTime 算真实总耗时，不是最后一次 queryAllStores 的内部耗时
        final trueTotalMs =
            DateTime.now().difference(_queryStartTime!).inMilliseconds;
        setState(() {
          _lastResult = result;
          _querying = false;
          _elapsedText = '查询耗时：${(trueTotalMs / 1000).toStringAsFixed(2)} 秒';
        });

        // 保存合并后的诊断日志（包含重登耗时）
        String? slowestStore;
        int slowestMs = 0;
        for (final d in allDiags) {
          if (d.totalMs > slowestMs) {
            slowestMs = d.totalMs;
            slowestStore = d.storeName;
          }
        }
        final logEntry = QueryLogEntry(
          timestamp: _queryStartTime!,
          barcode: barcode.trim(),
          storeCount: widget.configs.length,
          stores: allDiags,
          totalElapsedMs: trueTotalMs,
          reLoginTriggered: reLoginHappened,
          reLoginMs: reLoginHappened ? reLoginMs : null,
          slowestStore: slowestStore,
          slowestStoreMs: slowestMs > 0 ? slowestMs : null,
        );
        QueryLogger().add(logEntry);

        // 后台预下载商品图片：只预下载显示用图（小体积，保证卡片秒开）；
        // 大原图不主动批量下载，点击放大预览或发起补货时按需下载
        final displayUrls = <String>{};
        for (final s in result.stores.values) {
          final u = s.data?.imageUrl ?? '';
          if (u.isNotEmpty && !u.contains('default_200x200')) {
            final full = u.startsWith('http') ? u : 'https://img.pospal.cn$u';
            displayUrls.add(full);
          }
        }
        for (final u in displayUrls) {
          ProductImageCache.preload(u);
        }

        // 后台快速检查未勾选门店是否有照片（不阻塞结果展示）
        unawaited(_checkUncheckedStoreImages(barcode.trim()));

        // 多条匹配 → 弹窗让用户选择要查看的商品
        await _maybeShowCandidatePicker();

        // 记录操作日志：仅记录有结果的搜索，附带当时库存/商品名称/中文翻译
        final resultStores = _lastResult!.stores;
        final anyFound = resultStores.values.any((s) => s.ok && s.data != null);
        if (anyFound) {
          final prod = _currentProductData(_lastResult!);
          final prodName = prod?.name.trim() ?? '';
          final stockParts = <String>[];
          const orderKeys = ['store1', 'store2', 'store3'];
          for (final k in orderKeys) {
            final s = resultStores[k];
            if (s == null) continue;
            final d = s.data;
            final qty = d?.stock;
            final unit =
                (d == null || d.unit.isEmpty || d.unit == '—') ? '' : d.unit;
            final qtyText = qty == null
                ? '—'
                : (qty == qty.roundToDouble()
                    ? qty.toInt().toString()
                    : qty.toStringAsFixed(2));
            stockParts.add('${s.storeName}:$qtyText$unit');
          }
          final storeNames =
              resultStores.values.map((s) => s.storeName).join('、');
          final entryId = await OperationLogService.add(
            store: storeNames,
            action: '多店查询',
            // 记录里要写商品的完整条码：用户可能是按名称搜的、或只输了前几位，
            // 不能照抄搜索框里的内容（优先用银豹返回的商品条码）
            barcode: _fullBarcodeFor(prod, _lastResult!),
            detail: _elapsedText,
            name: prodName.isEmpty ? null : prodName,
            stocks: stockParts.isEmpty ? null : stockParts.join('  '),
          );
          // 中文翻译名称异步补全到该条记录
          if (prodName.isNotEmpty && _needsTranslation(prodName)) {
            unawaited(_fillLogTranslation(entryId, prodName));
          }
        } else {
          final storeNames =
              resultStores.values.map((s) => s.storeName).join('、');
          await OperationLogService.add(
            store: storeNames.isEmpty ? '全部门店' : storeNames,
            action: '查询无结果',
            barcode: barcode.trim(),
            detail: _elapsedText,
          );
        }
        unawaited(_refreshPhotoQueuedMark());
        // 队列里还有这个商品刚提交、没传完的照片：先把本地这张显示出来
        _refreshLocalPhotoForCurrent();
        // 补货按钮上的「上次提交补货日期」：后台拉一下服务器公共记录，拿到后刷新
        unawaited(_refreshRestockLog());

        _restartKeepAliveTimer();
        _checkLoginStatuses();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollController.hasClients) {
            _scrollController.animateTo(0,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOut);
          }
        });
      }
    } catch (e) {
      try {
        await OperationLogService.add(
          store: '全部门店',
          action: '查询失败',
          barcode: barcode.trim(),
          detail: '查询失败：$e',
          errorDetail: '$e',
        );
      } catch (_) {}
      if (mounted) {
        _timerRunning = false;
        setState(() {
          _error = '查询失败：$e';
          _elapsedText = '';
          _querying = false;
        });
      }
    }
  }

  bool _hasStorePhoto(ProductData d) {
    final u = d.imageUrl ?? '';
    return u.isNotEmpty && !u.contains('default_200x200');
  }

  /// 后台检查未勾选门店是否有该商品（总账号共享登录，未勾选门店也能查）。
  /// 检查完成后若有“部分门店有图、部分门店缺图”，自动入队后台同步照片。
  Future<void> _checkUncheckedStoreImages(String barcode) async {
    if (_checkingUncheckedImages) return;
    final unchecked = widget.configs.where((c) => !c.enabled).toList();
    if (unchecked.isEmpty) {
      // 全部门店都已勾选：无需额外检查，直接按勾选门店差异自动同步
      if (!mounted || _lastResult?.barcode != barcode) return;
      await _maybeAutoSyncPhoto(barcode);
      return;
    }
    _checkingUncheckedImages = true;
    try {
      final found = <String, ProductData>{};
      await Future.wait(unchecked.map((store) async {
        try {
          final r = await widget.queryService.queryByBarcode(store, barcode);
          if (r.ok && r.data != null && r.data!.name.isNotEmpty) {
            found[store.name] = r.data!;
          }
        } catch (_) {}
      }));
      // 若用户已发起新搜索（条码变化），丢弃本次检查结果
      if (!mounted || _lastResult?.barcode != barcode) return;
      setState(() {
        _uncheckedStoreProducts
          ..clear()
          ..addAll(found);
      });
      await _maybeAutoSyncPhoto(barcode);
    } finally {
      _checkingUncheckedImages = false;
    }
  }

  /// 自动照片同步：勾选/未勾选门店中存在“同款商品部分有图、部分缺图”时，
  /// 直接加入照片后台队列把图补到缺图门店（无需手动点按钮）。
  Future<void> _maybeAutoSyncPhoto(String barcode) async {
    if (!mounted || _imageSyncedToAll) return;
    final r = _lastResult;
    if (r == null || r.barcode != barcode) return;
    // 源商品：勾选结果里第一家“有图”的门店；勾选门店都没有图则看未勾选门店
    ProductData? src;
    String? srcStoreName;
    for (final s in r.stores.values) {
      if (s.ok && s.data != null && _hasStorePhoto(s.data!)) {
        src = s.data;
        srcStoreName = s.storeName;
        break;
      }
    }
    if (src == null) {
      for (final c in widget.configs) {
        final p = _uncheckedStoreProducts[c.name];
        if (p != null && _hasStorePhoto(p)) {
          src = p;
          srcStoreName = c.name;
          break;
        }
      }
    }
    if (src == null) return;
    final rawUrl = src.imageUrl ?? '';
    if (rawUrl.isEmpty) return;
    final full =
        rawUrl.startsWith('http') ? rawUrl : 'https://img.pospal.cn$rawUrl';
    final original = full.replaceAll('_200x200', '');

    // 目标门店：与源商品同名（同一商品）、但该店缺图的门店（勾选+未勾选）
    final missing = <StoreConfig>[];
    final enabledByName = <String, StoreConfig>{};
    for (final c in widget.configs) {
      if (c.enabled) enabledByName[c.name] = c;
    }
    for (final s in r.stores.values) {
      final cfg = enabledByName[s.storeName];
      if (cfg == null || cfg.name == srcStoreName) continue;
      final d = s.data;
      if (d == null) continue;
      // 同一商品按条码判断，名称不一致也照样补图
      final sameAsSrc = d.barcode == src.barcode ||
          d.barcode == barcode ||
          d.name == src.name;
      if (!sameAsSrc) continue;
      if (!_hasStorePhoto(d)) missing.add(cfg);
    }
    for (final c in widget.configs) {
      if (c.enabled || c.name == srcStoreName) continue;
      final p = _uncheckedStoreProducts[c.name];
      if (p == null) continue;
      final sameAsSrc2 = p.barcode == src.barcode ||
          p.barcode == barcode ||
          p.name == src.name;
      if (!sameAsSrc2) continue;
      if (!_hasStorePhoto(p)) missing.add(c);
    }
    if (missing.isEmpty) return;

    final uid = src.uid?.toString();
    if (await PhotoQueueService.instance.hasActiveJob(barcode, uid)) return;
    // 记录源店（已有图的门店，任意门店含总部）：总账号模式下走官方同步，
    // 只取图不再逐店重复上传，速度显著提升
    StoreConfig? srcCfg;
    for (final c in widget.configs) {
      if (c.name == srcStoreName && c.storeId.isNotEmpty) {
        srcCfg = c;
        break;
      }
    }
    try {
      final job = await PhotoQueueService.instance.enqueue(
        type: PhotoJobType.sync,
        barcode: barcode,
        productName: src.name,
        productUid: uid,
        sourceUrl: original,
        writeDesc: false,
        sourceStore: srcCfg,
        stores: missing,
      );
      _queueWatchBarcode = barcode;
      _queueWatchUid = uid;
      if (mounted) setState(() => _photoQueuedMark = true);
      if (!mounted) return;
      _showBanner('缺图已加入队列，自动同步 ${job.stores.length} 个门店');
    } catch (_) {
      // 入队失败静默处理，不打断查询
    }
  }

  /// 把队列里这个商品还没传完的照片读出来，先显示在图片框里。
  /// 读不到（队列跑完了 / 不是这个商品）就把本地缓存清掉，换回服务器上的图。
  Future<void> _refreshLocalPhoto(String barcode, String? productUid) async {
    final code = barcode.trim();
    if (code.isEmpty) return;
    Uint8List? bytes;
    try {
      bytes =
          await PhotoQueueService.instance.queuedImageBytes(code, productUid);
    } catch (_) {
      bytes = null;
    }
    if (!mounted) return;
    final old = _localPhotoBytes[code];
    if (bytes == null) {
      if (old == null) return;
      setState(() => _localPhotoBytes.remove(code));
      return;
    }
    if (old != null && old.length == bytes.length) return;
    final fresh = bytes;
    setState(() => _localPhotoBytes[code] = fresh);
  }

  /// 当前展示的商品：按商品的完整条码去队列里找那张还没传完的照片
  void _refreshLocalPhotoForCurrent() {
    final r = _lastResult;
    if (r == null) return;
    final prod = _currentProductData(r);
    final code = (prod != null && prod.barcode.trim().isNotEmpty)
        ? prod.barcode.trim()
        : r.barcode.trim();
    if (code.isEmpty) return;
    unawaited(_refreshLocalPhoto(code, prod?.uid?.toString()));
  }

  /// 刷新“照片已提交队列”标记：当前商品在后台队列中还有未完成的任务即显示
  Future<void> _refreshPhotoQueuedMark() async {
    final r = _lastResult;
    if (r == null) return;
    final prod = _currentProductData(r);
    if (prod == null) return;
    final uid = prod.uid?.toString();
    final code = prod.barcode.isNotEmpty ? prod.barcode : r.barcode;
    var queued = false;
    try {
      final jobs = await PhotoQueueService.instance.pendingJobs();
      for (final j in jobs) {
        if (j.status.isFinished) continue;
        if (j.barcode == code && (j.productUid ?? '') == (uid ?? '')) {
          queued = true;
          break;
        }
      }
    } catch (_) {}
    if (mounted && queued != _photoQueuedMark) {
      setState(() => _photoQueuedMark = queued);
    }
  }

  /// 实时计时器：每100ms更新一次已用时间
  void _startElapsedTimer() async {
    while (_timerRunning && mounted) {
      await Future.delayed(const Duration(milliseconds: 100));
      if (!_timerRunning || !mounted) break;
      if (_queryStartTime == null) break;
      final elapsed = DateTime.now().difference(_queryStartTime!);
      final secs = elapsed.inMilliseconds / 1000.0;
      if (mounted) {
        setState(() {
          _elapsedText = '查询中… ${secs.toStringAsFixed(1)} 秒';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Stack(
      children: [
        const Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFFF4F8FF), Color(0xFFE6F0FB)],
              ),
            ),
          ),
        ),
        GestureDetector(
          onTap: () => FocusScope.of(context).unfocus(),
          child: SingleChildScrollView(
            controller: _scrollController,
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                // ===== 查询结果区（最上面） =====
                if (_lastResult != null)
                  _buildResultSection(_lastResult!)
                else
                  _buildEmptyResultPlaceholder(),

                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: _buildErrorCard(_error!),
                  ),

                // ===== 条码输入 + 扫码（下方） =====
                const SizedBox(height: 8),
                _buildSearchCard(),

                // ===== 登录状态（底部） =====
                const SizedBox(height: 8),
                _buildSessionSection(),
              ],
            ),
          ),
        ),
        // 顶部通知横幅
        if (_bannerMsg != null)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: _buildBanner(),
          ),
      ],
    );
  }

  Widget _buildBanner() {
    return Material(
      color: _bannerError ? Colors.red : AppConstants.successColor,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(
                _bannerError ? Icons.error_outline : Icons.check_circle,
                size: 16,
                color: Colors.white,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _bannerMsg ?? '',
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                  // 成功类提示压成一行，避免遮住商品信息卡；报错保持换行、完整显示
                  maxLines: _bannerError ? null : 1,
                  overflow: _bannerError
                      ? TextOverflow.visible
                      : TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyResultPlaceholder() {
    return Column(
      children: [
        // 商品信息占位
        Card(
          elevation: 1,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppConstants.radiusMd)),
          child: const Padding(
            padding: EdgeInsets.all(20),
            child: Center(
              child: Text('输入条码查询商品信息',
                  style: TextStyle(
                      fontSize: 14, color: AppConstants.textSecondary)),
            ),
          ),
        ),
        const SizedBox(height: 8),
        // 库存占位
        Card(
          elevation: 1,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppConstants.radiusMd)),
          child: const Padding(
            padding: EdgeInsets.all(20),
            child: Center(
              child: Text('门店库存将显示在这里',
                  style: TextStyle(
                      fontSize: 14, color: AppConstants.textSecondary)),
            ),
          ),
        ),
      ],
    );
  }

  /// 查到商品后补拉一次商品详情（描述 + 创建日期）。
  /// 失败就当没有，不弹任何错误 —— 这两项只是补充信息。
  void _ensureProductDetail(
      ProductData data, String barcode, String? storeName, String key) {
    if (_detailInfo.containsKey(key) ||
        _detailLoading.contains(key) ||
        _detailTried.contains(key)) {
      return;
    }
    _detailTried.add(key);
    final store = _findConfig(storeName ?? '') ??
        widget.configs.where((c) => c.enabled).firstOrNull;
    if (store == null) return;
    _detailLoading.add(key);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final code = data.barcode.trim().isNotEmpty
            ? data.barcode.trim()
            : barcode.trim();
        final (err, product) = await widget.queryService.fetchProductForSync(
          store,
          code,
          productUid: data.uid?.toString(),
          productId: data.productId,
        );
        if (err != null || product == null) return;
        String pick(List<String> keys) {
          for (final k in keys) {
            final v = product[k];
            if (v != null && v.toString().trim().isNotEmpty) {
              return v.toString().trim();
            }
          }
          return '';
        }

        final info = (
          description: pick(['description', 'remarks', 'productDescription']),
          createDate: pick([
            'createdDatetime',
            'createDate',
            'createdDate',
            'createTime',
            'createdAt',
            'creationDate',
          ]),
        );
        if (!mounted) return;
        setState(() => _detailInfo[key] = info);
      } catch (_) {
      } finally {
        _detailLoading.remove(key);
      }
    });
  }

  /// 点商品描述：弹出「各门店商品描述」，逐个门店读一遍（列表接口里没有描述，
  /// 只能按门店分别拉商品详情）。只读，不改任何数据。
  Future<void> _openStoreDescriptions(ProductData data, String barcode) async {
    final r = _lastResult;
    if (r == null) return;
    final code =
        data.barcode.trim().isNotEmpty ? data.barcode.trim() : barcode.trim();
    // 顺序跟首页门店卡片一致：勾选的门店从左到右 → 左边那家排上面
    final entries = <({
      String storeKey,
      String storeName,
      StoreConfig cfg,
      String? productId
    })>[];
    const keyOrder = <String, int>{'store1': 0, 'store2': 1, 'store3': 2};
    final keys = r.stores.keys.toList()
      ..sort((a, b) => (keyOrder[a] ?? 99).compareTo(keyOrder[b] ?? 99));
    for (final k in keys) {
      final st = r.stores[k];
      final pd = st?.data;
      if (st == null || pd == null) continue; // 这次没查到数据的门店跳过
      final cfg = _findConfig(st.storeName);
      if (cfg == null) continue;
      entries.add((
        storeKey: k,
        storeName: st.storeName,
        cfg: cfg,
        productId: pd.productId,
      ));
    }
    if (entries.isEmpty) {
      _showBanner('没有可读取描述的门店', isError: true);
      return;
    }
    final key = _photoKey(data, barcode);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => _StoreDescriptionsDialog(
        queryService: widget.queryService,
        entries: entries,
        barcode: code,
        productUid: data.uid?.toString(),
        productName:
            (_productNameOverrides[_productKey(data)] ?? data.name).trim(),
        onReload: () {
          // 顺便让卡片里那条描述也重新读一次
          setState(() {
            _detailInfo.remove(key);
            _detailTried.remove(key);
          });
        },
      ),
    );
  }

  /// 在「固定宽 × 固定高」的小框里，挑一个尽量大的字号把整段文字放下。
  /// 关键是只缩字号、不缩整块：这样文字始终铺满右边那块宽度，右边不会留白。
  double _fitFontSize(String text, TextStyle style, double w, double h) {
    final base = style.fontSize ?? 11.0;
    if (w <= 0 || h <= 0) return base;
    var size = base;
    while (size > 5.0) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: style.copyWith(fontSize: size)),
        textDirection: TextDirection.ltr,
        maxLines: 60,
      )..layout(maxWidth: w);
      if (tp.height <= h) return size;
      size -= 0.25;
    }
    return 5.0;
  }

  /// 门店短标签：写进商品描述里，用来看出是哪家店改的。
  /// 取法（从短到长）：
  ///   1) 名字里 " - " 前面那段：`C2 - CHINA CASH AND CARRY 2店` → `C2`
  ///   2) 名字里的「数字+店」：`CHINA CASH AND CARRY 2店` → `2店`
  ///   3) 都没有就用名字本身（太长截断 6 字）
  String _storeShortLabel(String name) {
    final raw = name.trim();
    if (raw.isEmpty) return '';
    final dash = RegExp(r'\s*[-–—]\s*').firstMatch(raw);
    if (dash != null && dash.start > 0) {
      final head = raw.substring(0, dash.start).trim();
      if (head.isNotEmpty && head.length <= 8) return head;
    }
    final numStore = RegExp(r'(\d+)\s*店').firstMatch(raw);
    if (numStore != null) return '${numStore.group(1)}店';
    var label = raw;
    if (label.length > 6) label = label.substring(0, 6);
    return label;
  }

  /// 这家门店写进描述时用哪个标签。
  /// 如果短标签跟别的门店撞了（比如名字都带同样的前后缀），就退化成完整名字，
  /// 保证不同门店的标签一定不一样 —— 否则改一家会把另一家的记录顶掉。
  String _storeLabelForDesc(StoreConfig cfg) {
    final short = _storeShortLabel(cfg.name);
    if (short.isEmpty) return _storeShortLabel(cfg.storeId);
    final dup = widget.configs.any(
        (c) => c.storeKey != cfg.storeKey && _storeShortLabel(c.name) == short);
    if (!dup) return short;
    final full = cfg.name.trim();
    if (full.isNotEmpty) return full;
    return short;
  }

  /// 银豹「创建日期」原文可能是 "2016-09-13" 或 "2016-09-13 15:04:05"，
  /// 统一取成 yyyy-MM-dd；取不到日期就原样返回（最多 10 个字）
  String _fmtProductDate(String raw) {
    final s = raw.trim();
    final m = RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(s);
    if (m == null) return s.length > 10 ? s.substring(0, 10) : s;
    return '${m.group(1)}-${m.group(2)!.padLeft(2, '0')}-${m.group(3)!.padLeft(2, '0')}';
  }

  // ==================== 结果区 ====================

  Widget _buildResultSection(MultiStoreResult r) {
    // 找到第一个有数据的门店（用户已选择商品时优先显示所选商品）
    final firstData = _chosenProduct ??
        r.stores.values
            .where((s) => s.ok && s.data != null && s.data!.name.isNotEmpty)
            .firstOrNull
            ?.data;

    // 定位 firstData 属于哪家门店（查询结果只含勾选门店）：
    // 新照片以该店为源店上传一次，再官方同步到其它门店（含总部）
    String? firstStoreName;
    if (firstData != null) {
      for (final e in r.stores.entries) {
        final d = e.value.data;
        if (d == null) continue;
        final sameUid = d.uid != null &&
            firstData.uid != null &&
            d.uid.toString() == firstData.uid.toString();
        if (identical(d, firstData) || sameUid) {
          firstStoreName = e.value.storeName;
          break;
        }
      }
    }

    // 商品描述 / 创建日期：商品列表接口里没有，查到商品后补拉一次详情
    final detailKey = firstData == null ? '' : _photoKey(firstData, r.barcode);
    final detailInfo = detailKey.isEmpty ? null : _detailInfo[detailKey];
    final createDateText = firstData == null
        ? ''
        : (firstData.createDate.trim().isNotEmpty
            ? firstData.createDate.trim()
            : (detailInfo?.createDate ?? ''));
    if (firstData != null && detailKey.isNotEmpty) {
      _ensureProductDetail(firstData, r.barcode, firstStoreName, detailKey);
    }

    // 按 store1, store2, store3 固定顺序排列门店库存
    final sortedStoreKeys = ['store1', 'store2', 'store3']
        .where((k) => r.stores.containsKey(k))
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 商品信息
        // 全部门店都没有结果：顶部给醒目提示（区分搜不到 / 网络 / 登录）
        if (r.stores.values.every((s) => !s.ok || s.data?.name.isEmpty == true))
          _buildNoResultBanner(r),
        if (firstData != null)
          _buildProductInfo(firstData, r.barcode, firstStoreName),

        // 多条结果提示（用户尚未选择时）
        if (_chosenProduct == null &&
            firstData?.multipleMatches != null &&
            firstData!.multipleMatches! > 1)
          _buildMultipleHint(firstData.multipleMatches!),

        // 标题 + 方向提示同行
        const SizedBox(height: 12),
        Row(
          children: [
            const Text(
              '门店库存',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            // 商品创建日期：门店库存（2016-09-13）
            if (createDateText.isNotEmpty) ...[
              const SizedBox(width: 2),
              Text(
                '（${_fmtProductDate(createDateText)}）',
                style: const TextStyle(
                    fontSize: 12, color: AppConstants.textSecondary),
              ),
            ],
            const Spacer(),
            if (_transferQty != 0) ...[
              _hintDot(Colors.green),
              const SizedBox(width: 2),
              const Text('增加',
                  style: TextStyle(
                      fontSize: 10, color: AppConstants.textSecondary)),
              const SizedBox(width: 8),
              _hintDot(Colors.red),
              const SizedBox(width: 2),
              const Text('调出',
                  style: TextStyle(
                      fontSize: 10, color: AppConstants.textSecondary)),
              const SizedBox(width: 10),
            ],
            // 变动明细：从商品信息卡的单位行挪到这里
            if (firstData != null)
              SizedBox(
                width: 70,
                child: OutlinedButton(
                  onPressed: () => _openStockHistory(firstData, r.barcode),
                  child: const Text('变动明细', style: TextStyle(fontSize: 10)),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: Colors.white.withValues(alpha: 0.45),
                    foregroundColor: AppConstants.primaryColor,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 26),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.8)),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        // 卡片行（自适应宽度，填满屏幕）
        Row(
          children: _buildStoreCardsWithArrows(sortedStoreKeys, r),
        ),
        // 确认调货栏
        if (_transferQty != 0) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _cancelTransfer,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppConstants.textSecondary,
                    side: const BorderSide(color: AppConstants.textSecondary),
                    shape: RoundedRectangleBorder(
                        borderRadius:
                            BorderRadius.circular(AppConstants.radiusSm)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  child: const Text('取消'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: ElevatedButton(
                  onPressed: _confirmTransfer,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                        borderRadius:
                            BorderRadius.circular(AppConstants.radiusSm)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  child: _querying
                      ? const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white)),
                            SizedBox(width: 8),
                            Text('提交中…', style: TextStyle(fontSize: 13)),
                          ],
                        )
                      : Text('提交 ${_confirmBtnText()}',
                          style: const TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ),
        ],

        // 库存编辑按钮
        if (_editStockKey != null && _transferQty == 0) ...[
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
                child: _actionBtn(
                    '取消', Icons.cancel, Colors.grey, _cancelEditStock)),
            const SizedBox(width: 6),
            _editingStock
                ? Expanded(
                    child: SizedBox(
                      height: 36,
                      child: ElevatedButton(
                        onPressed: null,
                        style: ElevatedButton.styleFrom(
                            backgroundColor: AppConstants.primaryColor),
                        child: const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white)),
                            SizedBox(width: 8),
                            Text('提交中…',
                                style: TextStyle(
                                    fontSize: 13, color: Colors.white)),
                          ],
                        ),
                      ),
                    ),
                  )
                : Expanded(
                    child: _actionBtn('确认修改', Icons.check,
                        AppConstants.primaryColor, _confirmStockEdit)),
          ]),
        ],

        // 补货 + 打印按钮
        // 出售版在这里保留原控件源码，只屏蔽补货和打印入口。
        if (AppFeatures.enableRestock) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _actionBtn(
                    '顾客预订',
                    Icons.event_available,
                    const Color(0xFF00897B),
                    () => _handleRestock(r, booking: true),
                    enabled: !_dataBusy),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _actionBtn(
                    _restockBtnLabel(r, firstData),
                    Icons.add_shopping_cart,
                    AppConstants.primaryColor,
                    () => _handleRestock(r),
                    enabled: !_dataBusy),
              ),
            ],
          ),
        ],
        if (AppFeatures.enablePrinting) ...[
          const SizedBox(height: 6),
          Row(children: [
            if (_hasIp('p1'))
              Expanded(
                child: _actionBtn('大价签80', Icons.print, const Color(0xFFFF9800),
                    () => _enqueuePrint(r, 'p1')),
              ),
            if (_hasIp('p1') && _hasIp('p2')) const SizedBox(width: 6),
            if (_hasIp('p2'))
              Expanded(
                child: _actionBtn('中价签双列', Icons.print, const Color(0xFF00897B),
                    () => _enqueuePrint(r, 'p2')),
              ),
          ]),
          if (_hasIp('p3') || _hasIp('p4')) const SizedBox(height: 6),
          Row(children: [
            if (_hasIp('p3'))
              Expanded(
                child: _actionBtn('中价签单列', Icons.print, const Color(0xFF00897B),
                    () => _enqueuePrint(r, 'p3')),
              ),
            if (_hasIp('p3') && _hasIp('p4')) const SizedBox(width: 6),
            if (_hasIp('p4'))
              Expanded(
                child: _actionBtn('小价签', Icons.print, Colors.grey,
                    () => _enqueuePrint(r, 'p4')),
              ),
          ]),
        ],
        // 调试面板
        if (firstData?.rawKeys != null) _buildDebugPanel(firstData!),

        // 全部未找到提示

        const SizedBox(height: 16),
      ],
    );
  }

  /// 生成一维码 PNG（对应商品条码，便于电脑扫码枪直接扫描）
  Uint8List? _barcodePng(String code) {
    if (code.isEmpty) return null;
    final cached = _barcodeCache[code];
    if (cached != null) return cached;
    try {
      const maxW = 180;
      const targetH = 20;
      const quietPx = 10; // 左右白色安静区，便于扫码枪/识别引擎定位
      final bc = Barcode.code128();
      // 先用大宽度获取模块布局，再按整数 module 像素重绘，保证条宽比例正确
      final recipe = bc.make(code, width: 1000.0, height: 100.0).toList();
      double minBarW = double.infinity;
      double maxRight = 0;
      for (final el in recipe) {
        if (el is BarcodeBar && el.black) {
          if (el.width < minBarW) minBarW = el.width;
          if (el.left + el.width > maxRight) maxRight = el.left + el.width;
        }
      }
      if (minBarW <= 0 || maxRight <= 0) return null;
      final modules = (maxRight / minBarW).round();
      var modulePx = (maxW / modules).floor();
      if (modulePx < 1) modulePx = 1;
      if (modulePx > 3) modulePx = 3;
      final imgW = modules * modulePx + quietPx * 2;
      final scale = modulePx / minBarW;
      final image = img.Image(imgW, targetH);
      img.fill(image, 0xFFFFFFFF);
      for (final el in recipe) {
        // 只画黑色条；fillRect 的 x2 为闭区间，需减 1 避免条宽多画
        if (el is BarcodeBar && el.black) {
          final x = (el.left * scale).round() + quietPx;
          final bw = (el.width * scale).round();
          if (bw > 0) {
            img.fillRect(image, x, 0, x + bw - 1, targetH, 0xFF000000);
          }
        }
      }
      final png = Uint8List.fromList(img.encodePng(image));
      _barcodeCache[code] = png;
      return png;
    } catch (_) {
      return null;
    }
  }

  Widget _buildProductInfo(
      ProductData data, String barcode, String? sourceStoreName) {
    final barcodePng =
        _barcodePng(data.barcode.isNotEmpty ? data.barcode : barcode);
    // 商品描述（详情接口补拉来的；列表接口没有）
    final desc =
        QueryService.sortDescriptionByTime(
            (_detailInfo[_photoKey(data, barcode)]?.description ?? '').trim());
    // 右边描述框的高度 = 左边三行（一维码 30 / 供货商 22 / 单位 22）之和。
    // 写死高度，描述有几条记录都不会把框撑高，永远跟「单位」行齐平。
    final double descBoxH = (barcodePng != null ? 30.0 : 0.0) +
        (data.supplier.isNotEmpty ? 22.0 : 0.0) +
        22.0;
    return _GlassCard(
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 商品名称
                      _buildProductName(
                          _productNameOverrides[_productKey(data)] ?? data.name,
                          data),
                      const SizedBox(height: 6),
                      // 信息行
                      _buildInfoRow(
                        Icons.view_week,
                        '条码',
                        data.barcode.isNotEmpty ? data.barcode : barcode,
                        onTap: () => _copyText(
                            data.barcode.isNotEmpty ? data.barcode : barcode),
                        trailing:
                            AdvancedSettingsService.instance.allowExtBarcode
                                ? GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => _showExtBarcodeEditor(data),
                                    child: const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: Icon(Icons.add_circle_outline,
                                          size: 16,
                                          color: AppConstants.primaryColor),
                                    ),
                                  )
                                : null,
                        valueBadge: _extBarcodeBadge(data, barcode),
                        redTail: 5,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                _buildProductImageBox(data, barcode, sourceStoreName),
              ],
            ),
            // 图片框下面这块：左边「一维码 + 供货商 + 单位」，右边的空位放商品描述
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 一维码（条形码图片）位于图片框下方左侧。
                      // 高度写死 24：左边三行高度固定了，右边描述框才能跟「单位」行齐平
                      if (barcodePng != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: SizedBox(
                            height: 24,
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Image.memory(
                                  barcodePng,
                                  gaplessPlayback: true,
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (data.supplier.isNotEmpty)
                        InkWell(
                          onTap: AdvancedSettingsService.instance.allowSupplier
                              ? () => _showSupplierPicker(data,
                                  _supplierOverrides[barcode] ?? data.supplier)
                              : null,
                          borderRadius: BorderRadius.circular(4),
                          child: Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Row(
                              children: [
                                const Icon(Icons.business,
                                    size: 14, color: Color(0xFF28a745)),
                                const SizedBox(width: 6),
                                const Text('供货商：',
                                    style: TextStyle(
                                        fontSize: 13,
                                        color: AppConstants.textSecondary)),
                                Expanded(
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        // 名称过长时自动缩小字体保持单行完整显示（与商品名称一致）
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.centerLeft,
                                          child: Text(
                                            _supplierOverrides[barcode] ??
                                                data.supplier,
                                            style: const TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.bold,
                                                color: Color(0xFF28a745)),
                                          ),
                                        ),
                                      ),
                                      // 铅笔紧跟在供货商名字后面（以前顶在最右边，占掉了右侧空间）
                                      if (AdvancedSettingsService
                                          .instance.allowSupplier) ...[
                                        const SizedBox(width: 4),
                                        const Icon(Icons.edit,
                                            size: 13, color: Color(0xFF28a745)),
                                      ],
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      // 分类行（原「单位」位置）：点一下可换分类
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Row(
                          children: [
                            const Icon(Icons.category,
                                size: 14, color: AppConstants.textSecondary),
                            const SizedBox(width: 6),
                            const Text('分类：',
                                style: TextStyle(
                                    fontSize: 13,
                                    color: AppConstants.textSecondary)),
                            Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: AdvancedSettingsService
                                        .instance.allowCategory
                                    ? () => _showCategoryEditor(data)
                                    : null,
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        _categoryText(data),
                                        style: const TextStyle(fontSize: 13),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    if (AdvancedSettingsService
                                        .instance.allowCategory) ...[
                                      const SizedBox(width: 4),
                                      const Icon(Icons.edit,
                                          size: 12,
                                          color: AppConstants.primaryColor),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                // 商品描述：就放在「一维码/供货商/单位」右边那块空位里
                // （最多 3 行，超出省略；点一下看全文，可复制）
                if (desc.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  // 高度固定，跟左边三行（一维码/供货商/单位）齐平就好；
                  // 整段描述按比例缩小塞进去，有几条记录都能看到
                  SizedBox(
                    width: 150,
                    height: descBoxH,
                    child: InkWell(
                      onTap: () => _openStoreDescriptions(data, barcode),
                      borderRadius: BorderRadius.circular(6),
                      child: Container(
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(
                          color: AppConstants.bgColor,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: AppConstants.dividerColor),
                        ),
                        // 文字铺满这块宽度，装不下就自动缩小字号（只缩字、不缩整块，
                        // 所以右边不会留白，也不会因为整块缩放而提前折行）
                        child: LayoutBuilder(
                          builder: (c, cons) {
                            const base = TextStyle(fontSize: 10.5, height: 1.2);
                            final fs = _fitFontSize(
                                desc, base, cons.maxWidth, cons.maxHeight);
                            return ClipRect(
                              child: Text(
                                desc,
                                style: base.copyWith(fontSize: fs),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            // 进价 + 售价同行
            if (data.buyPrice != null || data.sellPrice != null)
              _buildPriceRow(data),
          ],
        ),
      ),
    );
  }

  /// 图片相关一律按「商品的完整条码」存取：
  /// 用户可能按名称搜索、或只输了条码前几位，不能直接用搜索框里的内容当键。
  String _photoKey(ProductData data, String fallbackBarcode) {
    final code = data.barcode.trim();
    return code.isNotEmpty ? code : fallbackBarcode.trim();
  }

  Widget _buildProductImageBox(
      ProductData data, String barcode, String? sourceStoreName) {
    final key = _photoKey(data, barcode);
    final overrideUrl = _productImageOverrides[key];
    final imageUrl = overrideUrl ?? data.imageUrl;
    final localBytes = _localPhotoBytes[key];
    final hasLocal = localBytes != null && localBytes.isNotEmpty;
    final hasImage = hasLocal ||
        (imageUrl != null &&
            imageUrl.isNotEmpty &&
            !imageUrl.contains('default_200x200'));
    return GestureDetector(
      onTap: () {
        HapticFeedback.mediumImpact();
        if (hasImage) {
          _showProductImagePreview(data, barcode, sourceStoreName);
        } else {
          _addProductImage(data, barcode, sourceStoreName);
        }
      },
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 70,
            height: 70,
            decoration: BoxDecoration(
              color: AppConstants.bgColor,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: AppConstants.dividerColor),
            ),
            child: _uploadingProductImage
                ? const Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : _photoQueuedMark && !hasImage
                    // 照片已提交后台队列但还没传完：框内转圈提示，直观知道在排队上传
                    ? const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            SizedBox(height: 3),
                            Text(
                              '上传中',
                              style: TextStyle(
                                  fontSize: 9,
                                  color: AppConstants.textSecondary),
                            ),
                          ],
                        ),
                      )
                    : hasLocal
                        ? Image.memory(
                            localBytes,
                            width: 70,
                            height: 70,
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            cacheWidth: 140,
                            cacheHeight: 140,
                          )
                        : hasImage
                            ? _CachedImage(
                                url: imageUrl!,
                                width: 70,
                                height: 70,
                                decodeWidth: 140,
                                decodeHeight: 140,
                              )
                            : Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  const Icon(Icons.camera_alt,
                                      size: 24,
                                      color: AppConstants.textSecondary),
                                  const SizedBox(height: 2),
                                  const Text(
                                    '添加图片',
                                    style: TextStyle(
                                        fontSize: 9,
                                        color: AppConstants.textSecondary),
                                  ),
                                ],
                              ),
          ),
          // 有图但还有队列任务在跑（换图/自动同步）时，角标提示仍在处理
          if (_photoQueuedMark && hasImage)
            Positioned(
              top: -3,
              right: -3,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E88E5),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.white, width: 1),
                ),
                child: const Text(
                  '队列中',
                  style: TextStyle(
                      fontSize: 8,
                      color: Colors.white,
                      height: 1.2,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 无图时点击：拍照/导入图片 → CropPage 手动裁剪成正方形 → 后台队列提交（全门店）
  Future<void> _addProductImage(
      ProductData data, String barcode, String? sourceStoreName) async {
    // 用户可能是按商品名称、或者只输了条码前几位搜到的：
    // 加照片、排队、写记录一律用「商品的完整条码」，不用搜索框里输入的内容。
    final code = data.barcode.trim().isNotEmpty ? data.barcode.trim() : barcode;
    // 选择图片来源
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text('拍照'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册导入'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;

    // 参照补货逻辑：选图后进入裁剪页，手动拖动正方形选框
    final picker = ImagePicker();
    final picked =
        await picker.pickImage(source: source, maxWidth: 1200, maxHeight: 1200);
    if (picked == null || !mounted) return;
    final croppedPath = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => CropPage(imagePath: picked.path)),
    );
    if (croppedPath == null || !mounted) return;

    // 空白照片（镜头被挡/选到空图/裁剪框只框到纯色）直接拦下：
    // 提交它会把银豹里原本正常的商品照片覆盖成空白
    try {
      final probe = await File(croppedPath).readAsBytes();
      // 裁剪页已经在编码用的后台 isolate 里对像素做过空白检查，
      // 这里不要再整张解码（主线程解码 800x800 JPEG 会卡一下），
      // 只做一次很轻的文件头检查，防止拿到网页/错误页。
      if (!ImageQuality.looksLikeImage(probe)) {
        if (mounted) {
          _showCopyableError('照片文件无效，已停止上传',
              ImageQuality.unreadableReason(probe, label: '这张照片'));
        }
        return;
      }
    } catch (_) {}

    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再上传图片', isError: true);
      return;
    }

    setState(() => _uploadingProductImage = true);
    try {
      final stores = PhotoQueueService.photoTargetStores(widget.configs);
      if (stores.isEmpty) {
        _showBanner('没有可同步的有效门店，请先完成门店登录', isError: true);
        return;
      }
      // 源店 = 数据所在门店（勾选门店）；取不到时退回勾选门店里第一家
      StoreConfig? srcConfig;
      if (sourceStoreName != null) {
        srcConfig = _findConfig(sourceStoreName);
      }
      if (srcConfig == null) {
        for (final c in widget.configs) {
          if (c.enabled && (c.storeId.isNotEmpty || c.isValid)) {
            srcConfig = c;
            break;
          }
        }
      }
      final raw = await File(croppedPath).readAsBytes();
      final job = await PhotoQueueService.instance.enqueue(
        type: PhotoJobType.add,
        barcode: code,
        productName: data.name,
        productUid: data.uid?.toString(),
        sourceStore: srcConfig,
        imageBytes: raw,
        opName: opName,
        writeDesc: true,
        stores: stores,
      );
      _queueWatchBarcode = code;
      _queueWatchUid = data.uid?.toString();
      if (mounted) setState(() => _photoQueuedMark = true);
      if (!mounted) return;
      _showBanner('照片已加入队列，自动同步 ${job.stores.length} 个门店');
      unawaited(_refreshLocalPhoto(code, data.uid?.toString()));
    } on PhotoBlankException catch (e) {
      if (mounted) _showCopyableError('照片是空白的，已停止上传', e.detail);
    } catch (e) {
      if (mounted) _showBanner('照片入队失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _uploadingProductImage = false);
    }
  }

  /// 删除照片：确认后删除所有选中门店的商品图片并清空卡片显示。
  Future<void> _deleteProductImage(ProductData data, String barcode,
      String? sourceStoreName) async {
    final code = data.barcode.trim().isNotEmpty ? data.barcode.trim() : barcode;
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再删除图片', isError: true);
      return;
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除照片'),
        content: const Text('确定删除这个商品在所有门店的照片吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // 取消该商品尚未完成的照片队列任务，避免删除后又被自动上传回来
    try {
      final jobs = await PhotoQueueService.instance.pendingJobs();
      for (final j in jobs) {
        if (j.barcode.trim() == code) {
          await PhotoQueueService.instance.deleteJob(j.id);
        }
      }
    } catch (_) {}
    final stores = PhotoQueueService.photoTargetStores(widget.configs);
    if (stores.isEmpty) {
      _showBanner('没有可同步的有效门店，请先完成门店登录', isError: true);
      return;
    }
    StoreConfig? srcConfig;
    if (sourceStoreName != null) {
      srcConfig = _findConfig(sourceStoreName);
    }
    if (srcConfig == null) {
      for (final c in widget.configs) {
        if (c.enabled && (c.storeId.isNotEmpty || c.isValid)) {
          srcConfig = c;
          break;
        }
      }
    }
    if (srcConfig == null) {
      _showBanner('找不到照片所在门店', isError: true);
      return;
    }
    setState(() => _uploadingProductImage = true);
    try {
      final (err, results) = await widget.queryService.deleteProductImages(
        seed: srcConfig,
        targets: stores,
        barcode: code,
        productUid: data.uid?.toString(),
        productId: data.productId,
      );
      if (!mounted) return;
      if (err != null) {
        _showCopyableError('删除照片失败', err);
        return;
      }
      final key = _photoKey(data, barcode);
      setState(() {
        _productImageOverrides[key] = '';
        _localPhotoBytes.remove(key);
      });
      final failStores = results
          .where((r) => r.$2 != null)
          .map((r) => r.$1.name)
          .toList();
      _showBanner(
          failStores.isEmpty
              ? '照片已删除'
              : '照片已删除，但部分门店同步失败：${failStores.join('、')}',
          isError: failStores.isNotEmpty);
    } catch (e) {
      if (mounted) _showCopyableError('删除照片失败', '$e');
    } finally {
      if (mounted) setState(() => _uploadingProductImage = false);
    }
  }

  /// 打开库存变动明细页（按勾选门店查询银豹变动记录）
  void _openStockHistory(ProductData data, String barcode) {
    HapticFeedback.mediumImpact();
    final enabledConfigs = widget.configs.where((c) => c.enabled).toList();
    if (enabledConfigs.isEmpty) {
      _showBanner('未勾选任何搜索门店', isError: true);
      return;
    }
    final realBarcode = data.barcode.isNotEmpty ? data.barcode : barcode;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => StockHistoryPage(
          configs: enabledConfigs,
          queryService: widget.queryService,
          barcode: realBarcode,
          productName: _productNameOverrides[_productKey(data)] ?? data.name,
        ),
      ),
    );
  }

  void _showProductImagePreview(
      ProductData data, String barcode, String? sourceStoreName) {
    /// 长按放大图：保存到系统相册
    Future<bool> _savePreviewImage(
        BuildContext ctx, Uint8List? localBytes, String? url) async {
      try {
        final bytes = (localBytes != null && localBytes.isNotEmpty)
            ? localBytes
            : (url == null ? null : await ProductImageCache.loadBytes(url));
        if (bytes == null || bytes.isEmpty) {
          if (ctx.mounted) _showBanner('图片还没加载好，请稍后再试', isError: true);
          return false;
        }
        await Gal.putImageBytes(bytes,
            name: 'product_${DateTime.now().millisecondsSinceEpoch}');
        return true;
      } catch (e) {
        if (ctx.mounted) _showCopyableError('保存图片失败', '$e');
        return false;
      }
    }

    final key = _photoKey(data, barcode);
    final url = _productImageOverrides[key] ?? data.imageUrl ?? '';
    final localBytes = _localPhotoBytes[key];
    final hasLocal = localBytes != null && localBytes.isNotEmpty;
    if (url.isEmpty && !hasLocal) return;
    // 预览加载原图（去掉 _200x200 缩略图后缀），走缓存优先组件
    final full = url.startsWith('http') ? url : 'https://img.pospal.cn$url';
    final original = full.replaceAll('_200x200', '');
    // 「更换照片」按钮一开始就是缩小状态（只留小相机图标），不挡照片；
    // 想换图点一下小图标展开，3 秒后自动收回去
    Timer? hideTimer;
    var showChangeBtn = false;
    Timer? saveMsgTimer;
    var savingImage = false;
    var saveMsg = '';
    final dialog = showDialog(
      context: context,
      // 背景压得很透：放大看图时，下面的商品名称/条码/价格仍然看得清
      barrierColor: Colors.black.withValues(alpha: 0.18),
      builder: (ctx) {
        final mq = MediaQuery.of(ctx);
        // 图片整体下移：上方留出商品信息卡的位置，不遮住名称/条码/价格
        final topGap = mq.padding.top + mq.size.height * 0.30;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            void startHideCountdown() {
              hideTimer?.cancel();
              hideTimer = Timer(const Duration(seconds: 3), () {
                if (!ctx.mounted) return;
                setDialogState(() => showChangeBtn = false);
              });
            }

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.pop(ctx),
              child: SizedBox.expand(
                child: Stack(
                  children: [
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: Padding(
                        padding: EdgeInsets.only(top: topGap, bottom: 8),
                        child: GestureDetector(
                          // 长按保存到相册
                          onLongPress: () => _savePreviewImage(
                            ctx,
                            hasLocal ? localBytes : null,
                            hasLocal ? null : original,
                          ),
                          child: InteractiveViewer(
                            maxScale: 5,
                            child: hasLocal
                                ? Image.memory(
                                    localBytes,
                                    fit: BoxFit.contain,
                                    gaplessPlayback: true,
                                  )
                                : _CachedImage(
                                    url: original,
                                    fit: BoxFit.contain,
                                    radius: 0,
                                    placeholder: const Icon(Icons.broken_image,
                                        size: 64, color: Colors.white70),
                                  ),
                          ),
                        ),
                      ),
                    ),
                    // 放大界面内选择是否更换照片（默认收起，点小图标才展开）
                    // 删除照片：圆形按钮，放在保存按钮上面
                    Positioned(
                      right: 16,
                      bottom: 148,
                      child: Tooltip(
                        message: '删除照片',
                        child: Material(
                          color: Colors.white.withValues(alpha: 0.45),
                          shape: const CircleBorder(),
                          elevation: 0,
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () {
                              Navigator.pop(ctx);
                              _deleteProductImage(
                                  data, barcode, sourceStoreName);
                            },
                            child: const SizedBox(
                              width: 36,
                              height: 36,
                              child: Icon(Icons.delete_outline,
                                  color: Colors.black87, size: 18),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // 保存图片：和相机按钮一样大小的圆形，放在它上面
                    Positioned(
                      right: 16,
                      bottom: 88,
                      child: Tooltip(
                        message: '保存图片到相册',
                        child: Material(
                          color: Colors.white.withValues(alpha: 0.45),
                          shape: const CircleBorder(),
                          elevation: 0,
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: savingImage
                                ? null
                                : () async {
                                    setDialogState(() {
                                      savingImage = true;
                                      saveMsg = '';
                                    });
                                    final ok = await _savePreviewImage(
                                      ctx,
                                      hasLocal ? localBytes : null,
                                      hasLocal ? null : original,
                                    );
                                    if (!ctx.mounted) return;
                                    setDialogState(() {
                                      savingImage = false;
                                      saveMsg = ok ? '已保存到相册' : '保存失败';
                                    });
                                    saveMsgTimer?.cancel();
                                    saveMsgTimer =
                                        Timer(const Duration(seconds: 2), () {
                                      if (ctx.mounted) {
                                        setDialogState(() => saveMsg = '');
                                      }
                                    });
                                  },
                            child: SizedBox(
                              width: 36,
                              height: 36,
                              child: Center(
                                child: savingImage
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.black87),
                                      )
                                    : const Icon(Icons.save,
                                        color: Colors.black87, size: 18),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // 保存反馈：正在保存 / 已保存 / 保存失败
                    if (savingImage || saveMsg.isNotEmpty)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 130,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.7),
                              borderRadius: BorderRadius.circular(18),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (savingImage) ...[
                                  const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: Colors.white),
                                  ),
                                  const SizedBox(width: 8),
                                ],
                                Text(
                                  savingImage ? '正在保存…' : saveMsg,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      right: 16,
                      bottom: 28,
                      child: AnimatedOpacity(
                        opacity: showChangeBtn ? 1 : 0,
                        duration: const Duration(milliseconds: 250),
                        child: IgnorePointer(
                          ignoring: !showChangeBtn,
                          child: FloatingActionButton.extended(
                            heroTag: 'change_product_image',
                            backgroundColor:
                                Colors.white.withValues(alpha: 0.92),
                            foregroundColor: Colors.black87,
                            icon: const Icon(Icons.camera_alt),
                            label: const Text('更换照片'),
                            onPressed: () {
                              hideTimer?.cancel();
                              Navigator.pop(ctx);
                              _addProductImage(data, barcode, sourceStoreName);
                            },
                          ),
                        ),
                      ),
                    ),
                    // 默认显示的小相机图标，点一下展开「更换照片」
                    if (!showChangeBtn)
                      Positioned(
                        right: 16,
                        bottom: 28,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () {
                            setDialogState(() => showChangeBtn = true);
                            startHideCountdown();
                          },
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.45),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.camera_alt,
                                size: 16, color: Colors.black54),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    dialog.whenComplete(() => hideTimer?.cancel());
  }

  final Map<String, String> _transCache = {};
  final Set<String> _transInflight = {};
  DateTime? _googleTransBlockedUntil;
  static const String _transPrefsKey = 'product_name_trans_cache_v1';
  bool _transLoaded = false;

  /// 复制文本到剪贴板并提示
  void _copyText(String text) {
    Clipboard.setData(ClipboardData(text: text));
    _showBanner('已复制：$text');
  }

  /// 商品身份键：优先用商品唯一ID，避免同一条码多个商品互相覆盖
  String _productKey(ProductData d) {
    final uid = d.uid?.toString() ?? '';
    if (uid.isNotEmpty) return 'uid:$uid';
    return 'bc:${d.barcode}';
  }

  Widget _buildProductName(String name, ProductData data) {
    if (name.isEmpty) {
      return const Text('(未命名商品)',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold));
    }

    // 商品名称完整显示（# 属于名称本身，不能按 # 拆分）
    final productName = name.trim();

    // 触发翻译（仅英文名）
    final needTrans = _needsTranslation(productName);
    if (needTrans &&
        !_transCache.containsKey(productName) &&
        !_transInflight.contains(productName)) {
      _translate(productName);
    }

    final canEditName = AdvancedSettingsService.instance.allowProductName;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        GestureDetector(
          // 单击复制，双击编辑商品名称并同步全部门店（关掉后不显示笔图标）
          onTap: () => _copyText(name),
          onDoubleTap: canEditName ? () => _showProductNameEditor(data) : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Flexible(
                // 名称过长时自动缩小字体保持单行完整显示，不截断
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    productName.isNotEmpty ? productName : '(未命名商品)',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              if (canEditName) ...[
                const SizedBox(width: 6),
                const Icon(Icons.edit_outlined,
                    size: 14, color: AppConstants.textSecondary),
              ],
            ],
          ),
        ),
        // 翻译结果
        if (needTrans && _transCache.containsKey(productName))
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                _transCache[productName]!,
                style: const TextStyle(
                    fontSize: 13,
                    color: Color(0xFFE65100),
                    fontWeight: FontWeight.w500),
              ),
            ),
          ),
      ],
    );
  }

  bool _needsTranslation(String text) {
    if (text.isEmpty) return false;
    // 包含中文字符的不需要翻译
    if (RegExp(r'[一-鿿]').hasMatch(text)) return false;
    // 只有数字/符号的不翻译
    if (!RegExp(r'[A-Za-z]{3,}').hasMatch(text)) return false;
    return true;
  }

  /// 为操作记录异步补全商品中文翻译名称（失败不阻断记录展示）
  Future<void> _fillLogTranslation(String entryId, String productName) async {
    var t = _transCache[productName];
    if ((t == null || t.isEmpty) && _needsTranslation(productName)) {
      t = await _translate(productName);
    }
    if (t != null &&
        t.isNotEmpty &&
        t.toLowerCase() != productName.toLowerCase()) {
      await OperationLogService.update(entryId, transName: t);
    }
  }

  Future<void> _loadTransCache() async {
    if (_transLoaded) return;
    _transLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_transPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw);
      if (map is Map) {
        for (final e in map.entries) {
          final k = e.key.toString();
          final v = e.value.toString();
          if (k.isNotEmpty && v.isNotEmpty) _transCache[k] = v;
        }
      }
      if (mounted) setState(() {});
    } catch (_) {}
  }

  Future<void> _saveTransCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_transCache.length > 200) {
        final keys = _transCache.keys.toList();
        for (final k in keys.take(_transCache.length - 200)) {
          _transCache.remove(k);
        }
      }
      await prefs.setString(_transPrefsKey, jsonEncode(_transCache));
    } catch (_) {}
  }

  Future<String?> _translate(String text) async {
    final cached = _transCache[text];
    if (cached != null && cached.isNotEmpty) return cached;
    if (!_transInflight.add(text)) return null;
    try {
      final httpClient = HttpClient();
      httpClient.connectionTimeout = const Duration(seconds: 5);
      String? result = await _tryGoogleTranslate(httpClient, text);

      // 翻不出来 → 去掉#货号和数字，只留英文再试
      if (result == null ||
          result.isEmpty ||
          result.toLowerCase() == text.toLowerCase()) {
        String clean = text
            .replaceAll(RegExp(r'\S*#\S*'), ' ')
            .replaceAll(RegExp(r'\b\d+\b'), ' ')
            .replaceAll(RegExp(r'[^a-zA-Z\s]'), ' ')
            .trim();
        if (clean.length > 2 &&
            !clean.toLowerCase().contains(text.toLowerCase())) {
          result = await _tryGoogleTranslate(httpClient, clean);
        }
      }
      // Google 限流/失败时用 MyMemory 兜底
      if (result == null ||
          result.isEmpty ||
          result.toLowerCase() == text.toLowerCase()) {
        result = await _tryMyMemoryTranslate(httpClient, text);
      }

      httpClient.close();

      if (result != null &&
          result.isNotEmpty &&
          result.toLowerCase() != text.toLowerCase()) {
        _transCache[text] = result;
        unawaited(_saveTransCache());
        if (mounted) setState(() {});
        return result;
      }
    } catch (_) {
    } finally {
      _transInflight.remove(text);
    }
    return null;
  }

  Future<String?> _tryGoogleTranslate(
      HttpClient httpClient, String text) async {
    if (_googleTransBlockedUntil != null &&
        DateTime.now().isBefore(_googleTransBlockedUntil!)) {
      return null;
    }
    try {
      final url =
          'https://translate.googleapis.com/translate_a/single?client=gtx&sl=en&tl=zh-CN&dt=t&q=${Uri.encodeComponent(text)}';
      final req = await httpClient.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final body = await resp.transform(utf8.decoder).join();
        final json = jsonDecode(body) as List<dynamic>;
        if (json.isNotEmpty &&
            json[0] is List &&
            (json[0] as List).isNotEmpty) {
          final first = (json[0] as List)[0];
          if (first is List && first.isNotEmpty) {
            return first[0].toString();
          }
        }
      } else if (resp.statusCode == 429 || resp.statusCode >= 500) {
        _googleTransBlockedUntil =
            DateTime.now().add(const Duration(minutes: 10));
      }
    } catch (_) {}
    return null;
  }

  Future<String?> _tryMyMemoryTranslate(
      HttpClient httpClient, String text) async {
    try {
      final url =
          'https://api.mymemory.translated.net/get?q=${Uri.encodeComponent(text)}&langpair=en|zh-CN';
      final req = await httpClient.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final data = json['responseData'];
      if (data is Map) {
        final t = (data['translatedText'] ?? '').toString().trim();
        if (t.isNotEmpty &&
            !t.toUpperCase().contains('MYMEMORY WARNING') &&
            t.toLowerCase() != text.toLowerCase()) {
          return t;
        }
      }
    } catch (_) {}
    return null;
  }

  Widget _buildInfoRow(IconData icon, String label, String value,
      {VoidCallback? onTap, Widget? trailing, Widget? valueBadge, int redTail = 0}) {
    final row = Row(
      children: [
        Icon(icon, size: 14, color: AppConstants.textSecondary),
        const SizedBox(width: 6),
        Text(
          '$label：',
          style: const TextStyle(
            fontSize: 13,
            color: AppConstants.textSecondary,
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: (redTail > 0 && value.length > redTail)
                    ? Text.rich(
                        TextSpan(
                          style: const TextStyle(fontSize: 13),
                          children: [
                            TextSpan(
                                text: value.substring(0, value.length - redTail)),
                            TextSpan(
                              text: value.substring(value.length - redTail),
                              style: const TextStyle(
                                color: Colors.red,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      )
                    : Text(
                        value,
                        style: const TextStyle(fontSize: 13),
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              // 值后面的小徽标（如条码后面的扩展条码个数）
              if (valueBadge != null) ...[
                const SizedBox(width: 6),
                valueBadge,
              ],
            ],
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        // 尾部按钮（如条码旁的「+」）用叠加方式放右边，不参与行高计算：
        // 否则会把条码行往下挤，名称/翻译/条码三行就超出右边图片框的高度了
        child: trailing == null
            ? row
            : Stack(
                clipBehavior: Clip.none,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 22),
                    child: row,
                  ),
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    child: Center(child: trailing),
                  ),
                ],
              ),
      ),
    );
  }

  /// 进价 + 售价同行（双击金额可修改并同步到银豹；单击不触发，避免误触）
  Widget _buildPriceRow(ProductData data) {
    final key = _productKey(data);
    final buyPrice = _buyPriceOverrides[key] ?? data.buyPrice;
    final sellPrice = _sellPriceOverrides[key] ?? data.sellPrice;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          if (buyPrice != null && AdvancedSettingsService.instance.allowBuyPrice) ...[
            GestureDetector(
              onDoubleTap: AdvancedSettingsService.instance.allowPrice
                  ? () => _showPriceEditor(data, isBuy: true)
                  : null,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.shopping_cart,
                      size: 14, color: AppConstants.textSecondary),
                  const SizedBox(width: 4),
                  const Text('进价：',
                      style: TextStyle(
                          fontSize: 12, color: AppConstants.textSecondary)),
                  Text(
                    'R${_numberToChinese(buyPrice)}',
                    style:
                        const TextStyle(fontSize: 12, color: Color(0xFF8B4513)),
                  ),
                  if (AdvancedSettingsService.instance.allowPrice) ...[
                    const SizedBox(width: 3),
                    const Icon(Icons.edit, size: 12, color: Color(0xFF8B4513)),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
          ],
          if (sellPrice != null)
            GestureDetector(
              onDoubleTap: AdvancedSettingsService.instance.allowPrice
                  ? () => _showPriceEditor(data, isBuy: false)
                  : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.monetization_on,
                        size: 14, color: Colors.red),
                    const SizedBox(width: 4),
                    const Text('售价：',
                        style: TextStyle(
                            fontSize: 12, color: AppConstants.textSecondary)),
                    Text(
                      'R${sellPrice.toStringAsFixed(2)}',
                      style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: Colors.red),
                    ),
                    if (AdvancedSettingsService.instance.allowPrice) ...[
                      const SizedBox(width: 4),
                      const Icon(Icons.edit, size: 12, color: Colors.red),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMultipleHint(int count) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Card(
        color: AppConstants.warningColor.withValues(alpha: 0.16),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              const Icon(Icons.warning_amber,
                  color: Color(0xFF8A5300), size: 18),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '查询到 $count 条匹配结果，当前显示第一条',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF7A4E00),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 当前要展示的商品：用户选择优先，否则取第一个有数据的门店
  ProductData? _currentProductData(MultiStoreResult r) {
    if (_chosenProduct != null) return _chosenProduct;
    return r.stores.values
        .where((s) => s.ok && s.data != null)
        .firstOrNull
        ?.data;
  }

  /// 操作记录要用「商品的完整条码」。
  /// 用户可能输入的是商品名称，或者只输了条码的前几位（甚至多输了空格），
  /// 记录里不能照抄搜索框内容——以银豹返回的商品条码为准，取不到才退回搜索词。
  /// 取不到商品时也顺手去掉搜索词里多余的空格，避免记录成「123 456」。
  String _fullBarcodeFor(ProductData? prod, MultiStoreResult r) {
    final fromProduct = (prod?.barcode ?? '').trim();
    if (fromProduct.isNotEmpty) return fromProduct;
    return r.barcode.replaceAll(RegExp(r'\s+'), '');
  }

  /// 搜索结果存在多个匹配商品时，弹窗让用户选择要查看的商品
  Future<void> _maybeShowCandidatePicker() async {
    final r = _lastResult;
    if (r == null) return;

    final storeNames = <String, String>{
      for (final e in r.stores.entries) e.key: e.value.storeName,
    };
    // 按 条码+名称 去重，收集所有门店返回的候选商品，并记录每个门店各自的库存，
    // 避免并发查询返回顺序不固定导致库存互相覆盖
    final unique = <String, _CandidateChoice>{};
    // 固定按首页门店顺序（store1/store2…），不跟并发返回先后走
    final orderedStores = r.stores.entries.toList()
      ..sort((a, b) => _storeKeyOrder(a.key).compareTo(_storeKeyOrder(b.key)));
    for (final e in orderedStores) {
      final s = e.value;
      if (!s.ok || s.data == null) continue;
      final cs = s.data!.candidates ?? <ProductData>[s.data!];
      for (final p in cs) {
        final key = '${p.barcode}\u0000${p.name}';
        final existing = unique[key];
        if (existing == null) {
          unique[key] = _CandidateChoice(
            product: p,
            storeStocks: {e.key: p.stock},
            storeNamesOfMatch: {e.key: s.storeName},
          );
        } else {
          // 同一个商品在各门店的库存分别记录，弹窗里按门店标注
          existing.storeStocks[e.key] = p.stock;
          existing.storeNamesOfMatch[e.key] = s.storeName;
        }
      }
    }
    if (unique.length < 2) return;

    final entries = unique.values.toList();
    final picked = await showDialog<_CandidateChoice>(
      context: context,
      builder: (ctx) => _CandidatePickerDialog(
        title: '找到 ${entries.length} 个匹配商品',
        entries: entries,
        storeNames: storeNames,
      ),
    );
    if (picked == null || !mounted) return;

    setState(() {
      _chosenProduct = picked.product;
      // 所有门店卡片统一显示所选商品，各自使用本店自己的库存；
      // 未返回该商品的门店显示“—”，避免不同商品混在同一行导致库存对不上
      final stores = Map<String, StoreStockResult>.from(_lastResult!.stores);
      for (final entry in stores.entries) {
        final old = entry.value;
        if (!old.ok || old.data == null) continue;
        final srcp = picked.product;
        stores[entry.key] = StoreStockResult(
          storeName: old.storeName,
          data: ProductData(
            barcode: srcp.barcode,
            name: srcp.name,
            specification: srcp.specification,
            category: srcp.category,
            stock: picked.storeStocks[entry.key],
            unit: srcp.unit,
            supplier: srcp.supplier,
            sellPrice: srcp.sellPrice,
            buyPrice: srcp.buyPrice,
            uid: srcp.uid,
            imageUrl: srcp.imageUrl,
            extBarcodeRaw: srcp.extBarcodeRaw,
            multipleMatches: srcp.multipleMatches,
            candidates: srcp.candidates,
            rawKeys: srcp.rawKeys,
            numericFields: srcp.numericFields,
            parseFailed: srcp.parseFailed,
            fromBrowser: srcp.fromBrowser,
            allColumns: srcp.allColumns,
          ),
          error: old.error,
          ok: old.ok,
        );
      }
      _lastResult = MultiStoreResult(
        barcode: _lastResult!.barcode,
        stores: stores,
        elapsedSeconds: _lastResult!.elapsedSeconds,
        diagnostics: _lastResult!.diagnostics,
      );
    });
  }

  /// 全部门店都没结果时的醒目提示：搜不到 / 网络错误 / 登录失效分开提示
  Widget _buildNoResultBanner(MultiStoreResult r) {
    final errors = r.stores.values
        .where((s) => !s.ok || s.data == null || s.data!.name.isEmpty)
        .map((s) => (s.error ?? '').toLowerCase())
        .toList();
    bool hasAny(List<String> keys) =>
        errors.any((e) => keys.any((k) => e.contains(k)));
    final isNetwork = hasAny([
      'socket',
      '连接',
      '超时',
      'timeout',
      'network',
      'failed host lookup',
      'connection',
      'http 5',
      'http 502',
      'http 503',
      'http 504',
    ]);
    final isLogin = hasAny(['登录', 'cookie', '401', '302']);

    final String title;
    final String sub;
    final Color color;
    if (isNetwork) {
      title = '网络错误：搜索失败';
      sub = '连不上银豹服务器，请检查手机网络，或确认门店/服务器能正常访问。\n条码：${r.barcode}';
      color = AppConstants.errorColor;
    } else if (isLogin) {
      title = '登录已失效';
      sub = '门店登录过期，请到配置页重新登录后再搜索。\n条码：${r.barcode}';
      color = AppConstants.warningColor;
    } else {
      title = '搜索不到该商品';
      sub = '条码：${r.barcode}\n请确认条码/商品名称是否正确，或该门店没有这个商品。';
      color = const Color(0xFFE65100);
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppConstants.radiusMd),
        border: Border.all(color: color, width: 1.5),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(isNetwork || isLogin ? Icons.wifi_off : Icons.search_off,
              color: color, size: 26),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: color)),
                const SizedBox(height: 4),
                Text(sub, style: TextStyle(fontSize: 12, color: color)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDebugPanel(ProductData data) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Card(
        elevation: 0,
        color: AppConstants.bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppConstants.radiusSm),
          side: BorderSide(color: AppConstants.dividerColor),
        ),
        child: ExpansionTile(
          title: Text(
            '🔍 原始数据字段 (${data.rawKeys?.split(',').length ?? 0}个)',
            style: const TextStyle(
                fontSize: 12, color: AppConstants.textSecondary),
          ),
          dense: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    data.rawKeys ?? '',
                    style: const TextStyle(
                      fontSize: 10,
                      fontFamily: 'monospace',
                      color: AppConstants.textSecondary,
                    ),
                  ),
                  if (data.numericFields != null &&
                      data.numericFields!.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '数字字段: ${data.numericFields}',
                      style: const TextStyle(
                        fontSize: 10,
                        fontFamily: 'monospace',
                        color: AppConstants.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== 补货对话框 ====================

  /// 玻璃质感主按钮样式：半透明色 + 白色描边 + 柔和阴影。
  ButtonStyle _glassButtonStyle(Color color) {
    return ElevatedButton.styleFrom(
      backgroundColor: color.withValues(alpha: 0.78),
      foregroundColor: Colors.white,
      disabledBackgroundColor: color.withValues(alpha: 0.35),
      disabledForegroundColor: Colors.white70,
      elevation: 2,
      shadowColor: color.withValues(alpha: 0.35),
      side: BorderSide(color: Colors.white.withValues(alpha: 0.55)),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
      ),
    );
  }

  Widget _actionBtn(
      String label, IconData icon, Color color, VoidCallback onTap,
      {bool enabled = true}) {
    return SizedBox(
      height: 36,
      child: ElevatedButton.icon(
        onPressed: enabled ? onTap : null,
        icon: Icon(icon, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12)),
        style: ElevatedButton.styleFrom(
          backgroundColor: color.withValues(alpha: 0.78),
          foregroundColor: Colors.white,
          elevation: 2,
          shadowColor: color.withValues(alpha: 0.35),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.55)),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14)),
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
      ),
    );
  }

  void _enqueuePrint(MultiStoreResult r, String printerId) {
    if (!AppFeatures.enablePrinting) return;
    _printChain = _printChain.then((_) async {
      await _handleDirectPrint(r, printerId);
      // 给电脑端打印服务一点收尾时间，再发下一张
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }).catchError((_) {});
  }

  Future<void> _handleDirectPrint(MultiStoreResult r, String printerId) async {
    if (!AppFeatures.enablePrinting) return;
    final firstData = _currentProductData(r);
    if (firstData == null) return;

    // 用缓存的打印机配置，不重复读磁盘
    final printer =
        widget.printerConfigs.where((p) => p.id == printerId).firstOrNull;
    if (printer == null || printer.ip.isEmpty) {
      _showBanner('请先在配置页设置打印机IP', isError: true);
      return;
    }
    final pcAddr = '${printer.ip}:18888';
    final barcode =
        firstData.barcode.isNotEmpty ? firstData.barcode : r.barcode;
    final json = jsonEncode({
      'barcode': barcode,
      'name': firstData.name,
      'price': firstData.sellPrice?.toStringAsFixed(2) ?? '',
      'supplier': firstData.supplier,
      'unit': firstData.unit,
      'templateId': printerId,
      'showPrice': printerId == 'p1' ? '1' : '0',
      'qty': '1',
    });

    if (printerId == 'p1') {
      // 大价签直接发
      final err = await _postJson(pcAddr, json);
      if (mounted) _showBanner(err ?? '已发送到电脑 ✓', isError: err != null);
    } else {
      showDialog(
          context: context,
          builder: (_) => _PcPrintDialog(
                json: json,
                pcAddr: pcAddr,
                onResult: (err) {
                  if (mounted)
                    _showBanner(err ?? '已发送到电脑 ✓', isError: err != null);
                },
              ));
    }
  }

  Future<String?> _postJson(String addr, String json) async {
    try {
      final parts = addr.split(':');
      final ip = parts[0];
      final port = int.tryParse(parts.length > 1 ? parts[1] : '18888') ?? 18888;
      final body = utf8.encode(json);
      // 头+体一次性合并，避免拆包
      final all = utf8.encode('POST / HTTP/1.1\r\n'
              'Host: $addr\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              'Connection: close\r\n'
              '\r\n') +
          body;
      final socket =
          await Socket.connect(ip, port, timeout: const Duration(seconds: 5));
      socket.add(all);
      await socket.flush();
      await socket.close();
      return null;
    } catch (e) {
      return '连接失败: $e';
    }
  }

  void _handleRestock(MultiStoreResult r, {bool booking = false}) {
    if (!AppFeatures.enableRestock) return;
    HapticFeedback.mediumImpact();
    final firstData = _currentProductData(r);
    final barcode = (firstData?.barcode.isNotEmpty == true)
        ? firstData!.barcode
        : r.barcode;
    // 查询结果图片：仅真正的商品图才传递（排除系统无图占位 default_200x200）
    String? prefillImageUrl;
    final srcImage =
        _productImageOverrides[barcode] ?? firstData?.imageUrl ?? '';
    final hasRealImage =
        srcImage.isNotEmpty && !srcImage.contains('default_200x200');
    if (hasRealImage) {
      prefillImageUrl = srcImage.startsWith('http')
          ? srcImage
          : 'https://img.pospal.cn$srcImage';
      prefillImageUrl = prefillImageUrl!.replaceAll('_200x200', '');
    }
    if (mounted && widget.onNavigateToRestock != null) {
      // 各门店库存（按查询结果里的门店顺序），随补货单一起上报
      final storeStocks = <String, String>{};
      // 必须按首页门店顺序（store1、store2…），不能按请求完成先后：
      // 并发查询时哪个店先回来，map 里就先插入哪个，会让老店排到新店前面
      final entries = r.stores.entries.toList()
        ..sort(
            (a, b) => _storeKeyOrder(a.key).compareTo(_storeKeyOrder(b.key)));
      for (final e in entries) {
        final st = e.value.data?.stock;
        if (st != null) storeStocks[e.value.storeName] = _fmtNum(st);
      }
      widget.onNavigateToRestock!(RestockPrefillData(
        barcode: barcode,
        storeStocks: storeStocks,
        supplier: firstData?.supplier ?? '',
        productName: (firstData?.name ?? '').replaceAll('&', ''),
        specification: firstData?.specification ?? '',
        buyPrice: firstData?.buyPrice,
        sellPrice: firstData?.sellPrice,
        imageUrl: prefillImageUrl,
        booking: booking,
        // 队列里刚提交、还没传完的照片：补货直接用这张发，不用等队列
        imageBytes: _localPhotoBytes[barcode],
        uid: firstData?.uid?.toString(),
      ));
    }
  }

  // ==================== 搜索卡片 ====================

  Widget _buildSearchCard() {
    return _GlassCard(
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '商品条码',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                if (!_querying && _elapsedText.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.timer_outlined,
                          size: 13, color: AppConstants.textSecondary),
                      const SizedBox(width: 3),
                      Text(
                        _elapsedText,
                        style: const TextStyle(
                            fontSize: 12, color: AppConstants.textSecondary),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                // 输入框
                Expanded(
                  child: GestureDetector(
                    onDoubleTap: () {
                      _barcodeController.selection = TextSelection(
                        baseOffset: 0,
                        extentOffset: _barcodeController.text.length,
                      );
                    },
                    child: TextField(
                      controller: _barcodeController,
                      focusNode: _barcodeFocus,
                      enabled: !_dataBusy,
                      // 默认数字键盘；切换后走普通英文键盘（邮箱变体，不走安全键盘、能复制粘贴）
                      keyboardType: _barcodeLetters
                          ? TextInputType.emailAddress
                          : AppConstants.numberKeyboard(),
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        hintText: '扫描或输入条码',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 12,
                        ),
                        border: OutlineInputBorder(
                          borderRadius:
                              BorderRadius.circular(AppConstants.radiusSm),
                        ),
                        suffixIconConstraints:
                            const BoxConstraints(minWidth: 34, minHeight: 34),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_barcodeLetters)
                              IconButton(
                                onPressed: _dataBusy ? null : _pasteIntoBarcode,
                                tooltip: '粘贴',
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints(
                                    minWidth: 34, minHeight: 34),
                                icon: const Icon(Icons.content_paste,
                                    size: 20,
                                    color: AppConstants.textSecondary),
                              ),
                            IconButton(
                              onPressed:
                                  _dataBusy ? null : _toggleBarcodeKeyboard,
                              tooltip: _barcodeLetters ? '切换数字键盘' : '切换字母键盘',
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                  minWidth: 34, minHeight: 34),
                              icon: Icon(
                                _barcodeLetters
                                    ? Icons.dialpad
                                    : Icons.keyboard_alt_outlined,
                                size: 20,
                                color: AppConstants.textSecondary,
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.search, size: 22),
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                  minWidth: 34, minHeight: 34),
                              onPressed: _dataBusy
                                  ? null
                                  : () => _query(_barcodeController.text),
                            ),
                          ],
                        ),
                      ),
                      style: const TextStyle(fontSize: 16),
                      textInputAction: TextInputAction.search,
                      onSubmitted: (v) {
                        if (_dataBusy) return;
                        _query(v);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // 扫码按钮
                SizedBox(
                  height: 42,
                  child: ElevatedButton(
                    onPressed: (_querying || widget.verifying || _dataBusy)
                        ? null
                        : () async {
                            final result =
                                await Navigator.of(context).push<String>(
                              MaterialPageRoute(
                                builder: (_) => ScannerView(
                                  onDetect: (b) => Navigator.pop(context, b),
                                  onClose: () => Navigator.pop(context),
                                ),
                              ),
                            );
                            if (result != null) {
                              _barcodeController.text = result;
                              _query(result);
                            }
                          },
                    style: _glassButtonStyle(AppConstants.primaryColor),
                    child: BarcodeIcon(size: 22, color: Colors.white),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // 查询按钮
            SizedBox(
              width: double.infinity,
              height: 42,
              child: ElevatedButton(
                onPressed:
                    (_querying || widget.verifying || _uploadingProductImage)
                        ? null
                        : () => _query(_barcodeController.text),
                style: _glassButtonStyle(AppConstants.primaryColor),
                child: _querying
                    ? Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            _elapsedText.isNotEmpty ? _elapsedText : '查询中…',
                            style: const TextStyle(fontSize: 14),
                          ),
                        ],
                      )
                    : const Text(
                        '查询多店',
                        style: TextStyle(fontSize: 16),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== 调货逻辑 ====================

  List<String> _getStoreKeys() {
    return ['store1', 'store2', 'store3']
        .where((k) => _lastResult?.stores.containsKey(k) ?? false)
        .toList();
  }

  int _getDelta(String storeKey) {
    final keys = _getStoreKeys();
    if (_transferQty == 0) return 0;
    if (keys.length == 2) {
      if (storeKey == keys[0]) return _transferQty;
      return -_transferQty;
    }
    if (storeKey == _transferTarget && _transferSource != null)
      return _transferQty.abs();
    if (storeKey == _transferSource) return -_transferQty.abs();
    return 0;
  }

  TransferBtnType _getBtnType(String storeKey) {
    final keys = _getStoreKeys();
    if (keys.length == 2) return TransferBtnType.add;
    if (_transferQty == 0) return TransferBtnType.add;
    if (storeKey == _transferTarget || storeKey == _transferSource)
      return TransferBtnType.add;
    return TransferBtnType.swap;
  }

  void _onTransferTap(String storeKey) {
    HapticFeedback.mediumImpact();
    if (!AdvancedSettingsService.instance.allowTransfer) {
      _showBanner('调货功能已在高级设置里关闭', isError: true);
      return;
    }
    if (!AdvancedSettingsService.instance.allowStock) {
      _showBanner('库存修改已在高级设置里关闭', isError: true);
      return;
    }
    _barcodeFocus.unfocus(); // 输入框失去焦点
    final keys = _getStoreKeys();

    if (keys.length == 2) {
      // 2店：无弹窗，直接对冲
      if (storeKey == keys[0]) {
        _transferQty++;
      } else {
        _transferQty--;
      }
    } else {
      // 3+店
      if (_transferSource == null) {
        // 未选来源 → 弹窗
        _showSourcePicker(storeKey);
        return;
      }

      if (storeKey == _transferTarget) {
        // 目标店：累加
        _transferQty = _transferQty.abs() + 1;
      } else if (storeKey == _transferSource) {
        // 来源店：减少调货量（对冲）
        _transferQty = _transferQty.abs() - 1;
      } else {
        // 非参与店：切换来源
        _showSourcePicker(_transferTarget!);
        return;
      }
    }

    if (_transferQty == 0) _cancelTransfer();
    setState(() {});
  }

  Widget _hintDot(Color color) {
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: color, width: 2),
      ),
    );
  }

  List<Widget> _buildStoreCardsWithArrows(
      List<String> keys, MultiStoreResult r) {
    final widgets = <Widget>[];
    for (int i = 0; i < keys.length; i++) {
      final key = keys[i];
      final entry = r.stores[key]!;
      widgets.add(Expanded(
        child: TransferStoreCard(
          storeName: entry.storeName,
          result: entry,
          delta: _getDelta(key),
          btnType: _getBtnType(key),
          disabled: !entry.ok || entry.data == null,
          showButton: keys.length > 1 &&
              AdvancedSettingsService.instance.allowTransfer,
          onTap: (keys.length > 1 &&
                  AdvancedSettingsService.instance.allowTransfer)
              ? () => _onTransferTap(key)
              : null,
          onDoubleTap: () => _startEditStock(key),
          isEditing: _editStockKey == key,
          stockController: _editStockKey == key ? _editStockController : null,
          onEditConfirm: _onEditCheckTap,
          // 点库存卡里的单位 → 打开单位修改（入口从商品信息卡挪到这里）
          onUnitTap:
              entry.data == null ? null : () => _showUnitEditor(entry.data!),
        ),
      ));

      if (i < keys.length - 1) {
        final a = keys[i];
        final b = keys[i + 1];
        final showArrow = _transferQty != 0 && _showArrowAt(a, b);
        widgets.add(_buildArrow(showArrow, a, b));
      }
    }
    return widgets;
  }

  bool _showArrowAt(String a, String b) {
    if (_transferQty == 0) return false;
    final keys = _getStoreKeys();
    // 找到源和目标
    String src, tgt;
    if (keys.length == 2) {
      src = _transferQty > 0 ? keys[1] : keys[0];
      tgt = _transferQty > 0 ? keys[0] : keys[1];
    } else {
      if (_transferSource == null || _transferTarget == null) return false;
      src = _transferSource!;
      tgt = _transferTarget!;
    }
    final srcIdx = keys.indexOf(src);
    final tgtIdx = keys.indexOf(tgt);
    final aIdx = keys.indexOf(a);
    final bIdx = keys.indexOf(b);
    final lo = srcIdx < tgtIdx ? srcIdx : tgtIdx;
    final hi = srcIdx > tgtIdx ? srcIdx : tgtIdx;
    // 两个都在源→目标路径范围内
    return aIdx >= lo && aIdx <= hi && bIdx >= lo && bIdx <= hi;
  }

  Widget _buildArrow(bool active, String from, String to) {
    if (!active) return const SizedBox(width: 6);

    final keys = _getStoreKeys();
    String tgt;
    if (keys.length == 2) {
      tgt = _transferQty > 0 ? keys[0] : keys[1];
    } else {
      tgt = _transferTarget!;
    }
    final tgtIdx = keys.indexOf(tgt);
    // 箭头指向目标店方向
    final pointRight = tgtIdx > keys.indexOf(from);

    return Container(
      width: 20,
      alignment: Alignment.center,
      child: Icon(
        pointRight ? Icons.arrow_forward : Icons.arrow_back,
        size: 18,
        color: Colors.red,
      ),
    );
  }

  String _confirmBtnText() {
    final qty = _transferQty.abs();
    final keys = _getStoreKeys();

    String sourceName, targetName;
    if (keys.length == 2) {
      if (_transferQty > 0) {
        sourceName = _lastResult!.stores[keys[1]]!.storeName;
        targetName = _lastResult!.stores[keys[0]]!.storeName;
      } else {
        sourceName = _lastResult!.stores[keys[0]]!.storeName;
        targetName = _lastResult!.stores[keys[1]]!.storeName;
      }
    } else {
      sourceName = _lastResult!.stores[_transferSource!]!.storeName;
      targetName = _lastResult!.stores[_transferTarget!]!.storeName;
    }
    return '$sourceName → $targetName（${qty}件）';
  }

  void _startEditStock(String storeKey) {
    if (!AdvancedSettingsService.instance.allowStock) return;
    HapticFeedback.mediumImpact();
    if (_transferQty != 0) return;
    final storeData = _lastResult?.stores[storeKey]?.data;
    setState(() {
      _editStockKey = storeKey;
      _editStockController.text = storeData?.stock?.toString() ?? '';
      _editStockController.selection = TextSelection(
          baseOffset: 0, extentOffset: _editStockController.text.length);
    });
  }

  void _cancelEditStock() {
    setState(() {
      _editStockKey = null;
      _editStockController.clear();
    });
  }

  void _onEditCheckTap() {
    FocusScope.of(context).unfocus();
    _confirmStockEdit();
  }

  Future<void> _confirmStockEdit() async {
    if (_editStockKey == null || _lastResult == null) return;
    final text = _editStockController.text.trim();
    if (text.isEmpty) return;
    final qty = double.tryParse(text);
    if (qty == null || qty < 0) {
      _showBanner('请输入有效库存数量', isError: true);
      return;
    }
    final storeData = _lastResult!.stores[_editStockKey!];
    if (storeData == null || storeData.data == null) return;
    final config = _findConfig(storeData.storeName);
    if (config == null) {
      _showBanner('找不到门店配置', isError: true);
      return;
    }
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再更新库存', isError: true);
      return;
    }
    final product = storeData.data!;
    final barcode =
        product.barcode.isNotEmpty ? product.barcode : _lastResult!.barcode;

    // 记录要同步到哪些门店 = 这次查到数据的所有「已勾选门店」。
    // 注意：库存只改用户点的那一家；这里只是为了把「更新库存」这条记录
    // 也写到其它门店的描述里，免得只有一家店看得到记录。
    const keyOrder = <String, int>{'store1': 0, 'store2': 1, 'store3': 2};
    final keys = _lastResult!.stores.keys.toList()
      ..sort((a, b) => (keyOrder[a] ?? 99).compareTo(keyOrder[b] ?? 99));
    final targets = <({StoreConfig cfg, StoreStockResult st})>[];
    for (final k in keys) {
      final st = _lastResult!.stores[k];
      if (st == null || st.data == null) continue;
      final c = _findConfig(st.storeName);
      if (c == null) continue;
      targets.add((cfg: c, st: st));
    }

    setState(() => _editingStock = true);
    try {
      // 1) 库存只改用户操作的那一家门店（别的门店库存一律不动）
      final error = await widget.queryService.updateProductStock(
        config,
        barcode,
        qty,
        productUid: product.uid?.toString(),
      );
      if (error != null) {
        _showBanner(error, isError: true);
      } else {
        // 2) 记录写成带门店标签的一行（例如「更新C2库存24（原库存74）」），
        //    并写到所有已勾选门店的描述里：
        //    总部模式走官方同步、门店模式各店各写一条，都不会漏门店。
        final storeLabel = _storeLabelForDesc(config);
        final line =
            '更新${storeLabel}库存${_fmtNum(qty)}（原库存${_fmtNum(product.stock)}）';
        final matchKey = '更新${storeLabel}库存';
        final noteSkipped = <String>[];
        for (final t in targets) {
          final descErr = await widget.queryService.updateProductOperationNote(
            t.cfg,
            barcode,
            opName,
            line,
            productUid: t.st.data!.uid?.toString(),
            matchLabel: matchKey,
            // 匹配顺序：① 同一家门店那一行；② 没有门店标识的老库存行（顶掉它）。
            alsoMatch: QueryService.isUnlabeledStockNote,
            // 收尾清理：没有门店标识的库存行 + 误写的「更新全部库存…」行，
            // 全部清掉，只留下各门店带标识的记录。
            dropMatcher: (l) =>
                l.contains('更新全部库存') || QueryService.isUnlabeledStockNote(l),
          );
          if (descErr != null) noteSkipped.add('${t.st.storeName}：$descErr');
        }
        _cancelEditStock();
        final code = _barcodeController.text.trim();
        if (code.isNotEmpty) {
          _query(code);
        }
        if (noteSkipped.isEmpty) {
          _showBanner('库存已更新（记录已同步 ${targets.length} 家门店）✓');
        } else {
          final detail = '操作：编辑库存（记录同步到已勾选门店）\n'
              '条码：$barcode\n'
              '只改了这一家门店的库存：${storeData.storeName} → ${_fmtNum(qty)}\n'
              '操作员：$opName\n'
              '时间：${DateTime.now()}\n\n'
              '记录已写入：${targets.length - noteSkipped.length} 家\n'
              '记录没写入的门店：\n${noteSkipped.join('\n')}';
          _showCopyableError('库存已更新，但部分门店描述没写入', detail);
        }
      }
    } catch (e) {
      _showBanner('更新失败: $e', isError: true);
    } finally {
      setState(() => _editingStock = false);
    }
  }

  void _cancelTransfer() {
    setState(() {
      _transferQty = 0;
      _transferTarget = null;
      _transferSource = null;
    });
  }

  /// 点击结果卡片的供货商，弹出选择框更换供货商并同步到银豹
  Future<void> _showSupplierPicker(ProductData data, String current) async {
    // 高级设置里关掉了：入口图标已经不显示，这里静默忽略，不再弹提示
    if (!AdvancedSettingsService.instance.allowSupplier) return;
    final options = widget.supplierOptions;
    if (options.isEmpty) {
      _showBanner('暂无供货商列表，请先在配置页同步/添加供货商', isError: true);
      return;
    }
    // 最近选过的 5 个供货商：放在最上面直接点，不用在长列表里一个个找。
    // 已经被删掉的供货商不显示（以当前列表为准）。
    var recents = const <String>[];
    try {
      final saved = await ConfigService.loadRecentSuppliers();
      recents = saved.where(options.contains).toList();
    } catch (_) {}
    if (!mounted) return;
    String selected = current;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        var keyword = '';
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            // 供货商名字可能很长：最近选择的按钮最多占半行，超出省略，
            // 长按能看到全称（下面的列表一直是全称）
            final chipMaxW = (MediaQuery.of(ctx).size.width - 32) / 2 - 6;
            final filtered = keyword.trim().isEmpty
                ? options
                : options.where((o) => o.contains(keyword.trim())).toList();
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  left: 16,
                  right: 16,
                  top: 16,
                  bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '选择供货商',
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                    if (current.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '当前：$current',
                          style: const TextStyle(
                              fontSize: 13, color: AppConstants.textSecondary),
                        ),
                      ),
                    if (recents.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: const [
                          Icon(Icons.history,
                              size: 14, color: AppConstants.textSecondary),
                          SizedBox(width: 4),
                          Text('最近选择',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: AppConstants.textSecondary)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: recents
                            .map((r) => Tooltip(
                                  message: r,
                                  child: GestureDetector(
                                    onTap: () =>
                                        setSheetState(() => selected = r),
                                    child: ConstrainedBox(
                                      constraints:
                                          BoxConstraints(maxWidth: chipMaxW),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 6),
                                        decoration: BoxDecoration(
                                          color: r == selected
                                              ? const Color(0xFF28a745)
                                                  .withValues(alpha: 0.12)
                                              : AppConstants.bgColor,
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          border: Border.all(
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.dividerColor,
                                          ),
                                        ),
                                        child: Text(
                                          r,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ))
                            .toList(),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      decoration: const InputDecoration(
                        hintText: '搜索供货商',
                        prefixIcon: Icon(Icons.search),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (v) => setSheetState(() => keyword = v),
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView(
                        shrinkWrap: true,
                        children: filtered.isEmpty
                            ? const [
                                Padding(
                                  padding: EdgeInsets.all(16),
                                  child: Text('无匹配供货商',
                                      style: TextStyle(
                                          color: AppConstants.textSecondary)),
                                ),
                              ]
                            : filtered
                                .map((o) => ListTile(
                                      dense: true,
                                      leading: Icon(
                                        o == selected
                                            ? Icons.radio_button_checked
                                            : Icons.radio_button_off,
                                        color: o == selected
                                            ? const Color(0xFF28a745)
                                            : AppConstants.textSecondary,
                                      ),
                                      title: Text(o,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      selected: o == selected,
                                      onTap: () =>
                                          setSheetState(() => selected = o),
                                    ))
                                .toList(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                          foregroundColor: Colors.white,
                        ),
                        onPressed: selected.isEmpty
                            ? null
                            : () {
                                Navigator.pop(ctx);
                                _syncSupplierChange(data, current, selected);
                              },
                        child: const Text('确定并同步'),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 总部模式（且所有门店都有门店ID）时返回用于官方同步的源店，否则返回 null
  StoreConfig? _hqSyncSource() {
    if (!ModeService.instance.isHqMode) return null;
    if (widget.configs.isEmpty) return null;
    if (widget.configs.any((c) => c.storeId.isEmpty)) return null;
    return widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
  }

  /// 本地立即生效：把某个字段改动应用到所选商品和所有门店卡片
  void _applyToLocalProducts(ProductData Function(ProductData d) map) {
    setState(() {
      if (_chosenProduct != null) {
        _chosenProduct = map(_chosenProduct!);
      }
      if (_lastResult != null) {
        final stores = Map<String, StoreStockResult>.from(_lastResult!.stores);
        for (final entry in stores.entries) {
          final old = entry.value;
          if (old.data == null) continue;
          stores[entry.key] = StoreStockResult(
            storeName: old.storeName,
            data: map(old.data!),
            error: old.error,
            ok: old.ok,
          );
        }
        _lastResult = MultiStoreResult(
          barcode: _lastResult!.barcode,
          stores: stores,
          elapsedSeconds: _lastResult!.elapsedSeconds,
          diagnostics: _lastResult!.diagnostics,
        );
      }
    });
  }

  /// 把查询页手动更换的供货商同步到银豹（仅勾选门店），并更新本地显示
  Future<void> _syncSupplierChange(
      ProductData data, String current, String newSupplier) async {
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    // 总部模式下即使值相同也继续，用来统一各门店不一致的供货商
    if (current == newSupplier && !ModeService.instance.isHqMode) {
      _showBanner('供货商未变化');
      return;
    }
    // 记一笔最近选择（最多留 5 个），下次点供货商可以直接点
    unawaited(ConfigService.addRecentSupplier(newSupplier));
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再更新供货商', isError: true);
      return;
    }
    // 总部模式：写全部门店（不勾选也要同步，保证各店数据一致）
    // 门店模式：只写勾选的门店
    final hqMode = ModeService.instance.isHqMode;
    final targetStores = hqMode
        ? widget.configs.toList()
        : widget.configs.where((c) => c.enabled).toList();
    if (targetStores.isEmpty) {
      _showBanner('未勾选任何门店，无法同步供货商', isError: true);
      return;
    }
    // 不遮全屏：仅禁用扫码与补货，打印标签等操作保持可用
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步供货商…', sticky: true);
    final errors = <String>[];
    var syncedCount = 0;
    final notLogged = <String>[];
    try {
      for (final store in targetStores) {
        try {
          final err = await widget.queryService.updateProductSupplier(
            store,
            barcode,
            newSupplier,
            productUid: data.uid?.toString(),
          );
          if (err == null) {
            syncedCount++;
          } else if (err != '未登录') {
            errors.add('${store.name}：$err');
          }
        } catch (e) {
          errors.add('${store.name}：$e');
        }
      }
      if (!mounted) return;
      setState(() => _supplierOverrides[barcode] = newSupplier);
      if (errors.isEmpty) {
        if (syncedCount == 0) {
          _showBanner('勾选的门店都没有登录，无法同步', isError: true);
          return;
        }
        // 操作记录描述（失败不阻断，静默忽略）
        final descErrors = <String>[];
        for (final store in targetStores) {
          try {
            final err = await widget.queryService.updateProductOperationNote(
              store,
              barcode,
              opName,
              '更新供货商$newSupplier（原供货商$current）',
              productUid: data.uid?.toString(),
              matchLabel: '更新供货商',
            );
            if (err != null && err != '未登录') {
              descErrors.add('${store.name}：$err');
            }
          } catch (e) {
            descErrors.add('${store.name}：$e');
          }
        }
        _showBanner(
            descErrors.isEmpty
                ? '供货商已更新为「$newSupplier」✓（$syncedCount 个门店）'
                : '供货商已更新为「$newSupplier」，描述未写入：${descErrors.join('；')}',
            isError: descErrors.isNotEmpty);
      } else {
        final notLoggedText =
            notLogged.isEmpty ? '' : '（未登录：${notLogged.join('、')}）';
        _showBanner('部分同步失败：${errors.join('；')}$notLoggedText', isError: true);
      }
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 双击商品名称：弹出编辑框，确定后同步到勾选门店
  void _showProductNameEditor(ProductData data) {
    // 高级设置里关掉了：入口图标已经不显示，这里静默忽略，不再弹提示
    if (!AdvancedSettingsService.instance.allowProductName) return;
    final current = _productNameOverrides[_productKey(data)] ?? data.name;
    final controller = TextEditingController(text: current);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑商品名称', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 1,
          maxLines: 3,
          textInputAction: TextInputAction.done,
          onSubmitted: (v) {
            final value = v.trim();
            if (value.isEmpty) return;
            Navigator.pop(ctx);
            _syncProductNameChange(data, value);
          },
          decoration: const InputDecoration(
            hintText: '输入新的商品名称',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              final value = controller.text.trim();
              if (value.isEmpty) return;
              Navigator.pop(ctx);
              _syncProductNameChange(data, value);
            },
            child: const Text('确定并同步'),
          ),
        ],
      ),
    );
  }

  /// 把新商品名称同步到银豹（仅勾选门店），并更新本地所有门店卡片显示
  Future<void> _syncProductNameChange(ProductData data, String newName) async {
    final key = _productKey(data);
    final current = _productNameOverrides[key] ?? data.name;
    if (current == newName) {
      _showBanner('名称未变化');
      return;
    }
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再更新名称', isError: true);
      return;
    }
    // 总部模式：名称一次同步到全部门店（官方同步接口，快）
    final hqSource = _hqSyncSource();
    if (hqSource != null) {
      final barcode =
          data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
      if (!mounted) return;
      setState(() => _syncingProductData = true);
      _showBanner('正在同步商品名称…', sticky: true);
      try {
        final targets = widget.configs
            .where((c) => c.storeKey != hqSource.storeKey)
            .toList();
        final (globalErr, results) =
            await widget.queryService.syncProductNameToStores(
          source: hqSource,
          targets: targets,
          barcode: barcode,
          newName: newName,
          productUid: data.uid?.toString(),
          noteOperatorName: opName,
          noteActionLabel: '更新商品名称',
          noteMatchLabel: '更新商品名称',
        );
        final errors = <String>[
          if (globalErr != null) '${hqSource.name}：$globalErr',
          for (final r in results)
            if (r.$2 != null) '${r.$1.name}：${r.$2}',
        ];
        if (!mounted) return;
        if (errors.isEmpty) {
          _productNameOverrides[key] = newName;
          _applyToLocalProducts((d) => d.copyWith(name: newName));
          _showBanner('商品名称已更新为「$newName」并同步全部门店 ✓');
        } else {
          _showBanner('名称同步失败：${errors.join('；')}', isError: true);
        }
      } finally {
        if (mounted) setState(() => _syncingProductData = false);
      }
      return;
    }
    final targetStores = widget.configs.where((c) => c.enabled).toList();
    if (targetStores.isEmpty) {
      _showBanner('未勾选任何门店，无法同步名称', isError: true);
      return;
    }
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    // 不遮全屏：仅禁用扫码与补货，打印标签等操作保持可用
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步商品名称…', sticky: true);
    final errors = <String>[];
    var syncedCount = 0;
    try {
      for (final store in targetStores) {
        try {
          final err = await widget.queryService.updateProductName(
            store,
            barcode,
            newName,
            productUid: data.uid?.toString(),
          );
          if (err == null) {
            syncedCount++;
          } else if (err != '未登录') {
            errors.add('${store.name}：$err');
          }
        } catch (e) {
          errors.add('${store.name}：$e');
        }
      }
      if (!mounted) return;
      // 本地立即生效：覆盖表 + 所选商品 + 所有门店卡片统一显示新名称
      setState(() {
        _productNameOverrides[key] = newName;
        if (_chosenProduct != null) {
          _chosenProduct = _chosenProduct!.copyWith(name: newName);
        }
        if (_lastResult != null) {
          final stores =
              Map<String, StoreStockResult>.from(_lastResult!.stores);
          for (final entry in stores.entries) {
            final old = entry.value;
            if (old.data == null) continue;
            stores[entry.key] = StoreStockResult(
              storeName: old.storeName,
              data: old.data!.copyWith(name: newName),
              error: old.error,
              ok: old.ok,
            );
          }
          _lastResult = MultiStoreResult(
            barcode: _lastResult!.barcode,
            stores: stores,
            elapsedSeconds: _lastResult!.elapsedSeconds,
            diagnostics: _lastResult!.diagnostics,
          );
        }
      });
      if (errors.isEmpty) {
        if (syncedCount == 0) {
          _showBanner('门店都没有登录，无法同步', isError: true);
          return;
        }
        // 操作记录描述（失败不阻断，静默忽略）
        final descErrors = <String>[];
        for (final store in targetStores) {
          try {
            final err = await widget.queryService.updateProductOperationNote(
              store,
              barcode,
              opName,
              '更新商品名称',
              productUid: data.uid?.toString(),
            );
            if (err != null && err != '未登录') {
              descErrors.add('${store.name}：$err');
            }
          } catch (e) {
            descErrors.add('${store.name}：$e');
          }
        }
        _showBanner(
            descErrors.isEmpty
                ? '商品名称已更新为「$newName」✓'
                : '商品名称已更新为「$newName」，描述未写入：${descErrors.join('；')}',
            isError: descErrors.isNotEmpty);
      } else {
        _showBanner('部分同步失败：${errors.join('；')}', isError: true);
      }
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 数字显示：去掉多余的小数（6.0→6，0.90→0.9，35.25→35.25）
  String _fmtNum(double? v) {
    if (v == null) return '—';
    var s = v.toStringAsFixed(2);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '');
      s = s.replaceFirst(RegExp(r'\.$'), '');
    }
    return s;
  }

  /// store1/store2… 的门店顺序（并发查询完成顺序 ≠ 首页门店顺序）
  int _storeKeyOrder(String key) {
    final m = RegExp(r'\d+').firstMatch(key);
    return m == null ? 9999 : int.tryParse(m.group(0)!) ?? 9999;
  }

  /// 解析售价输入（允许 R 前缀、千分位逗号、空格），非法返回 null
  double? _parseSellPriceInput(String raw) {
    final t = raw
        .trim()
        .replaceAll('R', '')
        .replaceAll('r', '')
        .replaceAll(',', '')
        .replaceAll(' ', '');
    if (t.isEmpty) return null;
    final v = double.tryParse(t);
    if (v == null || v.isNaN || v.isInfinite || v < 0) return null;
    return double.parse(v.toStringAsFixed(2));
  }

  /// 双击售价/进价：弹出编辑框，确定后同步
  void _showPriceEditor(ProductData data, {required bool isBuy}) {
    // 高级设置里关掉了：入口图标已经不显示，这里静默忽略，不再弹提示
    if (!AdvancedSettingsService.instance.allowPrice) return;
    final key = _productKey(data);
    final current = isBuy
        ? (_buyPriceOverrides[key] ?? data.buyPrice)
        : (_sellPriceOverrides[key] ?? data.sellPrice);
    final label = isBuy ? '进价' : '售价';
    final controller = TextEditingController(
        text: current == null ? '' : current.toStringAsFixed(2));
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('修改商品$label', style: const TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '当前$label：R${current?.toStringAsFixed(2) ?? '—'}',
              style: const TextStyle(
                  fontSize: 12, color: AppConstants.textSecondary),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: controller,
              autofocus: true,
              keyboardType: AppConstants.numberKeyboard(decimal: true),
              textInputAction: TextInputAction.done,
              onSubmitted: (v) {
                final price = _parseSellPriceInput(v);
                if (price == null) return;
                Navigator.pop(ctx);
                _syncPriceChange(data,
                    sellPrice: isBuy ? null : price,
                    buyPrice: isBuy ? price : null);
              },
              decoration: InputDecoration(
                hintText: '输入新的$label，例如 35.00',
                prefixText: 'R ',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              ModeService.instance.isHqMode
                  ? '保存后同步到全部门店（总部模式走官方同步，速度快），并写入一条操作记录。'
                  : '保存后同步到所有已勾选门店，并写入一条操作记录。',
              style: const TextStyle(
                  fontSize: 11, color: AppConstants.textSecondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              final price = _parseSellPriceInput(controller.text);
              if (price == null) return;
              Navigator.pop(ctx);
              _syncPriceChange(data,
                  sellPrice: isBuy ? null : price,
                  buyPrice: isBuy ? price : null);
            },
            child: const Text('确定并同步'),
          ),
        ],
      ),
    );
    // 打开编辑框就全选当前金额，直接输入就能覆盖
    WidgetsBinding.instance.addPostFrameCallback((_) {
      controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: controller.text.length,
      );
    });
  }

  /// 把新售价/进价同步到银豹，并更新本地所有门店卡片显示。
  /// 总部模式：源店改价后走官方「同步商品到门店」接口一次推给全部门店（含未勾选），快；
  /// 门店模式：逐店 FindProduct+SaveProduct，只处理已勾选门店。
  Future<void> _syncPriceChange(
    ProductData data, {
    double? sellPrice,
    double? buyPrice,
  }) async {
    final isBuy = buyPrice != null;
    final newPrice = isBuy ? buyPrice : sellPrice;
    if (newPrice == null) return;
    final label = isBuy ? '进价' : '售价';
    final key = _productKey(data);
    final current = isBuy
        ? (_buyPriceOverrides[key] ?? data.buyPrice)
        : (_sellPriceOverrides[key] ?? data.sellPrice);
    if (current != null && (current - newPrice).abs() < 0.005) {
      _showBanner('$label未变化');
      return;
    }

    // 总部模式：全部门店都归属同一总账号 → 走官方同步（快）
    final hqMode = ModeService.instance.isHqMode;
    final canOfficialSync =
        hqMode && widget.configs.every((c) => c.storeId.isNotEmpty);
    StoreConfig? hqSource;
    if (canOfficialSync) {
      hqSource = widget.configs.where((c) => c.enabled).firstOrNull ??
          widget.configs.firstOrNull;
    }
    final targetStores = hqMode
        ? <StoreConfig>[] // 总部模式由官方同步负责，逐店列表不用
        : widget.configs.where((c) => c.enabled).toList();
    if (!canOfficialSync && targetStores.isEmpty) {
      _showBanner('未勾选任何门店，无法同步$label', isError: true);
      return;
    }
    if (canOfficialSync && hqSource == null) {
      _showBanner('没有可用门店，无法同步$label', isError: true);
      return;
    }

    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再修改$label', isError: true);
      return;
    }
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步商品$label…', sticky: true);
    final priceText = _fmtNum(newPrice);
    final oldPriceText = _fmtNum(current);
    final errors = <String>[];
    var syncedCount = 0;
    // 需要写操作记录的门店
    final noteStores = <StoreConfig>[];
    try {
      if (canOfficialSync && hqSource != null) {
        final source = hqSource;
        final targets =
            widget.configs.where((c) => c.storeKey != source.storeKey).toList();
        final (globalErr, results) =
            await widget.queryService.syncProductPriceToStores(
          source: source,
          targets: targets,
          barcode: barcode,
          sellPrice: sellPrice,
          buyPrice: buyPrice,
          productUid: data.uid?.toString(),
          noteOperatorName: opName,
          noteActionLabel: '更新$label$priceText（原$label$oldPriceText）',
          noteMatchLabel: '更新$label',
        );
        if (globalErr != null) {
          errors.add('${source.name}：$globalErr');
        }
        for (final r in results) {
          final err = r.$2;
          if (err != null) errors.add('${r.$1.name}：$err');
        }
        syncedCount = 1 + results.where((r) => r.$2 == null).length;
        // 操作记录已合并进源店商品描述，并随上面的官方同步（remarks=商品描述）
        // 一起下发到所有门店，不用再逐店写一遍
      } else {
        for (final store in targetStores) {
          try {
            final err = await widget.queryService.updateProductPrice(
              store,
              barcode,
              sellPrice: sellPrice,
              buyPrice: buyPrice,
              productUid: data.uid?.toString(),
            );
            if (err == null) {
              syncedCount++;
            } else if (err != '未登录') {
              errors.add('${store.name}：$err');
            }
          } catch (e) {
            errors.add('${store.name}：$e');
          }
        }
        noteStores.addAll(targetStores);
      }
      if (!mounted) return;
      // 本地立即生效：覆盖表 + 所选商品 + 所有门店卡片统一显示新价格
      setState(() {
        if (isBuy) {
          _buyPriceOverrides[key] = newPrice;
        } else {
          _sellPriceOverrides[key] = newPrice;
        }
        if (_chosenProduct != null) {
          _chosenProduct = _chosenProduct!.copyWith(
            sellPrice: isBuy ? null : newPrice,
            buyPrice: isBuy ? newPrice : null,
          );
        }
        if (_lastResult != null) {
          final stores =
              Map<String, StoreStockResult>.from(_lastResult!.stores);
          for (final entry in stores.entries) {
            final old = entry.value;
            if (old.data == null) continue;
            stores[entry.key] = StoreStockResult(
              storeName: old.storeName,
              data: old.data!.copyWith(
                sellPrice: isBuy ? null : newPrice,
                buyPrice: isBuy ? newPrice : null,
              ),
              error: old.error,
              ok: old.ok,
            );
          }
          _lastResult = MultiStoreResult(
            barcode: _lastResult!.barcode,
            stores: stores,
            elapsedSeconds: _lastResult!.elapsedSeconds,
            diagnostics: _lastResult!.diagnostics,
          );
        }
      });
      if (errors.isEmpty) {
        if (syncedCount == 0) {
          _showBanner('门店都没有登录，无法同步', isError: true);
          return;
        }
        // 操作记录描述（失败不阻断，静默忽略）；4 路并发，门店多也不慢
        final descErrors = <String>[];
        const int maxNoteConcurrent = 4;
        var noteIndex = 0;
        Future<void> noteWorker() async {
          while (true) {
            final i = noteIndex++;
            if (i >= noteStores.length) return;
            final store = noteStores[i];
            try {
              final err = await widget.queryService.updateProductOperationNote(
                store,
                barcode,
                opName,
                '更新$label$priceText（原$label$oldPriceText）',
                productUid: data.uid?.toString(),
                matchLabel: '更新$label',
              );
              if (err != null && err != '未登录') {
                descErrors.add('${store.name}：$err');
              }
            } catch (e) {
              descErrors.add('${store.name}：$e');
            }
          }
        }

        final noteWorkers = noteStores.length < maxNoteConcurrent
            ? noteStores.length
            : maxNoteConcurrent;
        await Future.wait(
            List<Future<void>>.generate(noteWorkers, (_) => noteWorker()));
        _showBanner(
            descErrors.isEmpty
                ? '$label已更新为 R$priceText ✓'
                : '$label已更新为 R$priceText，描述未写入：${descErrors.join('；')}',
            isError: descErrors.isNotEmpty);
      } else {
        _showBanner('部分同步失败：${errors.join('；')}', isError: true);
      }
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 当前展示的分类名（本地覆盖优先）
  String _categoryText(ProductData data) {
    final v = _categoryOverrides[_productKey(data)] ?? data.category;
    final t = v.trim();
    return t.isEmpty ? '未分类' : t;
  }

  /// 把分类列表按父子层级排好：返回 (分类, 完整路径, 层级)
  List<(StoreCategory, String, int)> _orderedCategories(
      List<StoreCategory> list) {
    final byParent = <String, List<StoreCategory>>{};
    for (final c in list) {
      byParent.putIfAbsent(c.parentId, () => <StoreCategory>[]).add(c);
    }
    final out = <(StoreCategory, String, int)>[];
    final seen = <String>{};
    void walk(String parentKey, String prefix, int depth) {
      final children = byParent[parentKey];
      if (children == null) return;
      for (final c in children) {
        if (!seen.add(c.id)) continue;
        final path = prefix.isEmpty ? c.name : '$prefix / ${c.name}';
        out.add((c, path, depth));
        walk(c.id, path, depth + 1);
      }
    }

    walk('', '', 0);
    // 父分类缺失的数据也补到末尾，避免看不到
    for (final c in list) {
      if (seen.add(c.id)) out.add((c, c.name, 0));
    }
    return out;
  }

  /// 点分类：从当前门店已有的分类里选（含子分类，各门店 UID 不同）
  Future<void> _showCategoryEditor(ProductData data) async {
    if (!AdvancedSettingsService.instance.allowCategory) return;
    final store = widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
    if (store == null) {
      _showCopyableError('无法修改分类', '当前没有可用门店配置，请先在配置页添加并登录门店。');
      return;
    }
    _showBanner('正在读取门店分类…', sticky: true);
    final res = await widget.queryService.fetchStoreCategories(store);
    if (!mounted) return;
    if (res.categories.isEmpty) {
      _showBanner('读取分类失败', isError: true);
      _showCopyableError(
        '读取门店分类失败',
        '门店：${store.name}\n'
            '原因：${(res.error == null || res.error!.isEmpty) ? '该门店还没有商品分类' : res.error}\n\n'
            '返回原文：\n${res.debug.isEmpty ? '(空)' : res.debug}',
      );
      return;
    }
    _showBanner('已读取 ${res.categories.length} 个分类');
    final ordered = _orderedCategories(res.categories);
    final current = _categoryText(data);
    var selectedId = ordered
            .where((e) => e.$1.name.trim() == current)
            .map((e) => e.$1.id)
            .firstOrNull ??
        '';
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('修改商品分类', style: TextStyle(fontSize: 16)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('当前分类：$current',
                    style: const TextStyle(
                        fontSize: 12, color: AppConstants.textSecondary)),
                const SizedBox(height: 8),
                Text('${store.name} 已有的分类（含子分类，只能选不能新增）：',
                    style: const TextStyle(
                        fontSize: 11, color: AppConstants.textSecondary)),
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView(
                    shrinkWrap: true,
                    children: ordered.map((e) {
                      final c = e.$1;
                      final depth = e.$3;
                      final sel = c.id == selectedId;
                      return ListTile(
                        dense: true,
                        visualDensity:
                            const VisualDensity(horizontal: 0, vertical: -4),
                        contentPadding:
                            EdgeInsets.only(left: 8 + depth * 18, right: 8),
                        // 用画的圆点代替图标字体，安卓/iOS 都一定显示
                        leading: SizedBox(
                          width: 20,
                          height: 20,
                          child: Center(
                            child: Container(
                              width: 16,
                              height: 16,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  width: 2,
                                  color: sel
                                      ? AppConstants.primaryColor
                                      : AppConstants.textSecondary,
                                ),
                              ),
                              child: sel
                                  ? Center(
                                      child: Container(
                                        width: 8,
                                        height: 8,
                                        decoration: const BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: AppConstants.primaryColor,
                                        ),
                                      ),
                                    )
                                  : null,
                            ),
                          ),
                        ),
                        title: Row(
                          children: [
                            if (depth > 0) ...[
                              const SizedBox(
                                width: 10,
                                height: 10,
                                child: CustomPaint(
                                  painter: _TriPainter(
                                      color: AppConstants.textSecondary),
                                ),
                              ),
                              const SizedBox(width: 3),
                            ],
                            Expanded(
                              child: Text(
                                c.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: depth > 0 ? 13 : 14,
                                  fontWeight: depth > 0
                                      ? FontWeight.normal
                                      : FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        selected: sel,
                        onTap: () => setDialogState(() => selectedId = c.id),
                      );
                    }).toList(),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  ModeService.instance.isHqMode
                      ? '总部模式：保存后写全部门店（各门店用自己的分类编号），分类不一致的也会被统一。'
                      : '门店模式：只修改勾选的门店。',
                  style: const TextStyle(
                      fontSize: 11, color: AppConstants.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                foregroundColor: Colors.white,
              ),
              onPressed: selectedId.isEmpty
                  ? null
                  : () {
                      final hit = ordered.where((e) => e.$1.id == selectedId);
                      if (hit.isEmpty) return;
                      final picked = hit.first;
                      Navigator.pop(ctx);
                      _syncCategoryChange(data, picked.$1.name, picked.$2);
                    },
              child: const Text('确定并同步'),
            ),
          ],
        ),
      ),
    );
  }

  /// 把新分类同步到各门店：每个门店按「分类路径」找到自己的 UID 再保存。
  Future<void> _syncCategoryChange(
      ProductData data, String newCategory, String newPath) async {
    final key = _productKey(data);
    final oldText = _categoryText(data);
    final target = newCategory.trim();
    if (target.isEmpty) {
      _showBanner('分类不能为空', isError: true);
      return;
    }
    // 总部模式下即使值相同也继续，用来统一各门店不一致的分类
    if (target == oldText && !ModeService.instance.isHqMode) {
      _showBanner('分类未变化');
      return;
    }
    // 总部模式：写全部门店（不勾选也同步，保证各店分类一致）
    // 门店模式：只写勾选的门店
    final hqMode = ModeService.instance.isHqMode;
    final targets = hqMode
        ? widget.configs.toList()
        : widget.configs.where((c) => c.enabled).toList();
    if (targets.isEmpty) {
      _showCopyableError('无法同步分类', '当前没有任何门店配置，请先在配置页添加并登录门店。');
      return;
    }
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再修改分类', isError: true);
      return;
    }
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步商品分类…', sticky: true);
    final noteLabel = '更新分类$target（原分类$oldText）';
    final errors = <String>[];
    final storeNotes = <String>[];
    var syncedCount = 0;
    try {
      for (final store in targets) {
        try {
          final cats = await widget.queryService.fetchStoreCategories(store);
          final ordered = _orderedCategories(cats.categories);
          StoreCategory? hit;
          for (final e in ordered) {
            if (e.$2 == newPath) {
              hit = e.$1;
              break;
            }
          }
          hit ??= ordered
              .where((e) => e.$1.name.trim() == target)
              .map((e) => e.$1)
              .firstOrNull;
          if (hit == null) {
            errors.add('${store.name}：该门店没有分类「$newPath」');
            storeNotes.add('${store.name}：缺少该分类');
            continue;
          }
          final err = await widget.queryService.updateProductCategory(
            store,
            barcode,
            categoryUid: hit.id,
            categoryName: hit.name,
            productUid: data.uid?.toString(),
          );
          if (err == null) {
            syncedCount++;
            storeNotes.add('${store.name}：成功');
          } else if (err == '未登录') {
            errors.add('${store.name}：未登录（请先在配置页登录该门店再试）');
            storeNotes.add('${store.name}：未登录');
          } else {
            errors.add('${store.name}：$err');
            storeNotes.add('${store.name}：$err');
          }
        } catch (e) {
          errors.add('${store.name}：$e');
          storeNotes.add('${store.name}：$e');
        }
      }
      if (!mounted) return;
      if (errors.isEmpty) {
        setState(() => _categoryOverrides[key] = target);
        _applyToLocalProducts((d) => d.copyWith(category: target));
        for (final store in targets) {
          try {
            await widget.queryService.updateProductOperationNote(
              store,
              barcode,
              opName,
              noteLabel,
              productUid: data.uid?.toString(),
              matchLabel: '更新分类',
            );
          } catch (_) {}
        }
        _showBanner('分类已更新为「$target」✓（$syncedCount 个门店）');
      } else {
        final storeSummary = storeNotes.map(_oneLine).join('\n');
        final report = '商品：${data.name}（条码 $barcode）\n'
            '新分类：$newPath\n'
            '原分类：$oldText\n'
            '当前模式：${ModeService.instance.isHqMode ? '总部模式' : '门店模式'}\n\n'
            '各门店结果：\n$storeSummary\n\n'
            '错误明细：\n${errors.join('\n')}';
        OperationLogService.add(
          store: '分类更新',
          action: '更新失败',
          barcode: barcode,
          detail: '商品：${data.name}（条码 $barcode）\n'
              '新分类：$newPath（原分类$oldText）\n'
              '各门店结果：\n$storeSummary',
          name: data.name,
          errorDetail: report,
        );
        _showCopyableError('分类更新失败', report);
      }
    } catch (e, st) {
      final report = '商品：${data.name}（条码 $barcode）\n'
          '新分类：$newPath\n'
          '异常：$e\n\n'
          '技术细节：\n$st';
      _showCopyableError('分类更新异常', report);
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 双击单位：只从该门店「已有的单位」里选（不支持自定义输入，避免银豹报错）
  Future<void> _showUnitEditor(ProductData data) async {
    // 高级设置里关掉了：入口图标已经不显示，这里静默忽略，不再弹提示
    if (!AdvancedSettingsService.instance.allowUnit) return;
    final key = _productKey(data);
    final current = _unitOverrides[key] ?? data.unit;
    final currentText = (current.isEmpty || current == '—') ? '' : current;
    // 单位列表取自第一个勾选的门店（总部模式下它就是官方同步的源店）
    final unitStore = widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
    if (unitStore == null) {
      _showCopyableError('无法修改单位', '当前没有可用门店配置，请先在配置页添加并登录门店。');
      return;
    }
    _showBanner('正在读取门店单位…', sticky: true);
    final res = await widget.queryService.fetchStoreUnits(unitStore);
    if (!mounted) return;
    final units = res.units;
    final unitErr = res.error ?? '';
    if (units.isEmpty) {
      _showBanner('读取单位失败', isError: true);
      _showCopyableError(
        '读取门店单位失败',
        '门店：${unitStore.name}\n'
            '原因：${unitErr.isEmpty ? '该门店还没有商品单位' : unitErr}\n\n'
            '单位只能从银豹后台已有的单位里选，请先在该门店「商品单位」里新增后再试。',
      );
      return;
    }
    _showBanner('已读取 ${units.length} 个单位');
    var selected = currentText;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('修改商品单位', style: TextStyle(fontSize: 16)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '当前单位：${currentText.isEmpty ? '无' : currentText}',
                  style: const TextStyle(
                      fontSize: 12, color: AppConstants.textSecondary),
                ),
                const SizedBox(height: 8),
                Text('${unitStore.name} 已有的单位（只能选，不能自己新增）：',
                    style: const TextStyle(
                        fontSize: 11, color: AppConstants.textSecondary)),
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 260),
                  child: ListView(
                    shrinkWrap: true,
                    children: units
                        .map((u) => ListTile(
                              dense: true,
                              leading: Icon(
                                u.$2 == selected
                                    ? Icons.radio_button_checked
                                    : Icons.radio_button_off,
                                color: u.$2 == selected
                                    ? AppConstants.primaryColor
                                    : AppConstants.textSecondary,
                              ),
                              title: Text(u.$2,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              selected: u.$2 == selected,
                              onTap: () =>
                                  setDialogState(() => selected = u.$2),
                            ))
                        .toList(),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  ModeService.instance.isHqMode
                      ? '保存后同步到全部门店，并写入一条操作记录。'
                      : '保存后同步到所有已勾选门店，并写入一条操作记录。',
                  style: const TextStyle(
                      fontSize: 11, color: AppConstants.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _showUnitDiagnostic(data);
              },
              child: const Text('诊断'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                foregroundColor: Colors.white,
              ),
              onPressed: selected.isEmpty
                  ? null
                  : () {
                      final v = selected;
                      Navigator.pop(ctx);
                      _syncUnitChange(data, v);
                    },
              child: const Text('确定并同步'),
            ),
          ],
        ),
      ),
    );
  }

  /// 单位字段诊断：把门店单位列表 + 商品里的单位字段原文 + 列表显示的单位
  /// 全部弹出来，可长按选中或点复制发给管理员
  Future<void> _showUnitDiagnostic(ProductData data) async {
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    final unitStore = widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
    if (unitStore == null || barcode.isEmpty) {
      _showCopyableError('无法诊断', '没有可用门店或条码为空。');
      return;
    }
    _showBanner('正在读取单位诊断…', sticky: true);
    final text = await widget.queryService.buildUnitDiagnostic(
        unitStore, barcode,
        productUid: data.uid?.toString());
    if (!mounted) return;
    _showBanner('诊断已生成');
    _showCopyableError('单位字段诊断（复制发给管理员）', text);
  }

  /// 把新单位同步到银豹，并更新本地所有门店卡片显示。
  /// 总部模式：先比对各门店单位 UID —— 一样则官方同步一次推全部门店（快）；
  /// 不一样（或某店没有该单位）则逐店更新，每店用各自的 UID（稳）。
  /// 门店模式：逐店 FindProduct+SaveProduct，只处理已勾选门店。
  /// 任何失败都弹「可复制」的报错窗口，并写进操作记录，事后也能翻出来。
  Future<void> _syncUnitChange(ProductData data, String newUnit) async {
    final key = _productKey(data);
    final current = _unitOverrides[key] ?? data.unit;
    final currentText = (current.isEmpty || current == '—') ? '' : current;
    if (newUnit.isEmpty) {
      _showBanner('单位不能为空', isError: true);
      return;
    }
    if (newUnit == currentText) {
      _showBanner('单位未变化');
      return;
    }
    final oldText = currentText.isEmpty ? '无' : currentText;

    final hqMode = ModeService.instance.isHqMode;
    final canOfficialSync =
        hqMode && widget.configs.every((c) => c.storeId.isNotEmpty);
    StoreConfig? hqSource;
    if (canOfficialSync) {
      hqSource = widget.configs.where((c) => c.enabled).firstOrNull ??
          widget.configs.firstOrNull;
    }
    final targetStores = hqMode
        ? <StoreConfig>[]
        : widget.configs.where((c) => c.enabled).toList();
    if (!canOfficialSync && targetStores.isEmpty) {
      _showCopyableError('无法同步单位', '没有勾选任何门店。请在门店卡片上勾选要同步的门店后重试。');
      return;
    }
    if (canOfficialSync && hqSource == null) {
      _showCopyableError('无法同步单位', '没有可用门店（门店配置为空或全部无门店ID）。');
      return;
    }

    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再修改单位', isError: true);
      return;
    }
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步商品单位…', sticky: true);
    final noteLabel = '更新单位$newUnit（原单位$oldText）';
    final errors = <String>[];
    final warnings = <String>[];
    final storeNotes = <String>[];
    var syncedCount = 0;
    final noteStores = <StoreConfig>[];
    try {
      if (canOfficialSync && hqSource != null) {
        final source = hqSource;
        final targets =
            widget.configs.where((c) => c.storeKey != source.storeKey).toList();
        final res = await widget.queryService.syncProductUnitToStores(
          source: source,
          targets: targets,
          barcode: barcode,
          unitName: newUnit,
          productUid: data.uid?.toString(),
          noteOperatorName: opName,
          noteActionLabel: noteLabel,
          noteMatchLabel: '更新单位',
        );
        if (res.globalErr != null) {
          errors.add('${source.name}：${res.globalErr}');
          storeNotes.add('${source.name}：${res.globalErr}');
        }
        for (final r in res.results) {
          if (r.$2 != null) {
            errors.add('${r.$1.name}：${r.$2}');
            storeNotes.add('${r.$1.name}：${r.$2}');
          } else {
            storeNotes.add('${r.$1.name}：成功');
          }
        }
        syncedCount = res.results.where((r) => r.$2 == null).length;
        if (res.repaired.isNotEmpty) {
          warnings.add('${res.repaired.map((s) => s.name).join('、')}'
              '单位编号与其他门店不同，已单独补写');
          // 补写的门店再写一次商品描述，保证描述与单位一致
          noteStores.addAll(res.repaired);
        }
      } else {
        for (final store in targetStores) {
          try {
            final err = await widget.queryService.updateProductUnit(
              store,
              barcode,
              unitName: newUnit,
              productUid: data.uid?.toString(),
            );
            if (err == null) {
              syncedCount++;
              storeNotes.add('${store.name}：成功');
            } else if (err == '未登录') {
              errors.add('${store.name}：未登录（请先在配置页登录该门店再试）');
              storeNotes.add('${store.name}：未登录');
            } else {
              errors.add('${store.name}：$err');
              storeNotes.add('${store.name}：$err');
            }
          } catch (e) {
            errors.add('${store.name}：$e');
            storeNotes.add('${store.name}：$e');
          }
        }
        noteStores.addAll(targetStores);
      }
      if (!mounted) return;
      if (errors.isEmpty) {
        setState(() => _unitOverrides[key] = newUnit);
        _applyToLocalProducts((d) => d.copyWith(unit: newUnit));
        final descErrors = <String>[];
        for (final store in noteStores) {
          try {
            final err = await widget.queryService.updateProductOperationNote(
              store,
              barcode,
              opName,
              noteLabel,
              productUid: data.uid?.toString(),
              matchLabel: '更新单位',
            );
            if (err != null && err != '未登录') {
              descErrors.add('${store.name}：$err');
            }
          } catch (e) {
            descErrors.add('${store.name}：$e');
          }
        }
        final tail = warnings.isEmpty ? '' : '（${warnings.join('；')}）';
        if (descErrors.isEmpty) {
          _showBanner('单位已更新为「$newUnit」✓$tail');
        } else {
          final descTxt = descErrors.map(_oneLine).join('\n');
          final report = '商品：${data.name}（条码 $barcode）\n'
              '新单位：$newUnit\n\n'
              '单位已经改成功，但操作记录没写进去：\n$descTxt';
          OperationLogService.add(
            store: '单位更新',
            action: '描述写入失败',
            barcode: barcode,
            detail: '商品：${data.name}（条码 $barcode）\n'
                '单位已改成功，但操作记录没写进去：\n$descTxt',
            name: data.name,
            errorDetail: descErrors.join('\n'),
          );
          _showCopyableError('单位已更新，但操作记录未写入', report);
        }
      } else {
        final storeSummary = storeNotes.map(_oneLine).join('\n');
        final report = '商品：${data.name}（条码 $barcode）\n'
            '新单位：$newUnit\n'
            '原单位：$oldText\n'
            '当前模式：${hqMode ? '总部模式' : '门店模式'}\n\n'
            '各门店结果：\n$storeSummary\n\n'
            '错误明细：\n${errors.join('\n')}';
        OperationLogService.add(
          store: '单位更新',
          action: '更新失败',
          barcode: barcode,
          detail: '商品：${data.name}（条码 $barcode）\n'
              '新单位：$newUnit（原单位$oldText）\n'
              '各门店结果：\n$storeSummary',
          name: data.name,
          errorDetail: report,
        );
        _showCopyableError('单位更新失败', report);
      }
    } catch (e, st) {
      final report = '商品：${data.name}（条码 $barcode）\n'
          '新单位：$newUnit\n'
          '异常：$e\n\n'
          '技术细节：\n$st';
      OperationLogService.add(
        store: '单位更新',
        action: '更新异常',
        barcode: barcode,
        detail: '商品：${data.name}（条码 $barcode）\n'
            '新单位：$newUnit\n异常：${_oneLine(e.toString())}',
        name: data.name,
        errorDetail: report,
      );
      if (mounted) _showCopyableError('单位更新出错', report);
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 把银豹里这个商品「扩展条码」的原始返回复制出来：
  /// 每条都带上长度，方便核对是不是多了看不见/多出来的字符（例如一个 -）
  Future<void> _showExtBarcodeRaw(
      StoreConfig store, String barcode, ProductData data) async {
    final (err, product, codes) = await widget.queryService
        .fetchProductExtBarcodes(store, barcode,
            productUid: data.uid?.toString());
    if (!mounted) return;
    if (err != null) {
      _showCopyableError(
          '读取扩展条码原文失败', '门店：${store.name}\n条码：$barcode\n原因：$err');
      return;
    }
    final desc = (product?['description'] ?? '').toString();
    final rawJson =
        jsonEncode(product == null ? null : product['productExtBarcodes']);
    final lines = <String>[];
    for (var i = 0; i < codes.length; i++) {
      final v = codes[i];
      lines.add('第${i + 1}条：长度=${v.length}，内容=[$v]');
    }
    final text = '门店：${store.name}\n'
        '主条码：$barcode（长度 ${barcode.length}）\n'
        '扩展条码条数：${codes.length}\n'
        '${lines.isEmpty ? '（没有扩展条码）' : lines.join('\n')}\n\n'
        '商品描述：\n${desc.isEmpty ? '（空）' : desc}\n\n'
        '银豹返回的原文 productExtBarcodes：\n$rawJson';
    _showCopyableError('扩展条码原文（复制发给管理员）', text);
  }

  /// 条码旁的「+」：给商品增加扩展条码（一品多码），按模式同步到门店
  Future<void> _showExtBarcodeEditor(ProductData data) async {
    // 高级设置里关掉了：入口图标已经不显示，这里静默忽略，不再弹提示
    if (!AdvancedSettingsService.instance.allowExtBarcode) return;
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    if (barcode.isEmpty) {
      _showBanner('条码为空，无法增加扩展条码', isError: true);
      return;
    }
    final readStore = widget.configs.where((c) => c.enabled).firstOrNull ??
        widget.configs.firstOrNull;
    if (readStore == null) {
      _showCopyableError('无法增加扩展条码', '当前没有可用门店配置，请先在配置页添加并登录门店。');
      return;
    }
    _showBanner('正在读取扩展条码…', sticky: true);
    final (err, product, existing) = await widget.queryService
        .fetchProductExtBarcodes(readStore, barcode,
            productUid: data.uid?.toString());
    if (!mounted) return;
    // 读完就把「正在读取…」这条提示收掉：之前关掉弹窗它还一直挂在顶部
    if (err == null) _showBanner('已读取扩展条码（${existing.length} 条）');
    if (err != null) {
      _showBanner('读取扩展条码失败', isError: true);
      _showCopyableError(
        '读取扩展条码失败',
        '门店：${readStore.name}\n'
            '条码：$barcode\n'
            '原因：$err',
      );
      return;
    }
    // 一行一个扩展条码：已有的直接填在输入框里，可以改、可以删
    final rows = <TextEditingController>[
      for (final c in existing) TextEditingController(text: c),
    ];
    // 一个都没有时先给一行空的，方便直接输入
    if (rows.isEmpty) rows.add(TextEditingController());
    // 弹窗关掉后统一销毁（删掉的也在里面）
    final allRows = <TextEditingController>[...rows];
    String? rowError;

    final dialog = showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('扩展条码', style: TextStyle(fontSize: 16)),
          // 宽度铺满屏幕：条码数字长，默认宽度看不全
          insetPadding: const EdgeInsets.symmetric(vertical: 24),
          contentPadding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '主条码：$barcode',
                  style: const TextStyle(
                      fontSize: 12, color: AppConstants.textSecondary),
                ),
                const SizedBox(height: 2),
                Text(
                  '扩展条码（一行一个，可改可删）：',
                  style: const TextStyle(
                      fontSize: 12, color: AppConstants.textSecondary),
                ),
                const SizedBox(height: 6),
                ...rows.asMap().entries.map((e) => Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: e.value,
                              textInputAction: TextInputAction.next,
                              // 安卓上点条码输入框默认给数字键盘（条码基本都是数字，也可以扫码/粘贴）；
                              // iOS 同样是数字优先，但带 ABC 键可以切字母
                              keyboardType: AppConstants.numberKeyboard(),
                              decoration: InputDecoration(
                                hintText: '扩展条码',
                                isDense: true,
                                border: const OutlineInputBorder(),
                                suffixIcon: IconButton(
                                  tooltip: '扫码识别条码',
                                  icon: const Icon(Icons.qr_code_scanner,
                                      size: 20),
                                  onPressed: () =>
                                      _scanIntoExtBarcodeField(e.value),
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '删除这条',
                            icon: const Icon(Icons.delete_outline,
                                size: 20, color: Colors.red),
                            onPressed: () => setDialogState(() {
                              rows.removeAt(e.key);
                              rowError = null;
                            }),
                          ),
                        ],
                      ),
                    )),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => setDialogState(() {
                      final c = TextEditingController();
                      rows.add(c);
                      allRows.add(c);
                      rowError = null;
                    }),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('增加一条'),
                  ),
                ),
                if (rowError != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      rowError!,
                      style: const TextStyle(fontSize: 12, color: Colors.red),
                    ),
                  ),
                Text(
                  '只能由数字、字母、_ - * / 组成，最长 32 位；不能和主条码重复。\n'
                  '${ModeService.instance.isHqMode ? '保存后同步到全部门店（总部模式走官方同步，速度快），并写入一条操作记录。' : '保存后同步到所有已勾选门店，并写入一条操作记录。'}',
                  style: const TextStyle(
                      fontSize: 11, color: AppConstants.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => _showExtBarcodeRaw(readStore, barcode, data),
              child: const Text('复制原文'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                foregroundColor: Colors.white,
              ),
              onPressed: () {
                final (codes, err2) = _collectExtBarcodeRows(rows);
                if (err2 != null) {
                  setDialogState(() => rowError = err2);
                  return;
                }
                final dupMain = codes.where((c) => c == barcode).toList();
                if (dupMain.isNotEmpty) {
                  setDialogState(
                      () => rowError = '扩展条码不能和主条码重复：${dupMain.join('、')}');
                  return;
                }
                Navigator.pop(ctx);
                if (_sameBarcodeList(codes, existing)) {
                  _showBanner('扩展条码没有改动');
                  return;
                }
                _syncExtBarcodeChange(data, existing, product, codes);
              },
              child: const Text('保存并同步'),
            ),
          ],
        ),
      ),
    );
    unawaited(dialog.whenComplete(() {
      for (final c in allRows) {
        c.dispose();
      }
    }));
  }

  /// 两个扩展条码列表是否完全一样（顺序也要一致）
  static bool _sameBarcodeList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 扫条码后把结果填进扩展条码输入框（可连着扫多个，自动用逗号隔开）
  Future<void> _scanIntoExtBarcodeField(
      TextEditingController controller) async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => ScannerView(
          onDetect: (b) => Navigator.pop(context, b),
          onClose: () => Navigator.pop(context),
        ),
      ),
    );
    if (!mounted) return;
    final v = (scanned ?? '').trim();
    if (v.isEmpty) return;
    // 重新扫码时直接覆盖旧内容，避免上一次错误的条码残留在输入框里
    controller.text = v;
    controller.selection =
        TextSelection.fromPosition(TextPosition(offset: v.length));
  }

  /// 收集所有输入框里的扩展条码：空行=不要了；自动去重。
  /// 返回 (最终列表, 错误提示)，错误提示不为空时列表无效。
  static (List<String>, String?) _collectExtBarcodeRows(
      List<TextEditingController> rows) {
    final out = <String>[];
    for (final c in rows) {
      final v = c.text.trim();
      if (v.isEmpty) continue;
      final vErr = QueryService.validateExtBarcode(v);
      if (vErr != null) return (const <String>[], '$vErr：$v');
      if (out.contains(v)) continue;
      out.add(v);
    }
    return (out, null);
  }

  /// 把新增的扩展条码同步到银豹。
  /// 总部模式：只改源店，再用官方「同步商品到门店」把「扩展条码」一次推给全部门店（快）；
  /// 门店模式：逐店 FindProduct+SaveProduct，只处理已勾选门店。
  /// 任何失败都弹「可复制」的报错窗口，并写进操作记录，事后也能翻出来。
  Future<void> _syncExtBarcodeChange(
    ProductData data,
    List<String> existing,
    Map<String, dynamic>? product,
    List<String> codes,
  ) async {
    final hqMode = ModeService.instance.isHqMode;
    final canOfficialSync =
        hqMode && widget.configs.every((c) => c.storeId.isNotEmpty);
    StoreConfig? hqSource;
    if (canOfficialSync) {
      hqSource = widget.configs.where((c) => c.enabled).firstOrNull ??
          widget.configs.firstOrNull;
    }
    final targetStores = hqMode
        ? <StoreConfig>[]
        : widget.configs.where((c) => c.enabled).toList();
    if (!canOfficialSync && targetStores.isEmpty) {
      _showCopyableError('无法增加扩展条码', '没有勾选任何门店。请在门店卡片上勾选要同步的门店后重试。');
      return;
    }
    if (canOfficialSync && hqSource == null) {
      _showCopyableError('无法增加扩展条码', '没有可用门店（门店配置为空或全部无门店ID）。');
      return;
    }
    final opName = await _ensureOperatorName();
    if (opName == null) {
      _showBanner('请填写操作员姓名后再增加扩展条码', isError: true);
      return;
    }
    final barcode =
        data.barcode.isNotEmpty ? data.barcode : _lastResult?.barcode ?? '';
    if (!mounted) return;
    setState(() => _syncingProductData = true);
    _showBanner('正在同步扩展条码…', sticky: true);
    final errors = <String>[];
    final storeNotes = <String>[];
    var syncedCount = 0;
    // 门店模式：每家店的商品描述行各不相同（原条码可能不一样），HQ 模式由官方同步写描述
    final noteStores = <(StoreConfig, String)>[];
    try {
      if (canOfficialSync && hqSource != null) {
        final source = hqSource;
        final targets =
            widget.configs.where((c) => c.storeKey != source.storeKey).toList();
        final noteLabel = QueryService.extBarcodeNoteLabel(codes, existing);
        final (gErr, results) =
            await widget.queryService.syncProductExtBarcodesToStores(
          source: source,
          targets: targets,
          barcode: barcode,
          codes: codes,
          product: product,
          productUid: data.uid?.toString(),
          noteOperatorName: opName,
          noteActionLabel: noteLabel,
          noteMatchLabel: '更新扩展条码',
        );
        if (gErr != null) {
          errors.add('${source.name}：$gErr');
          storeNotes.add('${source.name}：$gErr');
        }
        for (final r in results) {
          if (r.$2 != null) {
            errors.add('${r.$1.name}：${r.$2}');
            storeNotes.add('${r.$1.name}：${r.$2}');
          } else {
            storeNotes.add('${r.$1.name}：成功');
          }
        }
        syncedCount = results.where((r) => r.$2 == null).length;
      } else {
        for (final store in targetStores) {
          try {
            final (err, before) =
                await widget.queryService.updateProductExtBarcodes(
              store,
              barcode,
              codes: codes,
              productUid: data.uid?.toString(),
            );
            if (err == null) {
              syncedCount++;
              storeNotes.add('${store.name}：成功');
              noteStores.add(
                  (store, QueryService.extBarcodeNoteLabel(codes, before)));
            } else if (err == '未登录') {
              errors.add('${store.name}：未登录（请先在配置页登录该门店再试）');
              storeNotes.add('${store.name}：未登录');
            } else {
              errors.add('${store.name}：$err');
              storeNotes.add('${store.name}：$err');
            }
          } catch (e) {
            errors.add('${store.name}：$e');
            storeNotes.add('${store.name}：$e');
          }
        }
      }
      if (!mounted) return;
      if (errors.isEmpty) {
        final descErrors = <String>[];
        for (final (store, label) in noteStores) {
          try {
            final err = await widget.queryService.updateProductOperationNote(
              store,
              barcode,
              opName,
              label,
              productUid: data.uid?.toString(),
              matchLabel: '更新扩展条码',
            );
            if (err != null && err != '未登录') {
              descErrors.add('${store.name}：$err');
            }
          } catch (e) {
            descErrors.add('${store.name}：$e');
          }
        }
        final scope = canOfficialSync ? widget.configs.length : syncedCount;
        if (descErrors.isEmpty) {
          final actionWord = codes.isEmpty ? '扩展条码已全部删除' : '扩展条码已更新';
          _showBanner('$actionWord，同步 $scope 家门店 ✓');
        } else {
          final descTxt = descErrors.map(_oneLine).join('\n');
          final report = '商品：${data.name}（条码 $barcode）\n'
              '扩展条码：${codes.isEmpty ? '无' : codes.join('、')}\n\n'
              '扩展条码已经加成功，但操作记录没写进去：\n$descTxt';
          OperationLogService.add(
            store: '扩展条码',
            action: '描述写入失败',
            barcode: barcode,
            detail: '商品：${data.name}（条码 $barcode）\n'
                '扩展条码已加成功，但操作记录没写进去：\n$descTxt',
            name: data.name,
            errorDetail: descErrors.join('\n'),
          );
          _showCopyableError('扩展条码已增加，但操作记录未写入', report);
        }
      } else {
        final storeSummary = storeNotes.map(_oneLine).join('\n');
        final report = '商品：${data.name}（条码 $barcode）\n'
            '扩展条码：${codes.isEmpty ? '无' : codes.join('、')}\n'
            '原有扩展条码：${existing.isEmpty ? '无' : existing.join('、')}\n'
            '当前模式：${hqMode ? '总部模式' : '门店模式'}\n\n'
            '各门店结果：\n$storeSummary\n\n'
            '错误明细：\n${errors.join('\n')}';
        OperationLogService.add(
          store: '扩展条码',
          action: '更新失败',
          barcode: barcode,
          detail: '商品：${data.name}（条码 $barcode）\n'
              '扩展条码：${codes.isEmpty ? '无' : codes.join('、')}\n'
              '各门店结果：\n$storeSummary',
          name: data.name,
          errorDetail: report,
        );
        _showCopyableError('扩展条码增加失败', report);
      }
    } catch (e, st) {
      final report = '商品：${data.name}（条码 $barcode）\n'
          '扩展条码：${codes.isEmpty ? '无' : codes.join('、')}\n'
          '异常：$e\n\n'
          '技术细节：\n$st';
      OperationLogService.add(
        store: '扩展条码',
        action: '更新异常',
        barcode: barcode,
        detail: '商品：${data.name}（条码 $barcode）\n'
            '扩展条码：${codes.isEmpty ? '无' : codes.join('、')}\n'
            '异常：${_oneLine(e.toString())}',
        name: data.name,
        errorDetail: report,
      );
      if (mounted) _showCopyableError('扩展条码增加出错', report);
    } finally {
      if (mounted) setState(() => _syncingProductData = false);
    }
  }

  /// 操作记录里只留一行结论，完整报错放 errorDetail（卡片里点开可复制）
  static String _oneLine(String text, {int maxChars = 100}) {
    final line = text.split('\n').first.trim();
    return line.length <= maxChars ? line : '${line.substring(0, maxChars)}…';
  }

  /// 可复制的报错弹窗（长报错不要只留一句提示）
  void _showCopyableError(String title, String detail) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.error_outline, color: Colors.red, size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(title, style: const TextStyle(fontSize: 16)),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            detail,
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              if (ctx.mounted) Navigator.pop(ctx);
              if (mounted) _showBanner('报错内容已复制');
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制'),
          ),
        ],
      ),
    );
  }

  void _showSourcePicker(String targetKey) {
    final keys = _getStoreKeys();
    final otherKeys = keys.where((k) => k != targetKey).toList();

    final storeNames = <String, String>{};
    if (_lastResult != null) {
      for (final k in keys) {
        storeNames[k] = _lastResult!.stores[k]?.storeName ?? k;
      }
    }

    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '从哪个店调出到「${storeNames[targetKey] ?? targetKey}」？',
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
            ),
            ...otherKeys.map((k) => ListTile(
                  leading: const Icon(Icons.arrow_forward, color: Colors.red),
                  title: Text(storeNames[k] ?? k),
                  subtitle: _lastResult?.stores[k]?.data?.stock != null
                      ? Text(
                          '当前库存: ${_formatStockStr(_lastResult!.stores[k]!.data!.stock)} ${_lastResult!.stores[k]!.data!.unit}')
                      : null,
                  onTap: () {
                    Navigator.pop(ctx);
                    setState(() {
                      _transferTarget = targetKey;
                      _transferSource = k;
                      _transferQty = 1;
                    });
                  },
                )),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('取消'),
              onTap: () => Navigator.pop(ctx),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  String _formatStockStr(double? stock) {
    if (stock == null) return '—';
    if (stock == stock.roundToDouble()) return stock.toInt().toString();
    return stock.toStringAsFixed(2);
  }

  /// 给单个门店写一条库存类操作记录（[line] 是整行文字，[matchKey] 用于覆盖同类行）
  /// 写一条库存记录到某家门店的商品描述。返回 null = 成功，否则返回失败原因
  /// （以前失败是静默吞掉的，结果出现「只写进一条、两边描述不一致」都查不出来）。
  Future<String?> _writeStockNote(
    StoreConfig store,
    String barcode,
    String line,
    String matchKey,
    String opName,
    String? productUid,
  ) async {
    try {
      return await widget.queryService.updateProductOperationNote(
        store,
        barcode,
        opName,
        line,
        productUid: productUid,
        matchLabel: matchKey,
        // 同一家门店那一行优先；没有就顶掉「没有门店标识」的老库存行
        alsoMatch: QueryService.isUnlabeledStockNote,
        dropMatcher: (l) =>
            l.contains('更新全部库存') || QueryService.isUnlabeledStockNote(l),
      );
    } catch (e) {
      return '$e';
    }
  }

  Future<void> _confirmTransfer() async {
    HapticFeedback.mediumImpact();
    if (!AdvancedSettingsService.instance.allowStock) return;
    if (_transferQty == 0 || _lastResult == null) return;
    final qty = _transferQty.abs();
    final keys = _getStoreKeys();

    String targetKey, sourceKey;
    if (keys.length == 2) {
      if (_transferQty > 0) {
        targetKey = keys[0];
        sourceKey = keys[1];
      } else {
        targetKey = keys[1];
        sourceKey = keys[0];
      }
    } else {
      targetKey = _transferTarget!;
      sourceKey = _transferSource!;
    }

    final targetResult = _lastResult!.stores[targetKey];
    final sourceResult = _lastResult!.stores[sourceKey];
    if (targetResult == null || sourceResult == null) return;

    final targetConfig = _findConfig(targetResult.storeName);
    final sourceConfig = _findConfig(sourceResult.storeName);
    if (targetConfig == null || sourceConfig == null) {
      if (mounted) {
        _showBanner('找不到门店配置', isError: true);
      }
      return;
    }

    final barcode = (_lastResult!.stores.values
            .firstWhere((s) => s.data?.barcode.isNotEmpty == true,
                orElse: () => _lastResult!.stores.values.first)
            .data
            ?.barcode ??
        _lastResult!.barcode);
    if (barcode.isEmpty) return;

    // 调货也会改库存，需要操作员姓名写商品描述（已保存过则不弹窗）
    final opName = await _ensureOperatorName();
    if (opName == null) {
      if (mounted) _showBanner('请填写操作员姓名后再调货', isError: true);
      return;
    }

    setState(() => _querying = true);

    // 调货一律走「来源店库存 -qty、目标店库存 +qty」两步直改各自门店库存，
    // 不再走银豹货流调出单（总店模式也一样）
    {
      final srcData = sourceResult.data;
      final tgtData = targetResult.data;
      if (srcData == null ||
          tgtData == null ||
          srcData.stock == null ||
          tgtData.stock == null) {
        if (mounted) {
          setState(() => _querying = false);
          _showBanner('门店库存数据缺失，无法调货', isError: true);
        }
        return;
      }
      final srcStock = srcData.stock!;
      final tgtStock = tgtData.stock!;
      final newSrcStock = srcStock - qty;
      final newTgtStock = tgtStock + qty;

      // 先减来源店，成功后再加目标店；目标店失败时回滚来源店，避免两边不一致
      final srcErr = await widget.queryService.updateProductStock(
        sourceConfig,
        barcode,
        newSrcStock,
        productUid: srcData.uid?.toString(),
      );
      var rollbackMsg = '';
      String? tgtErr;
      if (srcErr == null) {
        tgtErr = await widget.queryService.updateProductStock(
          targetConfig,
          barcode,
          newTgtStock,
          productUid: tgtData.uid?.toString(),
        );
        if (tgtErr != null) {
          // 目标店加库存失败 → 尝试把来源店恢复原值
          final rbErr = await widget.queryService.updateProductStock(
            sourceConfig,
            barcode,
            srcStock,
            productUid: srcData.uid?.toString(),
          );
          rollbackMsg =
              rbErr == null ? '；已回滚来源店库存' : '；来源店已减 $qty 件，回滚失败请手动核对（$rbErr）';
        }
      }
      if (mounted) {
        setState(() => _querying = false);
        if (srcErr == null && tgtErr == null) {
          _cancelTransfer();
          _showBanner(
              '调货成功: ${sourceResult.storeName} → ${targetResult.storeName} ($qty件)');
          OperationLogService.add(
            store: '${sourceResult.storeName} → ${targetResult.storeName}',
            action: '调货',
            barcode: barcode,
            detail: '调出 $qty 件',
          );
          // 门店模式调货＝直接改两店库存。
          // 两条记录（调出店一行、调入店一行）要写到「两家门店」的商品描述里，
          // 这样两个门店看到的描述内容一致；以前各写各的，两边就对不上了。
          final srcLabel = _storeLabelForDesc(sourceConfig);
          final tgtLabel = _storeLabelForDesc(targetConfig);
          final srcLine =
              '更新${srcLabel}库存${_fmtNum(newSrcStock)}（原库存${_fmtNum(srcStock)}）';
          final tgtLine =
              '更新${tgtLabel}库存${_fmtNum(newTgtStock)}（原库存${_fmtNum(tgtStock)}）';
          // 同一家门店必须「一条写完再写另一条」：否则两次读-改-写并发，
          // 后写的那次可能基于旧描述，把刚写进去的那行覆盖掉。
          final noteErrors = <String>[];
          Future<void> writeBothNotes(
              StoreConfig cfg, String? uid, String storeName) async {
            final e1 = await _writeStockNote(
                cfg, barcode, srcLine, '更新${srcLabel}库存', opName, uid);
            if (e1 != null) noteErrors.add('$storeName：$e1');
            final e2 = await _writeStockNote(
                cfg, barcode, tgtLine, '更新${tgtLabel}库存', opName, uid);
            if (e2 != null) noteErrors.add('$storeName：$e2');
          }

          await Future.wait([
            writeBothNotes(
                sourceConfig, srcData.uid?.toString(), sourceResult.storeName),
            writeBothNotes(
                targetConfig, tgtData.uid?.toString(), targetResult.storeName),
          ]);
          if (noteErrors.isNotEmpty) {
            final detail = '操作：调货（记录要写到调出店、调入店两家）\n'
                '条码：$barcode\n'
                '调货：${sourceResult.storeName} → ${targetResult.storeName}，$qty 件\n'
                '操作员：$opName\n'
                '时间：${DateTime.now()}\n\n'
                '两家门店各自要写两行（调出店一行、调入店一行）。\n'
                '没写进去的：\n${noteErrors.join('\n')}';
            _showCopyableError('调货已完成，但部分商品描述没写入', detail);
          }
          _query(barcode);
        } else {
          final parts = <String>[
            if (srcErr != null) '${sourceResult.storeName} 减库存失败：$srcErr',
            if (tgtErr != null) '${targetResult.storeName} 加库存失败：$tgtErr',
          ];
          _showTransferFailDialog(
            barcode: barcode,
            sourceName: sourceResult.storeName,
            targetName: targetResult.storeName,
            qty: qty,
            error: parts.join('；') + rollbackMsg,
          );
        }
      }
      return;
    }
  }

  void _showTransferFailDialog({
    required String barcode,
    required String sourceName,
    required String targetName,
    required int qty,
    required String error,
  }) {
    final now = DateTime.now();
    final timeStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';

    final report = StringBuffer();
    report.writeln('【调货失败通知】');
    report.writeln('时间: $timeStr');
    report.writeln('条码: $barcode');
    report.writeln('数量: $qty 件');
    report.writeln('---');
    report.writeln('调出: $sourceName');
    report.writeln('调入: $targetName');
    report.writeln('错误: $error');

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.error_outline, color: Colors.red, size: 20),
            SizedBox(width: 8),
            Text('调货失败', style: TextStyle(fontSize: 16)),
          ],
        ),
        content: SingleChildScrollView(
          child: Text(
            report.toString(),
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
          TextButton.icon(
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                final dir = Directory.systemTemp;
                final file = File('${dir.path}/调货失败_$barcode.txt');
                await file.writeAsString(report.toString());
                await Share.shareXFiles(
                  [XFile(file.path)],
                  subject: '调货失败通知 $barcode',
                );
              } catch (_) {
                _showBanner('分享失败，请截图发送', isError: true);
              }
            },
            icon: const Icon(Icons.share, size: 16),
            label: const Text('分享给管理员'),
          ),
        ],
      ),
    );
  }

  StoreConfig? _findConfig(String storeName) {
    for (final c in widget.configs) {
      if (c.name == storeName) return c;
    }
    return null;
  }

  // ==================== 错误卡片 ====================

  Widget _buildErrorCard(String error) {
    final e = error.toLowerCase();
    final isNetwork = e.contains('socket') ||
        e.contains('连接') ||
        e.contains('timeout') ||
        e.contains('超时') ||
        e.contains('network') ||
        e.contains('failed host lookup') ||
        e.contains('connection');
    final shown =
        isNetwork ? '网络错误：连接不上服务器，请检查手机网络或门店服务器。\n原始错误：$error' : error;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        color: AppConstants.errorColor.withValues(alpha: 0.1),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              const Icon(Icons.error_outline,
                  color: AppConstants.errorColor, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  shown,
                  style: const TextStyle(
                    color: AppConstants.errorColor,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ==================== 登录状态区 ====================

  Widget _buildSessionSection() {
    final visibleConfigs = widget.configs.where((c) => c.enabled).toList();
    final loggedInCount = _loginStatuses.values.where((v) => v).length;
    final totalCount = visibleConfigs.length;

    return Card(
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
        side: BorderSide(color: AppConstants.dividerColor),
      ),
      child: ExpansionTile(
        title: Row(
          children: [
            Icon(
              totalCount > 0 && loggedInCount == totalCount
                  ? Icons.check_circle
                  : Icons.info_outline,
              size: 16,
              color: totalCount > 0 && loggedInCount == totalCount
                  ? AppConstants.successColor
                  : AppConstants.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              '登录状态（$loggedInCount/$totalCount）',
              style: const TextStyle(
                fontSize: 13,
                color: AppConstants.textSecondary,
              ),
            ),
          ],
        ),
        dense: true,
        initiallyExpanded: totalCount > 0 && loggedInCount < totalCount,
        children: [
          if (visibleConfigs.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, 10),
              child: Text(
                '暂无门店配置，请切换到「配置」Tab 添加',
                style:
                    TextStyle(fontSize: 12, color: AppConstants.textSecondary),
              ),
            )
          else
            ...visibleConfigs.map((config) {
              final loggedIn = _loginStatuses[config.storeKey] ?? false;
              return Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                child: Row(
                  children: [
                    Icon(
                      loggedIn ? Icons.check_circle : Icons.cancel,
                      size: 14,
                      color: loggedIn
                          ? AppConstants.successColor
                          : AppConstants.errorColor,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        config.name,
                        style: const TextStyle(fontSize: 12),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      loggedIn ? '已登录' : '未登录',
                      style: TextStyle(
                        fontSize: 11,
                        color: loggedIn
                            ? AppConstants.successColor
                            : AppConstants.errorColor,
                      ),
                    ),
                  ],
                ),
              );
            }),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

/// 电脑打印弹窗（仅数量 + 价格勾选，JSON 已预生成）
class _PcPrintDialog extends StatefulWidget {
  final String json;
  final String pcAddr;
  final void Function(String? error)? onResult;
  const _PcPrintDialog(
      {required this.json, required this.pcAddr, this.onResult});
  @override
  State<_PcPrintDialog> createState() => _PcPrintDialogState();
}

class _PcPrintDialogState extends State<_PcPrintDialog> {
  final _qtyCtrl = TextEditingController(text: '1');
  bool _showPrice = false;
  bool _busy = false;
  late String _json;
  String _templateId = '';

  @override
  void initState() {
    super.initState();
    _templateId =
        RegExp(r'"templateId":"([^"]*)"').firstMatch(widget.json)?.group(1) ??
            '';
    _json = widget.json;
    _loadPriceMemory();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _qtyCtrl.selection =
          TextSelection(baseOffset: 0, extentOffset: _qtyCtrl.text.length);
    });
  }

  @override
  void dispose() {
    _qtyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPriceMemory() async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'pc_print_sp_$_templateId';
    if (mounted) setState(() => _showPrice = prefs.getBool(key) ?? false);
  }

  Future<void> _savePriceMemory(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('pc_print_sp_$_templateId', v);
  }

  Future<void> _doPrint() async {
    HapticFeedback.mediumImpact();
    final qty = int.tryParse(_qtyCtrl.text) ?? 1;
    if (qty < 1) return;
    // 更新数量+价格
    _json = _json.replaceAll(RegExp(r'"showPrice":"[01]"'),
        '"showPrice":"${_showPrice ? "1" : "0"}"');
    _json = _json.replaceAll(RegExp(r'"qty":"\d+"'), '"qty":"$qty"');
    setState(() => _busy = true);
    try {
      final parts = widget.pcAddr.split(':');
      final ip = parts[0];
      final pt = int.tryParse(parts.length > 1 ? parts[1] : '18888') ?? 18888;
      final body = utf8.encode(_json);
      final all = utf8.encode('POST / HTTP/1.1\r\n'
              'Host: ${widget.pcAddr}\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              'Connection: close\r\n'
              '\r\n') +
          body;
      final s =
          await Socket.connect(ip, pt, timeout: const Duration(seconds: 5));
      s.add(all);
      await s.flush();
      await s.close();
      if (mounted) {
        Navigator.pop(context);
        widget.onResult?.call(null);
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        widget.onResult?.call('连接失败: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('打印', style: TextStyle(fontSize: 16)),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Row(children: [
          const Text('数量:',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          const SizedBox(width: 12),
          SizedBox(
              width: 100,
              child: TextField(
                controller: _qtyCtrl,
                keyboardType: AppConstants.numberKeyboard(),
                autofocus: true,
                decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    border: OutlineInputBorder()),
                onSubmitted: (_) => _doPrint(),
              )),
          if (_json.contains('"showPrice"')) ...[
            const SizedBox(width: 16),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Checkbox(
                  value: _showPrice,
                  onChanged: (v) {
                    setState(() {
                      _showPrice = v ?? true;
                      _qtyCtrl.selection = TextSelection(
                          baseOffset: 0, extentOffset: _qtyCtrl.text.length);
                    });
                    _savePriceMemory(v ?? true);
                  },
                  visualDensity: VisualDensity.compact),
              const Text('价格', style: TextStyle(fontSize: 13)),
            ]),
          ],
        ]),
      ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        ElevatedButton(
          onPressed: _busy ? null : _doPrint,
          style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF1976D2),
              foregroundColor: Colors.white),
          child: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white))
              : const Text('打印'),
        ),
      ],
    );
  }
}

/// 缓存优先的商品图片：内存→磁盘→网络，未命中时后台下载后显示
class _CachedImage extends StatefulWidget {
  final String url;
  final BoxFit fit;
  final double? width;
  final double? height;
  final double radius;
  final int? decodeWidth;
  final int? decodeHeight;
  final Widget placeholder;
  const _CachedImage({
    required this.url,
    this.fit = BoxFit.cover,
    this.width,
    this.height,
    this.radius = 8,
    this.decodeWidth,
    this.decodeHeight,
    this.placeholder = const Icon(Icons.image_outlined,
        size: 28, color: AppConstants.textSecondary),
  });

  @override
  State<_CachedImage> createState() => _CachedImageState();
}

class _CachedImageState extends State<_CachedImage> {
  Uint8List? _bytes;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _CachedImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _bytes = null;
      _done = false;
      _load();
    }
  }

  Future<void> _load() async {
    final full = widget.url.startsWith('http')
        ? widget.url
        : 'https://img.pospal.cn${widget.url}';
    final bytes = await ProductImageCache.loadBytes(full);
    if (!mounted) return;
    setState(() {
      _bytes = bytes;
      _done = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final child = _bytes != null
        ? Image.memory(_bytes!,
            fit: widget.fit,
            gaplessPlayback: true,
            cacheWidth: widget.decodeWidth,
            cacheHeight: widget.decodeHeight)
        : (_done
            ? widget.placeholder
            : const Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ));
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: SizedBox(
        width: widget.width,
        height: widget.height,
        child: child,
      ),
    );
  }
}

/// 多个门店中的同一个候选商品（含各门店库存，避免互相覆盖）
class _CandidateChoice {
  ProductData product;
  final Map<String, double?> storeStocks;
  final Map<String, String> storeNamesOfMatch;

  _CandidateChoice({
    required this.product,
    required this.storeStocks,
    required this.storeNamesOfMatch,
  });
}

/// 多条匹配商品选择弹窗
class _CandidatePickerDialog extends StatefulWidget {
  final String title;
  final List<_CandidateChoice> entries;
  final Map<String, String> storeNames;

  const _CandidatePickerDialog({
    required this.title,
    required this.entries,
    required this.storeNames,
  });

  @override
  State<_CandidatePickerDialog> createState() => _CandidatePickerDialogState();
}

enum _CandidateSortField { none, price, stock, time }

class _CandidatePickerDialogState extends State<_CandidatePickerDialog> {
  _CandidateSortField _sortField = _CandidateSortField.none;
  bool _sortDesc = true;

  /// 当前正在放大的图片 URL（null = 正常列表）
  String? _previewUrl;

  /// 升/降比较（空值永远排最后）
  int _cmp(double? a, double? b) {
    if (a == null && b == null) return 0;
    if (a == null) return 1;
    if (b == null) return -1;
    final r = a.compareTo(b);
    return _sortDesc ? -r : r;
  }

  double? _totalStock(_CandidateChoice e) {
    var sum = 0.0;
    var any = false;
    for (final v in e.storeStocks.values) {
      if (v != null) {
        sum += v;
        any = true;
      }
    }
    return any ? sum : null;
  }

  DateTime? _createdAt(ProductData p) {
    final raw = p.createDate.trim();
    if (raw.isEmpty) return null;
    return DateTime.tryParse(raw.replaceAll('.', '-').replaceAll('/', '-'));
  }

  List<_CandidateChoice> get _sorted {
    final list = [...widget.entries];
    if (_sortField == _CandidateSortField.price) {
      list.sort((a, b) => _cmp(a.product.sellPrice, b.product.sellPrice));
    } else if (_sortField == _CandidateSortField.stock) {
      list.sort((a, b) => _cmp(_totalStock(a), _totalStock(b)));
    } else if (_sortField == _CandidateSortField.time) {
      list.sort((a, b) {
        final x = _createdAt(a.product);
        final y = _createdAt(b.product);
        if (x == null && y == null) return 0;
        if (x == null) return 1;
        if (y == null) return -1;
        final r = x.compareTo(y);
        return _sortDesc ? -r : r;
      });
    }
    return list;
  }

  Widget _sortChip(String label, _CandidateSortField field) {
    final active = _sortField == field;
    final text = (field == _CandidateSortField.none)
        ? label
        : (active ? '$label${_sortDesc ? '↓' : '↑'}' : label);
    return ChoiceChip(
      label: Text(text, style: const TextStyle(fontSize: 12)),
      selected: active,
      visualDensity: VisualDensity.compact,
      onSelected: (_) {
        setState(() {
          if (field == _CandidateSortField.none) {
            _sortField = _CandidateSortField.none;
            _sortDesc = true;
          } else if (_sortField != field) {
            // 第一次点某个字段 = 降序
            _sortField = field;
            _sortDesc = true;
          } else {
            // 再点同一个按钮 = 升序/降序来回切
            _sortDesc = !_sortDesc;
          }
        });
      },
    );
  }

  /// 一行内容（多结果列表用）
  Widget _kvLine(String text, {Color? color, bool bold = false}) {
    return Padding(
      padding: EdgeInsets.zero,
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          height: 1.15,
          color: color,
          fontWeight: bold ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final entries = _sorted;
    final size = MediaQuery.sizeOf(context);
    return Dialog(
      // 贴底显示：宽度铺满，高度从下往上占屏幕 2/3
      alignment: Alignment.bottomCenter,
      insetPadding: EdgeInsets.zero,
      backgroundColor: Colors.transparent,
      child: Container(
        width: double.infinity,
        height: size.height * 0.78,
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 8, 0),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(widget.title,
                              style: const TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w600)),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(context),
                          tooltip: '关闭',
                          icon: const Icon(Icons.close, size: 20),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _sortChip('默认', _CandidateSortField.none),
                        _sortChip('售价', _CandidateSortField.price),
                        _sortChip('库存', _CandidateSortField.stock),
                        _sortChip('时间', _CandidateSortField.time),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Divider(height: 1),
                  Expanded(
                    child: ListView.separated(
                      itemCount: entries.length,
                      separatorBuilder: (_, __) =>
                          const Divider(height: 1, indent: 12, endIndent: 12),
                      itemBuilder: (ctx, i) {
                        final entry = entries[i];
                        final p = entry.product;
                        final stockParts = entry.storeStocks.entries.map((e) {
                          final storeLabel = widget.storeNames[e.key] ??
                              entry.storeNamesOfMatch[e.key] ??
                              e.key;
                          final v = e.value;
                          final stockStr = v != null ? _fmtStockNum(v) : '—';
                          return '$storeLabel: $stockStr';
                        }).toList();
                        final stockText = stockParts.isEmpty
                            ? ''
                            : '库存：${stockParts.join('  ')}';
                        final showThumb = _hasImage(p);
                        return InkWell(
                          onTap: () => Navigator.pop(ctx, entry),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // 点图片先放大，点文字区域才选中
                                GestureDetector(
                                  onTap: showThumb
                                      ? () => setState(
                                          () => _previewUrl = p.imageUrl!)
                                      : null,
                                  child: SizedBox(
                                    width: 48,
                                    height: 48,
                                    child: showThumb
                                        ? _CachedImage(
                                            url: p.imageUrl!,
                                            width: 48,
                                            height: 48,
                                            decodeWidth: 96,
                                            decodeHeight: 96,
                                            radius: 6,
                                          )
                                        : const Icon(Icons.inventory_2_outlined,
                                            color: AppConstants.primaryColor,
                                            size: 34),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        p.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600),
                                      ),
                                      const SizedBox(height: 2),
                                      _kvLine('条码：${p.barcode}'),
                                      if (p.supplier.trim().isNotEmpty)
                                        _kvLine('供货商：${p.supplier}'),
                                      if (p.unit.trim().isNotEmpty &&
                                          p.unit != '—')
                                        _kvLine('单位：${p.unit}'),
                                      if (p.sellPrice != null)
                                        _kvLine(
                                          '售价：R${p.sellPrice!.toStringAsFixed(2)}',
                                          color: Colors.red,
                                          bold: true,
                                        ),
                                      if (stockText.isNotEmpty)
                                        _kvLine(stockText),
                                      if (p.createDate.trim().isNotEmpty)
                                        _kvLine(
                                          '创建：${p.createDate}',
                                          color: AppConstants.textSecondary,
                                        ),
                                    ],
                                  ),
                                ),
                                const Icon(Icons.chevron_right, size: 20),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            // 放大图盖在同一弹窗内，不会被其他页面遮挡
            if (_previewUrl != null)
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (_, box) => GestureDetector(
                    onTap: () => setState(() => _previewUrl = null),
                    child: ColoredBox(
                      color: Colors.black,
                      child: ClipRect(
                        child: InteractiveViewer(
                          minScale: 1,
                          maxScale: 5,
                          clipBehavior: Clip.hardEdge,
                          child: Image.network(
                            _previewUrl!.startsWith('http')
                                ? _previewUrl!
                                : 'https://img.pospal.cn${_previewUrl!}',
                            fit: BoxFit.contain,
                            width: box.maxWidth,
                            height: box.maxHeight,
                            loadingBuilder: (c, child, progress) =>
                                progress == null
                                    ? child
                                    : const Center(
                                        child: CircularProgressIndicator()),
                            errorBuilder: (c, e, s) => const Center(
                              child: Text('图片加载失败',
                                  style: TextStyle(color: Colors.grey)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 是否有真实商品图片（默认占位图不算）
  static bool _hasImage(ProductData p) {
    final url = p.imageUrl ?? '';
    return url.isNotEmpty && !url.contains('default_200x200');
  }

  static String _fmtStockNum(double v) {
    if (v == v.roundToDouble()) return v.toInt().toString();
    return v.toStringAsFixed(2);
  }
}

/// 「各门店商品描述」弹窗：逐个已勾选门店读一遍该商品的描述，方便对比。
/// 只读，不改数据；读取失败会把原因写在对应门店下面。
class _StoreDescriptionsDialog extends StatefulWidget {
  const _StoreDescriptionsDialog({
    required this.queryService,
    required this.entries,
    required this.barcode,
    required this.productUid,
    required this.productName,
    this.onReload,
  });

  final QueryService queryService;
  final List<
      ({
        String storeKey,
        String storeName,
        StoreConfig cfg,
        String? productId
      })> entries;
  final String barcode;
  final String? productUid;
  final String productName;
  final VoidCallback? onReload;

  @override
  State<_StoreDescriptionsDialog> createState() =>
      _StoreDescriptionsDialogState();
}

class _StoreDescriptionsDialogState extends State<_StoreDescriptionsDialog> {
  late Future<List<({String storeName, String desc, String? error})>> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<({String storeName, String desc, String? error})>> _load() async {
    final tasks = widget.entries.map((e) async {
      try {
        final (err, product) = await widget.queryService.fetchProductForSync(
          e.cfg,
          widget.barcode,
          productUid: widget.productUid,
          productId: e.productId,
        );
        if (err != null || product == null) {
          return (
            storeName: e.storeName,
            desc: '',
            error: err ?? '商品数据为空',
          );
        }
        final desc = (product['description'] ?? product['remarks'] ?? '')
            .toString()
            .trim();
        final sortedDesc = desc.isEmpty
            ? ''
            : QueryService.sortDescriptionByTime(desc);
        return (
          storeName: e.storeName,
          desc: sortedDesc.isEmpty ? '（空）' : sortedDesc,
          error: null,
        );
      } catch (ex) {
        return (storeName: e.storeName, desc: '', error: '读取失败：$ex');
      }
    }).toList();
    return Future.wait(tasks);
  }

  String _copyText(
      List<({String storeName, String desc, String? error})> rows) {
    final b = StringBuffer();
    if (widget.productName.isNotEmpty) b.writeln('商品：${widget.productName}');
    b.writeln('条码：${widget.barcode}');
    for (final r in rows) {
      b.writeln('');
      b.writeln('【${r.storeName}】');
      b.writeln(r.error != null ? '（读取失败：${r.error}）' : r.desc);
    }
    return b.toString().trimRight();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('各门店商品描述', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: double.maxFinite,
        child: FutureBuilder<
            List<({String storeName, String desc, String? error})>>(
          future: _future,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final rows = snap.data ?? const [];
            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.productName.isNotEmpty)
                    Text('商品：${widget.productName}',
                        style: const TextStyle(
                            fontSize: 12, color: AppConstants.textSecondary)),
                  Text('条码：${widget.barcode}',
                      style: const TextStyle(
                          fontSize: 12, color: AppConstants.textSecondary)),
                  const SizedBox(height: 8),
                  for (final r in rows) ...[
                    Text('【${r.storeName}】',
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    SelectableText(
                      r.error != null ? '读取失败：${r.error}' : r.desc,
                      style: TextStyle(
                        fontSize: 12,
                        color: r.error != null
                            ? const Color(0xFFD32F2F)
                            : AppConstants.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            final rows = await _future;
            await Clipboard.setData(ClipboardData(text: _copyText(rows)));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('已复制各门店描述'), duration: Duration(seconds: 1)));
          },
          child: const Text('复制全部'),
        ),
        TextButton(
          onPressed: () {
            widget.onReload?.call();
            setState(() => _future = _load());
          },
          child: const Text('重新读取'),
        ),
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('关闭')),
      ],
    );
  }
}

/// 子分类前面的小三角（自绘，避免安卓缺字形）
class _TriPainter extends CustomPainter {
  final Color color;
  const _TriPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final path = Path()
      ..moveTo(size.width * 0.2, size.height * 0.1)
      ..lineTo(size.width * 0.85, size.height * 0.5)
      ..lineTo(size.width * 0.2, size.height * 0.9)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _TriPainter old) => old.color != color;
}

/// 磨砂玻璃质感卡片：用于搜索卡片和商品信息卡。
class _GlassCard extends StatelessWidget {
  final Widget child;

  const _GlassCard({required this.child});

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(AppConstants.radiusMd + 2);
    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF1A4B8C).withValues(alpha: 0.10),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: 0.86),
                  Colors.white.withValues(alpha: 0.66),
                ],
              ),
              border: Border.all(
                  color: Colors.white.withValues(alpha: 0.75)),
              borderRadius: radius,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}
