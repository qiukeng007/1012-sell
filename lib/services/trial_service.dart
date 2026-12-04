import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_host.dart';
import '../utils/http_ua.dart';
import 'sell_auth_service.dart';

/// 试用期：以「机器码」为准记录首次使用时间。
///
/// 防卸载重装的思路：
/// 1. 本地 SharedPreferences 记一份（快）
/// 2. 服务器 `PIC/sell_trial_<机器码>.txt` 记一份（卸载重装也能读回来）
/// 3. 服务器有就以服务器为准；都没有才从现在开始，并上传记录
class TrialService {
  TrialService._();

  static const int trialDays = 3;
  static const String _localKey = 'sale_trial_start';
  static String get _base => AppHost.base;

  static String _norm(String code) =>
      code.replaceAll('-', '').replaceAll(' ', '').trim().toUpperCase();

  static Future<int> trialStartMs(String machineCode) async {
    final prefs = await SharedPreferences.getInstance();
    final local = prefs.getInt(_localKey) ?? 0;
    final code = _norm(machineCode);

    if (code.isNotEmpty) {
      try {
        final auth = await SellAuthService.instance.query('');
        final uri = Uri.parse(
            '$_base/PIC/sell_trial_$code.txt');
        final resp = await http.get(uri, headers: await SellAuthService.instance.headersWithUa()).timeout(const Duration(seconds: 6));
        if (resp.statusCode == 200) {
          final body = utf8.decode(resp.bodyBytes, allowMalformed: true).trim();
          if (!body.toLowerCase().contains('<html')) {
            final ms = int.tryParse(body) ?? 0;
            if (ms > 0) {
              await prefs.setInt(_localKey, ms);
              return ms;
            }
          }
        }
      } catch (_) {}
    }

    if (local > 0) return local;

    final start = DateTime.now().millisecondsSinceEpoch;
    await prefs.setInt(_localKey, start);
    if (code.isNotEmpty) unawaited(_upload(code, start));
    return start;
  }

  static int daysLeft(int startMs) {
    const trialMs = trialDays * 24 * 60 * 60 * 1000;
    final rest = trialMs - (DateTime.now().millisecondsSinceEpoch - startMs);
    if (rest <= 0) return 0;
    return (rest / (24 * 60 * 60 * 1000)).ceil();
  }

  static Future<void> _upload(String code, int startMs) async {
    try {
      final bytes = utf8.encode('$startMs');
      final boundary = '----cashcarry${DateTime.now().millisecondsSinceEpoch}';
      final body = BytesBuilder();
      void w(List<int> b) => body.add(b);
      void line(String s) => w(utf8.encode('$s\r\n'));
      line('--$boundary');
      line('Content-Disposition: form-data; name="user"');
      line('');
      w(utf8.encode('sell_trial_$code'));
      w(const [13, 10]);
      line('--$boundary');
      line('Content-Disposition: form-data; name="image"; filename="log.txt"');
      line('Content-Type: text/plain');
      line('');
      w(bytes);
      w(const [13, 10]);
      line('--$boundary--');
      line('');
      final payload = body.toBytes();
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      try {
        final auth = await SellAuthService.instance.query('');
        final req = await client.postUrl(Uri.parse(
            '$_base/index.esp?uploadlog'));
        req.headers.set('User-Agent', kBrowserUa);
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
    } catch (_) {}
  }
}