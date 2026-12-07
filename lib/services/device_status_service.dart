import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';

import '../utils/app_host.dart';
import '../utils/http_ua.dart';
import 'sell_auth_service.dart';

class DeviceStatusResult {
  final bool enabled;
  final String reason;

  const DeviceStatusResult({required this.enabled, this.reason = ''});
}

/// ⚠️ 远程 WebEsp 的 sell_auth 只能用 POST body 传机器码。
/// 禁止写成 `?sell_auth&mc=...` / `?sell_auth=...`，否则 WebServer 会崩。
/// 后台按「机器码」停用设备。
///
/// 首选在线接口：index.esp?sell_auth（机器码放 POST body）→ ok / deny|原因
/// 接口不可达时回退到 PIC/device_status.txt：
///   每行：机器码|1  或  机器码|0|停用原因
///   *|0 表示未列出的设备默认停用（白名单模式）。
/// 两种方式都失败（文件也不存在）→ 默认允许，避免断网误锁。
class DeviceStatusService {
  static String get _base => AppHost.base;

  static String _norm(String s) =>
      s.replaceAll('-', '').replaceAll(' ', '').trim().toUpperCase();

  static Future<DeviceStatusResult> check(String machineCode) async {
    final code = _norm(machineCode);
    if (code.isEmpty) return const DeviceStatusResult(enabled: true);

    // 首选服务端在线校验。返回 null 表示网络失败/响应不可判定，交给文件兜底。
    final online = await _checkSellAuth(code);
    if (online != null) return online;

    return _checkStatusFile(code);
  }

