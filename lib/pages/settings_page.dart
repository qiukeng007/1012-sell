import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/auth_service.dart';
import '../models/store_config.dart';
import '../models/login_session.dart';
import '../models/query_log.dart';
import '../services/config_service.dart';
import '../services/login_service.dart';
import '../services/photo_queue_service.dart';
import '../services/session_manager.dart';
import '../services/query_logger.dart';
import '../services/keepalive_logger.dart';
import '../services/foreground_service.dart';
import '../services/usage_log_service.dart';
import '../services/update_service.dart';
import '../services/mode_service.dart';
import '../widgets/license_info_card.dart';
import '../widgets/operator_barcode_card.dart';
import '../widgets/config_form.dart';
import '../widgets/login_button.dart';
import 'mode_select_page.dart';
import 'advanced_settings_page.dart';
import '../services/advanced_settings_service.dart';
import 'wechat_login_page.dart';
import 'notify_card.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import '../services/notify_service.dart';
import '../services/store_sync_service.dart';
import '../models/printer_config.dart';
import '../services/print_service.dart';
import '../widgets/printer_widgets.dart';
import '../utils/constants.dart';
import '../config/app_features.dart';

/// 配置管理页面
class SettingsPage extends StatefulWidget {
  final ConfigService configService;
  final LoginService loginService;
  final SessionManager sessionManager;
  final VoidCallback? onConfigChanged;
  final int refreshTick;

  /// 配置页当前是否显示在屏幕上（主页切页时由 HomePage 传进来）
  final bool isCurrent;

