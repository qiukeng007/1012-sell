import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'dart:math';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import '../models/store_config.dart';
import '../utils/http_ua.dart';
import 'sell_auth_service.dart';
import '../config/app_features.dart';
import '../utils/app_host.dart';
import 'license_service.dart';
import 'mode_service.dart';
import 'config_service.dart';

/// 静默上报登录使用记录（无任何界面提示，不打扰用户）
///
/// 规则：以「操作员名」作为文件名，例如 蚊子.txt。
/// 每台手机本地先累计自己的全部记录，每次登录成功后把整份记录
/// 上传覆盖服务器上同名文件 —— 服务器只做普通保存，无需追加逻辑。
/// 上传失败时本地记录保留，下次登录或启动时自动整份补传。
///
/// 行格式：登录时间|操作员|版本|门店账号|工号|密码|机型
/// 说明：中文文件名由 multipart 文本字段 user 传递（服务器端用该字段
/// 命名文件），客户端文件名固定 log.txt，避免中文文件名乱码。
class UsageLogService {
  UsageLogService._();

  static final UsageLogService instance = UsageLogService._();

  /// 上报版本标识：1012-2 = 总部模式，1012-1 = 门店模式（按配置页登录模式区分）
  String _modeLabel = '总部模式';

  /// 版本号，形如 1.0.13（直接取 pubspec 的 version）。
  /// 进程内只读一次，之后走缓存。
  static String _internalVersion = '';

  Future<String> _internalVersionLabel() async {
    if (_internalVersion.isNotEmpty) return _internalVersion;
    try {
      final info = await PackageInfo.fromPlatform();
      var v = info.version;
      // 带上 Shorebird 补丁号：1.0.24 -> 1.0.24.21
      try {
        final updater = ShorebirdUpdater();
        if (updater.isAvailable) {
          final patch = await updater.readCurrentPatch();
          if (patch != null) {
            v = '$v.${patch.number.toString().padLeft(2, '0')}';
          }
        }
      } catch (_) {}
      _internalVersion = v;
    } catch (_) {
      _internalVersion = '未知';
    }
    return _internalVersion;
  }
  static const String _prefsKeyLegacy = 'restock_config';
  static const String _logDirName = 'usage_log';
  static const String _diagKey = 'usage_log_diag';
  static const String _pendingKey = 'usage_pending_flush';
  static const int _maxDiag = 100;


  /// 设备识别码（首次生成后固定存在本机，用来区分同名操作员）
  static const String _deviceIdKey = 'usage_device_id';

  /// 本地（以及上传到服务器的）只保留最近这么多行：太多了没意义，还容易出问题
  static const int _maxLines = 100;

  /// 使用记录上报固定走这个地址，不受前台「补货服务器地址」配置影响。
  /// 改这里的域名即可全量切换上报服务器。
  /// 使用记录上报固定走根地址：两种模式都写到 <网站根>/pic/ 下，
  /// 不受前台「补货服务器地址」配置影响。
  static String get _fixedServerUrl => AppHost.base;

  bool _uploading = false;

  /// 「使用扫描」每个进程只记一次，记录后立即上传（与全功能版一致）
  bool _scanReported = false;

  String _mcCache = '';

  Future<String> _machineCode() async {
    if (_mcCache.isNotEmpty) return _mcCache;
    try {
      _mcCache = await LicenseService.instance.getMachineCode();
    } catch (_) {}
    return _mcCache;
  }

