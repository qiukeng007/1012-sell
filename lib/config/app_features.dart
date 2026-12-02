/// 出售版功能开关。
///
/// 这里的屏蔽只影响入口和执行，不删除原有源码；后期恢复功能时把对应值
/// 改回 `true`，并按 AndroidManifest.xml 里的 SALE-DISABLED 注释恢复清单项。
import '../utils/app_host.dart';

class AppFeatures {
  const AppFeatures._();

  static const bool saleEdition = true;

  static const bool enableNotifications = false;
  static const bool enableForegroundKeepAlive = false;
  static const bool enableRestock = false;
  static const bool enablePrinting = false;
  static const bool enableShorebirdPatches = true;

  /// 出售版不要求补货服务器地址，但登录、启动和扫码使用记录仍上传到固定后台。
  static const bool requireRestockServer = false;
  static const bool enableRemoteUsageReporting = true;

  /// 离线注册码：Ed25519 公钥验签，注册码绑定下方包名的机器码。
  static const bool requireLicense = true;
  static const String licensePackageId = 'com.qiukeng.pospalstock.sell';

  /// 出售版独立在线更新目录：
  /// {updateBaseUrl}/PIC/SELL_app_version_full.txt
  /// {updateBaseUrl}/PIC/app-release.apk
  /// {updateBaseUrl}/PIC/patch_notes.txt
  static String get updateBaseUrl => '${AppHost.base}/sell';

  static const String licensePublicKey =
      'cXK7bl5AuD7363rtUQRzu_KlUxNhcwDzJOAyeexrnPg';
}
