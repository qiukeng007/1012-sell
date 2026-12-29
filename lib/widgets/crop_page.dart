import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import '../utils/image_quality.dart';
import '../services/recent_photos_service.dart';

/// 裁剪 — 拖动选框，等比映射
///
/// 重要：裁剪页的解码 / 旋转 / 裁剪 / 压缩全部直接在主 isolate 用 Dart 做
/// （和 1.0.24 早期版本一样，安卓 iOS 都快）。
/// 不要再改回 compute / Isolate.run，也不要用 ui.Image.toByteData：
/// 在 iPhone 上起 isolate（跨 isolate 传大图）、或者 Impeller 的 GPU 回读
/// 都要等好几秒，点「确认」会卡 2~8 秒；主 isolate 直接做反而几百毫秒就完了。
class CropPage extends StatefulWidget {
  final String imagePath;
  const CropPage({super.key, required this.imagePath});
  @override
  State<CropPage> createState() => _CropPageState();
}

class _CropPageState extends State<CropPage> {
  bool _busy = false;
  double _cropW = 0, _cropX = -1, _cropY = -1;
  double _scale = 1.0;
  double _baseScale = 1.0;
  double _panX = 0, _panY = 0;

  /// 解码出来的原图（不修改）——旋转一律从它按累计角度重算，避免多次旋转累积毛刺
  img.Image? _originalSrc;

  /// 当前用于裁剪的图（旋转后 = 旋转好的新图；没旋转时 = 原图）
  img.Image? _src;

  /// 旋转后显示的临时文件（没旋转时为空 → 显示原图）
  String? _displayPath;
  double _totalAngle = 0;
  bool _loaded = false;
  String? _failReason;