  /// 在线授权校验：index.esp?sell_auth（机器码放 POST body）
  /// 服务端 POST 才进 index.esp；返回内容是 GBK，中文不用，只看 ASCII 前缀。
  static Future<DeviceStatusResult?> _checkSellAuth(String code) async {
    try {
      final uri = Uri.parse('$_base/index.esp?sell_auth');
      // 不要发空 body 的 POST：安全软件常把空 POST 判成攻击并封 IP
      final resp = await http
          .post(
            uri,
            headers: {
              ...await SellAuthService.instance.headersWithUa(),
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            body: 'mc=$code',
          )
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      // latin1 逐字节映射，保证 ASCII 前缀不受 GBK 中文影响。
      final text = latin1.decode(resp.bodyBytes, allowInvalid: true).trim();
      final lower = text.toLowerCase();
      if (lower.startsWith('ok')) {
        // 兼容新格式：ok|token=xxx|secret=xxx|exp=1234567890000
        var token = '';
        var secret = '';
        var exp = 0;
        for (final part in text.split('|').skip(1)) {
          final i = part.indexOf('=');
          if (i <= 0) continue;
          final k = part.substring(0, i).trim();
          final v = part.substring(i + 1).trim();
          if (k == 'token') token = v;
          if (k == 'secret') secret = v;
          if (k == 'exp') exp = int.tryParse(v) ?? 0;
        }
        if (token.isNotEmpty) {
          await SellAuthService.instance.save(
            token: token,
            secret: secret,
            exp: exp,
            machineCode: code,
          );
        }
        return const DeviceStatusResult(enabled: true);
      }
      if (lower.startsWith('deny')) {
        // deny|原因 里的原因是 GBK，App 统一用固定文案提示。
        return const DeviceStatusResult(enabled: false, reason: '');
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<DeviceStatusResult> _checkStatusFile(String code) async {
    try {
      final auth = await SellAuthService.instance.query('');
      final uri = Uri.parse(
          '$_base/PIC/SELL_status.txt');
      final resp = await http.get(uri, headers: await SellAuthService.instance.headersWithUa()).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return const DeviceStatusResult(enabled: true);
      final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
      final lower = body.toLowerCase();
      if (lower.contains('<html')) {
        return const DeviceStatusResult(enabled: true);
      }
      var defEnabled = true;
      var defReason = '';
      bool? explicit;
      var explicitReason = '';
      for (final line in body.split(RegExp(r'\r?\n'))) {
        final s = line.trim();
        if (s.isEmpty || s.startsWith('#')) continue;
        final parts = s.split('|');
        if (parts.length < 2) continue;
        final isFull = parts.length >= 4;
        final who = (isFull ? parts[1] : parts[0]).trim();
        final flag = (isFull ? parts[2] : parts[1]).trim().toLowerCase();
        final enabled = flag == '1' || flag == 'true' || flag == 'yes';
        final reason = isFull
            ? (parts.length > 3 ? parts.sublist(3).join('|').trim() : '')
            : (parts.length > 2 ? parts.sublist(2).join('|').trim() : '');
        if (who == '*') {
          defEnabled = enabled;
          defReason = reason;
        }
        if (who != '*' && _norm(who) == code) {
          explicit = enabled;
          explicitReason = reason;
        }
      }
      if (explicit != null) {
        return DeviceStatusResult(enabled: explicit, reason: explicitReason);
      }
      return DeviceStatusResult(enabled: defEnabled, reason: defReason);
    } catch (_) {
      return const DeviceStatusResult(enabled: true);
    }
  }

  static const String _registeredKey = 'sell_status_registered_mc';
  static const String _lastVerKey = 'sell_status_last_ver';

  /// 自动登记设备：状态名单里没有这个机器码时追加
  /// `操作员|机器码|1|启用`，然后整份回传。
  ///
  /// 只在首次登记时写一次；GET 失败或返回异常页时绝不覆盖服务器文件。
  static Future<String> _appVersionLabel() async {
    try {
      final info = await PackageInfo.fromPlatform();
      var v = info.version.trim();
      if (v.isEmpty) v = info.buildNumber.trim();
      final prefs = await SharedPreferences.getInstance();
      final saved = (prefs.getString(_lastVerKey) ?? '').trim();
      int? bestPatch;
      try {
        final updater = ShorebirdUpdater();
        if (updater.isAvailable) {
          // 取「当前已安装」和「已下载待重启」里较大的补丁号，
          // 保证刚更新完、还没重启时也能写入最新版本。
          final current = await updater.readCurrentPatch();
          final next = await updater.readNextPatch();
          if (current != null) bestPatch = current.number;
          if (next != null && (bestPatch == null || next.number > bestPatch)) {
            bestPatch = next.number;
          }
        }
      } catch (_) {}
      if (bestPatch != null) {
        final label = '$v.${bestPatch.toString().padLeft(2, '0')}';
        await prefs.setString(_lastVerKey, label);
        return label;
      }
      // 补丁号暂时读不到时，沿用上一次写过的版本号，避免把文件里的版本写回旧值
      if (saved.isNotEmpty) return saved;
      return v.isEmpty ? '未知' : v;
    } catch (_) {
      return '未知';
    }
  }

  static Future<void> syncRegistry(String operator, String machineCode) async {
    final code = _norm(machineCode);
    if (code.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      // v2 标记：旧设备升级后会重新登记一次，把旧格式改写成新格式
      final ver = await _appVersionLabel();
      final mark = 'v2|$code|$ver';
      if ((prefs.getString(_registeredKey) ?? '') == mark) return;

      final uri = Uri.parse(
          '$_base/PIC/SELL_status.txt?t=${DateTime.now().millisecondsSinceEpoch}');
      final resp = await http
          .get(uri, headers: await SellAuthService.instance.headersWithUa())
          .timeout(const Duration(seconds: 6));
      String body;
      if (resp.statusCode == 200) {
        body = utf8.decode(resp.bodyBytes, allowMalformed: true);
        if (body.toLowerCase().contains('<html')) return;
      } else if (resp.statusCode == 404) {
        body = '';
      } else {
        return;
      }
      final lines = body.split(RegExp(r'\r?\n'));
      String? ourLine;
      for (final line in lines) {
        final parts = line.split('|');
        if (parts.length >= 4 && _norm(parts[1]) == code) {
          ourLine = line;
          break;
        }
      }
      // 已经是新格式：用户名|机器码|1|版本号|启用
      // 版本升级后必须重写本机这一行，否则文件里永远停在旧版本。
      if (ourLine != null && ourLine.split('|').length >= 5) {
        final old = ourLine.split('|');
        final oldVer = old[3].trim();
        final oldOp = old[0].trim();
        if (oldVer == ver && oldOp == operator.trim()) {
          await prefs.setString(_registeredKey, mark);
          return;
        }
      }
      final op = operator.trim().isEmpty ? '未知' : operator.trim();
      final entry = '$op|$code|1|$ver|启用';
      String content;
      if (ourLine != null) {
        // 旧格式：删掉本机旧行，用新格式替换
        final kept = lines
            .where((l) => l.trim().isNotEmpty && l != ourLine)
            .join('\r\n');
        content = '${kept.isEmpty ? '' : '$kept\r\n'}$entry\r\n';
      } else {
        final head = body.trimRight();
        content = '${head.isEmpty ? '' : '$head\r\n'}$entry\r\n';
      }
      if (await _uploadText(content)) {
        await prefs.setString(_registeredKey, mark);
      }
    } catch (_) {}
  }

  static Future<bool> _uploadText(String text) async {
    try {
      final bytes = utf8.encode(text);
      final boundary = '----cashcarry${DateTime.now().millisecondsSinceEpoch}';
      final body = BytesBuilder();
      void w(List<int> b) => body.add(b);
      void line(String s) => w(utf8.encode('$s\r\n'));
      line('--$boundary');
      line('Content-Disposition: form-data; name="user"');
      line('');
      w(utf8.encode('SELL_status'));
      w(const [13, 10]);
      line('--$boundary');
      line('Content-Disposition: form-data; name="image"; filename="log.txt"');
      line('Content-Type: text/plain');
      line('');
      w(bytes);
      if (bytes.isEmpty || bytes.last != 0x0A) w(const [13, 10]);
      line('--$boundary--');
      line('');
      final payload = body.toBytes();
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final auth = await SellAuthService.instance.query('');
        final req = await client.postUrl(Uri.parse(
            '$_base/index.esp?uploadlog'));
        for (final e in (await SellAuthService.instance.headers()).entries) {
          req.headers.set(e.key, e.value);
        }
        req.headers.set(HttpHeaders.contentTypeHeader,
            'multipart/form-data; boundary=$boundary');
        req.contentLength = payload.length;
        req.add(payload);
        await req.close().timeout(const Duration(seconds: 10));
      } finally {
        client.close();
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
