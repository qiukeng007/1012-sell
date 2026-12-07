/// 销售版授权参数（兼容占位）。
///
/// ⚠️ 远程 WebServer（易语言 WebEsp）限制（已实测）：
/// - URL 里带 `&` 或 `=` 会让进程崩溃
/// - 任何自定义 HTTP 头（包括 X-Sell-*）也会让它崩溃
/// - 路径里多一段 `/xxx` 同样会崩
///
/// 因此本服务不再向补货服务器发送任何 token / 签名 / 自定义头：
/// headers() 和 headersWithUa() 都返回空，query() 返回空串。
/// 服务端当前是兼容模式（卖版_强制校验=假），不带头也会放行。
/// 以后若要恢复强校验，只能把参数放进 POST body，绝不能放 URL 或 HTTP 头。
class SellAuthService {
  SellAuthService._();

  static final SellAuthService instance = SellAuthService._();

  /// 保留接口：启动校验拿到 token 后仍可调用，但不再保存/发送。
  Future<void> save({
    required String token,
    required String secret,
    required int exp,
    required String machineCode,
  }) async {}

  /// 不再发送任何自定义请求头。
  Future<Map<String, String>> headers() async => const <String, String>{};

  /// 不再覆盖 User-Agent，使用 http 包默认头，和全功能版一致。
  Future<Map<String, String>> headersWithUa() async =>
      const <String, String>{};

  /// 不再拼接任何 URL 参数（`&` / `=` 会让 WebEsp 崩溃）。
  Future<String> query(String path) async => '';
}
