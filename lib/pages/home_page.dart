import 'package:flutter/material.dart';
import '../models/store_config.dart';
import '../services/config_service.dart';
import '../services/login_service.dart';
import '../services/query_service.dart';
import '../services/restock_service.dart';
import '../services/offline_queue_service.dart';
import '../services/session_manager.dart';
import '../models/printer_config.dart';
import '../models/restock_prefill_data.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/auth_service.dart';
import '../services/update_service.dart';
import '../services/user_status_service.dart';
import '../services/foreground_service.dart';
import '../services/keepalive_logger.dart';
import '../services/notify_service.dart';
import '../services/photo_queue_service.dart';
import '../services/mode_service.dart';
import '../services/usage_log_service.dart';
import '../services/server_recovery_service.dart';
import '../models/keepalive_log.dart';
import '../utils/constants.dart';
import '../config/app_features.dart';
import 'settings_page.dart';
import 'query_page.dart';
import 'restock_page.dart';
import 'mode_select_page.dart';
import 'records_page.dart';
import 'notify_page.dart';

/// 主页（底部导航栏 Tab 切换）
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

enum _VerifyState { pending, checking, valid, expired, loggingIn, failed }

class _StoreVerifyStatus {
  final String name;
  _VerifyState state;
  String message;
  _StoreVerifyStatus(
      {required this.name,
      this.state = _VerifyState.pending,
      this.message = ''});
}

