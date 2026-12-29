import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';

/// 「最近拍的照片」里的一张照片。
class RecentPhoto {
  final String path;
  final DateTime time;
  const RecentPhoto(this.path, this.time);
}

/// 「最近拍的照片」：App 自己留一份裁剪/保存过的商品照片（存在应用私有目录）。
///
/// 为什么要这个：OPPO/ColorOS 的系统相册选择器（com.android.photopicker）
/// 是从 OPPO 相册的索引同步的，刚存进相册的照片要等 1~2 分钟才会出现在选择器里；
/// 这里 App 自己存一份，给别的商品换图时直接在本页选，不用等系统选择器，也不要权限。
class RecentPhotosService {
  RecentPhotosService._();
  static final RecentPhotosService instance = RecentPhotosService._();

  /// 最多保留多少张（超出自动删最旧的）
  static const int maxCount = 60;

  Future<Directory> _dir() async {
    final base = await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}recent_photos');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// 把一张照片文件存入最近列表（失败静默，不影响主流程）。
  Future<void> addFile(String srcPath) async {
    try {
      final src = File(srcPath);
      if (!await src.exists()) return;
      final bytes = await src.readAsBytes();
      if (bytes.isEmpty) return;
      await addBytes(bytes, ext: _extOf(srcPath, bytes));
    } catch (_) {}
  }

  /// 把一张照片字节存入最近列表（失败静默，不影响主流程）。
  Future<void> addBytes(Uint8List bytes, {String? ext}) async {
    try {
      if (bytes.isEmpty) return;
      final dir = await _dir();
      final now = DateTime.now();
      final f = File(
          '${dir.path}${Platform.pathSeparator}r_${now.millisecondsSinceEpoch}.${ext ?? _extFromMagic(bytes)}');
      await f.writeAsBytes(bytes, flush: true);
      await _prune(dir);
    } catch (_) {}
  }

  /// 最近的在前。
  Future<List<RecentPhoto>> list() async {
    try {
      final dir = await _dir();
      final items = <RecentPhoto>[];
      await for (final ent in dir.list(followLinks: false)) {
        if (ent is File) {
          try {
            final st = await ent.stat();
            items.add(RecentPhoto(ent.path, st.modified));
          } catch (_) {}
        }
      }
      items.sort((a, b) => b.time.compareTo(a.time));
      return items;
    } catch (_) {
      return const [];
    }
  }

  Future<void> delete(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  Future<void> _prune(Directory dir) async {
    final items = <(File, DateTime)>[];
    await for (final ent in dir.list(followLinks: false)) {
      if (ent is File) {
        try {
          items.add((ent, (await ent.stat()).modified));
        } catch (_) {}
      }
    }
    items.sort((a, b) => b.$2.compareTo(a.$2));
    for (var i = maxCount; i < items.length; i++) {
      try {
        await items[i].$1.delete();
      } catch (_) {}
    }
  }

  static String _extFromMagic(Uint8List b) {
    if (b.length > 2 && b[0] == 0xFF && b[1] == 0xD8) return 'jpg';
    if (b.length > 8 && b[0] == 0x89 && b[1] == 0x50) return 'png';
    if (b.length > 12 && b[0] == 0x52 && b[1] == 0x49 && b[8] == 0x57) {
      return 'webp';
    }
    return 'jpg';
  }

  static String _extOf(String path, Uint8List bytes) {
    final dot = path.lastIndexOf('.');
    if (dot >= 0 && dot < path.length - 1) {
      final e = path.substring(dot + 1).toLowerCase();
      if (e == 'jpg' || e == 'jpeg') return 'jpg';
      if (e == 'png' || e == 'webp') return e;
    }
    return _extFromMagic(bytes);
  }
}