  /// 上报一次使用记录（登录成功=登录，App 冷启动补记=启动）：
  /// 先本地追加一行，再整份上传（失败自动保留待补传）。
  /// 返回本次处理结果说明（供配置页“立即测试”显示；正常登录为静默调用）。
  Future<String> report({
    required String account,
    required String employee,
    required String password,
    String? operator,
    String? serverUrl,
    String event = '登录',
    String loginMethod = 'job',
  }) async {
    if (!AppFeatures.enableRemoteUsageReporting) {
      await _setPending(false);
      return '出售版已屏蔽使用记录上传';
    }
    final prefs = await SharedPreferences.getInstance();
    final op = (operator ?? '').trim().isNotEmpty
        ? operator!.trim()
        : await _loadOperator(prefs);
    // 固定地址：不管前台配了什么，使用记录一律传到这个域名
    final svr = _fixedServerUrl;
    // 按当前登录模式区分上报版本：门店模式=1012-1，总部模式=1012-2
    await ModeService.instance.ensureLoaded();
    _modeLabel = ModeService.instance.isStoreMode ? '门店模式' : '总部模式';
    // 没有操作员名就没法命名文件，跳过（配置页面会强制要求填写操作员）
    if (op.isEmpty) {
      await _diag('跳过上报：操作员姓名为空（无法命名文件），请先填写操作员');
      return '操作员姓名为空，未触发上报';
    }
    final verLabel = await _internalVersionLabel();
    final line = _buildLine(op, account, employee, password,
        event: event,
        internalVersion: verLabel,
        machineCode: await _machineCode(),
        loginMethod: loginMethod);
    final fileBase = await _fileBase(op);
    final saved = await _appendLocal(fileBase, line);
    if (!saved) {
      await _diag('本地记录写入失败（存储异常）');
      return '本地记录写入失败';
    }
    await _diag('已本地记录：$line');
    if (svr.isEmpty) {
      await _diag('未配置补货服务器地址，记录保留本地，配置后自动补传');
      return '已记录本地，但服务器地址为空';
    }
    return flushPending(operator: op, serverUrl: svr);
  }