class _HomePageState extends State<HomePage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  /// 当前页签用 ValueNotifier：切换页签不再整页 setState
  /// （setState 会把 5 个页面全部重建，切补货页/配置页会明显卡顿）
  final ValueNotifier<int> _tabIndex = ValueNotifier<int>(0);

  /// 配置页是否正在显示：单独一个 notifier，切别的页签不会白重建配置页
  final ValueNotifier<bool> _settingsVisible = ValueNotifier<bool>(false);

  /// 用户停用校验（避免重复弹窗/重复请求）
  bool _userBlockedDialogOpen = false;
  DateTime _lastUserStatusCheck = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastUserStatusKey = '';
  final PageController _pageController = PageController();

  /// 通知页（抓通知 + 语音播报）只有安卓有：iOS 系统不允许第三方 App 读通知栏，也不支持播报
  /// 通知页：出售版先屏蔽，原版仍只在安卓提供。
  static final bool _hasNotify =
      AppFeatures.enableNotifications && NotifyService.supported;
  static const bool _hasRestock = AppFeatures.enableRestock;

  /// 「配置」页在底部导航 / PageView 里的下标（安卓中间多一个「通知」页）
  int get _settingsTabIndex => 2 + (_hasRestock ? 1 : 0) + (_hasNotify ? 1 : 0);
  int get _recordsTabIndex => 1 + (_hasRestock ? 1 : 0);
  int get _notifyTabIndex => _recordsTabIndex + 1;

  // 服务实例
  late final ConfigService _configService;
  late final SessionManager _sessionManager;
  late final LoginService _loginService;
  late final QueryService _queryService;
  RestockService? _restockService;

  // 服务
  late final AuthService _authService;

  // 状态
  List<StoreConfig> _configs = [];
  List<PrinterConfig> _printerConfigs = [];
  bool _loading = true;
  bool _verifying = false;
  bool _needAuth = false;
  bool _authDialogShowing = false;
  String _configJson = '';
  final List<_StoreVerifyStatus> _verifyList = [];
  final String _autoLoginMessage = '';
  final Set<String> _verifiedKeys = {};
  bool _serverOnline = false;
  Timer? _serverCheckTimer;

  // 补丁：长时间不关 App 也要能收到更新 → 隔天检查一次
  Timer? _patchDayTimer;
  DateTime _lastPatchDay = DateTime.now();
  bool _patchCheckRunning = false;
  int _pendingSubmitCount = 0;
  bool _flushingOffline = false;
  int _photoQueueCount = 0;
  bool _queueProcessing = false;
  late final AnimationController _queueRing;
  StreamSubscription<PhotoJobEvent>? _photoQueueSub;

  RestockPrefillData? _prefillData;
  bool _silentSupplierFetched = false;

  /// 首页右上角「图片数量」：门店库存卡片左边那家店（第一个已勾选门店）
  /// 「商品图片：已设置」的商品种数
  int? _imageCount;
  bool _imageCountLoading = false;
  DateTime? _imageCountAt;
  String _imageCountStoreName = '';

  /// 最近一次取数的接口原文（长按数字可复制，用于核对电脑端与手机端差异）
  String _imageCountDiag = '';
  static const String _imageCountCachePrefix = 'image_count_';
  int _settingsRefreshTick = 0;
  final ValueNotifier<int> _recordsRefreshTick = ValueNotifier<int>(0);

  /// 底部铃铛旁边那个状态点：权限开了没、监听连着没、语音播报开着没
  bool _notifyEnabled = false;
  bool _notifyConnected = false;
  bool _notifySpeak = false;
  Timer? _notifyDotTimer;
  final ValueNotifier<({String barcode, String imageUrl})?>
      _restockImageNotifier = ValueNotifier(null);
  final ValueNotifier<({String barcode, String supplier})?>
      _restockSupplierNotifier = ValueNotifier(null);

  @override
  void initState() {
    super.initState();
    ServerRecoveryService.instance.start();
    WidgetsBinding.instance.addObserver(this);
    PhotoQueueService.instance.addListener(_onPhotoQueueChanged);
    _photoQueueSub = PhotoQueueService.instance.events.listen(_onPhotoJobEvent);
    _queueRing = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 750));
    _onPhotoQueueChanged();
    _initAuth();
    // 启动后尽力补传上次未上传成功的登录记录（静默）
    unawaited(UsageLogService.instance.flushPending());
    // 通知抓取 + 语音播报（安卓原生监听，进页面就能收到实时推送）
    if (AppFeatures.enableNotifications) {
      unawaited(NotifyService.instance.start());
      unawaited(_refreshNotifyDot());
      _startNotifyDotTimer();
    }
    if (AppFeatures.enableForegroundKeepAlive) {
      unawaited(ForegroundService.start());
    }
    // Shorebird 补丁：启动检查一次，之后隔天检查（下载完再弹内容，点重启生效）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeCheckPatchOnNewDay(force: true);
    });
    // 每 20 分钟看一次是不是隔天了（一直不关 App 也能拿到更新）
    _patchDayTimer = Timer.periodic(const Duration(minutes: 20), (_) {
      _maybeCheckPatchOnNewDay();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    PhotoQueueService.instance.removeListener(_onPhotoQueueChanged);
    _photoQueueSub?.cancel();
    _queueRing.dispose();
    _serverCheckTimer?.cancel();
    _notifyDotTimer?.cancel();
    _patchDayTimer?.cancel();
    _restockImageNotifier.dispose();
    _restockSupplierNotifier.dispose();
    _tabIndex.dispose();
    _recordsRefreshTick.dispose();
    _settingsVisible.dispose();
    _pageController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_loading) return;
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        // App 真的不在前台了 → 启动前台服务保活
        _notifyDotTimer?.cancel();
        _notifyDotTimer = null;
        if (AppFeatures.enableForegroundKeepAlive) {
          final fgNow = DateTime.now();
          ForegroundService.start().then((ok) {
            KeepAliveLogger().add(KeepAliveLogEntry(
              timestamp: fgNow,
              event: ok ? 'started' : 'start_failed',
              detail: ok
                  ? 'Foreground service started'
                  : 'Foreground service start returned false',
              success: ok,
            ));
            if (!ok) {
              debugPrint('[KeepAlive] foreground service start failed');
            }
          });
        }
        break;
      case AppLifecycleState.inactive:
        // 只是失了焦点：启动瞬间、下拉通知栏、系统弹框都会走这里。
        // 这不是「进后台」，所以不在这里拉保活服务（否则一开 App 就冒通知）
        break;
      case AppLifecycleState.resumed:
        // 回到前台也继续挂着保活服务：状态栏一直看得到「保持在线」图标，
        // 语音引擎也不会被冻（等切到后台再起就来不及了）
        if (AppFeatures.enableForegroundKeepAlive) {
          unawaited(ForegroundService.start());
        }
        if (AppFeatures.enableNotifications) {
          unawaited(NotifyService.instance.ensureConnected());
          unawaited(_refreshNotifyDot());
          _startNotifyDotTimer();
        }
        // 隔天回到前台也检查一次补丁
        _maybeCheckPatchOnNewDay();
        // 队列自愈：回到前台主动把照片队列跑起来。
        // 以前只有「启动 App」或「再提交照片」才会启动，
        // 一旦被系统中断过，任务会一直卡在「处理中」等到下一次提交。
        unawaited(PhotoQueueService.instance.start());
        // 回到前台再确认一次操作员有没有被后台停用
        if (AppFeatures.enableRemoteUsageReporting) {
          unawaited(_checkUserStatus(
            AppFeatures.updateBaseUrl,
            _restockService?.operatorName ?? '',
          ));
        }
        break;
      default:
        break;
    }
  }

  Future<void> _initAuth() async {
    // 预热网络，触发权限弹窗
    try {
      await HttpClient().getUrl(Uri.parse('https://www.google.com'));
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    _authService = AuthService(prefs);
    _configService = ConfigService();
    _sessionManager = SessionManager();
    _loginService = LoginService(_sessionManager);
    _queryService = QueryService(_sessionManager);
    await PhotoQueueService.instance.attach(_queryService);
    _loadConfigs();
  }

  Future<void> _loadConfigs({bool skipVerify = false}) async {
    // 非首次加载时静默更新，不显示加载动画
    if (!_loading) {
      try {
        final configs = await _configService.loadConfigs();
        final restockConfig = await _loadRestockConfigWithOperator();
        final printers = await _configService.loadPrinterConfigs();
        if (mounted)
          setState(() {
            _configs = configs;
            _restockService = RestockService(restockConfig);
            _printerConfigs = printers;
          });
        // 门店勾选变化后，右上角图片数量跟着换成对应门店的记录
        // 操作员/服务器改了也重新确认停用状态
        if (AppFeatures.enableRemoteUsageReporting) {
          unawaited(_checkUserStatus(
            AppFeatures.updateBaseUrl,
            restockConfig.operatorName,
          ));
        }
        await _loadCachedImageCount();
        if (_imageCount == null) unawaited(_refreshImageCount());
      } catch (_) {}
      return;
    }
    try {
      // 首次安装：先选择一次登录模式（选定后不再询问；需要更换时在配置页底部「重置模式」）
      await ModeService.instance.ensureLoaded();
      if (!ModeService.instance.isSelected &&
          !ModeService.instance.prompting &&
          mounted) {
        ModeService.instance.prompting = true;
        try {
          await Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => const ModeSelectPage(firstRun: true),
              fullscreenDialog: true,
            ),
          );
        } finally {
          ModeService.instance.prompting = false;
        }
      }
      final configs = await _configService.loadConfigs();
      // 加载补货配置
      final restockConfig = await _loadRestockConfigWithOperator();
      // 加载打印机配置
      final printers = await _configService.loadPrinterConfigs();
      if (mounted) {
        setState(() {
          _configs = configs;
          _printerConfigs = printers;
          _restockService = RestockService(restockConfig);
          _loading = false;
        });
        // 首页右上角图片数量：先显示上次缓存，再后台刷新一次
        await _loadCachedImageCount();
        unawaited(_refreshImageCount());
        // 首次使用：没有服务器地址则先弹窗填写
        var effectiveConfig = restockConfig;
        if (AppFeatures.requireRestockServer &&
            effectiveConfig.serverUrl.isEmpty) {
          final svrUrl = await _askServerUrl();
          if (svrUrl.isNotEmpty) {
            effectiveConfig = effectiveConfig.copyWith(serverUrl: svrUrl);
            await _configService.saveRestockConfig(effectiveConfig);
            _restockService = RestockService(effectiveConfig);
          }
        }
        final svrUrl = AppFeatures.updateBaseUrl;

        // 检查是否需要系统授权
        _configJson = jsonEncode({
          'configs': configs.map((c) => c.toJson()).toList(),
          'restock': effectiveConfig.toJson(),
        });
        if (!AppFeatures.requireLicense &&
            await _authService.needReAuth(_configJson, svrUrl)) {
          setState(() => _needAuth = true);
        }

        // 首次加载时验证登录状态 + 检查 APP 更新（并行执行）
        // 出售版检查独立更新接口；登录验证仍按门店配置执行。
        if (!skipVerify) {
          _checkAppUpdate();
          if (configs.isNotEmpty) _verifyAndAutoLogin(configs);
        }
        if (AppFeatures.enableRemoteUsageReporting) {
          unawaited(_checkUserStatus(svrUrl, effectiveConfig.operatorName));
          unawaited(_reportAppStart(configs, effectiveConfig));
        }
        if (AppFeatures.enableRestock && AppFeatures.requireRestockServer) {
          _startServerCheck();
        }
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<RestockConfig> _loadRestockConfigWithOperator() async {
    var config = await _configService.loadRestockConfig();
    final operator = _authService.operatorName.trim();
    if (operator.isNotEmpty && config.operatorName != operator) {
      config = config.copyWith(operatorName: operator);
      await _configService.saveRestockConfig(config);
    }
    return config;
  }

  /// 冷启动（含后台被杀后重开）静默补记一条使用记录并尝试上传。
  /// 只有已配置操作员与账号时才记录；失败静默保留，待下次启动自动补传。
  Future<void> _reportAppStart(
      List<StoreConfig> configs, RestockConfig restock) async {
    try {
      final op = restock.operatorName.trim();
      if (op.isEmpty) return;
      await ModeService.instance.ensureLoaded();
      if (ModeService.instance.isStoreMode) {
        // 门店模式：给每个启用的门店各补一条
        for (final c in configs) {
          if (!c.enabled) continue;
          if (c.account.trim().isEmpty && c.cashierJobNumber.trim().isEmpty) {
            continue;
          }
          await UsageLogService.instance.report(
            account: c.account.trim(),
            employee: c.cashierJobNumber.trim(),
            password: c.password,
            operator: op,
            serverUrl: restock.serverUrl,
            event: '启动',
            loginMethod: c.loginMethod,
          );
        }
      } else {
        // 总部模式：总账号一条
        final prefs = await SharedPreferences.getInstance();
        final account = (prefs.getString('login_account') ?? '').trim();
        if (account.isEmpty) return;
        final method = prefs.getString('login_method') ?? 'job';
        await UsageLogService.instance.report(
          account: account,
          employee: method == 'job'
              ? (prefs.getString('login_employee') ?? '').trim()
              : '',
          password: prefs.getString('login_password') ?? '',
          operator: op,
          serverUrl: restock.serverUrl,
          event: '启动',
          loginMethod: method,
        );
      }
    } catch (_) {
      // 静默失败，不影响启动流程
    }
  }

  /// 验证各门店登录状态（所有门店同时验证）
  Future<void> _verifyAndAutoLogin(List<StoreConfig> configs) async {
    _verifyList.clear();
    final validConfigs = <StoreConfig>[];
    for (final config in configs) {
      if (!config.enabled) continue; // 只验证勾选了搜索的门店
      if (config.storeId.isEmpty && !config.isValid) continue; // 总账号同步门店无需工号密码
      _verifyList.add(_StoreVerifyStatus(name: config.name));
      validConfigs.add(config);
    }

    if (_verifyList.isEmpty) return;

    setState(() => _verifying = true);

    // 所有门店一起设为"验证中"
    for (int i = 0; i < _verifyList.length; i++) {
      _verifyList[i].state = _VerifyState.checking;
      _verifyList[i].message = '正在验证登录状态…';
    }

    // 同时验证所有门店
    final tasks = <Future<void>>[];
    for (int i = 0; i < validConfigs.length; i++) {
      final idx = i;
      final config = validConfigs[i];
      tasks.add(_verifyOneStore(idx, config));
    }

    await Future.wait(tasks);

    // 延迟一下让用户看到最终状态
    await Future.delayed(const Duration(milliseconds: 800));
    if (mounted) {
      setState(() {
        _verifying = false;
      });
    }
    // 启动时可能还没登录好，自动登录结束后补一次图片数量
    if (_imageCount == null) unawaited(_refreshImageCount());
  }

  Future<void> _verifyOneStore(int i, StoreConfig config) async {
    final isValid = await _sessionManager.isCookieValid(
      config.storeKey,
      config.baseUrl,
    );

    if (isValid) {
      _verifiedKeys.add(config.storeKey);
      _updateVerify(i, _VerifyState.valid, '登录有效 ✓');
      return;
    }

    // Cookie 过期：工号登录走 HTTP 自动重登；账号密码登录无工号，提示到设置页手动重登
    _updateVerify(i, _VerifyState.expired, '登录已过期');
    await Future.delayed(const Duration(milliseconds: 300));
    if (!config.isValid || config.loginMethod == 'account') {
      _updateVerify(
          i,
          _VerifyState.failed,
          config.loginMethod == 'account'
              ? '账号密码登录已过期，请到设置页重新登录'
              : '请到设置页重新登录');
      return;
    }
    _updateVerify(i, _VerifyState.loggingIn, '正在重新登录…');

    try {
      await _loginService.login(
        config,
        onProgress: (progress) {
          _updateVerify(i, _VerifyState.loggingIn, progress.message);
        },
      );
      _verifiedKeys.add(config.storeKey);
      _updateVerify(i, _VerifyState.valid, '重新登录成功 ✓');
    } catch (_) {
      _updateVerify(i, _VerifyState.failed, '自动登录失败，请到设置页手动登录');
    }
  }

  void _updateVerify(int index, _VerifyState state, String message) {
    if (!mounted) return;
    setState(() {
      _verifyList[index].state = state;
      _verifyList[index].message = message;
    });
  }

  Future<String> _askServerUrl() async {
    final ctrl = TextEditingController();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('配置补货服务器'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('请输入补货服务器地址：', style: TextStyle(fontSize: 14)),
          const SizedBox(height: 12),
          TextField(
              controller: ctrl,
              decoration: const InputDecoration(
                  hintText: '例如: http://192.168.1.138',
                  border: OutlineInputBorder())),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('确认')),
        ],
      ),
    );
    return ctrl.text.trim();
  }

  Future<void> _showAuthDialog() async {
    final pwdCtrl = TextEditingController();
    final serverUrl = AppFeatures.updateBaseUrl;
    final remotePwd = await _authService.fetchRemotePassword(serverUrl);
    final useFallback = remotePwd.isEmpty;
    final effectivePwd = useFallback ? '21771737' : remotePwd;

    if (!mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('系统安全验证'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(useFallback ? Icons.close : Icons.check_circle,
                    size: 16, color: useFallback ? Colors.red : Colors.green),
                const SizedBox(width: 6),
                Text(useFallback ? '无法连接服务器，使用默认密码' : '服务器连接成功 ✓',
                    style: TextStyle(
                        fontSize: 13,
                        color: useFallback ? Colors.red : Colors.green)),
              ],
            ),
            const SizedBox(height: 8),
            const Text('请输入授权码：', style: TextStyle(fontSize: 14)),
            const SizedBox(height: 12),
            TextField(
              controller: pwdCtrl,
              obscureText: true,
              keyboardType: AppConstants.numberKeyboard(),
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '请输入授权码',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (pwdCtrl.text.trim() == effectivePwd) {
                Navigator.pop(ctx, true);
              } else {
                ScaffoldMessenger.of(ctx).showSnackBar(
                  const SnackBar(
                      content: Text('授权码错误'), backgroundColor: Colors.red),
                );
              }
            },
            child: const Text('验证'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      // 检查操作员姓名
      if (_authService.operatorName.isEmpty) {
        await _showOperatorDialog();
      }
      final serverUrl = AppFeatures.updateBaseUrl;
      await _authService.authorize(_configJson, serverUrl,
          operator: _authService.operatorName);

      // 同步操作员姓名到补货配置
      if (_authService.operatorName.isNotEmpty) {
        final config = await _configService.loadRestockConfig();
        final updated =
            config.copyWith(operatorName: _authService.operatorName);
        await _configService.saveRestockConfig(updated);
        if (mounted) {
          setState(() => _restockService = RestockService(updated));
        }
      }
      setState(() {
        _needAuth = false;
        _authDialogShowing = false;
      });
    } else {
      _authDialogShowing = false;
    }
  }

  Future<void> _showOperatorDialog() async {
    final nameCtrl = TextEditingController();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('操作员姓名'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('请输入您的操作员姓名：', style: TextStyle(fontSize: 14)),
            const SizedBox(height: 12),
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(
                hintText: '例如：张三',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              final name = nameCtrl.text.trim();
              if (name.isNotEmpty) {
                _authService.saveOperator(name);
                Navigator.pop(ctx);
              }
            },
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }

  void _startServerCheck() {
    _serverCheckTimer?.cancel();
    _checkServerOnline();
    _serverCheckTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _checkServerOnline();
    });
  }

  Future<void> _checkServerOnline() async {
    // 刷新离线待提交记录数量
    try {
      final pending = await OfflineQueueService.instance.getPendingCount();
      if (mounted && pending != _pendingSubmitCount) {
        setState(() => _pendingSubmitCount = pending);
      }
    } catch (_) {}
    String url = AppFeatures.updateBaseUrl;
    if (url.isEmpty) {
      if (mounted) setState(() => _serverOnline = false);
      return;
    }
    final wasOnline = _serverOnline;
    // 多路径尝试（大小写都试）
    for (final path in [
      '/PIC/SELL_password.txt',
      '/pic/SELL_password.txt',
      '/index.esp?query_booking',
      '/'
    ]) {
      try {
        final client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 3);
        final uri = Uri.parse('$url$path');
        final request = await client.getUrl(uri);
        final response =
            await request.close().timeout(const Duration(seconds: 3));
        client.close();
        if (response.statusCode == 200 || response.statusCode == 302) {
          if (mounted) setState(() => _serverOnline = true);
          // 服务器由离线恢复为在线 → 自动补提交离线保存的记录
          if (!wasOnline) {
            _flushOfflineQueue();
          }
          return;
        }
      } catch (_) {}
    }
    if (mounted) setState(() => _serverOnline = false);
  }

  /// 服务器恢复后自动补提交离线队列中的补货/预定记录
  Future<void> _flushOfflineQueue() async {
    if (_flushingOffline) return;
    final service = _restockService;
    if (service == null) return;
    _flushingOffline = true;
    try {
      final items = await OfflineQueueService.instance.getItems();
      if (items.isEmpty) return;
      for (final item in items) {
        try {
          final imageBytes =
              item.imageBase64.isEmpty ? null : base64Decode(item.imageBase64);
          final res = item.type == 'booking'
              ? await service.submitBooking(
                  shopName: item.shopName,
                  phone: item.phone,
                  barcode: item.barcode,
                  quantity: item.quantity,
                  desc: item.desc,
                  imageBytes: imageBytes,
                  imageName: item.imageName,
                )
              : await service.submitReplenish(
                  shopName: item.shopName,
                  barcode: item.barcode,
                  quantity: item.quantity,
                  desc: item.desc,
                  stockPriceNote: item.stockPriceNote,
                  imageBytes: imageBytes,
                  imageName: item.imageName,
                );
          if (res.ok) {
            await OfflineQueueService.instance.removeItem(item.id);
          } else {
            // 服务器在线但补提交仍失败（数据问题等），停止本次，避免重复尝试
            break;
          }
        } catch (_) {
          break;
        }
      }
    } finally {
      _flushingOffline = false;
      final count = await OfflineQueueService.instance.getPendingCount();
      if (mounted) setState(() => _pendingSubmitCount = count);
    }
  }

  Future<void> _checkAppUpdate() async {
    final update = UpdateService();
    final newVer = await update.checkUpdate();
    if (!mounted || newVer.isEmpty) return;
    final currentInternal = await update.currentInternalVersion;
    final versionName = await update.versionName;
    if (!mounted) return;

    // 有新版本就强制停在提示框：不提供下载链接，也不能继续使用旧版
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('需要更新版本'),
          content: Text(
            '当前版本 $versionName（内部版本 $currentInternal）\n'
            '服务器最新版本 $newVer。\n\n'
            '旧版本已停止使用，请联系作者获取新版本后再打开。\n\n作者微信：qiu99252057',
            style: const TextStyle(fontSize: 14),
          ),
          actions: [
            TextButton(
              onPressed: () => SystemNavigator.pop(),
              child: const Text('退出'),
            ),
          ],
        ),
      ),
    );
  }

  /// 检查操作员是否被后台停用：服务器 PIC/user_status.txt
  /// 被停用就弹不可关闭的提示（只能退出），防止继续使用。
  Future<void> _checkUserStatus(String serverUrl, String operator) async {
    final op = operator.trim();
    final url = serverUrl.trim();
    if (op.isEmpty || url.isEmpty || _userBlockedDialogOpen) return;

    // 同一个操作员 30 秒内不重复请求（防止切配置时连续弹）
    final key = '$url|$op';
    final now = DateTime.now();
    if (key == _lastUserStatusKey &&
        now.difference(_lastUserStatusCheck).inSeconds < 30) {
      return;
    }
    _lastUserStatusKey = key;
    _lastUserStatusCheck = now;

    // 停用名单既可以写操作员名，也可以写「操作员+设备+识别码」只停用某台设备
    String fileBase = '';
    try {
      fileBase = await UsageLogService.instance.deviceFileBaseFor(op);
    } catch (_) {}
    final st = await UserStatusService.check(url, op, fileBase: fileBase);
    if (!mounted || st.enabled || _userBlockedDialogOpen) return;

    _userBlockedDialogOpen = true;
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('账号已停用'),
          content: Text(
            '操作员「$op」已被停用，无法继续使用本 APP。\n'
            '${st.reason.isNotEmpty ? '原因：${st.reason}\n' : ''}\n'
            '请联系管理员开通后再使用。',
            style: const TextStyle(fontSize: 14),
          ),
          actions: [
            TextButton(
              onPressed: () => SystemNavigator.pop(),
              child: const Text('退出'),
            ),
          ],
        ),
      ),
    );
    _userBlockedDialogOpen = false;
  }

  /// 隔天检查一次补丁：用户一直不关 App 也能拿到更新
  void _maybeCheckPatchOnNewDay({bool force = false}) {
    if (!AppFeatures.enableShorebirdPatches) return;
    final now = DateTime.now();
    final changed = force ||
        now.year != _lastPatchDay.year ||
        now.month != _lastPatchDay.month ||
        now.day != _lastPatchDay.day;
    if (!changed) return;
    _lastPatchDay = now;
    unawaited(_checkShorebirdPatch());
  }

  /// 检查 Shorebird 补丁：先下载，下载完成后再弹「更新内容」，点「重启」生效
  Future<void> _checkShorebirdPatch() async {
    if (_patchCheckRunning) return;
    _patchCheckRunning = true;
    try {
      final updater = ShorebirdUpdater();
      if (!updater.isAvailable) return;
      final status = await updater.checkForUpdate();
      if (!mounted || status != UpdateStatus.outdated) return;

      final notes = UpdateService().fetchPatchNotes();
      var downloadingOpen = true;
      unawaited(showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const _PatchDownloadingDialog(),
      ).then((_) => downloadingOpen = false));

      var updated = true;
      try {
        await updater.update();
      } catch (_) {
        updated = false;
      }
      // 取本次补丁的版本号，弹窗里显示（安卓/苹果各自编号）
      String? newVersion;
      if (updated) {
        try {
          final next = await updater.readNextPatch();
          if (next != null) {
            final info = await PackageInfo.fromPlatform();
            newVersion =
                '${info.version}.${next.number.toString().padLeft(2, '0')}';
          }
        } catch (_) {}
      }

      if (!mounted) return;

      // 关掉“正在下载”
      if (downloadingOpen) {
        Navigator.of(context, rootNavigator: true).pop();
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PatchUpdateDialog(
            notes: notes, updated: updated, newVersion: newVersion),
      );
    } catch (_) {
    } finally {
      _patchCheckRunning = false;
    }
  }

  void _navigateToRestock(RestockPrefillData data) {
    setState(() {
      _prefillData = data;
    });
    _tabIndex.value = 1;
    _pageController.animateToPage(1,
        duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    _maybeSilentFetchSuppliers();
  }

  /// 静默获取供货商（每次启动仅一次）
  /// 供货商列表为空或为手动模式时：缓存名称→UID 映射，并更新为银豹排序列表且只读
  void _maybeSilentFetchSuppliers() {
    if (_silentSupplierFetched) return;
    _silentSupplierFetched = true;
    _silentFetchSuppliers();
  }

  Future<void> _silentFetchSuppliers() async {
    var processed = 0;
    try {
      // 供货商列表为空时也需要自动获取：门店模式登录后静默同步一次
      final manualMode = _restockService?.suppliersManualMode ?? false;
      final hasSuppliers = (_restockService?.suppliers.isNotEmpty ?? false);
      if (!manualMode && hasSuppliers) return;
      var listUpdated = false;
      // 记录抓取开始时的登录模式：中途切换模式就放弃写入，避免串到另一种配置
      final startedStoreMode = ModeService.instance.isStoreMode;
      for (final store in _configs) {
        if (!store.enabled) continue;
        if (!await _sessionManager.isCookieValid(
            store.storeKey, store.baseUrl)) {
          continue;
        }
        processed++;
        // 静默缓存供货商名称→UID 映射（补货提交同步供货商时优先使用）
        await _queryService.silentRefreshSupplierUid(store);
        if (listUpdated) continue;
        // 静默获取供货商列表（全局配置，任一门店成功即可）
        final result = await _loginService.fetchSuppliers(store);
        if (result.suppliers.isEmpty) continue;
        if (ModeService.instance.isStoreMode != startedStoreMode) {
          // 模式已切换：这次结果属于另一种模式的配置，丢弃并允许在新模式下重抓
          _silentSupplierFetched = false;
          return;
        }
        final current = await _configService.loadRestockConfig();
        final updated = current.copyWith(
          suppliers: result.suppliers.join(','),
          suppliersReadonly: true,
        );
        await _configService.saveRestockConfig(updated);
        listUpdated = true;
        if (mounted) {
          setState(() {
            _restockService = RestockService(updated);
            _settingsRefreshTick++;
          });
        }
      }
      if (processed == 0) {
        // 没有可用的已登录门店时，允许下次再触发
        _silentSupplierFetched = false;
      }
    } catch (_) {
      // 静默失败不影响主流程
      if (processed == 0) _silentSupplierFetched = false;
    }
  }

  void _onPhotoQueueChanged() {
    if (!mounted) return;
    final n = PhotoQueueService.instance.pendingCount;
    final running = PhotoQueueService.instance.isProcessingActive;
    if (running != _queueProcessing || n != _photoQueueCount) {
      setState(() {
        _queueProcessing = running;
        _photoQueueCount = n;
      });
    }
    if (n > 0) {
      if (!_queueRing.isAnimating) _queueRing.repeat();
    } else {
      if (_queueRing.isAnimating) {
        _queueRing
          ..stop()
          ..reset();
      }
    }
  }

  /// 队列任务完成后：全成功时通知搜索页更新该条码的商品图片
  void _onPhotoJobEvent(PhotoJobEvent e) {
    if (!mounted) return;
    if (e.fullSuccess && e.imageUrl != null && e.imageUrl!.isNotEmpty) {
      _restockImageNotifier.value = (barcode: e.barcode, imageUrl: e.imageUrl!);
    }
  }

  /// 首页顶部左侧“队列 N”徽标：彩色三色圈 + 数字；
  /// 有任务正在上传时三色圈旋转，空闲时静止显示。
  Widget _buildPhotoQueuePill() {
    final n = _photoQueueCount;
    final text = n > 99 ? '99+' : '$n';
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('队列',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600)),
          const SizedBox(width: 5),
          SizedBox(
            width: 24,
            height: 24,
            child: Stack(
              alignment: Alignment.center,
              children: [
                // 红/黄/绿三色圈：运行中整体旋转
                RotationTransition(
                  turns: _queueRing,
                  child: const CustomPaint(
                    size: Size.square(24),
                    painter: _PhotoQueueTriColorRingPainter(),
                  ),
                ),
                SizedBox(
                  width: 16,
                  height: 16,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(text,
                        maxLines: 1,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            shadows: [
                              Shadow(color: Colors.black54, blurRadius: 2.0)
                            ])),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVerifyBanner() {
    return Material(
      color: const Color(0xFF1976D2),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _verifyList
                              .where((v) => v.state == _VerifyState.valid)
                              .length ==
                          _verifyList.length
                      ? '全部验证完成'
                      : '验证登录状态… ${_verifyList.where((v) => v.state == _VerifyState.valid).length}/${_verifyList.length}',
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVerifyRow(_StoreVerifyStatus info) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          _verifyIcon(info.state),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(info.name,
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(info.message,
                    style: const TextStyle(
                        fontSize: 12, color: AppConstants.textSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _verifyIcon(_VerifyState state) {
    switch (state) {
      case _VerifyState.pending:
        return const Icon(Icons.circle_outlined,
            size: 24, color: AppConstants.textSecondary);
      case _VerifyState.checking:
      case _VerifyState.loggingIn:
        return const SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(
              strokeWidth: 2.5, color: AppConstants.primaryColor),
        );
      case _VerifyState.valid:
        return const Icon(Icons.check_circle,
            size: 26, color: AppConstants.successColor);
      case _VerifyState.expired:
        return const Icon(Icons.warning_amber,
            size: 26, color: AppConstants.warningColor);
      case _VerifyState.failed:
        return const Icon(Icons.cancel,
            size: 26, color: AppConstants.errorColor);
    }
  }

  /// 门店库存卡片左边那家店 = 第一个已勾选门店（与搜索页 store1 对齐）
  StoreConfig? get _firstEnabledStore {
    for (final c in _configs) {
      if (c.enabled) return c;
    }
    return null;
  }

  /// 读取缓存的图片数量（启动/切换门店时先显示，避免空白）
  Future<void> _loadCachedImageCount() async {
    final store = _firstEnabledStore;
    if (store == null) {
      if (mounted) setState(() => _imageCount = null);
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getInt('$_imageCountCachePrefix${store.storeKey}');
    final ts = prefs.getInt('$_imageCountCachePrefix${store.storeKey}_at');
    if (!mounted) return;
    setState(() {
      _imageCount = v;
      _imageCountStoreName = store.name;
      _imageCountAt =
          ts == null ? null : DateTime.fromMillisecondsSinceEpoch(ts);
    });
  }

  /// 刷新图片数量（manual=true 时失败会弹可复制报错）
  Future<void> _refreshImageCount({bool manual = false}) async {
    if (_imageCountLoading) return;
    final store = _firstEnabledStore;
    if (store == null) {
      if (mounted) setState(() => _imageCount = null);
      if (manual) {
        await _showCopyableInfo('没有已勾选的门店。\n\n请先到「配置 → ID数据管理」勾选要查询的门店，再刷新。');
      }
      return;
    }
    setState(() {
      _imageCountLoading = true;
      _imageCountStoreName = store.name;
    });
    final startedAt = DateTime.now();
    final res = await _queryService.fetchImageProductCount(store);
    // 至少让「跳动的三个点」显示 700ms，避免太快看不到反馈
    final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
    if (elapsedMs < 700) {
      await Future.delayed(Duration(milliseconds: 700 - elapsedMs));
    }
    if (!mounted) return;
    if (!res.ok || res.count == null) {
      setState(() {
        _imageCountLoading = false;
        _imageCountDiag = res.diagnostic ?? '';
      });
      if (manual) {
        await _showCopyableInfo('图片数量获取失败\n\n'
            '门店：${store.name}\n'
            '原因：${res.error ?? '未知'}\n\n'
            '${res.diagnostic ?? ''}');
      }
      return;
    }
    final now = DateTime.now();
    setState(() {
      _imageCount = res.count;
      _imageCountLoading = false;
      _imageCountAt = now;
      _imageCountDiag = res.diagnostic ?? '';
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('$_imageCountCachePrefix${store.storeKey}', res.count!);
    await prefs.setInt('$_imageCountCachePrefix${store.storeKey}_at',
        now.millisecondsSinceEpoch);
  }

  /// 点数字看详情（门店/数量/更新时间，可复制）
  Future<void> _showImageCountDetail() async {
    final store = _firstEnabledStore;
    final name = store?.name ??
        (_imageCountStoreName.isEmpty ? '—' : _imageCountStoreName);
    final at = _imageCountAt;
    final when = at == null
        ? '尚未获取'
        : '${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')} '
            '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    await _showCopyableInfo('图片数量（商品图片：已设置）\n\n'
        '门店：$name\n'
        '数量：${_imageCount ?? '—'} 种商品\n'
        '更新时间：$when\n\n'
        '取值：门店库存卡片左边那家店；点顶部的数字即可手动刷新。'
        '${_imageCountDiag.isEmpty ? '' : '\n\n—— 接口原文（核对用）——\n$_imageCountDiag'}');
  }

  /// 可复制弹窗（长文本可选中 + 一键复制）
  /// 状态点的数据来源
  Future<void> _refreshNotifyDot() async {
    if (!NotifyService.supported) return;
    try {
      final rt = await NotifyService.instance.runtimeState();
      final en = rt['listenerEnabled'] == true;
      final cn = rt['connected'] == true;
      final sp = rt['speak'] != false;
      if (!mounted) return;
      if (en != _notifyEnabled ||
          cn != _notifyConnected ||
          sp != _notifySpeak) {
        setState(() {
          _notifyEnabled = en;
          _notifyConnected = cn;
          _notifySpeak = sp;
        });
      }
    } catch (_) {}
  }

  /// 底部「通知」铃铛旁边的状态点：
  /// 绿=权限已开、监听已连上、语音播报开着（完全正常）
  /// 红=通知使用权没开（完全不通）
  /// 半绿半红=其它情况：连着但语音播报关着，或者权限开了但监听掉线
  Widget _notifyDot() {
    final ok = _notifyEnabled && _notifyConnected && _notifySpeak;
    final half = !ok && _notifyEnabled;
    // 别再往框外挤（从前 left:-5 / top:-4）：超出图标框的部分会被父容器裁掉，
    // 看着就是「小圆点显示不全」。贴着左上角画，整个圆一定在框里。
    return Positioned(
      left: 0,
      top: 0,
      child: Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: ok
              ? const Color(0xFF35D07F)
              : (half ? null : const Color(0xFFFF4D4F)),
          gradient: half
              ? const LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [Color(0xFF35D07F), Color(0xFFFF4D4F)],
                  stops: [0.5, 0.5],
                )
              : null,
          border: Border.all(color: Colors.white, width: 1),
        ),
      ),
    );
  }

  void _startNotifyDotTimer() {
    if (!NotifyService.supported) return;
    _notifyDotTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_refreshNotifyDot());
    });
  }

  Future<void> _showCopyableInfo(String msg) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('图片数量'),
        content: SingleChildScrollView(
          child: SelectableText(msg, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: msg));
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已复制到剪贴板')));
            },
            child: const Text('复制'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  void _onConfigChanged() {
    _loadConfigs(skipVerify: true);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Scaffold(
        backgroundColor: AppConstants.primaryColor,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.qr_code_scanner,
                  size: 56, color: Colors.white70),
              const SizedBox(height: 20),
              const Text(
                AppConstants.appName,
                style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: Colors.white),
              ),
              const SizedBox(height: 24),
              const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                    strokeWidth: 2.5, color: Colors.white),
              ),
              const SizedBox(height: 14),
              const Text('正在加载配置…',
                  style: TextStyle(fontSize: 14, color: Colors.white70)),
            ],
          ),
        ),
      );
    }

    // 系统授权检查（配置变更或首次使用）
    if (_needAuth && !_authDialogShowing) {
      _authDialogShowing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _showAuthDialog());
    }

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leadingWidth: _photoQueueCount > 0 ? 80 : null,
        leading: _photoQueueCount > 0 ? _buildPhotoQueuePill() : null,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(AppConstants.appName),
            const SizedBox(width: 8),
            if (AppFeatures.enableRestock) ...[
              GestureDetector(
                onTap: () async {
                  await _checkServerOnline();
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content:
                          Text(_serverOnline ? '补货服务器已连接 ✓' : '补货服务器无法连接 ✗'),
                      duration: const Duration(seconds: 2),
                      backgroundColor: _serverOnline
                          ? AppConstants.successColor
                          : Colors.red,
                    ));
                  }
                },
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color:
                        _serverOnline ? Colors.greenAccent : Colors.redAccent,
                    boxShadow: [
                      BoxShadow(
                          color: (_serverOnline ? Colors.green : Colors.red)
                              .withValues(alpha: 0.6),
                          blurRadius: 4),
                    ],
                  ),
                ),
              ),
              if (_pendingSubmitCount > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    constraints:
                        const BoxConstraints(minWidth: 17, minHeight: 17),
                    decoration: const BoxDecoration(
                      color: Color(0xFFF57C00),
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      '$_pendingSubmitCount',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
            ],
          ],
        ),
        // 图片数量：固定贴 AppBar 最右侧，不挤标题行里的小绿点/离线角标
        actions: [
          // 图片数量（门店库存卡片左边那家店：商品图片=已设置的商品种数）
          // 点数字 = 手动刷新；长按 = 查看门店/更新时间明细
          GestureDetector(
            onTap: _imageCountLoading
                ? null
                : () => _refreshImageCount(manual: true),
            onLongPress: _showImageCountDetail,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.20),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.image_outlined,
                      size: 13, color: Colors.white),
                  const SizedBox(width: 3),
                  // 刷新中显示三个跳动的点，避免"点了没反应"的错觉
                  if (_imageCountLoading)
                    const SizedBox(
                      height: 16,
                      width: 20,
                      child: Center(child: _BouncingDots()),
                    )
                  else
                    Text(
                      _imageCount?.toString() ?? '—',
                      style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
        ],
        backgroundColor: AppConstants.primaryColor,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: Stack(
        children: [
          PageView(
            controller: _pageController,
            // 预建相邻页：点「补货/预订」时不再现建整页，避免卡顿
            allowImplicitScrolling: true,
            onPageChanged: (i) {
              // 切页就把输入焦点释放掉，键盘自动收起
              FocusManager.instance.primaryFocus?.unfocus();
              _tabIndex.value = i;
              if (i == _recordsTabIndex) {
                _recordsRefreshTick.value++;
              }
              _settingsVisible.value = i == _settingsTabIndex;
              // 打开配置页也触发静默获取供货商（手动模式下仅一次）
              if (AppFeatures.enableRestock && i == _settingsTabIndex) {
                _maybeSilentFetchSuppliers();
              }
              // 打开通知页就算看过了，底部红点清零（iOS 没有通知页，不会命中）
              if (_hasNotify && i == _notifyTabIndex) {
                NotifyService.instance.markAllRead();
              }
            },
            children: [
              // Tab 0: 查询（默认首页）
              QueryPage(
                printerConfigs:
                    AppFeatures.enablePrinting ? _printerConfigs : const [],
                configs: _configs,
                queryService: _queryService,
                sessionManager: _sessionManager,
                loginService: _loginService,
                onNavigateToRestock:
                    AppFeatures.enableRestock ? _navigateToRestock : null,
                verifiedKeys: _verifiedKeys,
                verifying: _verifying,
                imageUpdateNotifier: _restockImageNotifier,
                supplierUpdateNotifier: _restockSupplierNotifier,
                supplierOptions: _restockService?.suppliers ?? [],
              ),
              // Tab 1: 补货
              if (_hasRestock && _restockService != null)
                RestockPage(
                  pageController: _pageController,
                  restockService: _restockService!,
                  prefillData: _prefillData,
                  onPrefillConsumed: () => setState(() => _prefillData = null),
                  queryService: _queryService,
                  configs: _configs,
                  onImageUploaded: (barcode, imageUrl) => _restockImageNotifier
                      .value = (barcode: barcode, imageUrl: imageUrl),
                  onSupplierSynced: (barcode, supplier) =>
                      _restockSupplierNotifier.value =
                          (barcode: barcode, supplier: supplier),
                  onSubmitted: () {
                    _pageController.animateToPage(0,
                        duration: const Duration(milliseconds: 300),
                        curve: Curves.easeOut);
                    _tabIndex.value = 0;
                    _prefillData = null;
                    // 不 setState：刚提交完再整页重建会卡一下；下一次重建自然带上 null
                  },
                )
              else if (_hasRestock)
                const Center(child: Text('加载补货配置失败')),
              // Tab 2: 记录
              ValueListenableBuilder<int>(
                valueListenable: _recordsRefreshTick,
                builder: (_, tick, __) => RecordsPage(refreshTick: tick),
              ),
              // Tab 3: 通知（收到通知 + 语音播报）—— 仅安卓有
              if (_hasNotify) const NotifyPage(),
              // Tab 4: 配置
              ValueListenableBuilder<bool>(
                valueListenable: _settingsVisible,
                builder: (_, visible, __) => SettingsPage(
                  configService: _configService,
                  loginService: _loginService,
                  sessionManager: _sessionManager,
                  onConfigChanged: _onConfigChanged,
                  refreshTick: _settingsRefreshTick,
                  isCurrent: visible,
                ),
              ),
            ],
          ),
          // 登录状态验证横幅
          if (_verifying)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _buildVerifyBanner(),
            ),
          // 自动登录提示浮层
          if (_autoLoginMessage.isNotEmpty)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Material(
                color: AppConstants.primaryColor.withValues(alpha: 0.95),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _autoLoginMessage,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
      // type: fixed —— 不加这个的话，5 个标签时只有选中的那个显示文字（默认 4 个以上就变 shifting）
      // 底部铃铛上不显示未读条数（太占地方），只留那颗状态点
      bottomNavigationBar: ValueListenableBuilder<int>(
        valueListenable: _tabIndex,
        builder: (_, tab, __) => BottomNavigationBar(
          currentIndex: tab,
          type: BottomNavigationBarType.fixed,
          onTap: (index) {
            HapticFeedback.mediumImpact();
            // 点底部导航也算切页：先放掉焦点把键盘收起来
            FocusManager.instance.primaryFocus?.unfocus();
            _pageController.animateToPage(index,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOut);
          },
          selectedItemColor: AppConstants.primaryColor,
          unselectedItemColor: AppConstants.textSecondary,
          items: [
            const BottomNavigationBarItem(
              icon: Icon(Icons.qr_code_scanner),
              label: '查询',
            ),
            if (_hasRestock)
              const BottomNavigationBarItem(
                icon: Icon(Icons.add_business),
                label: '补货',
              ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.receipt_long),
              label: '记录',
            ),
            if (_hasNotify)
              BottomNavigationBarItem(
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    const Icon(Icons.notifications),
                    // 通知状态点：绿=权限开了且连着；红=权限没开；半绿半红=掉了线
                    if (NotifyService.supported) _notifyDot(),
                  ],
                ),
                label: '通知',
              ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.settings),
              label: '配置',
            ),
          ],
        ),
      ),
    );
  }
}

