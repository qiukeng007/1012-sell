/// 统一浏览器 UA。
///
/// Dart HttpClient / package:http 默认 UA 是 `Dart/3.x (dart:io)`，
/// 部分服务器安全软件（宝塔/云锁/安全狗）会把它当爬虫，直接封 IP。
/// 所有对外请求统一带这个 UA。
const String kBrowserUa =
    'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';