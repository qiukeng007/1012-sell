import 'dart:convert';

/// 服务器地址在运行时还原，避免明文域名出现在安装包里（防 strings 直接搜到）。
class AppHost {
  AppHost._();

  // 服务器地址经 XOR 0x5A 后 base64，源码不写明文
  static const String _encoded = 'Mi4uKilgdXUtPzQgM21tYmJjY3Q+Kj40KXQ1KD0=';
  static const int _key = 0x5A;
  static String _cached = '';

  static String get base {
    if (_cached.isNotEmpty) return _cached;
    final bytes = base64Decode(_encoded);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] ^= _key;
    }
    _cached = utf8.decode(bytes);
    return _cached;
  }
}