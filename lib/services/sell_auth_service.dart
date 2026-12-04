import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/http_ua.dart';

/// ⚠️ 远程 WebServer（易语言 WebEsp）限制，务必遵守：
/// - URL 里带 `&` 或 `=` 会让 WebServer 进程崩溃
/// - 自定义 HTTP 头（如 X-Sell-Token）也会让它崩溃
/// - 路径里多一段 `/xxx` 同样会崩
///
/// 因此本服务只保存 token / 生成签名，**不要把参数拼到 URL 或 HTTP 头**。
/// 需要鉴权时，参数只能放在 POST body 里。
/// 销售版授权 token / 请求签名。
///
/// 启动时 `sell_auth` 返回 `ok|token=...|secret=...|exp=...`，
/// 之后所有后台请求带 `app=sell&mc=&ts=&token=&sign=`。
/// 服务端兼容模式下校验失败也放行；切到强制模式后才会真正拒绝。
class SellAuthService {
  SellAuthService._();

  static final SellAuthService instance = SellAuthService._();

  static const String _kToken = 'sell_auth_token';
  static const String _kSecret = 'sell_auth_secret';
  static const String _kExp = 'sell_auth_exp';
  static const String _kMc = 'sell_auth_mc';

  String _token = '';
  String _secret = '';
  String _mc = '';
  int _exp = 0;
  bool _loaded = false;

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _token = prefs.getString(_kToken) ?? '';
      _secret = prefs.getString(_kSecret) ?? '';
      _exp = prefs.getInt(_kExp) ?? 0;
      _mc = prefs.getString(_kMc) ?? '';
    } catch (_) {}
  }

  Future<void> save({
    required String token,
    required String secret,
    required int exp,
    required String machineCode,
  }) async {
    _token = token.trim();
    _secret = secret.trim();
    _exp = exp;
    _mc = machineCode.trim();
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kToken, _token);
      await prefs.setString(_kSecret, _secret);
      await prefs.setInt(_kExp, _exp);
      await prefs.setString(_kMc, _mc);
    } catch (_) {}
  }

  bool get hasToken {
    if (_token.isEmpty) return false;
    if (_exp > 0 && DateTime.now().millisecondsSinceEpoch > _exp) return false;
    return true;
  }

  /// 请求头形式的鉴权参数。URL 不能带 `&`/`=`（远程 WebServer 会崩），
  /// 所以 app/mc/token/ts/sign 全部放在 HTTP 头里。
  Future<Map<String, String>> headers() async {
    await _load();
    if (!hasToken) return const <String, String>{};
    final ts = DateTime.now().millisecondsSinceEpoch;
    final sign = await _sign('$ts|$_token');
    return <String, String>{
      'X-Sell-App': 'sell',
      'X-Sell-Mc': _mc,
      'X-Sell-Token': _token,
      'X-Sell-Ts': '$ts',
      'X-Sell-Sign': sign,
    };
  }
  /// 带浏览器 UA 的完整请求头，给 http 包直接用。
  Future<Map<String, String>> headersWithUa() async {
    final h = await headers();
    return <String, String>{'User-Agent': kBrowserUa, ...h};
  }
  /// 返回要拼到 URL 后面的参数（不含开头的 &）。没有 token 时返回空串，
  /// 保持兼容旧服务端。
  Future<String> query(String path) async {
    await _load();
    if (!hasToken) return '';
    final ts = DateTime.now().millisecondsSinceEpoch;
    final sign = await _sign('$ts|$_token');
    return 'app=sell&mc=${Uri.encodeQueryComponent(_mc)}&ts=$ts'
        '&token=${Uri.encodeQueryComponent(_token)}'
        '&sign=${Uri.encodeQueryComponent(sign)}';
  }

  Future<String> _sign(String data) async {
    if (_secret.isEmpty) return '';
    try {
      final mac = await Hmac.sha256().calculateMac(
        utf8.encode(data),
        secretKey: SecretKey(utf8.encode(_secret)),
      );
      return mac.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    } catch (_) {
      return '';
    }
  }
}