import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import '../utils/image_quality.dart';

/// 裁剪 — 拖动选框，等比映射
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
  img.Image? _src;
  img.Image? _originalSrc;
  double _totalAngle = 0;
  Rect _imgRect = Rect.zero;
  bool _loaded = false;
  String? _failReason;
  /// 旋转后显示的是新写出来的临时文件（裁剪计算仍按 _src，保持一致）
  String? _displayPath;
  /// 滑杆拖动的预览角度（松手后会烘焙进 _src 并归零）
  double _previewAngle = 0;
  bool _rotating = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    img.Image? decoded;
    List<int> bytes = const [];
    String? failReason;
    try {
      bytes = await File(widget.imagePath).readAsBytes();
    } catch (e) {
      failReason = '读不到这张照片的文件：$e';
    }
    if (failReason == null) {
      final result = await Isolate.run(() {
        try {
          final d = ImageQuality.tryDecode(bytes);
          return (d, '');
        } catch (e) {
          return (null, '解码时出错：$e');
        }
      });
      decoded = result.$1;
      if (result.$2.isNotEmpty) {
        failReason = result.$2;
      } else if (decoded == null) {
        failReason = ImageQuality.unreadableReason(bytes, label: '这张照片');
      }
    }
    _src = decoded;
    _originalSrc = decoded;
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

  /// 按任意角度旋转并烘焙进 _src（从原图按累计角度重算，避免多次旋转累积毛刺）。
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
        oldPathForDelete = _displayPath;
      } else {
        final result = await Isolate.run(() {
          final r = img.copyRotate(original, newAngle,
              interpolation: img.Interpolation.linear);
          final jpg = Uint8List.fromList(img.encodeJpg(r, quality: 95));
          return (r, jpg);
        });
        rotated = result.$1;
        final out = File(
            '${Directory.systemTemp.path}/rot_${DateTime.now().millisecondsSinceEpoch}.jpg');
        await out.writeAsBytes(result.$2);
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
    if (_src == null) return Rect.zero;
    final a = _src!.width / _src!.height;
    final va = bw / bh.clamp(1, double.infinity);
    double iw, ih;
    if (a > va) { iw = bw; ih = iw / a; }
    else { ih = bh; iw = ih * a; }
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
      // 缩放+平移后的图片显示区域
      final scaledW = ir.width * _scale;
      final scaledH = ir.height * _scale;
      final scaledLeft = ir.left - (scaledW - ir.width) / 2 + _panX;
      final scaledTop = ir.top - (scaledH - ir.height) / 2 + _panY;
      final sx = ((_cropX - scaledLeft) / scaledW * _src!.width)
          .round()
          .clamp(0, _src!.width - 1);
      final sy = ((_cropY - scaledTop) / scaledH * _src!.height)
          .round()
          .clamp(0, _src!.height - 1);
      final sw = (_cropW / scaledW * _src!.width)
          .round()
          .clamp(1, _src!.width - sx);
      final sh = (_cropW / scaledH * _src!.height)
          .round()
          .clamp(1, _src!.height - sy);

      final src = _src!;
      final result = await Isolate.run(() {
        final cropped = img.copyCrop(src, sx, sy, sw, sh);
        final resized = img.copyResize(cropped, width: 800, height: 800);
        final jpg = Uint8List.fromList(img.encodeJpg(resized, quality: 85));
        final blank = ImageQuality.blankImageReason(resized,
            label: '裁剪后的照片', byteSize: jpg.length);
        return (jpg, blank);
      });
      final jpg = result.$1;
      final blank = result.$2;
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
      if (mounted) Navigator.pop(context, out.path);
    } catch (e, st) {
      // 裁剪本来就没成功过：以前这里会悄悄拿「没裁剪的原图」去提交，
      // 现在改成把原因原样摆出来（可复制），不做静默替换。
      if (!mounted) return;
      setState(() => _busy = false);
      await _showCropFailed(e, st);
    }
  }

  /// 裁剪出错：原因可一键复制，留在裁剪页让用户重选或返回。
  Future<void> _showCropFailed(Object e, StackTrace st) async {
    final detail = '裁剪这张照片时出错，没有生成新照片（也没有提交任何东西）。\n\n'
        '照片：${widget.imagePath}\n'
        '裁剪框：x=${_cropX.toStringAsFixed(0)} y=${_cropY.toStringAsFixed(0)} '
        '边长=${_cropW.toStringAsFixed(0)} 缩放=${_scale.toStringAsFixed(2)} '
        '平移=(${_panX.toStringAsFixed(0)},${_panY.toStringAsFixed(0)})\n'
        '原图尺寸：${_src == null ? '未加载' : '${_src!.width}x${_src!.height}'}\n'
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
  /// 返回 true = 用户选择「仍然使用这张图」，false = 回裁剪页重拍/重选（默认不提交）。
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
    _imgRect = _computeImgRect(sw, bh);
    if (_cropX < 0) { _cropX = (sw - _cropW) / 2; _cropY = (bh - _cropW) / 2; }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black, foregroundColor: Colors.white,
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
            onPressed: (_busy || !_loaded) ? null : _done,
            child: Text(_busy ? '…' : '确认 ✓',
                style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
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
                      _scale = (_baseScale * d.scale).clamp(1.0, 4.0).toDouble();
                      _clampPan(c.maxWidth, c.maxHeight);
                    } else if (_scale > 1.01) {
                      // 放大后：单指拖动图片，把任意角落移到裁剪框下
                      _panX += d.focalPointDelta.dx;
                      _panY += d.focalPointDelta.dy;
                      _clampPan(c.maxWidth, c.maxHeight);
                    } else {
                      // 未放大：单指拖动裁剪框
                      _cropX = (_cropX + d.focalPointDelta.dx)
                          .clamp(0.0, c.maxWidth - _cropW).toDouble();
                      _cropY = (_cropY + d.focalPointDelta.dy)
                          .clamp(0.0, c.maxHeight - _cropW).toDouble();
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
                          child: Image.file(File(_displayPath ?? widget.imagePath),
                              fit: BoxFit.contain,
                              width: c.maxWidth,
                              height: c.maxHeight),
                        ),
                      ),
                    ),
                    CustomPaint(
                      size: Size(c.maxWidth, c.maxHeight),
                      painter: _Mask(Rect.fromLTWH(_cropX, _cropY, _cropW, _cropW)),
                    ),
                    Positioned(
                      left: 16,
                      right: 16,
                      bottom: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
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
                                    : (v) => setState(() => _previewAngle = v),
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
                          child:
                              CircularProgressIndicator(color: Colors.white)),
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
    canvas.drawPath(Path.combine(PathOperation.difference, Path()..addRect(r), Path()..addRect(crop)), Paint()..color = Colors.black54);
    canvas.drawRect(crop, Paint()..color = Colors.white..style = PaintingStyle.stroke..strokeWidth = 2.0);
  }
  @override
  bool shouldRepaint(_Mask old) => old.crop != crop;
}