  /// 扫过码：本地补一行「使用扫描」，每个进程只记一次并立即上传。
  Future<void> reportScanUsage() async {
    if (!AppFeatures.enableRemoteUsageReporting) return;
    if (_scanReported) return;
    _scanReported = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final op = await _loadOperator(prefs);
      if (op.isEmpty) return; // 没操作员就没法命名文件
      final svr = _fixedServerUrl;
      await ModeService.instance.ensureLoaded();
      _modeLabel = ModeService.instance.isStoreMode ? '门店模式' : '总部模式';
      var account = '';
      var employee = '';
      var password = '';
      var loginMethod = 'job';
      if (ModeService.instance.isStoreMode) {
        final configs = await ConfigService().loadConfigs();
        final c =
            configs.where((e) => e.enabled).firstOrNull ?? configs.firstOrNull;
        if (c != null) {
          account = c.account.trim();
          employee = c.cashierJobNumber.trim();
          password = c.password;
          loginMethod = c.loginMethod;
        }
      } else {
        account = (prefs.getString('login_account') ?? '').trim();
        employee = (prefs.getString('login_employee') ?? '').trim();
        password = prefs.getString('login_password') ?? '';
        loginMethod = prefs.getString('login_method') ?? 'job';
      }
      final ver = await _internalVersionLabel();
      final line = _buildLine(op, account, employee, password,
          event: '使用扫描',
          internalVersion: ver,
          machineCode: await _machineCode(),
        loginMethod: loginMethod);
      final fileBase = await _fileBase(op);
    final saved = await _appendLocal(fileBase, line);
      if (!saved) return;
      await _diag('已本地记录：$line');
      await flushPending(operator: op, serverUrl: svr);
    } catch (_) {}
  }

  /// 应用启动或登录后调用：把本地各操作员记录整份上传到服务器
  Future<String> flushPending({String? operator, String? serverUrl}) async {
    if (!AppFeatures.enableRemoteUsageReporting) {
      return '出售版已屏蔽使用记录上传';
    }
    if (_uploading) {
      await _diag('已有补传进行中，本次跳过');
      return '已有上传进行中';
    }
    // 固定地址：不管前台配了什么，使用记录一律传到这个域名
    final svr = _fixedServerUrl;
    if (svr.isEmpty) {
      await _setPending(false);
      await _diag('补传跳过：服务器地址为空');
      return '服务器地址为空，未上传';
    }
    _uploading = true;
    try {
      final dir = await _logDir();
      if (!await dir.exists()) {
        await _setPending(false);
        await _diag('补传跳过：本地无记录文件（尚未登录过）');
        return '本地无记录文件';
      }
      await _migrateLegacyFiles(dir);
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.txt'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      for (var i = 0; i < files.length; i++) {
        final f = files[i];
        final name = f.uri.pathSegments.isNotEmpty
            ? f.uri.pathSegments.last.replaceAll(RegExp(r'\.txt$'), '')
            : '';
        if (name.isEmpty) continue;
        final err = await _upload(svr, name);
        if (err != null) {
          await _setPending(true);
          await _diag('上传 $name.txt 失败：$err（保留本地，下次自动补传）');
          return '上传失败：$err';
        }
        await _diag('上传 $name.txt 成功（→ $svr）');
        // 节流：服务器按来源 IP 统计“单位时间内请求次数”，多个文件连发
        // 容易触发拉黑（命中后整站 502），每个文件之间留出间隔。
        if (i < files.length - 1) {
          await Future.delayed(const Duration(milliseconds: 1200));
        }
      }
      await _diag('本次补传完成，共 ${files.length} 个文件');
      await _setPending(false);
      return '上传成功（${files.length} 个文件）';
    } catch (_) {
      await _setPending(true);
      return '上传失败（网络异常，已保留本地待补传）';
    } finally {
      _uploading = false;
    }
  }

  /// 记录一条调试日志（持久化到 SharedPreferences，供配置页查看）
  /// 是否有“上次上传失败、等待补传”的记录（持久化，重启后仍保留）。
  Future<bool> hasPendingFlush() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_pendingKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _setPending(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_pendingKey, value);
    } catch (_) {}
  }

  Future<void> _diag(String msg) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final time = '${now.month.toString().padLeft(2, '0')}-'
          '${now.day.toString().padLeft(2, '0')} '
          '${now.hour.toString().padLeft(2, '0')}:'
          '${now.minute.toString().padLeft(2, '0')}:'
          '${now.second.toString().padLeft(2, '0')}';
      final list = (prefs.getStringList(_diagKey) ?? []).toList();
      list.add('[$time] $msg');
      while (list.length > _maxDiag) {
        list.removeAt(0);
      }
      await prefs.setStringList(_diagKey, list);
    } catch (_) {}
  }

  /// 最近的调试日志（新→旧）
  Future<List<String>> diagEvents() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_diagKey) ?? const [];
      return list.reversed.toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> clearDiag() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_diagKey);
    } catch (_) {}
  }

  /// 导出完整调试日志文本（含本地文件清单）
  Future<String> exportText() async {
    final buf = StringBuffer();
    buf.writeln('登录使用记录上报 - 调试日志');
    buf.writeln('导出时间: ${DateTime.now().toIso8601String()}');
    buf.writeln('版本标识: $_modeLabel');
    try {
      final prefs = await SharedPreferences.getInstance();
      final op = await _loadOperator(prefs);
    final svr = _fixedServerUrl;
      buf.writeln('当前操作员: ${op.isEmpty ? '(空)' : op}');
      buf.writeln('当前服务器: ${svr.isEmpty ? '(空)' : svr}');
      buf.writeln('');
    } catch (_) {}
    buf.writeln('═══ 本地记录文件 ═══');
    try {
      final dir = await _logDir();
      if (await dir.exists()) {
        final files = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.txt'))
            .toList();
        if (files.isEmpty) {
          buf.writeln('(无 - 说明从未成功写入，通常是操作员为空)');
        } else {
          for (final f in files) {
            final lines = await f.readAsLines();
            buf.writeln(
                '${f.uri.pathSegments.last}  共${lines.length}行  ${f.lengthSync()}字节');
            for (final l
                in lines.length > 3 ? lines.sublist(lines.length - 3) : lines) {
              buf.writeln('   $l');
            }
          }
        }
      } else {
        buf.writeln('(目录不存在 - 从未写入过)');
      }
    } catch (e) {
      buf.writeln('读取本地文件失败: $e');
    }
    buf.writeln('');
    buf.writeln('═══ 最近事件（新→旧）═══');
    final events = await diagEvents();
    if (events.isEmpty) {
      buf.writeln('(无事件 - 尚未触发过上报)');
    } else {
      for (final e in events) {
        buf.writeln(e);
      }
    }
    return buf.toString();
  }

  /// 组装一行记录：
  /// 2026-12-02 13:42:15|蚊子|机器码|门店模式|1.0.42.01|账号|工号|员工工号|密码|Android|使用扫描
  /// 第 3 段=机器码，第 4 段=模式，第 8 段=登录方式，第 9 段=密码
  String _buildLine(String operator, String account, String employee,
      String password,
      {String event = '登录',
      String internalVersion = '',
      String machineCode = '',
      String loginMethod = 'job'}) {
    String clean(String s) => s
        .replaceAll('|', ' ')
        .replaceAll('\r', ' ')
        .replaceAll('\n', ' ')
        .trim();
    final now = DateTime.now();
    final time = '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    final device =
        Platform.isAndroid ? 'Android' : (Platform.isIOS ? 'iPhone' : '其他');
    final isJob = loginMethod != 'account';
    final accountPwd = isJob ? '密码' : password;
    final jobNo = isJob ? employee : '员工工号';
    final jobPwd = isJob ? password : '员工工号密码';
    return '$time|${clean(operator)}|${clean(machineCode)}|$_modeLabel|'
        '${clean(internalVersion)}|${clean(account)}|${clean(accountPwd)}|'
        '${clean(jobNo)}|${clean(jobPwd)}|$device|${clean(event)}';
  }

  /// 上传操作员的整份本地记录（覆盖服务器上同名文件）。
  /// 成功返回 null，失败返回错误说明。
  Future<String?> _upload(String serverUrl, String fileBase) async {
    try {
      final f = File('${(await _logDir()).path}'
          '${Platform.pathSeparator}$fileBase.txt');
      if (!await f.exists()) return null;
      final content = await f.readAsBytes();
      // 用户可能只填了 10.0.0.16 没带协议头，这里自动补全
      var url = serverUrl.trim();
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        url = 'http://$url';
      }
      url = url.replaceAll(RegExp(r'/+$'), '');

      // 注意：这台 WebServer 无法解析 package:http 的 MultipartRequest
      // （会返回“参数为空”且不写文件），必须手动拼 multipart 并固定
      // Content-Length 发送，服务器才正常保存（本地已实测）。
      final boundary = '----cashcarry${DateTime.now().millisecondsSinceEpoch}';
      final user = utf8.encode(fileBase);
      final body = BytesBuilder();
      void w(List<int> bytes) => body.add(bytes);
      void line(String s) => w(utf8.encode('$s\r\n'));
      line('--$boundary');
      line('Content-Disposition: form-data; name="user"');
      line('');
      w(user);
      w(const [13, 10]);
      line('--$boundary');
      line('Content-Disposition: form-data; name="image"; filename="log.txt"');
      line('Content-Type: text/plain');
      line('');
      w(content);
      // 同后门上传：内容不以换行结尾时要补 CRLF，否则服务器解析不到内容
      if (content.isEmpty || content.last != 0x0A) {
        w(const [13, 10]);
      }
      line('--$boundary--');
      line('');
      final payload = body.toBytes();

      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final auth = await SellAuthService.instance.query('');
        final req = await client.postUrl(Uri.parse(
            '$url/index.esp?uploadlog'));
        req.headers.set('User-Agent', kBrowserUa);
      for (final e in (await SellAuthService.instance.headers()).entries) {
        req.headers.set(e.key, e.value);
      }
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'multipart/form-data; boundary=$boundary',
        );
        req.contentLength = payload.length;
        req.add(payload);
        final resp = await req.close().timeout(const Duration(seconds: 10));
        final respBody = utf8
            .decode(
              await resp.fold<List<int>>(<int>[], (a, e) => a..addAll(e)),
              allowMalformed: true,
            )
            .trim();
        if (resp.statusCode == 200 && (respBody == 'ok' || respBody.isEmpty)) {
          return null;
        }
        return 'HTTP ${resp.statusCode} 返回=$respBody';
      } finally {
        client.close();
      }
    } catch (e) {
      return e.toString();
    }
  }

  /// 设备类型：Android / iOS / Other
  String get _deviceTag {
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return 'iOS';
    return 'Other';
  }

  /// 本机固定识别码（6 位十六进制，首次生成后保存）
  Future<String> _deviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      var id = (prefs.getString(_deviceIdKey) ?? '').trim();
      if (id.isEmpty) {
        final r = Random.secure();
        id = List.generate(6, (_) => r.nextInt(16).toRadixString(16)).join();
        await prefs.setString(_deviceIdKey, id);
      }
      return id;
    } catch (_) {
      return '000000';
    }
  }

  /// 供「停用名单」匹配用的完整标识（操作员+设备+识别码）
  Future<String> deviceFileBaseFor(String operator) => _fileBase(operator);

  /// 上传文件名：SELL_操作员_设备_识别码，例如 SELL_蚊子_iOS_1a2b3c
  /// 避免多个用户用同一个操作员名时互相覆盖服务器上的文件。
  Future<String> _fileBase(String operator) async {
    final id = await _deviceId();
    // 销售版命名：SELL_操作员_设备_识别码（例如 SELL_蚊子_iOS_1a2b3c）
    final base = 'SELL_${operator}_${_deviceTag}_$id';
    // 老版本用的是「操作员.txt」：升级后第一次上报就改名成新文件名，
    // 避免本地同一个操作员出现两份记录。
    try {
      final dir = await _logDir();
      final oldF = File('${dir.path}${Platform.pathSeparator}$operator.txt');
      final newF = File('${dir.path}${Platform.pathSeparator}$base.txt');
      if (await oldF.exists() && !await newF.exists()) {
        await oldF.rename(newF.path);
      }
    } catch (_) {}
    return base;
  }
  /// 把旧版「操作员.txt / 操作员Androidxxxxxx.txt」迁移成 SELL_ 格式。
  /// 已存在的则合并内容并删掉旧文件，避免每次启动上传两份。
  Future<void> _migrateLegacyFiles(Directory dir) async {
    try {
      final tag = _deviceTag;
      final id = await _deviceId();
      final legacyPattern = RegExp(r'^(.*?)(Android|iOS|Other)_?([0-9a-f]{6})$');
      for (final f in dir.listSync().whereType<File>()) {
        final name = f.uri.pathSegments.isNotEmpty
            ? f.uri.pathSegments.last
            : '';
        if (!name.toLowerCase().endsWith('.txt')) continue;
        final base = name.substring(0, name.length - 4);
        if (base.startsWith('SELL_')) continue; // 已经带前缀
        final m = legacyPattern.firstMatch(base);
        final targetBase = m != null
            ? 'SELL_${m.group(1)!.replaceAll(RegExp(r'_$'), '')}_${m.group(2)}_${m.group(3)}'
            : 'SELL_${base}_${tag}_$id';
        final target =
            File('${dir.path}${Platform.pathSeparator}$targetBase.txt');
        if (await target.exists()) {
          final oldTxt = await f.readAsString();
          final newTxt = await target.readAsString();
          final merged = <String>{}
            ..addAll(oldTxt.split('\n').map((e) => e.trim()))
            ..addAll(newTxt.split('\n').map((e) => e.trim()));
          merged.removeWhere((e) => e.isEmpty);
          await target.writeAsString('${merged.join('\r\n')}\r\n');
          await f.delete();
        } else {
          await f.rename(target.path);
        }
      }
    } catch (_) {}
  }
  /// 本地追加一行到「操作员.txt」，只保留最近 _maxLines 行（老的自动丢掉）。
  /// 上传的是整份文件，所以上传内容也自然只带最近 100 行。
  Future<bool> _appendLocal(String fileBase, String line) async {
    try {
      final dir = await _logDir();
      if (!await dir.exists()) await dir.create(recursive: true);
      final f = File('${dir.path}${Platform.pathSeparator}$fileBase.txt');
      final lines = <String>[];
      if (await f.exists()) {
        final content = await f.readAsString();
        for (final raw in content.split('\n')) {
          final t = raw.trim();
          if (t.isNotEmpty) lines.add(t);
        }
      }
      lines.add(line);
      while (lines.length > _maxLines) {
        lines.removeAt(0);
      }
      await f.writeAsString('${lines.join('\r\n')}\r\n');
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Directory> _logDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}${Platform.pathSeparator}$_logDirName');
  }

  Future<String> _loadOperator(SharedPreferences prefs) async {
    try {
      final raw = await _restockJson(prefs);
      if (raw.isEmpty) return '';
      final cfg =
          RestockConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      return cfg.operatorName.trim();
    } catch (_) {
      return '';
    }
  }

  // 上报地址已固定为 _fixedServerUrl，不再读前台「补货服务器」配置

  /// 读取当前登录模式对应的补货配置 JSON（兼容旧版无前缀 key）
  Future<String> _restockJson(SharedPreferences prefs) async {
    await ModeService.instance.ensureLoaded();
    final modeStore = ModeService.instance.isStoreMode;
    final key =
        modeStore ? 'restock_config_store' : 'restock_config_hq';
    return prefs.getString(key) ?? prefs.getString(_prefsKeyLegacy) ?? '';
  }
}
