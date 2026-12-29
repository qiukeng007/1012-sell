import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'crop_page.dart';
import 'recent_photos_page.dart';

/// 给商品换照片时统一的选图入口：
/// 底部弹窗选「拍照 / 从相册导入 / 最近拍的照片」，返回裁好的照片文件路径；
/// 用户取消返回 null。
///
/// 「最近拍的照片」是 App 自己保存在私有目录里的最近裁剪/保存过的照片，
/// 直接在本页选即可，不用等系统相册选择器刷新（OPPO 上有 1~2 分钟索引延迟）。
Future<String?> pickProductPhoto(BuildContext context) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Wrap(
        children: [
          ListTile(
            leading: const Icon(Icons.camera_alt),
            title: const Text('拍照'),
            onTap: () => Navigator.pop(ctx, 'camera'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('从相册导入'),
            onTap: () => Navigator.pop(ctx, 'gallery'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_album_outlined),
            title: const Text('最近拍的照片'),
            subtitle: const Text('App 里保存过的最近照片，可直接选'),
            onTap: () => Navigator.pop(ctx, 'recent'),
          ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return null;

  // 最近拍的照片：已经是裁好的 800x800，直接返回路径
  if (choice == 'recent') {
    return Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const RecentPhotosPage()),
    );
  }

  final source = choice == 'camera' ? ImageSource.camera : ImageSource.gallery;
  final picker = ImagePicker();
  final picked =
      await picker.pickImage(source: source, maxWidth: 1200, maxHeight: 1200);
  if (picked == null || !context.mounted) return null;
  return Navigator.of(context).push<String>(
    MaterialPageRoute(builder: (_) => CropPage(imagePath: picked.path)),
  );
}