  const SettingsPage({
    super.key,
    required this.configService,
    required this.loginService,
    required this.sessionManager,
    this.onConfigChanged,
    this.refreshTick = 0,
    this.isCurrent = true,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage>
    with AutomaticKeepAliveClientMixin {
  /// 配置页挂在 PageView 上；不保活的话，每次切走 State 就被销毁，
  /// 切回来又跑一遍首次加载 → 用户看到的就是「每次点配置页都转圈」。
  @override
  bool get wantKeepAlive => true;

  List<StoreConfig> _configs = [];
  RestockConfig _restockConfig = const RestockConfig();
  List<PrinterConfig> _printerConfigs = [];
  List<String> _printerProfiles = [];
  String _activeProfile = '默认';
  bool _loading = true;
  bool _saving = false;
  bool _updatingSuppliers = false;
  bool _autoSupplierSyncing = false;
  String _appVersion = '';
  String _serverStatus = '';
  Timer? _autoSaveTimer;
  Timer? _serverCheckTimer;
  late final _serverCtrl = TextEditingController();
  late final _suppliersCtrl = TextEditingController();
  // 门店模式：全局后台地址输入框
  late final _baseUrlCtrl = TextEditingController();
  // 总账号登录（ID数据管理）
  late final _masterAccountCtrl = TextEditingController();
  late final _masterBaseUrlCtrl = TextEditingController();
  late final _masterEmployeeCtrl = TextEditingController();
  late final _masterPasswordCtrl = TextEditingController();
  bool _syncingStores = false;
  String _masterLoginTime = '';
  bool _masterLoggedIn = false;
  // 总账号登录方式：'account'=账号密码登录（账号+登录密码），'job'=员工工号登录（账号+员工工号+工号密码）
  String _masterLoginMethod = 'account';
  // 登录模式：true=门店模式（逐店工号登录），false=总部模式（总账号微信扫码）
  bool _storeMode = false;
  final Map<String, TextEditingController> _storeNameCtrls = {};
  // 登录状态跟踪
  final Map<String, LoginStatus> _loginStatuses = {};
  final Map<String, LoginProgress> _loginProgresses = {};
  // 照片后台队列记录（队列中 + 历史，时间倒序）
  List<PhotoJob> _photoJobs = [];
  // 照片队列日志：搜索关键词 / 是否显示全部
  final TextEditingController _photoFilterCtrl = TextEditingController();
  String _photoFilter = '';
  bool _photoShowAll = false;
  Timer? _photoJobsDebounce;
  // 电池优化白名单状态（保活用：不在白名单里，锁屏后系统可能冻结 App）
  Future<bool>? _batteryOptFuture;

  @override
  void initState() {
    super.initState();
    PhotoQueueService.instance.addListener(_reloadPhotoJobs);
    AdvancedSettingsService.instance.addListener(_onAdvSettingsChanged);
    _reloadPhotoJobs();
    _batteryOptFuture = ForegroundService.isIgnoringBatteryOptimizations();
    _initMode();
  }

  void _onAdvSettingsChanged() {
    if (mounted) setState(() {});
  }

  /// 先读取持久化的登录模式，再加载配置
  Future<void> _initMode() async {
    await ModeService.instance.ensureLoaded();
    if (!mounted) return;
    setState(() => _storeMode = ModeService.instance.isStoreMode);
    await _loadConfigs();
  }

  /// 队列/日志变化后刷新显示（防抖 + 内容没变就不重建，避免配置页滚动/展开时卡顿）
  void _reloadPhotoJobs() {
    _photoJobsDebounce?.cancel();
    _photoJobsDebounce = Timer(const Duration(milliseconds: 400), () async {
      final jobs = await PhotoQueueService.instance.allJobs();
      if (!mounted) return;
      final same = jobs.length == _photoJobs.length &&
          List<bool>.generate(jobs.length, (i) {
            final a = jobs[i];
            final b = _photoJobs[i];
            return a.id == b.id &&
                a.status == b.status &&
                a.results.length == b.results.length &&
                a.lastError == b.lastError;
          }).every((e) => e);
      if (same) return;
      setState(() => _photoJobs = jobs);
    });
  }

  @override
  void didUpdateWidget(SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 静默获取供货商成功后由 HomePage 通知刷新列表显示
    if (oldWidget.refreshTick != widget.refreshTick) {
      _loadConfigs(silent: true);
    }
  }

  @override
  void dispose() {
    _autoSaveTimer?.cancel();
    _serverCheckTimer?.cancel();
    _photoJobsDebounce?.cancel();
    PhotoQueueService.instance.removeListener(_reloadPhotoJobs);
    AdvancedSettingsService.instance.removeListener(_onAdvSettingsChanged);
    _serverCtrl.dispose();
    _suppliersCtrl.dispose();
    _masterAccountCtrl.dispose();
    _masterBaseUrlCtrl.dispose();
    _masterEmployeeCtrl.dispose();
    _masterPasswordCtrl.dispose();
    _baseUrlCtrl.dispose();
    _photoFilterCtrl.dispose();
    for (final c in _storeNameCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  /// 自动保存补货配置（延迟 1 秒，连续输入时只触发一次）
  void _autoSaveRestock(VoidCallback update) {
    update();
    setState(() {});
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 1000), () {
      widget.configService.saveRestockConfig(_restockConfig);
      widget.onConfigChanged?.call();
    });
  }

  /// 补货服务器地址变更：保存后旧的检查结果作废，防抖后自动重新检查
  void _onServerUrlChanged(String v) {
    _autoSaveRestock(() {
      _restockConfig = _restockConfig.copyWith(serverUrl: v);
    });
    _serverCheckTimer?.cancel();
    setState(() => _serverStatus = '');
    _serverCheckTimer =
        Timer(const Duration(milliseconds: 900), _checkServerStatus);
  }

  /// 门店模式：已有登录但供货商列表为空时，静默自动获取一次（失败不提示）
  Future<void> _maybeAutoSyncSuppliers() async {
    if (!AppFeatures.enableRestock) return;
    if (_autoSupplierSyncing) return;
    if (ModeService.instance.isHqMode) return;
    // 记录抓取开始时的登录模式：中途切换模式就放弃写入，避免串到另一种配置
    final startedStoreMode = ModeService.instance.isStoreMode;
    if (_restockConfig.suppliers.trim().isNotEmpty) return;
    if (_restockConfig.suppliersReadonly) return;
    StoreConfig? loggedIn;
    for (final config in _configs) {
      if (!config.enabled) continue;
      if (config.account.trim().isEmpty) continue;
      final isValid = await widget.sessionManager.isCookieValid(
        config.storeKey,
        config.baseUrl,
      );
      if (isValid) {
        loggedIn = config;
        break;
      }
    }
    if (loggedIn == null) return;
    _autoSupplierSyncing = true;
    try {
      final result = await widget.loginService.fetchSuppliers(
        loggedIn.copyWith(
          baseUrl: loggedIn.baseUrl.trim().isEmpty
              ? AppConstants.defaultBaseUrl
              : loggedIn.baseUrl.trim(),
        ),
      );
      if (ModeService.instance.isStoreMode != startedStoreMode) return;
      if (mounted && result.suppliers.isNotEmpty) {
        final updated = _restockConfig.copyWith(
          suppliers: result.suppliers.join(','),
          suppliersReadonly: true,
        );
        await widget.configService.saveRestockConfig(updated);
        if (mounted) {
          setState(() {
            _restockConfig = updated;
            _suppliersCtrl.text = updated.suppliers;
          });
          widget.onConfigChanged?.call();
        }
      }
    } catch (_) {
      // 静默失败：不干扰用户，可稍后手动「更新供货商」或重新登录
    } finally {
      _autoSupplierSyncing = false;
    }
  }

  Future<void> _loadConfigs({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final loaded = await widget.configService.loadConfigs();
      // 清理历史遗留的重复门店配置
      var configs = _dedupeConfigs(loaded);
      // 修复历史遗留：后台地址被旧逻辑降级成 http://（会导致微信扫码登录失败），统一改回 https
      var baseUrlChanged = false;
      final fixedConfigs = <StoreConfig>[];
      for (final c in configs) {
        final nb = AppConstants.normalizePospalUrl(c.baseUrl);
        if (nb != c.baseUrl) baseUrlChanged = true;
        fixedConfigs.add(nb == c.baseUrl ? c : c.copyWith(baseUrl: nb));
      }
      configs = fixedConfigs;
      if (configs.length != loaded.length || baseUrlChanged) {
        await widget.configService.saveConfigs(configs);
      }
      final restockConfig = await widget.configService.loadRestockConfig();
      final printers = await widget.configService.loadPrinterConfigs();
      final profiles = await widget.configService.getProfileNames();
      final active = await widget.configService.getActiveProfileName();
      final info = await PackageInfo.fromPlatform();
      // 补丁号：安装包版本不会变，但 Shorebird 补丁号每发一次 +1
      var appVerText = info.version;
      try {
        if (!AppFeatures.enableShorebirdPatches) {
          throw StateError('patches disabled');
        }
        final updater = ShorebirdUpdater();
        if (updater.isAvailable) {
          final patch = await updater.readCurrentPatch();
          if (patch != null) {
            appVerText =
                '${info.version}.${patch.number.toString().padLeft(2, '0')}';
          }
        }
      } catch (_) {}
      setState(() {
        _configs = configs;
        _restockConfig = restockConfig;
        _printerConfigs = printers;
        _printerProfiles = profiles;
        _activeProfile = active;
        // 版本号 + Shorebird 补丁号（有补丁时显示）
        _appVersion = appVerText;
        _loading = false;
      });
      // 同步控制器（并修复历史遗留：全局后台地址被旧逻辑降级成 http://）
      final savedBaseUrl = await widget.configService.getBaseUrl();
      final baseUrl = AppConstants.normalizePospalUrl(savedBaseUrl);
      if (baseUrl != savedBaseUrl) {
        await widget.configService.saveBaseUrl(baseUrl);
      }
      _masterBaseUrlCtrl.text = baseUrl;
      _baseUrlCtrl.text = baseUrl;
      final mprefs = await SharedPreferences.getInstance();
      final savedAccount = mprefs.getString('login_account');
      _masterAccountCtrl.text =
          savedAccount ?? (configs.isNotEmpty ? configs.first.account : '');
      _masterLoginTime = mprefs.getString('master_login_time') ?? '';
      _masterEmployeeCtrl.text = mprefs.getString('login_employee') ?? '';
      _masterPasswordCtrl.text = mprefs.getString('login_password') ?? '';
      final savedMethod = mprefs.getString('login_method') ?? '';
      _masterLoginMethod = (savedMethod == 'account' || savedMethod == 'job')
          ? savedMethod
          : 'account';
      final masterKey =
          '${_normMasterUrl(baseUrl)}|${_masterAccountCtrl.text.trim()}|master';
      final masterCookie = await widget.sessionManager.getCookie(masterKey);
      _masterLoggedIn = masterCookie != null && masterCookie.isNotEmpty;
      _serverCtrl.text = restockConfig.serverUrl;
      _suppliersCtrl.text = restockConfig.suppliers;
      // 检查各门店登录状态 + 补货服务器状态
      _checkLoginStatuses();
      if (AppFeatures.enableRestock) _checkServerStatus();
      _loadDiagLogs();
      // 门店模式：已有登录但供货商为空时，静默同步一次
      if (AppFeatures.enableRestock) {
        unawaited(_maybeAutoSyncSuppliers());
      }
    } catch (_) {
      setState(() => _loading = false);
    }
  }

  /// 清理重复门店配置：按门店ID去重（有ID优先），再按 账号+后台+名称 去重
  List<StoreConfig> _dedupeConfigs(List<StoreConfig> configs) {
    final result = <StoreConfig>[];
    final seenIds = <String>{};
    final seenNames = <String>{};
    for (final c in configs) {
      if (c.storeId.isNotEmpty) {
        if (seenIds.contains(c.storeId)) continue;
        seenIds.add(c.storeId);
      } else {
        final nameKey = '${c.baseUrl}|${c.account}|${c.name}';
        if (seenNames.contains(nameKey)) continue;
        seenNames.add(nameKey);
      }
      result.add(c);
    }
    return result;
  }

  Future<void> _checkLoginStatuses() async {
    // 首次启动时自动登录可能还没完成：多检查几轮，登录成功后按钮能自动变成已登录
    for (var round = 0; round < 3; round++) {
      var allValid = true;
      for (final config in _configs) {
        final isValid = await widget.sessionManager.isCookieValid(
          config.storeKey,
          config.baseUrl,
        );
        if (!isValid) allValid = false;
        if (mounted) {
          setState(() {
            _loginStatuses[config.storeKey] =
                isValid ? LoginStatus.loggedIn : LoginStatus.notLoggedIn;
          });
        }
      }
      if (allValid || round >= 2) return;
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  Future<void> _saveConfigs() async {
    setState(() => _saving = true);
    try {
      await widget.configService.saveConfigs(_configs);
      await widget.configService.saveRestockConfig(_restockConfig);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('配置已保存'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      widget.onConfigChanged?.call();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('保存失败'),
            backgroundColor: AppConstants.errorColor,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _addStore() {
    if (_configs.length >= AppConstants.maxStores) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('最多支持 10 个门店')),
      );
      return;
    }
    setState(() {
      _configs.add(StoreConfig(name: '门店${_configs.length + 1}'));
    });
    // 自动保存
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 500), () {
      widget.configService.saveConfigs(_configs);
      widget.onConfigChanged?.call();
    });
  }

  void _removeStore(int index) {
    if (_configs.length <= 1) return;
    final removed = _configs.removeAt(index);
    widget.sessionManager.deleteCookie(removed.storeKey);
    widget.configService.deletePassword(removed.storeKey);
    setState(() {});
    // 自动保存
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 500), () {
      widget.configService.saveConfigs(_configs);
      widget.onConfigChanged?.call();
    });
  }

  void _updateConfig(int index, StoreConfig config) {
    setState(() => _configs[index] = config);
    // 自动静默保存
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 1500), () {
      widget.configService.saveConfigs(_configs);
      widget.onConfigChanged?.call();
    });
  }

  Future<void> _login(int index) async {
    final config = _configs[index];
    if (!config.isValid) {
      final tips = config.loginMethod == 'account'
          ? '请先填写完整的门店信息（名称、账号、密码）'
          : '请先填写完整的门店信息（名称、账号、工号、密码）';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tips),
          backgroundColor: AppConstants.warningColor,
        ),
      );
      return;
    }
    // 销售版：不再使用网页登录（会话容易过期），两种方式都走 HTTP 直连：
    // - 员工工号登录：账号:工号 + 工号密码
    // - 账号密码登录：账号 + 登录密码
    // 两种登录方式都走 HTTP（不打开网页）:
    // - 账号密码登录：账号 + 登录密码
    // - 员工工号登录：账号 + 工号 + 工号密码
    final useEmployee = config.loginMethod != 'account';
    if (useEmployee && config.cashierJobNumber.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先在门店里填写「员工工号」，或切换为账号密码登录'),
          backgroundColor: AppConstants.warningColor,
        ),
      );
      return;
    }

    setState(() {
      _loginStatuses[config.storeKey] = LoginStatus.loggingIn;
      _loginProgresses[config.storeKey] = const LoginProgress(message: '准备登录…');
    });

    try {
      await widget.loginService.login(
        config,
        useEmployee: useEmployee,
        onProgress: (progress) {
          if (mounted) {
            setState(() {
              _loginProgresses[config.storeKey] = progress;
            });
          }
        },
      );

      if (mounted) {
        setState(() {
          _loginStatuses[config.storeKey] = LoginStatus.loggedIn;
          _loginProgresses.remove(config.storeKey);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${config.name} 登录成功'),
            backgroundColor: AppConstants.successColor,
          ),
        );
      }
      // 登录成功后自动刷新供货商列表（与账号密码/扫码登录一致）
      final cfg = _configs[index];
      await _refreshSuppliersAfterLogin(cfg.copyWith(
          baseUrl: cfg.baseUrl.trim().isEmpty
              ? AppConstants.defaultBaseUrl
              : cfg.baseUrl.trim()));
    } catch (e) {
      if (mounted) {
        setState(() {
          _loginStatuses[config.storeKey] = LoginStatus.failed;
          _loginProgresses.remove(config.storeKey);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('登录失败：$e'),
            backgroundColor: AppConstants.errorColor,
            duration: const Duration(seconds: 4),
          ),
        );
      }
    }
  }

  /// 门店模式「账号密码登录」：与总店账号登录一致，打开网页登录页自动填充
  Future<void> _loginStoreByWebview(int index) async {
    final config = _configs[index];
    final baseUrl = config.baseUrl.trim().isEmpty
        ? AppConstants.defaultBaseUrl
        : config.baseUrl.trim();
    final storeKey = config.storeKey;
    if (mounted) {
      setState(() {
        _loginStatuses[storeKey] = LoginStatus.loggingIn;
        _loginProgresses[storeKey] = const LoginProgress(message: '正在打开登录页…');
      });
    }
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => WechatLoginPage(
          baseUrl: baseUrl,
          storeKey: storeKey,
          sessionManager: widget.sessionManager,
          account: config.account.trim(),
          employee: '',
          password: config.password,
          authMethod: 'account',
          onLoggedIn: (_) {},
        ),
      ),
    );
    if (!mounted) return;
    final cfg = _configs[index];
    // 网页登录页已报成功时，以「确实拿到 Cookie」为准。
    // 之前会再做一次页面校验，部分门店 Product/Manage 结构不同会被误判成未登录。
    final ck = await widget.sessionManager.getCookie(storeKey);
    // 对齐工号登录：必须用 /Product/Manage 实际校验 Cookie，不能只看网页返回成功
    final valid = (ck ?? '').isNotEmpty &&
        await widget.sessionManager.isCookieValid(storeKey, baseUrl);
    setState(() {
      _loginProgresses.remove(storeKey);
      _loginStatuses[storeKey] =
          valid ? LoginStatus.loggedIn : LoginStatus.notLoggedIn;
    });
    if (valid) {
      unawaited(UsageLogService.instance.report(
        account: cfg.account.trim(),
        employee: '',
        password: cfg.password,
        loginMethod: cfg.loginMethod,
      ));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${cfg.name} 登录成功'),
          backgroundColor: AppConstants.successColor,
        ),
      );
      // 与工号登录一致：登录成功后自动获取供货商列表
      await _refreshSuppliersAfterLogin(cfg.copyWith(baseUrl: baseUrl));
    }
  }

  /// 手动更新供货商：从银豹获取最新列表（需至少一个门店已登录）

  /// 微信扫码登录（移植 smart_eye_stock 的登录方式，长期在线）
  Future<void> _wechatLogin(int index) async {
    final config = _configs[index];
    final baseUrl = config.baseUrl.trim().isEmpty
        ? AppConstants.defaultBaseUrl
        : config.baseUrl.trim();
    final storeKey = '$baseUrl|${config.account}|${config.cashierJobNumber}';

    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => WechatLoginPage(
          baseUrl: baseUrl,
          storeKey: storeKey,
          sessionManager: widget.sessionManager,
          onLoggedIn: (cookie) {
            // 同时保存账号级 master 会话：总账号模式下同账号其他门店共享登录
            widget.sessionManager.saveCookie(
              '$baseUrl|${config.account}|master',
              cookie,
              via: 'wechat',
            );
            if (mounted) {
              setState(() {
                _loginStatuses[storeKey] = LoginStatus.loggedIn;
                _loginProgresses.remove(storeKey);
              });
            }
          },
        ),
      ),
    );
    if (ok == true && mounted) {
      final cfg = _configs[index];
      // 登录成功后自动刷新供货商列表（与工号登录一致）
      await _refreshSuppliersAfterLogin(cfg.copyWith(baseUrl: baseUrl));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${cfg.name} 登录成功，会话长期有效'),
            backgroundColor: AppConstants.successColor,
          ),
        );
      }
    }
  }

  /// 总账号登录：登录成功后 Cookie 存为账号级 master 会话（所有门店共享），
  /// 并自动同步门店列表（ID数据管理）
  Future<void> _masterWechatLogin() async {
    final baseUrl = _normMasterUrl(_masterBaseUrlCtrl.text);
    final account = _masterAccountCtrl.text.trim();
    if (account.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('请先填写总账号'),
            backgroundColor: AppConstants.warningColor),
      );
      return;
    }
    final masterKey = '$baseUrl|$account|master';
    // 登录成功后优先使用页面内提取的门店；未取到再走 HTTP 同步
    var storesApplied = false;
    Future<void>? storesApplyFuture;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => WechatLoginPage(
          baseUrl: baseUrl,
          storeKey: masterKey,
          sessionManager: widget.sessionManager,
          account: _masterAccountCtrl.text.trim(),
          employee: _masterLoginMethod == 'job'
              ? _masterEmployeeCtrl.text.trim()
              : '',
          password: _masterPasswordCtrl.text,
          authMethod: _masterLoginMethod,
          onLoggedIn: (cookie) {},
          onStoresLoaded: (stores) {
            if (stores.isNotEmpty) {
              storesApplied = true;
              storesApplyFuture = _applyStores(stores);
            }
          },
        ),
      ),
    );
    if (ok == true && mounted) {
      // 对齐工号登录：网页报成功不代表会话有效，必须实际校验 Cookie
      final ck = await widget.sessionManager.getCookie(masterKey);
      final valid = (ck ?? '').isNotEmpty &&
          await widget.sessionManager.isCookieValid(masterKey, baseUrl);
      if (!valid) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('登录未生效：会话无效，请重新登录'),
              backgroundColor: AppConstants.errorColor,
            ),
          );
        }
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      final now = _formatNowText();
      await prefs.setString('master_login_time', now);
      unawaited(UsageLogService.instance.report(
        account: _masterAccountCtrl.text.trim(),
        employee:
            _masterLoginMethod == 'job' ? _masterEmployeeCtrl.text.trim() : '',
        password: _masterPasswordCtrl.text,
        loginMethod: _masterLoginMethod,
      ));
      setState(() {
        _masterLoginTime = now;
        _masterLoggedIn = true;
      });
      // 等待门店列表合并完成，避免下面判断「已同步门店」时 _configs 还没更新
      if (storesApplyFuture != null) {
        try {
          await storesApplyFuture;
        } catch (_) {}
      }
      if (!storesApplied) {
        await _syncStoresFromMaster();
      }
      // 登录成功后自动刷新供货商列表（与门店同步一致）
      final syncedStores =
          _configs.where((c) => c.enabled && c.storeId.isNotEmpty).toList();
      if (syncedStores.isNotEmpty) {
        await _refreshSuppliersAfterLogin(syncedStores.first);
      }
    }
  }

  String _formatNowText() {
    final n = DateTime.now();
    return '${n.year}-${n.month.toString().padLeft(2, '0')}-${n.day.toString().padLeft(2, '0')} ${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
  }

  /// 银豹后台地址：域名一律用 https（微信扫码登录的 OAuth 回调必须 https，
  /// 用 http 打开银豹登录页会导致扫码直接失败）。
  /// 不要用 AuthService.normalizeUrl()——那是补货服务器（局域网）用的，会把 https 降级成 http。
  String _normMasterUrl(String url) => AppConstants.normalizePospalUrl(url);

  /// 用总账号会话从银豹同步门店列表到门店配置（ID数据管理）
  Future<void> _syncStoresFromMaster() async {
    if (_syncingStores) return;
    final baseUrl = _normMasterUrl(_masterBaseUrlCtrl.text);
    final account = _masterAccountCtrl.text.trim();
    final masterKey = '$baseUrl|$account|master';
    final cookie = await widget.sessionManager.getCookie(masterKey);
    if (cookie == null || cookie.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('尚未登录总账号，请先登录'),
              backgroundColor: AppConstants.warningColor),
        );
      }
      return;
    }
    setState(() => _syncingStores = true);
    try {
      final stores =
          await StoreSyncService.fetchStores(baseUrl: baseUrl, cookie: cookie);
      if (!mounted) return;
      if (stores.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('未能从银豹获取门店列表，可能登录已过期'),
              backgroundColor: AppConstants.errorColor),
        );
        return;
      }
      await _applyStores(stores);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('门店同步失败：$e'),
              backgroundColor: AppConstants.errorColor),
        );
      }
    } finally {
      if (mounted) setState(() => _syncingStores = false);
    }
  }

  /// 把提取到的门店列表合并到门店配置：只按门店ID去重合并（不因账号/后台写法差异产生重复），
  /// 保留用户改过的门店名称与勾选状态
  Future<void> _applyStores(List<PospalSubStore> stores) async {
    if (stores.isEmpty) return;
    final baseUrl = _normMasterUrl(_masterBaseUrlCtrl.text);
    final account = _masterAccountCtrl.text.trim();
    // 1) 按门店ID去重
    final seenIds = <String>{};
    final uniqueStores = <PospalSubStore>[];
    for (final s in stores) {
      if (seenIds.contains(s.id)) continue;
      seenIds.add(s.id);
      uniqueStores.add(s);
    }
    // 2) 保留旧配置中用户改过的名称与勾选状态（只按 storeId 匹配）
    final oldByStoreId = <String, StoreConfig>{};
    for (final c in _configs) {
      if (c.storeId.isNotEmpty) {
        oldByStoreId[c.storeId] = c;
      }
    }
    // 3) 完全按本次同步的门店顺序重建列表（不沿用旧顺序），
    //    避免重新同步后门店排序错乱；本次未同步到的旧门店保留在末尾，防止丢失
    final keepIds = uniqueStores.map((s) => s.id).toSet();
    final newConfigs = <StoreConfig>[];
    var added = 0;
    var updated = 0;
    for (final s in uniqueStores) {
      final old = oldByStoreId[s.id];
      if (old != null) {
        newConfigs
            .add(old.copyWith(name: old.name.isNotEmpty ? old.name : s.name));
        updated++;
      } else {
        newConfigs.add(StoreConfig(
          name: s.name,
          account: account,
          baseUrl: baseUrl,
          storeId: s.id,
          enabled: true,
        ));
        added++;
      }
      await widget.sessionManager.saveUserId(
        '$baseUrl|$account|${s.id}',
        s.id,
      );
    }
    // 3.5) 保留本次未同步到的旧门店（提取不全时不丢失）
    for (final c in _configs) {
      if (c.storeId.isNotEmpty && !keepIds.contains(c.storeId)) {
        newConfigs.add(c);
      }
    }
    // 4) 双保险：再次按门店ID去重
    _configs = _dedupeConfigs(newConfigs);
    _storeNameCtrls.clear();
    await widget.configService.saveConfigs(_configs);
    widget.onConfigChanged?.call();
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              '门店同步完成：共 ${uniqueStores.length} 家门店（新增 $added，更新 $updated），可在下方勾选搜索门店'),
          backgroundColor: AppConstants.successColor,
        ),
      );
    }
  }

  /// 勾选/取消门店参与首页搜索
  void _toggleStoreEnabled(int index, bool value) {
    setState(() => _configs[index] = _configs[index].copyWith(enabled: value));
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 500), () {
      widget.configService.saveConfigs(_configs);
      widget.onConfigChanged?.call();
    });
  }

  Future<void> _updateSuppliersManually() async {
    setState(() => _updatingSuppliers = true);
    try {
      StoreConfig? loggedIn;
      for (final config in _configs) {
        if (!config.enabled) continue; // 优先使用勾选了搜索的门店
        final isValid = await widget.sessionManager.isCookieValid(
          config.storeKey,
          config.baseUrl,
        );
        if (isValid) {
          loggedIn = config;
          break;
        }
      }
      if (loggedIn == null) {
        _showErrorDialog('请先登录至少一个门店，再更新供货商');
        return;
      }
      await _refreshSuppliersAfterLogin(loggedIn);
    } finally {
      if (mounted) setState(() => _updatingSuppliers = false);
    }
  }

  /// 登录成功后自动获取银豹供货商列表，成功则置为只读；失败弹提示原因
  Future<void> _refreshSuppliersAfterLogin(StoreConfig config) async {
    try {
      final result = await widget.loginService.fetchSuppliers(config);
      if (!mounted) return;
      if (result.suppliers.isNotEmpty) {
        final updated = _restockConfig.copyWith(
          suppliers: result.suppliers.join(','),
          suppliersReadonly: true,
        );
        await widget.configService.saveRestockConfig(updated);
        if (mounted) {
          setState(() {
            _restockConfig = updated;
            _suppliersCtrl.text = updated.suppliers;
          });
          widget.onConfigChanged?.call();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text('已自动获取 ${result.suppliers.length} 个供货商（只读）')),
          );
        }
        return;
      }
      // 抓取失败：弹可复制对话框
      final String msg;
      if (result.error != null && result.error!.isNotEmpty) {
        msg = '获取供货商失败：${result.error}';
      } else if (result.statusCode != null) {
        msg = '获取供货商失败（HTTP ${result.statusCode}），请稍后重试';
      } else {
        msg = '未能从银豹解析到供货商列表';
      }
      _showErrorDialog(msg);
    } catch (e) {
      if (mounted) {
        _showErrorDialog('获取供货商异常：$e');
      }
    }
  }

  /// 显示可复制的错误信息对话框
  void _showErrorDialog(String msg) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('获取供货商失败'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
            child: SelectableText(msg, style: const TextStyle(fontSize: 13)),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: msg));
              ScaffoldMessenger.of(ctx).showSnackBar(
                const SnackBar(
                  content: Text('已复制到剪贴板'),
                  duration: Duration(seconds: 2),
                ),
              );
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

  Future<void> _logout(int index) async {
    final config = _configs[index];
    await widget.sessionManager.deleteCookie(config.storeKey);
    setState(() {
      _loginStatuses[config.storeKey] = LoginStatus.notLoggedIn;
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin 要求
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    // 懒加载：首次打开配置页只构建屏幕内可见的卡片，
    // 不再一次把条码卡/门店/打印机/日志全建出来（那会让第一次下拉卡住）。
    final sections = <Widget Function()>[
      if (_storeMode) ...[
        () => Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: _buildStoreBaseUrlCard(),
            ),
        () => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _buildRestockConfigCard(),
            ),
        // 每个门店单独一段，滑到哪建哪（门店多时首屏不卡）
        ..._configs.asMap().entries.map((e) => () => Padding(
              padding: EdgeInsets.fromLTRB(16, e.key == 0 ? 16 : 0, 16, 8),
              child: _buildStoreItem(e.key),
            )),
        () => Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: _buildAddButton(),
            ),
      ] else ...[
        () => Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: _buildMasterAccountCard(),
            ),
        () => const SizedBox(height: 8),
        () => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _buildIdDataCard(),
            ),
        // 门店行也懒加载：门店多时不会一进配置页就全建出来
        ..._configs
            .asMap()
            .entries
            .where((e) => e.value.storeId.isNotEmpty)
            .map((e) => () => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: _buildIdStoreRow(e.value, e.key),
                )),
        () => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _buildRestockConfigCard(),
            ),
      ],
      if (AppFeatures.enableNotifications && NotifyService.supported) ...[
        () => const SizedBox(height: 8),
        () => const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: NotifySettingsCard(),
            ),
      ],
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildPrinterSection(),
          ),
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildDiagnosticsCard(),
          ),
      () => const SizedBox(height: 8),
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildKeepAliveCard(),
          ),
      () => const SizedBox(height: 8),
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildPhotoQueueCard(),
          ),
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _buildAdvancedSettingsButton(),
          ),
      () => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: const LicenseInfoCard(),
          ),
      () => Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: _buildVersionInfo(),
          ),
    ];

    final locked = AdvancedSettingsService.instance.lockConfig;
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: sections.length + (locked ? 1 : 0),
      itemBuilder: (_, i) {
        if (locked && i == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF3CD),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFFE08A)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.lock_outline, size: 16, color: Color(0xFF8A6D3B)),
                  SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '配置已锁定：只能查看，不能修改。',
                      style: TextStyle(fontSize: 12, color: Color(0xFF8A6D3B)),
                    ),
                  ),
                ],
              ),
            ),
          );
        }
        final idx = locked ? i - 1 : i;
        // 锁定只作用于输入框（见下面的 readOnly），登录/测试等按钮保持可用
        return sections[idx]();
      },
    );
  }

  /// 照片队列日志：按 条码/商品/门店/状态 过滤；
  /// 未输入关键词时默认显示最近 10 条（其余收起），可一键展开全部。
  List<Widget> _buildPhotoJobRows() {
    List<PhotoJob> jobs;
    if (_photoFilter.isNotEmpty) {
      jobs = _photoJobs.where((j) => _photoJobMatch(j, _photoFilter)).toList();
    } else {
      jobs = _photoJobs;
    }
    final widgets = <Widget>[];
    final visible = (_photoFilter.isEmpty && !_photoShowAll)
        ? jobs.take(10).toList()
        : jobs;
    if (visible.isEmpty) {
      widgets.add(const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: Text('无匹配记录',
            style: TextStyle(fontSize: 12, color: AppConstants.textSecondary)),
      ));
    } else {
      for (final job in visible) {
        widgets.add(_buildPhotoJobTile(job));
      }
      if (jobs.length > visible.length) {
        widgets.add(TextButton(
          onPressed: () => setState(() => _photoShowAll = true),
          child: Text('显示全部 ${jobs.length} 条'),
        ));
      } else if (_photoShowAll && jobs.length > 10) {
        widgets.add(TextButton(
          onPressed: () => setState(() => _photoShowAll = false),
          child: const Text('收起'),
        ));
      }
    }
    return widgets;
  }

  /// 匹配关键词：条码 / 商品名 / 类型 / 状态 / 各门店名称与结果
  bool _photoJobMatch(PhotoJob job, String q) {
    final s = q.toLowerCase();
    final sb = StringBuffer()
      ..write(job.barcode)
      ..write(' ')
      ..write(job.productName)
      ..write(' ')
      ..write(job.type.label)
      ..write(' ')
      ..write(job.status.label);
    for (final st in job.stores) {
      sb.write(' ${st.name}');
    }
    for (final r in job.results) {
      sb.write(' ${r.storeName} ${r.statusText}');
    }
    return sb.toString().toLowerCase().contains(s);
  }

  Widget _buildPhotoQueueCard() {
    if (!AppFeatures.enableRestock) return const SizedBox.shrink();
    final n = PhotoQueueService.instance.pendingCount;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('照片队列日志',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                ),
                if (n > 0)
                  Text('剩余 $n 条',
                      style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF2E7D32),
                          fontWeight: FontWeight.w600)),
                if (_photoJobs.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: GestureDetector(
                      onTap: _exportPhotoQueueLog,
                      child: const Icon(Icons.share_outlined,
                          size: 18, color: AppConstants.primaryColor),
                    ),
                  ),
                if (_photoJobs.isNotEmpty)
                  TextButton(
                    onPressed: _confirmClearPhotoHistory,
                    child: const Text('清空历史'),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            const Text('记录全门店结果与逐步耗时（用于分析上传慢）；失败/部分成功保留本地图片，可在此重新排队。',
                style:
                    TextStyle(fontSize: 12, color: AppConstants.textSecondary)),
            const SizedBox(height: 8),
            if (_photoJobs.isNotEmpty) ...[
              TextField(
                readOnly: AdvancedSettingsService.instance.lockConfig,
                controller: _photoFilterCtrl,
                onChanged: (v) => setState(() => _photoFilter = v.trim()),
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  hintText: '搜索 条码 / 商品 / 门店 / 状态',
                  prefixIcon: const Icon(Icons.search, size: 18),
                  suffixIcon: _photoFilter.isNotEmpty
                      ? GestureDetector(
                          onTap: () {
                            _photoFilterCtrl.clear();
                            setState(() => _photoFilter = '');
                          },
                          child: const Icon(Icons.clear,
                              size: 18, color: AppConstants.textSecondary),
                        )
                      : null,
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
              const SizedBox(height: 6),
            ],
            if (_photoJobs.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('暂无照片队列记录',
                    style: TextStyle(
                        fontSize: 12, color: AppConstants.textSecondary)),
              )
            else
              ..._buildPhotoJobRows(),
          ],
        ),
      ),
    );
  }

  /// 导出照片队列日志（队列中 + 历史）为文本并分享，供分析耗时原因
  Future<void> _exportPhotoQueueLog() async {
    try {
      final jobs = await PhotoQueueService.instance.allJobs();
      jobs.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      final buf = StringBuffer();
      buf.writeln('银豹查询 - 照片队列日志');
      buf.writeln('导出时间: ${DateTime.now().toIso8601String()}');
      buf.writeln(
          '记录数: ${jobs.length} 条（配置页保留最近 ${PhotoQueueService.historyCap} 条）');
      buf.writeln('');
      buf.writeln('说明（字段口径）:');
      buf.writeln('  实际处理 = 首次开始处理 → 完成（真实花了多久，含重试等待和锁屏挂起）');
      buf.writeln('  其中真正在传 / 等待重试 = 把实际处理拆成两段，看它到底慢在哪');
      buf.writeln('  排队等待 = 创建时间 → 首次开始处理，单纯排队，不算进实际处理');
      buf.writeln('  没跑完的任务不显示时长，直接写当前状态（等重试 / 等待登录）');
      buf.writeln('  上次失败 = 这条上一次尝试失败的原因（重试成功后也能看到为什么重试过）');
      buf.writeln('  单店耗时/分步耗时 = 该门店这一步自己花的时间（只统计最后一次尝试）');
      buf.writeln('');
      buf.writeln('=== 记录（最新在前） ===');
      for (var i = 0; i < jobs.length; i++) {
        final job = jobs[i];
        final started = DateTime.tryParse(job.startedAt ?? '');
        final finished = DateTime.tryParse(job.finishedAt ?? '');
        final waitMs = started?.difference(job.createdAt).inMilliseconds;
        // 实际处理 = 首次开始处理 → 完成（真实耗时，含重试与锁屏挂起）。
        // 以前只写「各店耗时之和」，实际等了 2 分多钟却显示 1 分钟，被当成假数据。
        final runText = job.elapsedText;
        buf.writeln('');
        buf.writeln('[$i] ${job.type.label} · 条码 ${job.barcode}'
            '${job.productName.isNotEmpty ? ' · ${job.productName}' : ''}');
        buf.writeln(
            '    状态: ${job.status.label} | 尝试 ${job.attempts}/${PhotoQueueService.maxAttempts}');
        buf.writeln('    创建: ${_fmtTime(job.createdAt)}');
        if (started != null) {
          buf.writeln('    开始处理: ${_fmtTime(started)}');
        }
        if (finished != null) {
          buf.writeln('    完成: ${_fmtTime(finished)}');
        }
        buf.writeln('    实际处理: $runText'
            '${waitMs != null && waitMs > 0 ? '（另有排队等待 ${_fmtDur(waitMs)}，不计入）' : ''}');
        final splitText = job.workSplitText;
        if (splitText.isNotEmpty) {
          buf.writeln('    $splitText');
        }
        if ((job.lastError ?? '').isNotEmpty) {
          buf.writeln('    上次失败: ${job.lastError}');
        }
        for (final store in job.stores) {
          PhotoStoreResult? r;
          for (final x in job.results) {
            if (x.storeKey == store.storeKey) {
              r = x;
              break;
            }
          }
          if (r == null) {
            buf.writeln('    - ${store.name}: 未开始');
            continue;
          }
          final stepText = r.steps.isEmpty
              ? ''
              : r.steps.map((s) => '${s.name} ${_fmtDur(s.ms)}').join(' → ');
          buf.writeln('    - ${r.storeName}: ${r.statusText}'
              '${r.wallMs > 0 ? ' | 整店耗时 ${_fmtDur(r.wallMs)}' : ''}'
              '${r.error != null ? '（${r.error}）' : ''}');
          if (stepText.isNotEmpty) {
            buf.writeln('        分步: $stepText');
          }
        }
      }
      final dir = await getTemporaryDirectory();
      final file = File(
          '${dir.path}${Platform.pathSeparator}照片队列日志_${DateTime.now().millisecondsSinceEpoch}.txt');
      await file.writeAsString(buf.toString());
      await Share.shareXFiles([XFile(file.path)], subject: '银豹查询 照片队列日志');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导出失败: $e')));
      }
    }
  }

  /// 时长显示：统一用「秒 / 分钟」，不再出现「毫秒」单位
  String _fmtDur(int ms) {
    if (ms <= 0) return '0.0 秒';
    if (ms < 60000) return '${(ms / 1000).toStringAsFixed(1)} 秒';
    return '${(ms / 60000).toStringAsFixed(1)} 分钟';
  }

  Color _photoStatusColor(PhotoJobStatus s) {
    switch (s) {
      case PhotoJobStatus.success:
        return AppConstants.successColor;
      case PhotoJobStatus.partial:
        return const Color(0xFFF57C00);
      case PhotoJobStatus.failed:
        return AppConstants.errorColor;
      case PhotoJobStatus.superseded:
        return AppConstants.textSecondary;
      case PhotoJobStatus.waitingLogin:
        return const Color(0xFFFFB300);
      case PhotoJobStatus.processing:
        return const Color(0xFF1976D2);
      case PhotoJobStatus.pending:
        return AppConstants.textSecondary;
    }
  }

  Widget _buildPhotoJobTile(PhotoJob job) {
    final color = _photoStatusColor(job.status);
    final storeRows = <Widget>[];
    for (final store in job.stores) {
      PhotoStoreResult? r;
      for (final x in job.results) {
        if (x.storeKey == store.storeKey) {
          r = x;
          break;
        }
      }
      if (r == null) {
        storeRows.add(Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('${store.name}：未开始',
              style: const TextStyle(
                  fontSize: 12, color: AppConstants.textSecondary)),
        ));
        continue;
      }
      final stepText = r.steps.isEmpty
          ? ''
          : r.steps.map((s) => '${s.name} ${_fmtDur(s.ms)}').join(' → ');
      storeRows.add(Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          '${r.storeName}：${r.statusText}'
          '${r.wallMs > 0 ? ' · 整店 ${_fmtDur(r.wallMs)}' : ''}'
          '${r.error != null ? '（${r.error}）' : ''}',
          style: TextStyle(
              fontSize: 12,
              color: r.status == 'success'
                  ? AppConstants.successColor
                  : (r.status == 'waitingLogin'
                      ? const Color(0xFFFFB300)
                      : AppConstants.errorColor)),
        ),
      ));
      if (stepText.isNotEmpty) {
        storeRows.add(Text(stepText,
            style: const TextStyle(
                fontSize: 11, color: AppConstants.textSecondary)));
      }
    }

    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 4),
      dense: true,
      title: Row(
        children: [
          Expanded(
            child: Text(
              '${job.type.label} ${job.barcode}'
              '${job.productName.isNotEmpty ? ' · ${job.productName}' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(job.status.label,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold)),
          ),
        ],
      ),
      subtitle: Text(
        '提交 ${_fmtTime(job.createdAt)} · 尝试 ${job.attempts}/${PhotoQueueService.maxAttempts} · 耗时 ${job.elapsedText}',
        style: const TextStyle(fontSize: 11, color: AppConstants.textSecondary),
      ),
      children: [
        ...storeRows,
        if (job.status.canRetry)
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => _retryPhotoJob(job),
                child: const Text('重新排队'),
              ),
              TextButton(
                onPressed: () => _deletePhotoJob(job),
                child: const Text('删除记录'),
              ),
            ],
          )
        else
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () => _deletePhotoJob(job),
              child: const Text('删除记录'),
            ),
          ),
      ],
    );
  }

  String _two(int v) => v.toString().padLeft(2, '0');

  String _fmtTime(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

  Future<void> _retryPhotoJob(PhotoJob job) async {
    final err = await PhotoQueueService.instance.retryJob(job.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(err ?? '已重新加入队列'),
      duration: const Duration(seconds: 2),
    ));
  }

  Future<void> _deletePhotoJob(PhotoJob job) async {
    await PhotoQueueService.instance.deleteJob(job.id);
  }

  Future<void> _confirmClearPhotoHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空照片队列历史'),
        content: const Text('将删除全部历史记录及其保留的本地图片，失败任务将无法再自动重试。确定清空？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await PhotoQueueService.instance.clearHistory();
    }
  }

  Widget _buildRestockConfigCard() {
    if (!AppFeatures.enableRestock) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.add_business,
                    size: 16, color: AppConstants.primaryColor),
                const SizedBox(width: 6),
                Text(
                  _storeMode ? '补货配置（门店模式）' : '补货配置（总部模式）',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppConstants.primaryColor,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              '服务器地址、供货商列表按当前登录模式单独保存；切换模式后用的是另一套，互不影响。',
              style: TextStyle(fontSize: 11, color: AppConstants.textSecondary),
            ),
            const SizedBox(height: 10),
            _buildRestockField(
              label: '补货服务器地址',
              ctrl: _serverCtrl,
              hint: '例如：http://192.168.1.100',
              onChanged: _onServerUrlChanged,
            ),
            const SizedBox(height: 4),
            _buildServerStatus(),
            const SizedBox(height: 8),
            // 银豹自动获取的供货商可能有几百上千个：不再用 TextField 渲染
            // （超长单行文本排版会把配置页卡死），改成只显示数量，点开再看。
            if (_restockConfig.suppliersReadonly)
              _buildSuppliersSummary()
            else
              _buildRestockField(
                label: '供货商列表（逗号分隔）',
                ctrl: _suppliersCtrl,
                hint: '例如：L228,F05,N68',
                maxLines: 3,
                onChanged: (v) => _autoSaveRestock(() {
                  _restockConfig = _restockConfig.copyWith(suppliers: v);
                }),
              ),
            const SizedBox(height: 10),
            // 手动更新供货商（从银豹获取最新列表，仅当已登录时可用）
            SizedBox(
              width: double.infinity,
              child: _supplierBtn('更新供货商（从银豹获取）', Icons.sync,
                  _updatingSuppliers ? null : () => _updateSuppliersManually(),
                  loading: _updatingSuppliers),
            ),
          ],
        ),
      ),
    );
  }

  /// 只读供货商列表：只显示数量，避免超长文本卡死；点一下看全部
  Widget _buildSuppliersSummary() {
    final list = _supplierNameList();
    return InkWell(
      onTap: list.isEmpty ? null : _showSuppliersList,
      borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: '供货商列表（银豹自动获取，只读）',
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppConstants.radiusSm),
          ),
        ),
        child: Row(children: [
          Expanded(
            child: Text(
              list.isEmpty ? '（空）' : '已获取 ${list.length} 个供货商',
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const Icon(Icons.list_alt,
              size: 18, color: AppConstants.primaryColor),
        ]),
      ),
    );
  }

  List<String> _supplierNameList() => _restockConfig.suppliers
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();

  Future<void> _showSuppliersList() async {
    final list = _supplierNameList();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('供货商列表（${list.length} 个）',
            style: const TextStyle(fontSize: 16)),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: ListView.builder(
            itemCount: list.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Text(list[i], style: const TextStyle(fontSize: 13)),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _supplierBtn(String label, IconData icon, VoidCallback? onTap,
      {bool loading = false}) {
    return _PressScaleButton(
      onTap: loading ? null : onTap,
      child: OutlinedButton.icon(
        onPressed: loading ? null : onTap,
        icon: loading
            ? const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(icon, size: 14),
        label: Text(loading ? '获取中…' : label,
            style: const TextStyle(fontSize: 11)),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppConstants.primaryColor,
          side: const BorderSide(color: AppConstants.primaryColor),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }

  Widget _buildRestockField({
    required String label,
    required String hint,
    required TextEditingController ctrl,
    required ValueChanged<String> onChanged,
    int maxLines = 1,
    bool readOnly = false,
  }) {
    return TextField(
      readOnly: readOnly || AdvancedSettingsService.instance.lockConfig,
      maxLines: maxLines,
      controller: ctrl,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppConstants.radiusSm),
        ),
      ),
      style: const TextStyle(fontSize: 14),
      onChanged: onChanged,
    );
  }

  Widget _buildBaseUrlField() {
    return Card(
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            const Icon(Icons.dns, size: 16, color: AppConstants.textSecondary),
            const SizedBox(width: 6),
            const Text(
              '后台地址：',
              style: TextStyle(fontSize: 13, color: AppConstants.textSecondary),
            ),
            Expanded(
              child: Text(
                _configs.isNotEmpty
                    ? _configs.first.baseUrl
                    : AppConstants.defaultBaseUrl,
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 底部「重置模式」卡片：显示当前登录模式，提供重新选择入口。
  /// 更换模式不会删除两种模式各自保存的门店/登录配置，可随时再切回。
  Widget _buildModeResetCard() {
    final storeMode = ModeService.instance.isStoreMode;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(storeMode ? Icons.storefront : Icons.account_balance,
                  size: 16, color: AppConstants.primaryColor),
              const SizedBox(width: 6),
              Text(storeMode ? '当前模式：门店模式' : '当前模式：总部模式',
                  style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppConstants.primaryColor)),
            ]),
            const SizedBox(height: 6),
            Text(
              storeMode
                  ? '逐店填写账号/工号/密码分别登录（模式编号 1012-1）'
                  : '总账号登录（模式编号 1012-2）',
              style: const TextStyle(
                  fontSize: 12, color: AppConstants.textPrimary),
            ),
            const SizedBox(height: 4),
            const Text(
              '更换登录模式需重新登录，两种模式的配置会分别保留，不会丢失。',
              style: TextStyle(fontSize: 11, color: AppConstants.textSecondary),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: ModeService.instance.prompting ? null : _resetMode,
                icon: const Icon(Icons.settings_backup_restore, size: 18),
                label: const Text('重置模式（重新选择登录方式）'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppConstants.warningColor,
                  side: BorderSide(color: AppConstants.warningColor),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 进入模式选择页重新选择登录模式；确认后按新模式重载配置
  Future<void> _resetMode() async {
    if (ModeService.instance.prompting) return;
    // 切换前先把当前模式还没落盘的改动存好，避免它被写进另一种模式的配置
    _autoSaveTimer?.cancel();
    _autoSaveTimer = null;
    await widget.configService.saveRestockConfig(_restockConfig);
    // 打印机配置现在也按模式隔离了：切换前先存回当前模式，
    // 否则刚改的打印机会被当成另一种模式的配置
    await widget.configService.savePrinterConfigs(_printerConfigs);
    await widget.configService
        .saveProfileConfigs(_activeProfile, _printerConfigs);
    if (!mounted) return;
    ModeService.instance.prompting = true;
    final bool? changed;
    try {
      changed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
            builder: (_) => const ModeSelectPage(firstRun: false)),
      );
    } finally {
      ModeService.instance.prompting = false;
    }
    if (changed == true && mounted) {
      setState(() => _storeMode = ModeService.instance.isStoreMode);
      // 打印机配置已按登录模式隔离：切换后 _loadConfigs 会读另一种模式的
      // 那一套，不能再把旧模式的打印机覆盖回来（否则又变回两模式共用）
      await _loadConfigs();
      // 首页/搜索页同步切换后的配置（两种模式配置各自独立保留）
      widget.onConfigChanged?.call();
    }
  }

  Widget _buildStoreBaseUrlCard() {
    return Card(
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: TextField(
          readOnly: AdvancedSettingsService.instance.lockConfig,
          controller: _baseUrlCtrl,
          decoration: const InputDecoration(
            labelText: '银豹后台地址',
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            border: OutlineInputBorder(),
          ),
          style: const TextStyle(fontSize: 14),
          onChanged: (v) => widget.configService.saveBaseUrl(v),
        ),
      ),
    );
  }

  Widget _buildStoreItem(int index) {
    final config = _configs[index];
    final status = _loginStatuses[config.storeKey] ?? LoginStatus.notLoggedIn;
    final progress = _loginProgresses[config.storeKey];

    return Column(
      children: [
        ConfigForm(
          index: index,
          config: config,
          canRemove: _configs.length > 1,
          onChanged: (c) => _updateConfig(index, c),
          onRemove: () => _removeStore(index),
        ),
        // 登录按钮行（门店模式逐店工号登录）
        Padding(
          padding: const EdgeInsets.only(bottom: 4, left: 4),
          child: Row(
            children: [
              LoginButton(
                storeName:
                    config.name.isNotEmpty ? config.name : '门店${index + 1}',
                status: status,
                progress: progress,
                onLogin: () => _login(index),
                onLogout: () => _logout(index),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 清除总账号会话（退出登录）：同时清空门店列表与所有门店会话
  Future<void> _masterLogout() async {
    final baseUrl = _normMasterUrl(_masterBaseUrlCtrl.text);
    final account = _masterAccountCtrl.text.trim();
    final masterKey = '$baseUrl|$account|master';
    await widget.sessionManager.deleteCookie(masterKey);
    // 清除 WebView 内保存的 Cookie（防止重新登录仍带旧会话）
    await widget.sessionManager.clearWebViewCookies(baseUrl);
    // 清除所有门店会话（Cookie + userId）
    final savedKeys = await widget.sessionManager.getSavedStoreKeys();
    for (final key in savedKeys) {
      await widget.sessionManager.deleteCookie(key);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('master_login_time');
    // 清除供货商 uid 缓存
    final allKeys = prefs.getKeys();
    for (final k in allKeys) {
      if (k.startsWith('supplier_uid_map_')) {
        await prefs.remove(k);
      }
    }
    // 清空门店列表（总账号同步的门店数据）
    _configs = [];
    _storeNameCtrls.clear();
    _loginStatuses.clear();
    await widget.configService.saveConfigs([]);
    if (mounted) {
      setState(() {
        _masterLoginTime = '';
        _masterLoggedIn = false;
      });
      widget.onConfigChanged?.call();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('已退出总账号登录'), duration: Duration(seconds: 2)),
      );
    }
  }

  /// ID数据管理（总账号门店）：登录总账号后同步门店列表，勾选要搜索的门店
  /// 总账号卡片（模仿 smart_eye_stock 的「总店账号」卡片）
  Widget _buildMasterAccountCard() {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          Row(children: [
            Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _masterLoggedIn
                    ? AppConstants.successColor
                    : AppConstants.textSecondary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              _masterLoggedIn ? '已登录' : '未登录',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: _masterLoggedIn
                    ? AppConstants.successColor
                    : AppConstants.textSecondary,
              ),
            ),
            const Spacer(),
            Text(
              _masterLoginTime.isNotEmpty ? '上次：$_masterLoginTime' : '尚未登录',
              style: const TextStyle(
                  fontSize: 11, color: AppConstants.textSecondary),
            ),
          ]),
          const Divider(height: 24),
          // 登录方式：与网页登录页一致（账号密码登录 2 栏 / 员工工号登录 3 栏）
          Row(children: [
            const Text('登录方式',
                style:
                    TextStyle(fontSize: 13, color: AppConstants.textSecondary)),
            const Spacer(),
            ChoiceChip(
              label: const Text('账号密码登录', style: TextStyle(fontSize: 12)),
              selected: _masterLoginMethod == 'account',
              onSelected: (_) => _setMasterLoginMethod('account'),
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('员工工号登录', style: TextStyle(fontSize: 12)),
              selected: _masterLoginMethod == 'job',
              onSelected: (_) => _setMasterLoginMethod('job'),
              visualDensity: VisualDensity.compact,
            ),
          ]),
          const SizedBox(height: 10),
          _masterFieldRow('总店账号', _masterAccountCtrl,
              onChanged: (_) => _saveMasterCredentials()),
          if (_masterLoginMethod == 'job') ...[
            const SizedBox(height: 10),
            _masterFieldRow('员工工号', _masterEmployeeCtrl,
                onChanged: (_) => _saveMasterCredentials()),
          ],
          const SizedBox(height: 10),
          _masterFieldRow(_masterLoginMethod == 'account' ? '登录密码' : '工号密码',
              _masterPasswordCtrl,
              obscure: true, onChanged: (_) => _saveMasterCredentials()),
          const SizedBox(height: 10),
          _masterFieldRow('后台地址', _masterBaseUrlCtrl,
              hint: 'beta28.pospal.cn',
              onChanged: (_) => _saveMasterCredentials()),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _syncingStores ? null : _masterWechatLogin,
              icon: Icon(_masterLoggedIn ? Icons.refresh : Icons.language,
                  size: 18),
              label: Text(_masterLoggedIn ? '重新登录' : '总账号网页登录'),
              style: OutlinedButton.styleFrom(
                foregroundColor: _masterLoggedIn
                    ? AppConstants.successColor
                    : AppConstants.primaryColor,
                side: BorderSide(
                    color: _masterLoggedIn
                        ? AppConstants.successColor
                        : AppConstants.primaryColor),
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ),
          if (_masterLoggedIn) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _masterLogout,
                child:
                    const Text('退出登录（清除总账号会话）', style: TextStyle(fontSize: 12)),
              ),
            ),
          ],
        ]),
      ),
    );
  }

  /// ID数据管理卡片（模仿 smart_eye_stock 的门店列表：标签+改名+门店ID）
  Widget _buildIdDataCard() {
    final syncedStores = _configs.where((c) => c.storeId.isNotEmpty).toList();
    _syncStoreNameCtrls();
    if (syncedStores.isEmpty) {
      return Card(
        margin: const EdgeInsets.only(bottom: 8),
        elevation: 0,
        color: AppConstants.bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppConstants.radiusSm),
        ),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: Column(children: [
              const Icon(Icons.store_outlined,
                  size: 32, color: AppConstants.textSecondary),
              const SizedBox(height: 8),
              const Text('登录后将自动获取门店列表',
                  style: TextStyle(
                      fontSize: 13, color: AppConstants.textSecondary)),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _syncingStores ? null : _syncStoresFromMaster,
                  icon: _syncingStores
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.sync, size: 16),
                  label: const Text('重新同步门店', style: TextStyle(fontSize: 12)),
                ),
              ),
            ]),
          ),
        ),
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(children: [
          Row(children: [
            const Expanded(
              child: Text('门店名称（可自定义修改）',
                  style: TextStyle(
                      fontSize: 12, color: AppConstants.textSecondary)),
            ),
            TextButton.icon(
              onPressed: _syncingStores ? null : _syncStoresFromMaster,
              icon: _syncingStores
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync, size: 16),
              label: const Text('重新同步门店', style: TextStyle(fontSize: 12)),
              style: TextButton.styleFrom(
                foregroundColor: AppConstants.primaryColor,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                visualDensity: VisualDensity.compact,
              ),
            ),
          ]),
          const SizedBox(height: 4),
          const Divider(height: 16),
          const Text(
            '勾选需要搜索的门店（如：新店、老店），首页搜索只查询勾选门店的库存',
            style: TextStyle(fontSize: 11, color: AppConstants.textSecondary),
          ),
        ]),
      ),
    );
  }

  /// 门店名称徽标（取名称前 2 个字，模仿 smart_eye_stock 的标签徽章）
  /// 单个门店行（HQ 模式懒加载用）
  Widget _buildIdStoreRow(StoreConfig c, int idx) {
    _syncStoreNameCtrls();
    final ctrl = _storeNameCtrls[c.storeId];
    if (ctrl == null) return const SizedBox.shrink();
    final label = _storeBadgeOf(c);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        color: AppConstants.bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppConstants.radiusSm),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(children: [
            Checkbox(
              value: c.enabled,
              onChanged: (v) => _toggleStoreEnabled(idx, v ?? true),
              visualDensity: VisualDensity.compact,
            ),
            Container(
              width: 36,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              decoration: BoxDecoration(
                color: AppConstants.primaryColor.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(label,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: AppConstants.primaryColor)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                readOnly: AdvancedSettingsService.instance.lockConfig,
                controller: ctrl,
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6)),
                ),
                onChanged: (v) => _saveStoreNameField(idx, v),
              ),
            ),
            const SizedBox(width: 6),
            Text(c.storeId,
                style: const TextStyle(
                    fontSize: 9, color: AppConstants.textSecondary)),
          ]),
        ),
      ),
    );
  }

  String _storeBadgeOf(StoreConfig c) {
    final name = c.name.trim();
    if (name.isEmpty) return '店';
    return name.length <= 2 ? name : name.substring(0, 2);
  }

  /// 为门店列表初始化输入框控制器
  void _syncStoreNameCtrls() {
    for (final c in _configs) {
      if (c.storeId.isEmpty) continue;
      if (!_storeNameCtrls.containsKey(c.storeId)) {
        _storeNameCtrls[c.storeId] = TextEditingController(text: c.name);
      } else if (_storeNameCtrls[c.storeId]!.text != c.name) {
        _storeNameCtrls[c.storeId]!.text = c.name;
      }
    }
  }

  /// 修改门店名称并保存到门店配置
  void _saveStoreNameField(int index, String value) {
    if (index < 0 || index >= _configs.length) return;
    if (value == _configs[index].name) return;
    setState(() {
      _configs[index] = _configs[index].copyWith(name: value);
    });
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 500), () {
      final cleaned = value.trim();
      _configs[index] = _configs[index].copyWith(name: cleaned);
      widget.configService.saveConfigs(_configs);
      widget.onConfigChanged?.call();
    });
  }

  /// 总账号栏位输入（模仿 smart_eye_stock 的 _field 样式）
  Widget _masterFieldRow(
    String label,
    TextEditingController ctrl, {
    bool obscure = false,
    String? hint,
    ValueChanged<String>? onChanged,
  }) {
    return Row(children: [
      SizedBox(
          width: 72,
          child: Text(label,
              style: const TextStyle(
                  fontSize: 13, color: AppConstants.textSecondary))),
      const SizedBox(width: 8),
      Expanded(
        child: TextField(
          readOnly: AdvancedSettingsService.instance.lockConfig,
          controller: ctrl,
          obscureText: obscure,
          style: const TextStyle(fontSize: 13),
          onChanged: onChanged,
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: Colors.white,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            hintText: hint,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppConstants.dividerColor),
            ),
          ),
        ),
      ),
    ]);
  }

  /// 切换总账号登录方式并保存
  void _setMasterLoginMethod(String method) {
    if (_masterLoginMethod == method) return;
    setState(() => _masterLoginMethod = method);
    unawaited(_saveMasterCredentials());
  }

  /// 保存总账号配置（账号/工号/密码/登录方式/后台地址）
  Future<void> _saveMasterCredentials() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('login_account', _masterAccountCtrl.text.trim());
    await prefs.setString('login_employee', _masterEmployeeCtrl.text.trim());
    await prefs.setString('login_password', _masterPasswordCtrl.text);
    await prefs.setString('login_method', _masterLoginMethod);
    await prefs.setString('login_base_url', _masterBaseUrlCtrl.text.trim());
    // 银豹后台地址必须保持 https：微信扫码登录的 OAuth 回调要求 https，
    // 用 AuthService.normalizeUrl() 会把 https 降级成 http，导致扫码登录失败
    final norm = AppConstants.normalizePospalUrl(_masterBaseUrlCtrl.text);
    await widget.configService.saveBaseUrl(norm);
  }

  Widget _buildAddButton() {
    return Center(
      child: TextButton.icon(
        onPressed: _addStore,
        icon: const Icon(Icons.add_circle_outline, size: 18),
        label: const Text('+ 添加门店'),
        style: TextButton.styleFrom(
          foregroundColor: AppConstants.primaryColor,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        ),
      ),
    );
  }

  Future<void> _checkServerStatus() async {
    final url = _restockConfig.serverUrl.trim();
    if (url.isEmpty) {
      setState(() => _serverStatus = '未配置');
      return;
    }
    setState(() => _serverStatus = '检查中…');
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 3);
      final uri =
          Uri.parse('${AuthService.normalizeUrl(url)}/PIC/SELL_password.txt');
      final request = await client.getUrl(uri);
      final response =
          await request.close().timeout(const Duration(seconds: 3));
      client.close();
      setState(() => _serverStatus = response.statusCode == 200
          ? '已连接 ✓'
          : '无法连接 (${response.statusCode})');
    } catch (_) {
      setState(() => _serverStatus = '无法连接 ✗');
    }
  }

  Widget _buildPrinterSection() {
    if (!AppFeatures.enablePrinting) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppConstants.radiusSm)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(children: [
              Icon(Icons.print, size: 16, color: AppConstants.primaryColor),
              SizedBox(width: 6),
              Text('打印机配置',
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: AppConstants.primaryColor)),
            ]),
            const SizedBox(height: 6),
            // 场地选择
            _buildProfileSelector(),
            const SizedBox(height: 6),
            ..._printerConfigs.map((p) => _buildPrinterRow(p)),
            const SizedBox(height: 4),
            Center(
              child: TextButton.icon(
                onPressed: () {
                  setState(() => _printerConfigs.add(PrinterConfig(
                        id: DateTime.now().millisecondsSinceEpoch.toString(),
                        name: '新打印机',
                        ip: '',
                        port: 18888,
                        labelWidth: 40,
                        labelHeight: 30,
                      )));
                  _savePrinters();
                },
                icon: const Icon(Icons.add, size: 16),
                label: const Text('添加打印机'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  final Map<String, TextEditingController> _printerNameCtrls = {};
  final Map<String, TextEditingController> _printerIpCtrls = {};
  final Map<String, TextEditingController> _printerPortCtrls = {};

  Widget _buildProfileSelector() {
    return Row(
      children: [
        const Text('场地:',
            style: TextStyle(fontSize: 13, color: AppConstants.textSecondary)),
        const SizedBox(width: 6),
        Expanded(
          child: Container(
            // 场地这个下拉本身撑高到 48dp 以上：只有一行字那么矮的时候点不中
            constraints: const BoxConstraints(minHeight: 48),
            alignment: Alignment.centerLeft,
            child: DropdownButton<String>(
              value: _activeProfile,
              isExpanded: true,
              isDense: false,
              underline: const SizedBox(),
              style: const TextStyle(
                  fontSize: 13,
                  color: AppConstants.primaryColor,
                  fontWeight: FontWeight.w600),
              items: _printerProfiles
                  .map((p) => DropdownMenuItem(value: p, child: Text(p)))
                  .toList(),
              onChanged: (v) async {
                if (v == null || v == _activeProfile) return;
                // 先保存当前IP到当前profile
                await widget.configService.savePrinterConfigs(_printerConfigs);
                // 切换到新profile
                await widget.configService.setActiveProfile(v);
                final newConfigs =
                    await widget.configService.loadPrinterConfigs();
                setState(() {
                  _activeProfile = v;
                  _printerConfigs = newConfigs;
                });
                // 通知 HomePage 重新加载打印机配置，否则查询页显示的还是旧数据
                widget.onConfigChanged?.call();
              },
            ),
          ),
        ),
        const SizedBox(width: 4),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _renameProfile(),
          child: const Padding(
            padding: EdgeInsets.all(10),
            child:
                Icon(Icons.edit, size: 18, color: AppConstants.textSecondary),
          ),
        ),
        const SizedBox(width: 2),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _createProfile(),
          child: const Padding(
            padding: EdgeInsets.all(10),
            child: Icon(Icons.add_circle_outline,
                size: 18, color: AppConstants.primaryColor),
          ),
        ),
      ],
    );
  }

  Future<void> _createProfile() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('新建场地配置'),
              content: TextField(
                  readOnly: AdvancedSettingsService.instance.lockConfig,
                  controller: ctrl,
                  decoration: const InputDecoration(
                      hintText: '例如: 家里、店铺2', border: OutlineInputBorder()),
                  autofocus: true),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('创建')),
              ],
            ));
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      final name = ctrl.text.trim();
      await widget.configService.savePrinterConfigs(_printerConfigs);
      await widget.configService.createProfile(name);
      setState(() {
        _printerProfiles = [..._printerProfiles, name];
        _activeProfile = name;
      });
    }
  }

  Future<void> _renameProfile() async {
    final ctrl = TextEditingController(text: _activeProfile);
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('重命名 / 删除场地'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                TextField(
                    readOnly: AdvancedSettingsService.instance.lockConfig,
                    controller: ctrl,
                    decoration: const InputDecoration(
                        hintText: '新名称', border: OutlineInputBorder()),
                    autofocus: true),
                if (_printerProfiles.length > 1) ...[
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () async {
                      Navigator.pop(ctx, false);
                      final confirm = await showDialog<bool>(
                          context: context,
                          builder: (c) => AlertDialog(
                                title: Text('删除「$_activeProfile」？'),
                                content: const Text('打印机配置不会丢失，可随时切回'),
                                actions: [
                                  TextButton(
                                      onPressed: () => Navigator.pop(c, false),
                                      child: const Text('取消')),
                                  TextButton(
                                      onPressed: () => Navigator.pop(c, true),
                                      child: const Text('删除',
                                          style: TextStyle(color: Colors.red))),
                                ],
                              ));
                      if (confirm == true) {
                        await widget.configService
                            .deleteProfile(_activeProfile);
                        final names =
                            await widget.configService.getProfileNames();
                        final active =
                            await widget.configService.getActiveProfileName();
                        final configs =
                            await widget.configService.loadPrinterConfigs();
                        setState(() {
                          _printerProfiles = names;
                          _activeProfile = active;
                          _printerConfigs = configs;
                        });
                      }
                    },
                    icon: const Icon(Icons.delete_outline,
                        size: 14, color: Colors.red),
                    label: const Text('删除此场地',
                        style: TextStyle(color: Colors.red, fontSize: 12)),
                    style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Colors.red)),
                  ),
                ],
              ]),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('保存')),
              ],
            ));
    if (ok == true &&
        ctrl.text.trim().isNotEmpty &&
        ctrl.text.trim() != _activeProfile) {
      await widget.configService
          .renameProfile(_activeProfile, ctrl.text.trim());
      final names = await widget.configService.getProfileNames();
      setState(() {
        _printerProfiles = names;
        _activeProfile = ctrl.text.trim();
      });
    }
  }

  Widget _buildPrinterRow(PrinterConfig p) {
    _printerNameCtrls.putIfAbsent(
        p.id, () => TextEditingController(text: p.name));
    _printerIpCtrls.putIfAbsent(p.id, () => TextEditingController(text: p.ip));
    _printerPortCtrls.putIfAbsent(
        p.id, () => TextEditingController(text: p.port.toString()));
    // 同步外部变更
    if (_printerNameCtrls[p.id]!.text != p.name)
      _printerNameCtrls[p.id]!.text = p.name;
    if (_printerIpCtrls[p.id]!.text != p.ip) _printerIpCtrls[p.id]!.text = p.ip;
    if (_printerPortCtrls[p.id]!.text != p.port.toString())
      _printerPortCtrls[p.id]!.text = p.port.toString();

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.grey.shade200)),
      child: Row(children: [
        Expanded(
            flex: 2,
            child: TextField(
              readOnly: AdvancedSettingsService.instance.lockConfig,
              decoration: const InputDecoration(
                  isDense: true,
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  border: OutlineInputBorder()),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              controller: _printerNameCtrls[p.id]!,
              onChanged: (v) => _updatePrinter(p.copyWith(name: v)),
            )),
        const SizedBox(width: 4),
        Expanded(
            flex: 3,
            child: TextField(
              readOnly: AdvancedSettingsService.instance.lockConfig,
              decoration: const InputDecoration(
                  isDense: true,
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  border: OutlineInputBorder()),
              style: const TextStyle(fontSize: 13),
              controller: _printerIpCtrls[p.id]!,
              onChanged: (v) => _updatePrinter(p.copyWith(ip: v)),
            )),
        const SizedBox(width: 4),
        SizedBox(
            width: 60,
            child: TextField(
              readOnly: AdvancedSettingsService.instance.lockConfig,
              decoration: const InputDecoration(
                  isDense: true,
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  border: OutlineInputBorder()),
              style: const TextStyle(fontSize: 13),
              controller: _printerPortCtrls[p.id]!,
              keyboardType: AppConstants.numberKeyboard(),
              onChanged: (v) =>
                  _updatePrinter(p.copyWith(port: int.tryParse(v) ?? 18888)),
            )),
        const SizedBox(width: 4),
        GestureDetector(
          onTap: () {
            setState(() {
              _printerConfigs.removeWhere((c) => c.id == p.id);
              _printerNameCtrls.remove(p.id)?.dispose();
              _printerIpCtrls.remove(p.id)?.dispose();
              _printerPortCtrls.remove(p.id)?.dispose();
            });
            _savePrinters();
          },
          child: const Icon(Icons.delete_outline,
              size: 18, color: AppConstants.errorColor),
        ),
      ]),
    );
  }

  void _updatePrinter(PrinterConfig updated) {
    final i = _printerConfigs.indexWhere((p) => p.id == updated.id);
    if (i >= 0) {
      setState(() => _printerConfigs[i] = updated);
      _savePrinters();
    }
  }

  Future<void> _savePrinters() async {
    await widget.configService.savePrinterConfigs(_printerConfigs);
    await widget.configService
        .saveProfileConfigs(_activeProfile, _printerConfigs);
    // 通知首页重新加载打印机配置，否则查询页打印按钮不显示/不更新
    widget.onConfigChanged?.call();
  }

  void _editPrinter(PrinterConfig p) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => PrinterEditSheet(
          printer: p,
          onSave: (updated) {
            _updatePrinter(updated);
          }),
    );
  }

  Widget _buildServerStatus() {
    final connected = _serverStatus.contains('✓');
    final checking = _serverStatus.contains('…');
    final failed = _serverStatus.contains('无法连接');
    return Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: connected
                ? AppConstants.successColor
                : checking
                    ? AppConstants.warningColor
                    : failed
                        ? AppConstants.errorColor
                        : AppConstants.textSecondary,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          _serverStatus.isEmpty ? '点击检查' : _serverStatus,
          style: TextStyle(
              fontSize: 12,
              color: connected
                  ? AppConstants.successColor
                  : AppConstants.textSecondary),
        ),
        const Spacer(),
        GestureDetector(
          onTap: _checkServerStatus,
          child: const Icon(Icons.refresh,
              size: 16, color: AppConstants.textSecondary),
        ),
      ],
    );
  }

  // ==================== 查询诊断 ====================

  List<QueryLogEntry> _diagLogs = [];
  bool _diagExpanded = false;
  int _diagFileSize = 0;
  String _diagStats = '';

  Future<void> _loadDiagLogs() async {
    final logger = QueryLogger();
    await logger.ensureLoaded();
    final size = await logger.getFileSize();
    if (mounted) {
      setState(() {
        _diagLogs = logger.entries;
        _diagStats = logger.statsSummary;
        _diagFileSize = size;
      });
    }
  }

  Widget _buildDiagnosticsCard() {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 标题行
            Row(
              children: [
                const Icon(Icons.bug_report, size: 16, color: Colors.orange),
                const SizedBox(width: 6),
                const Text(
                  '查询诊断日志',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.orange,
                  ),
                ),
                const Spacer(),
                // 刷新按钮
                GestureDetector(
                  onTap: _loadDiagLogs,
                  child: const Icon(Icons.refresh,
                      size: 16, color: AppConstants.textSecondary),
                ),
                const SizedBox(width: 12),
                // 导出按钮
                GestureDetector(
                  onTap: () async {
                    await QueryLogger().exportAndShare();
                  },
                  child: const Icon(Icons.share,
                      size: 16, color: AppConstants.primaryColor),
                ),
                if (_diagLogs.isNotEmpty) ...[
                  const SizedBox(width: 12),
                  // 清空按钮
                  GestureDetector(
                    onTap: () async {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('清空诊断日志'),
                          content: const Text('确定要清空所有查询诊断记录吗？'),
                          actions: [
                            TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('取消')),
                            TextButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('清空')),
                          ],
                        ),
                      );
                      if (ok == true) {
                        await QueryLogger().clear();
                        _loadDiagLogs();
                      }
                    },
                    child: const Icon(Icons.delete_outline,
                        size: 16, color: AppConstants.errorColor),
                  ),
                ],
              ],
            ),

            // 统计摘要
            if (_diagStats.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _diagStats,
                style: const TextStyle(
                    fontSize: 11, color: AppConstants.textSecondary),
              ),
              if (_diagFileSize > 0)
                Text(
                  '日志文件: ${(_diagFileSize / 1024).toStringAsFixed(1)} KB',
                  style: const TextStyle(
                      fontSize: 10, color: AppConstants.textSecondary),
                ),
            ] else ...[
              const SizedBox(height: 6),
              const Text(
                '暂无查询记录，进行查询后自动记录每步耗时',
                style:
                    TextStyle(fontSize: 11, color: AppConstants.textSecondary),
              ),
            ],

            // 日志列表
            if (_diagLogs.isNotEmpty) ...[
              const SizedBox(height: 8),
              // 展开/收起
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _diagExpanded = !_diagExpanded),
                child: SizedBox(
                  // 整行 48dp 热区：16px 的箭头单独去点，十下中一下
                  height: 48,
                  child: Row(
                    children: [
                      Icon(
                        _diagExpanded ? Icons.expand_less : Icons.expand_more,
                        size: 26,
                        color: AppConstants.primaryColor,
                      ),
                      Text(
                        _diagExpanded
                            ? '收起详情'
                            : '展开最近 ${_diagLogs.length > 20 ? 20 : _diagLogs.length} 条记录',
                        style: const TextStyle(
                            fontSize: 13, color: AppConstants.primaryColor),
                      ),
                    ],
                  ),
                ),
              ),
              if (_diagExpanded) ...[
                const SizedBox(height: 4),
                SizedBox(
                  height: 260,
                  child: ListView.separated(
                    itemCount: _diagLogs.length > 50 ? 50 : _diagLogs.length,
                    separatorBuilder: (_, __) => const Divider(height: 4),
                    itemBuilder: (context, i) => _buildDiagEntry(_diagLogs[i]),
                  ),
                ),
                if (_diagLogs.length > 50)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '... 还有 ${_diagLogs.length - 50} 条旧记录（导出可查看全部）',
                      style: const TextStyle(
                          fontSize: 10, color: AppConstants.textSecondary),
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  int _expandedDiagIndex = -1;

  Widget _buildDiagEntry(QueryLogEntry entry) {
    final i = _diagLogs.indexOf(entry);
    final isExpanded = _expandedDiagIndex == i;
    final icon = entry.isTimeout ? '🚫' : (entry.isSlow ? '⚠️' : '✅');
    final Color iconColor = entry.isTimeout
        ? AppConstants.errorColor
        : (entry.isSlow
            ? AppConstants.warningColor
            : AppConstants.successColor);

    return GestureDetector(
      onTap: () => setState(() {
        _expandedDiagIndex = isExpanded ? -1 : i;
      }),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        decoration: BoxDecoration(
          color: isExpanded ? Colors.grey.shade100 : null,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 单行摘要
            Row(
              children: [
                Text(icon, style: const TextStyle(fontSize: 12)),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    entry.oneLine,
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: iconColor,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            // 展开详情
            if (isExpanded) ...[
              const SizedBox(height: 4),
              ...entry.stores.map((s) => Padding(
                    padding: const EdgeInsets.only(left: 20, bottom: 2),
                    child: Text(
                      s.summary,
                      style: const TextStyle(
                        fontSize: 10,
                        fontFamily: 'monospace',
                        color: AppConstants.textSecondary,
                      ),
                    ),
                  )),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildKeepAliveCard() {
    if (!AppFeatures.enableForegroundKeepAlive) {
      return const SizedBox.shrink();
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text('保活日志',
                    style:
                        TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                const Spacer(),
                GestureDetector(
                  onTap: () => KeepAliveLogger().exportAndShare(),
                  child: const Icon(Icons.share, size: 16, color: Colors.blue),
                ),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              '记录前台服务启动/停止/失败、上传省电锁的开关，帮助诊断后台保活问题',
              style: TextStyle(fontSize: 11, color: Colors.grey),
            ),
            const SizedBox(height: 8),
            FutureBuilder<bool>(
              future: _batteryOptFuture,
              builder: (ctx, snap) {
                final ignoring = snap.data;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      ignoring == null
                          ? '电池优化白名单: 检测中…'
                          : (ignoring
                              ? '电池优化白名单: 已加入（锁屏后不会被系统冻结）'
                              : '电池优化白名单: 未加入（锁屏后系统可能冻结 App，照片会停传）'),
                      style: TextStyle(
                        fontSize: 11,
                        color: ignoring == false
                            ? AppConstants.warningColor
                            : Colors.grey,
                      ),
                    ),
                    if (ignoring == false) ...[
                      const SizedBox(height: 6),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton(
                          onPressed: _requestBatteryWhitelist,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppConstants.primaryColor,
                            side: BorderSide(color: AppConstants.primaryColor),
                            padding: const EdgeInsets.symmetric(vertical: 8),
                          ),
                          child: const Text('加入电池优化白名单',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 申请把本 App 加入电池优化白名单：不在白名单里，锁屏后系统可能直接冻结，
  /// 照片队列就会停在上传中途（国内 ROM 尤其明显）
  Future<void> _requestBatteryWhitelist() async {
    final ok = await ForegroundService.requestIgnoreBatteryOptimizations();
    if (!mounted) return;
    setState(() {
      _batteryOptFuture = ForegroundService.isIgnoringBatteryOptimizations();
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? '已打开系统设置，请选「允许」或「不受限制」；回来后这一行会变成已加入'
          : '系统没有响应这个请求，请手动去 设置 > 应用 > 银豹查询 > 电池，选「不受限制」'),
      duration: const Duration(seconds: 6),
    ));
  }

  /// 高级设置按钮（放在配置页底部）
  Widget _buildAdvancedSettingsButton() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          onPressed: _openAdvancedSettings,
          icon: const Icon(Icons.tune, size: 18),
          label: const Text('高级设置'),
          style: OutlinedButton.styleFrom(
            foregroundColor: AppConstants.primaryColor,
            side: const BorderSide(color: AppConstants.primaryColor),
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      ),
    );
  }

  /// 出售版只使用本地默认密码；原版保留远程 password.txt 校验。
  Future<void> _openAdvancedSettings() async {
    const localOnly = AppFeatures.saleEdition;
    String remotePwd = '';
    if (!localOnly) {
      final serverUrl = _restockConfig.serverUrl.trim();
      if (serverUrl.isNotEmpty) {
        try {
          final auth = AuthService(await SharedPreferences.getInstance());
          remotePwd = await auth.fetchRemotePassword(serverUrl);
        } catch (_) {}
      }
    }
    final useFallback = localOnly || remotePwd.isEmpty;
    final effectivePwd =
        useFallback ? AdvancedSettingsService.fallbackPassword : remotePwd;

    final ctrl = TextEditingController();
    if (!mounted) return;
    final input = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('高级设置验证'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!localOnly) ...[
              Row(
                children: [
                  Icon(
                    useFallback ? Icons.warning_amber : Icons.check_circle,
                    size: 16,
                    color: useFallback
                        ? AppConstants.warningColor
                        : AppConstants.successColor,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      useFallback ? '无法连接服务器，使用默认密码' : '服务器连接成功 ✓',
                      style: TextStyle(
                        fontSize: 12,
                        color: useFallback
                            ? AppConstants.warningColor
                            : AppConstants.successColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ],
            TextField(
              controller: ctrl,
              autofocus: true,
              obscureText: true,
              keyboardType: AppConstants.numberKeyboard(),
              decoration: const InputDecoration(hintText: '请输入验证密码'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (input == null) return;
    if (input.trim() != effectivePwd) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('密码错误'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const AdvancedSettingsPage()),
    );
  }

  Widget _buildVersionInfo() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          onPressed: _showAboutVersion,
          icon: const Icon(Icons.info_outline, size: 18),
          label: Text('关于版本（${_appVersion}）'),
          style: OutlinedButton.styleFrom(
            foregroundColor: AppConstants.primaryColor,
            side: const BorderSide(color: AppConstants.primaryColor),
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      ),
    );
  }

  Future<void> _showAboutVersion() async {
    if (!mounted) return;
    // 先立即弹窗，更新检查放到 FutureBuilder 里异步加载，避免点击后卡住
    await showDialog<void>(
      context: context,
      builder: (ctx) => FutureBuilder<({String notes, String newVer, bool patch})>(
        future: _loadUpdateInfo(),
        builder: (ctx, snap) {
          final info = snap.data;
          final loading = snap.connectionState != ConnectionState.done;
          final notes = info?.notes ?? '';
          return AlertDialog(
            title: const Text('关于版本'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText('当前版本：$_appVersion'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const SelectableText('作者微信：qiu99252057'),
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: '复制微信号',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.copy, size: 16),
                        onPressed: () async {
                          await Clipboard.setData(
                              const ClipboardData(text: 'qiu99252057'));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                                const SnackBar(content: Text('微信号已复制')));
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('更新说明：',
                      style: TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  SelectableText(notes.isEmpty
                      ? (loading ? '正在加载…' : '暂无更新说明')
                      : notes),
                ],
              ),
            ),
            actions: [
              if (info?.patch == true)
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _applyPatchAndRestart();
                  },
                  icon: const Icon(Icons.system_update, size: 16),
                  label: const Text('发现新版本，点击更新重启'),
                )
              else if (info != null && info.newVer.isNotEmpty)
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    UpdateService().openDownloadPage();
                  },
                  icon: const Icon(Icons.download, size: 16),
                  label: Text('发现新版本 ${info.newVer}，点击下载'),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<({String notes, String newVer, bool patch})> _loadUpdateInfo() async {
    String notes = '';
    String newVer = '';
    bool patch = false;
    try {
      notes = await UpdateService().fetchPatchNotes();
    } catch (_) {}
    try {
      newVer = await UpdateService().checkUpdate('');
    } catch (_) {}
    try {
      final updater = ShorebirdUpdater();
      if (updater.isAvailable) {
        patch = await updater.checkForUpdate() == UpdateStatus.outdated;
      }
    } catch (_) {}
    return (notes: notes, newVer: newVer, patch: patch);
  }

  Future<void> _applyPatchAndRestart() async {
    try {
      final updater = ShorebirdUpdater();
      if (await updater.checkForUpdate() == UpdateStatus.outdated) {
        await updater.update();
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('更新完成，正在重启…')));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      exit(0);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('更新失败：$e')));
    }
  }

  Widget _buildSaveButton() {
    return Center(
      child: _saving
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : ElevatedButton.icon(
              onPressed: _saveConfigs,
              icon: const Icon(Icons.save, size: 18),
              label: const Text('保存配置'),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                foregroundColor: Colors.white,
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              ),
            ),
    );
  }
}

/// 带按压缩放动画的按钮包装（点击时缩小，松手恢复）
class _PressScaleButton extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  const _PressScaleButton({super.key, required this.child, this.onTap});

  @override
  State<_PressScaleButton> createState() => _PressScaleButtonState();
}

class _PressScaleButtonState extends State<_PressScaleButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTapDown:
          widget.onTap == null ? null : (_) => setState(() => _pressed = true),
      onTapUp:
          widget.onTap == null ? null : (_) => setState(() => _pressed = false),
      onTapCancel:
          widget.onTap == null ? null : () => setState(() => _pressed = false),
      child: AnimatedScale(
        scale: _pressed ? 0.95 : 1.0,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}