/// 队列角标的三色圈画笔（红/黄/绿三段圆弧）
class _PhotoQueueTriColorRingPainter extends CustomPainter {
  const _PhotoQueueTriColorRingPainter();

  static const double _rad120 = 2.0943951023931953; // 120° 弧度
  static const double _rad90 = 1.5707963267948966; // 90° 弧度

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 4.0;
    final center = size.center(Offset.zero);
    final rect = Rect.fromCircle(
        center: center, radius: (size.shortestSide - stroke) / 2 - 0.5);
    const colors = [
      Color(0xFFE53935), // 红
      Color(0xFFFFC107), // 黄
      Color(0xFF00E676), // 绿
    ];
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.butt;
    for (var i = 0; i < colors.length; i++) {
      paint.color = colors[i];
      canvas.drawArc(rect, -_rad90 + _rad120 * i, _rad120, false, paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 三个跳动的白点：图片数量刷新中的进度反馈
class _BouncingDots extends StatefulWidget {
  const _BouncingDots();

  @override
  State<_BouncingDots> createState() => _BouncingDotsState();
}

class _BouncingDotsState extends State<_BouncingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            // 依次跳动：每个点在自己的 1/3 周期里上下移动
            final t = (_controller.value * 3 - i).clamp(0.0, 1.0);
            final dy = t < 0.5 ? -4.0 * (t * 2) : -4.0 * (1 - (t - 0.5) * 2);
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1.5),
              child: Transform.translate(
                offset: Offset(0, dy),
                child: Container(
                  width: 4,
                  height: 4,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            );
          }),
        );
      },
    );
  }
}

