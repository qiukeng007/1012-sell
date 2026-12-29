import 'dart:io';
import 'package:flutter/material.dart';
import '../services/recent_photos_service.dart';

/// 最近拍的照片：App 内选刚裁剪 / 保存过的商品照片（不用等系统相册选择器）。
/// 点一张照片 → 把它的文件路径 pop 回上一页；长按可删除。
class RecentPhotosPage extends StatefulWidget {
  const RecentPhotosPage({super.key});

  @override
  State<RecentPhotosPage> createState() => _RecentPhotosPageState();
}

class _RecentPhotosPageState extends State<RecentPhotosPage> {
  List<RecentPhoto>? _items;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final items = await RecentPhotosService.instance.list();
    if (mounted) setState(() => _items = items);
  }

  static String _fmt(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  Future<void> _confirmDelete(RecentPhoto p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这张照片？', style: TextStyle(fontSize: 16)),
        content: const Text('只从「最近拍的照片」里删掉，不影响已经上传到商品的图片。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok == true) {
      await RecentPhotosService.instance.delete(p.path);
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Scaffold(
      appBar: AppBar(title: const Text('最近拍的照片')),
      body: items == null
          ? const Center(child: CircularProgressIndicator())
          : items.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      '还没有最近拍的照片。\n\n在 App 里拍照/裁剪，或点「保存图片到相册」后，照片会自动出现在这里，给别的商品换图时可以直接选。',
                      style: TextStyle(fontSize: 14, height: 1.5),
                    ),
                  ),
                )
              : GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    mainAxisSpacing: 6,
                    crossAxisSpacing: 6,
                  ),
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final p = items[i];
                    return GestureDetector(
                      onTap: () => Navigator.pop(context, p.path),
                      onLongPress: () => _confirmDelete(p),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.file(
                              File(p.path),
                              fit: BoxFit.cover,
                              cacheWidth: 300,
                              gaplessPlayback: true,
                              errorBuilder: (_, __, ___) => const ColoredBox(
                                color: Colors.black12,
                                child: Icon(Icons.broken_image_outlined),
                              ),
                            ),
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: Container(
                                color: Colors.black45,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 2),
                                child: Text(
                                  _fmt(p.time),
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 10),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}
