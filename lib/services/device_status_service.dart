import 'dart:convert';

import 'package:http/http.dart' as http;

import '../utils/app_host.dart';

class DeviceStatusResult {
  final bool enabled;
  final String reason;

  const DeviceStatusResult({required this.enabled, this.reason = ''});
}

/// 后台按「机器码」停用设备：PIC/device_status.txt
/// 每行：机器码|1  或  机器码|0|停用原因
/// *|0 表示未列出的设备默认停用（白名单模式）。
/// 文件不存在 / 网络失败 → 默认允许，避免误锁。
class DeviceStatusService {
  static String get _base => AppHost.base;

  static String _norm(String s) =>
      s.replaceAll('-', '').replaceAll(' ', '').trim().toUpperCase();

  static Future<DeviceStatusResult> check(String machineCode) async {
    final code = _norm(machineCode);
    if (code.isEmpty) return const DeviceStatusResult(enabled: true);
    try {
      final uri = Uri.parse(
          '$_base/PIC/device_status.txt?t=${DateTime.now().millisecondsSinceEpoch}');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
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
        final who = parts[0].trim();
        final flag = parts[1].trim().toLowerCase();
        final enabled = flag == '1' || flag == 'true' || flag == 'yes';
        final reason = parts.length > 2 ? parts.sublist(2).join('|').trim() : '';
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
}