/// 正在下载补丁：无按钮、不可返回，下载完自动关闭
class _PatchDownloadingDialog extends StatelessWidget {
  const _PatchDownloadingDialog();

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: const [
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 12),
            Expanded(
              child: Text(
                '正在下载更新，请稍候…',
                style: TextStyle(fontSize: 14),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 补丁更新内容：下载完成后弹出，点「重启」结束进程，下次打开即生效
class _PatchUpdateDialog extends StatelessWidget {
  const _PatchUpdateDialog(
      {required this.notes, this.updated = true, this.newVersion});

  final Future<String> notes;
  final bool updated;
  final String? newVersion;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(newVersion == null ? '发现新内容' : '发现新内容（v$newVersion）'),
      content: SizedBox(
        width: 380,
        child: FutureBuilder<String>(
          future: notes,
          builder: (context, snap) {
            final loading = snap.connectionState != ConnectionState.done;
            final text = (snap.data ?? '').trim();
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 300),
                  child: SingleChildScrollView(
                    child: loading
                        ? const Padding(
                            padding: EdgeInsets.symmetric(vertical: 24),
                            child: Center(
                              child: SizedBox(
                                width: 22,
                                height: 22,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              ),
                            ),
                          )
                        : Text(
                            text.isEmpty ? '本次更新为功能优化与问题修复。' : text,
                            style: const TextStyle(fontSize: 14, height: 1.5),
                          ),
                  ),
                ),
                const SizedBox(height: 12),
                const Divider(height: 1),
                const SizedBox(height: 8),
                Text(
                  updated ? '更新已下载，点「重启」后生效。' : '更新下载失败，可稍后重启 App 再试。',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () {
            Navigator.of(context).pop();
            // 结束进程：下次打开就是新补丁（iOS 不支持程序内重启）
            exit(0);
          },
          child: const Text('重启'),
        ),
      ],
    );
  }
}
