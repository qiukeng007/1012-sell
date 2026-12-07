import 'dart:async';

import 'package:http/http.dart' as http;

import 'update_service.dart';
import 'usage_log_service.dart';

/// 补货服务器/后台断线恢复检测：
/// 每 60 秒探测一次固定后台，从离线恢复为在线时，自动把本地积压的
/// 使用记录整份补传，避免断链期间的数据一直留在手机里。
class ServerRecoveryService {
  ServerRecoveryService._();

  static final ServerRecoveryService instance = ServerRecoveryService._();

  Timer? _timer;
  bool _lastOnline = true;
  bool _checking = false;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => _check());
    _check();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      final resp = await http
          .get(Uri.parse('${UpdateService.fixedServer}/PIC/'))
          .timeout(const Duration(seconds: 6));
      final online = resp.statusCode == 200;
      if (online) {
        // 不只看“离线→在线”切换：只要有上次失败的待补传标记，
        // 每次探测成功都继续重试，短暂断线也能自动补上，无需重启。
        final pending = await UsageLogService.instance.hasPendingFlush();
        if (!_lastOnline || pending) {
          await UsageLogService.instance.flushPending();
        }
      }
      _lastOnline = online;
    } catch (_) {
      _lastOnline = false;
    } finally {
      _checking = false;
    }
  }
}