  /// 滑杆拖动的预览角度（松手后会烘焙进旋转图并归零）
  double _previewAngle = 0;
  bool _rotating = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    img.Image? decoded;
    String? failReason;
    try {
      final bytes = await File(widget.imagePath).readAsBytes();
      try {
        decoded = ImageQuality.tryDecode(bytes);
      } catch (e) {
        decoded = null;
        failReason = '解码时出错：$e';
      }
      if (decoded == null && failReason == null) {
        failReason = ImageQuality.unreadableReason(bytes, label: '这张照片');
      }
    } catch (e) {
      failReason = '读不到这张照片的文件：$e';
    }
    _originalSrc = decoded;
    _src = decoded;
    _failReason = failReason;
    if (mounted) setState(() => _loaded = true);
  }

  /// 照片在本机解不开时的提示：文字可一键复制，并且不会卡死在裁剪页。
  Future<void> _showUnreadable() async {
    final detail =
        '${_failReason ?? '这张照片在本机解不开。'}\n\n文件：${widget.imagePath}';
    final back = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('这张照片打不开', style: TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: SelectableText(detail, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              if (ctx.mounted) Navigator.pop(ctx, true);
            },
            child: const Text('复制'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('返回重选'),
          ),
        ],
      ),
    );
    if (back == true && mounted) Navigator.pop(context);
  }

  /// 按任意角度旋转：从原图按累计角度重算（避免毛刺和累积转码）。
  Future<void> _rotateBy(double degrees) async {
    if (_busy || _rotating || _src == null || _originalSrc == null) return;
    if (degrees.abs() < 0.01) {
      if (mounted) setState(() => _previewAngle = 0);
      return;
    }
    setState(() => _rotating = true);
    try {
      final newAngle = _totalAngle + degrees;
      final original = _originalSrc!;
      img.Image rotated;
      String? newDisplayPath;
      String? oldPathForDelete;
      if (newAngle % 360 == 0) {
        rotated = original;
        newDisplayPath = null;
        oldPathForDelete = _displayPath;
      } else {
        rotated = img.copyRotate(original, newAngle,
            interpolation: img.Interpolation.linear);
        final jpg = img.encodeJpg(rotated, quality: 95);
        final out = File(
            '${Directory.systemTemp.path}/rot_${DateTime.now().millisecondsSinceEpoch}.jpg');
        await out.writeAsBytes(jpg);
        newDisplayPath = out.path;
        oldPathForDelete = _displayPath;
      }
      if (!mounted) return;
      setState(() {
        _totalAngle = newAngle;
        _src = rotated;
        _displayPath = newDisplayPath;
        _previewAngle = 0;
        // 旋转后尺寸变了：缩放/平移复位、裁剪框重新居中
        _scale = 1.0;
        _baseScale = 1.0;
        _panX = 0;
        _panY = 0;
        _cropX = -1;
        _cropY = -1;
      });
      if (oldPathForDelete != null) {
        try {
          File(oldPathForDelete).delete();
        } catch (_) {}
      }
    } catch (e) {
      if (mounted) await _showRotateFailed(e);
    } finally {
      if (mounted) setState(() => _rotating = false);
    }
  }

  /// 旋转出错：原因可一键复制（旋转失败不改动照片）
  Future<void> _showRotateFailed(Object e) async {
    final detail = '旋转这张照片时出错（照片没有改动）。\n\n'
        '照片：${widget.imagePath}\n'
        '错误：$e';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('旋转失败', style: TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: SelectableText(detail, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('复制'),
          ),
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  double get _topPad => MediaQuery.of(context).padding.top + kToolbarHeight;

  Rect _computeImgRect(double bw, double bh) {
    final s = _src;
    if (s == null) return Rect.zero;
    final a = s.width / s.height;
    final va = bw / bh.clamp(1, double.infinity);
    double iw, ih;
    if (a > va) {
      iw = bw;
      ih = iw / a;
    } else {
      ih = bh;
      iw = ih * a;
    }
    return Rect.fromLTWH((bw - iw) / 2, (bh - ih) / 2, iw, ih);
  }

  /// 放大后把图片平移限制在裁剪框仍被图片覆盖的范围内，这样四个角都能移到框下。
  void _clampPan(double bw, double bh) {
    if (_scale <= 1.001) {
      _panX = 0;
      _panY = 0;
      return;
    }
    final ir = _computeImgRect(bw, bh);
    final scaledW = ir.width * _scale;
    final scaledH = ir.height * _scale;
    final baseLeft = ir.left - (scaledW - ir.width) / 2;
    final baseTop = ir.top - (scaledH - ir.height) / 2;
    final maxPanX = _cropX - baseLeft;
    final minPanX = (_cropX + _cropW) - (baseLeft + scaledW);
    if (minPanX <= maxPanX) {
      _panX = _panX.clamp(minPanX, maxPanX).toDouble();
    } else {
      _panX = (minPanX + maxPanX) / 2;
    }
    final maxPanY = _cropY - baseTop;
    final minPanY = (_cropY + _cropW) - (baseTop + scaledH);
    if (minPanY <= maxPanY) {
      _panY = _panY.clamp(minPanY, maxPanY).toDouble();
    } else {
      _panY = (minPanY + maxPanY) / 2;
    }
  }

  Future<void> _done() async {
    if (_busy || _src == null) return;
    setState(() => _busy = true);
    try {
      final bw = MediaQuery.of(context).size.width;
      final bh = MediaQuery.of(context).size.height - _topPad;
      final ir = _computeImgRect(bw, bh);
      // 缩放 + 平移后的图片显示区域
      final scaledW = ir.width * _scale;
      final scaledH = ir.height * _scale;
      final scaledLeft = ir.left - (scaledW - ir.width) / 2 + _panX;
      final scaledTop = ir.top - (scaledH - ir.height) / 2 + _panY;
      final src = _src!;
      final sx = ((_cropX - scaledLeft) / scaledW * src.width)
          .round()
          .clamp(0, src.width - 1);
      final sy = ((_cropY - scaledTop) / scaledH * src.height)
          .round()
          .clamp(0, src.height - 1);
      final sw = (_cropW / scaledW * src.width)
          .round()
          .clamp(1, src.width - sx);
      final sh = (_cropW / scaledH * src.height)
          .round()
          .clamp(1, src.height - sy);

      final cropped = img.copyCrop(src, sx, sy, sw, sh);
      final resized = img.copyResize(cropped, width: 800, height: 800);
      final jpg = img.encodeJpg(resized, quality: 85);
      // 空白照片就地拦下（直接判断内存里的图，不重新解码 JPEG）
      final blank = ImageQuality.blankImageReason(resized,
          label: '裁剪后的照片', byteSize: jpg.length);
      if (blank != null) {
        final useAnyway = mounted ? await _showBlankDialog(blank) : false;
        if (!useAnyway) {
          if (mounted) setState(() => _busy = false);
          return;
        }
      }
      final out = File(
          '${Directory.systemTemp.path}/crop_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(jpg);
      // 留一份到「最近拍的照片」：给别的商品换图时可以直接选，不用等系统相册选择器
      unawaited(RecentPhotosService.instance.addBytes(Uint8List.fromList(jpg)));
      if (mounted) Navigator.pop(context, out.path);
    } catch (e, st) {
      if (!mounted) return;
      setState(() => _busy = false);
      await _showCropFailed(e, st);
    }
  }

  /// 裁剪出错：原因可一键复制，留在裁剪页让用户重选或返回。
  Future<void> _showCropFailed(Object e, StackTrace st) async {
    final src = _src;
    final detail = '裁剪这张照片时出错，没有生成新照片（也没有提交任何东西）。\n\n'
        '照片：${widget.imagePath}\n'
        '裁剪框：x=${_cropX.toStringAsFixed(0)} y=${_cropY.toStringAsFixed(0)} '
        '边长=${_cropW.toStringAsFixed(0)} 缩放=${_scale.toStringAsFixed(2)} '
        '平移=(${_panX.toStringAsFixed(0)},${_panY.toStringAsFixed(0)})\n'
        '原图尺寸：${src == null ? '未加载' : '${src.width}x${src.height}'}，'
        '旋转=${_totalAngle.toStringAsFixed(1)}°\n'
        '错误：$e\n'
        '位置：${st.toString().split('\n').take(3).join(' | ')}\n\n'
        '可以先返回，重新拍一张或换一张相册里的图片再试。';
    final back = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('裁剪失败', style: TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: SelectableText(detail, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              if (ctx.mounted) Navigator.pop(ctx, false);
            },
            child: const Text('复制'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('返回重选'),
          ),
        ],
      ),
    );
    if (back == true && mounted) Navigator.pop(context);
  }

  /// 空白照片提示：取证文字可一键复制。
  Future<bool> _showBlankDialog(String detail) async {
    final use = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('这张照片是空白的', style: TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: SelectableText(detail, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: detail));
              if (ctx.mounted) Navigator.pop(ctx, false);
            },
            child: const Text('复制'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('返回重拍'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('仍然使用'),
          ),
        ],
      ),
    );
    return use == true;
  }

  @override
  Widget build(BuildContext context) {
    final sw = MediaQuery.of(context).size.width;
    final bh = MediaQuery.of(context).size.height - _topPad;
    if (_cropW == 0) _cropW = sw - 80;
    if (_cropX < 0) {
      _cropX = (sw - _cropW) / 2;
      _cropY = (bh - _cropW) / 2;
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('裁剪 (拖动选框)'),
        actions: [
          IconButton(
            tooltip: '向左转 90°',
            onPressed: (_busy || _rotating || !_loaded || _src == null)
                ? null
                : () => _rotateBy(-90),
            icon: const Icon(Icons.rotate_left),
            color: Colors.white,
          ),
          IconButton(
            tooltip: '向右转 90°',
            onPressed: (_busy || _rotating || !_loaded || _src == null)
                ? null
                : () => _rotateBy(90),
            icon: const Icon(Icons.rotate_right),
            color: Colors.white,
          ),
          TextButton(
            onPressed: (_busy || !_loaded || _src == null) ? null : _done,
            child: Text(_busy ? '…' : '确认 ✓',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold)),
          ),
        ],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator(color: Colors.white))
          : (_src == null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.broken_image_outlined,
                          color: Colors.white70, size: 56),
                      const SizedBox(height: 12),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 24),
                        child: Text('这张照片在本机打不开，不能裁剪',
                            style: TextStyle(color: Colors.white, fontSize: 15)),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: _showUnreadable,
                        child: const Text('查看原因 / 复制'),
                      ),
                    ],
                  ),
                )
              : LayoutBuilder(builder: (_, c) {
                  return GestureDetector(
                    onScaleStart: (_) => _baseScale = _scale,
                    onScaleUpdate: (d) {
                      setState(() {
                        if (d.pointerCount >= 2) {
                          _scale = (_baseScale * d.scale)
                              .clamp(1.0, 4.0)
                              .toDouble();
                          _clampPan(c.maxWidth, c.maxHeight);
                        } else if (_scale > 1.01) {
                          // 放大后：单指拖动图片，把任意角落移到裁剪框下
                          _panX += d.focalPointDelta.dx;
                          _panY += d.focalPointDelta.dy;
                          _clampPan(c.maxWidth, c.maxHeight);
                        } else {
                          // 未放大：单指拖动裁剪框
                          _cropX = (_cropX + d.focalPointDelta.dx)
                              .clamp(0.0, c.maxWidth - _cropW)
                              .toDouble();
                          _cropY = (_cropY + d.focalPointDelta.dy)
                              .clamp(0.0, c.maxHeight - _cropW)
                              .toDouble();
                        }
                      });
                    },
                    child: Stack(
                      children: [
                        Transform.translate(
                          offset: Offset(_panX, _panY),
                          child: Transform.scale(
                            scale: _scale,
                            alignment: Alignment.center,
                            child: Transform.rotate(
                              angle: _previewAngle * math.pi / 180,
                              child: Image.file(
                                  File(_displayPath ?? widget.imagePath),
                                  fit: BoxFit.contain,
                                  width: c.maxWidth,
                                  height: c.maxHeight,
                                  gaplessPlayback: true),
                            ),
                          ),
                        ),
                        CustomPaint(
                          size: Size(c.maxWidth, c.maxHeight),
                          painter: _Mask(
                              Rect.fromLTWH(_cropX, _cropY, _cropW, _cropW)),
                        ),
                        Positioned(
                          left: 16,
                          right: 16,
                          bottom: 12,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(color: Colors.white24),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.rotate_right,
                                    color: Colors.white70, size: 18),
                                Expanded(
                                  child: Slider(
                                    min: -180,
                                    max: 180,
                                    divisions: 360,
                                    value: _previewAngle,
                                    activeColor: Colors.white,
                                    inactiveColor: Colors.white24,
                                    label: '${_previewAngle.round()}°',
                                    onChanged: (_busy || _rotating)
                                        ? null
                                        : (v) =>
                                            setState(() => _previewAngle = v),
                                    onChangeEnd: (_busy || _rotating)
                                        ? null
                                        : (v) => _rotateBy(v),
                                  ),
                                ),
                                SizedBox(
                                  width: 40,
                                  child: Text(
                                    '${_previewAngle.round()}°',
                                    textAlign: TextAlign.right,
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 12),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_busy || _rotating)
                          const Center(
                              child: CircularProgressIndicator(
                                  color: Colors.white)),
                      ],
                    ),
                  );
                })),
    );
  }
}

class _Mask extends CustomPainter {
  final Rect crop;
  _Mask(this.crop);
  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawPath(
        Path.combine(PathOperation.difference, Path()..addRect(r),
            Path()..addRect(crop)),
        Paint()..color = Colors.black54);
    canvas.drawRect(
        crop,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0);
  }

  @override
  bool shouldRepaint(_Mask old) => old.crop != crop;
}
