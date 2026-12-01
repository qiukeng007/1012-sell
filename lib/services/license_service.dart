import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../config/app_features.dart';

class LicenseException implements Exception {
  final String message;
  const LicenseException(this.message);

  @override
  String toString() => message;
}

/// 设备本地注册码校验。
///
/// 注册码由私钥签名，APP 只携带公钥；更换手机后机器码不同，旧注册码
/// 无法通过验签后的设备绑定检查。
class LicenseService {
  LicenseService._();

  static final LicenseService instance = LicenseService._();

  static const _channel = MethodChannel('com.example.pospal_stock_app/license');
  static const _licenseKey = 'sale_license_v1';

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  String? _cachedMachineCode;

  Future<String> getMachineCode({bool forceRefresh = false}) async {
    if (!forceRefresh && _cachedMachineCode != null) {
      return _cachedMachineCode!;
    }
    try {
      final code = await _channel.invokeMethod<String>('getMachineCode') ?? '';
      final normalized = _normalizeMachineCode(code);
      if (normalized.length != 20) {
        throw const LicenseException('无法生成有效机器码，请重启 APP 后重试');
      }
      _cachedMachineCode = _formatMachineCode(normalized);
      return _cachedMachineCode!;
    } on PlatformException catch (e) {
      throw LicenseException('读取手机机器码失败：${e.message ?? e.code}');
    } catch (e) {
      if (e is LicenseException) rethrow;
      throw LicenseException('读取手机机器码失败：$e');
    }
  }

  Future<bool> isActivated() async {
    if (!AppFeatures.requireLicense) return true;
    try {
      final code = await _secureStorage.read(key: _licenseKey) ?? '';
      if (code.isEmpty) return false;
      await verifyRegistrationCode(code);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> activate(String registrationCode) async {
    final code = _normalizeRegistrationCode(registrationCode);
    await verifyRegistrationCode(code);
    await _secureStorage.write(key: _licenseKey, value: code);
  }

  Future<void> verifyRegistrationCode(String registrationCode) async {
    final code = _normalizeRegistrationCode(registrationCode);
    final parts = code.split('.');
    if (parts.length != 3 || parts.first != 'PSS1') {
      throw const LicenseException('注册码格式不正确，请重新复制完整注册码');
    }

    late final List<int> payloadBytes;
    late final List<int> signatureBytes;
    try {
      payloadBytes = base64Url.decode(base64Url.normalize(parts[1]));
      signatureBytes = base64Url.decode(base64Url.normalize(parts[2]));
    } catch (_) {
      throw const LicenseException('注册码内容损坏，请重新复制完整注册码');
    }

    final algorithm = Ed25519();
    final publicKey = SimplePublicKey(
      base64Url.decode(base64Url.normalize(AppFeatures.licensePublicKey)),
      type: KeyPairType.ed25519,
    );
    final signature = Signature(signatureBytes, publicKey: publicKey);
    final valid = await algorithm.verify(payloadBytes, signature: signature);
    if (!valid) {
      throw const LicenseException('注册码签名无效，请联系销售方重新生成');
    }

    late final Map<String, dynamic> payload;
    try {
      payload = jsonDecode(utf8.decode(payloadBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw const LicenseException('注册码数据不完整，请联系销售方');
    }

    if (payload['v'] != 1 || payload['pkg'] != AppFeatures.licensePackageId) {
      throw const LicenseException('注册码不适用于当前 APP');
    }

    final machineCode = await getMachineCode();
    if (payload['machine'] != machineCode) {
      throw const LicenseException('注册码已绑定其他手机，不能在本机使用');
    }
  }

  Future<void> clear() => _secureStorage.delete(key: _licenseKey);

  static String _normalizeRegistrationCode(String value) {
    return value
        .trim()
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll('“', '')
        .replaceAll('”', '')
        .replaceAll('\uFEFF', '');
  }

  static String _normalizeMachineCode(String value) {
    return value.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').toUpperCase();
  }

  static String _formatMachineCode(String value) {
    final groups = <String>[];
    for (var i = 0; i < value.length; i += 4) {
      groups.add(value.substring(i, i + 4));
    }
    return groups.join('-');
  }
}
