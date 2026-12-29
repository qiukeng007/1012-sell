import 'dart:io';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import '../utils/image_quality.dart';
import '../services/recent_photos_service.dart';

/// 把原生引擎裁好的 800x800 RGBA 像素编码成 JPEG（放在后台 isolate，避免卡 UI）。
List<Object?> _encodeCropJpeg(Map<String, dynamic> args) {
  final rgba = args['rgba'] as Uint8List;
  final w = args['w'] as int;
  final h = args['h'] as int;
  final image = img.Image.fromBytes(w, h, rgba, format: img.Format.rgba);
  // 先按 85 编码；如果超过 512KB（入队压缩阈值），直接在这里降质重编，
  // 这样入队时就不用再解码+重编码一次（少一次后台开销）。
  var jpg = Uint8List.fromList(img.encodeJpg(image, quality: 85));
  if (jpg.length >= 512 * 1024) {
    for (final q in const [75, 65, 55, 45]) {
      jpg = Uint8List.fromList(img.encodeJpg(image, quality: q));
      if (jpg.length < 512 * 1024) break;
    }
  }
  final blank = ImageQuality.blankImageReason(image,
      label: '裁剪后的照片', byteSize: jpg.length);
  return <Object?>[jpg, blank];
}

/// 后台解码原图为 RGBA（给裁剪/旋转用）：纯 Dart 解码，不占用主线程。
/// 返回 [rgba(Uint8List?), width, height]。只传字节/数字，不能传 ui.Image。
List<Object?> _decodeCropSourceIsolate(String path) {
  try {
    final bytes = File(path).readAsBytesSync();
    var im = img.decodeImage(bytes);
    if (im == null) return <Object?>[null, 0, 0];
    // 和 Flutter 原生解码一样按 EXIF 方向把图摆正
    im = img.bakeOrientation(im);
    final rgba = Uint8List.fromList(im.getBytes(format: img.Format.rgba));
    return <Object?>[rgba, im.width, im.height];
  } catch (_) {
    return <Object?>[null, 0, 0];
  }
}

/// 旋转预览：在后台 isolate 里把 RGBA 旋转任意角度并编一张 JPEG 给界面显示。
/// 返回 [jpegBytes, 旋转后的宽, 旋转后的高]（宽高是原尺寸的旋转包围盒，用于映射裁剪框）。
List<Object?> _rotatePreviewIsolate(Map<String, dynamic> args) {
  final rgba = args['rgba'] as Uint8List;
  final w = args['w'] as int;
  final h = args['h'] as int;
  final angle = (args['angle'] as num).toDouble();
  final im = img.Image.fromBytes(w, h, rgba, format: img.Format.rgba);
  final rotated =
      img.copyRotate(im, angle, interpolation: img.Interpolation.linear);
  final ow = rotated.width;
  final oh = rotated.height;
  var forDisplay = rotated;
  final longSide = ow > oh ? ow : oh;
  if (longSide > 1000) {
    forDisplay = ow >= oh
        ? img.copyResize(rotated,
            width: 1000, interpolation: img.Interpolation.linear)
        : img.copyResize(rotated,
            height: 1000, interpolation: img.Interpolation.linear);
  }
  final jpg = Uint8List.fromList(img.encodeJpg(forDisplay, quality: 80));
  return <Object?>[jpg, ow, oh];
}

/// 后台 isolate 完成「旋转 → 裁剪 → 缩放 800x800 → JPEG 编码 → 空白检查」。
/// 只用纯数据（RGBA 字节 + 数字），不经过 Flutter 的 ui.Image，
/// 因此没有 iOS 上 toImage/toByteData 的 GPU 回读等待。返回 [jpgBytes, blankReason]。
List<Object?> _cropEncodeFromRgbaIsolate(Map<String, dynamic> args) {
  final rgba = args['rgba'] as Uint8List;
  final w = args['w'] as int;
  final h = args['h'] as int;
  final angle = (args['angle'] as num).toDouble();
  final leftN = (args['leftN'] as num).toDouble();
  final topN = (args['topN'] as num).toDouble();
  final wN = (args['wN'] as num).toDouble();
  final hN = (args['hN'] as num).toDouble();
  const outSize = 800;

  var im = img.Image.fromBytes(w, h, rgba, format: img.Format.rgba);
  if (angle % 360 != 0) {
    im = img.copyRotate(im, angle, interpolation: img.Interpolation.linear);
  }
  final rw = im.width;
  final rh = im.height;
  final sx = (leftN * rw).round().clamp(0, rw - 1);
  final sy = (topN * rh).round().clamp(0, rh - 1);
  final cw = (wN * rw).round().clamp(1, rw - sx);
  final ch = (hN * rh).round().clamp(1, rh - sy);
  var out = img.copyCrop(im, sx, sy, cw, ch);
  if (out.width != outSize || out.height != outSize) {
    out = img.copyResize(out,
        width: outSize,
        height: outSize,
        interpolation: img.Interpolation.linear);
  }
  // 先按 85 编码；超过 512KB（入队压缩阈值）就直接降质重编，入队时不用再压
  var jpg = Uint8List.fromList(img.encodeJpg(out, quality: 85));
  if (jpg.length >= 512 * 1024) {
    for (final q in const [75, 65, 55, 45]) {
      jpg = Uint8List.fromList(img.encodeJpg(out, quality: q));
      if (jpg.length < 512 * 1024) break;
    }
  }
  final blank = ImageQuality.blankImageReason(out,
      label: '裁剪后的照片', byteSize: jpg.length);
  return <Object?>[jpg, blank];
}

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
  Uint8List? _displayBytes;
  ui.Image? _origImage;
  int _origW = 0, _origH = 0;
  int _srcW = 0, _srcH = 0;
  double _totalAngle = 0;
  bool _loaded = false;
  String? _failReason;
  /// 滑杆拖动的预览角度（松手后会烘焙进旋转图并归零）
  double _previewAngle = 0;
  bool _rotating = false;
  /// 原图在后台 isolate 里解码好的 RGBA（页面打开时就开始准备，确认时直接用）
  Future<List<Object?>?>? _rawSourceFuture;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _origImage?.dispose();
    super.dispose();
  }

  /// 用 Flutter 原生图像引擎解码，速度快且和 Image.file 显示方向一致。
  Future<void> _load() async {
    try {
      final raw = await File(widget.imagePath).readAsBytes();
      final data = raw;
      final codec = await ui.instantiateImageCodec(data);
      final frame = await codec.getNextFrame();
      codec.dispose();
      final image = frame.image;
      _origImage = image;
      _origW = image.width;
      _origH = image.height;
      _srcW = _origW;
      _srcH = _origH;
      _failReason = null;
      // 后台先把原图解码成 RGBA（不阻塞界面，等用户调好裁剪框时早已就绪）
      _ensureRawSource();
    } catch (e) {
      _failReason = '这张照片在本机打不开：$e';
    }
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

  /// 用原生 Canvas 把原图按角度旋转，渲染成新图并返回 PNG 字节供预览。
  Future<(Uint8List, int, int)> _renderRotatedPng(
      double angleDeg, ui.Image src) async {
    final rad = angleDeg * math.pi / 180;
    final cosA = math.cos(rad).abs();
    final sinA = math.sin(rad).abs();
    final outW = (src.width * cosA + src.height * sinA).round();
    final outH = (src.width * sinA + src.height * cosA).round();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()..filterQuality = FilterQuality.high;
    canvas.drawRect(
      Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
      Paint()..color = Colors.black,
    );
    canvas.translate(outW / 2, outH / 2);
    canvas.rotate(rad);
    canvas.drawImage(src, Offset(-src.width / 2, -src.height / 2), paint);
    final picture = recorder.endRecording();
    final out = await picture.toImage(outW, outH);
    picture.dispose();
    try {
      final data = await out.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('旋转图片编码失败');
      final png = Uint8List.fromList(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      return (png, outW, outH);
    } finally {
      out.dispose();
    }
  }

  /// 后台解码原图成 RGBA（只做一次，之后复用）。返回 null 表示失败。
  Future<List<Object?>?> _ensureRawSource() async {
    _rawSourceFuture ??= compute(_decodeCropSourceIsolate, widget.imagePath);
    try {
      return await _rawSourceFuture!;
    } catch (_) {
      return null;
    }
  }

  /// 旋转预览：优先走后台 isolate 的纯 Dart 旋转（避免 iOS 原生 GPU 回读慢），
  /// 拿不到 RGBA 缓存时退回原生画布渲染。
  Future<(Uint8List, int, int)> _renderRotatedPreview(double angle) async {
    final raw = await _ensureRawSource();
    final rgba = raw?[0] as Uint8List?;
    final rw = raw?[1] as int? ?? 0;
    final rh = raw?[2] as int? ?? 0;
    if (rgba != null && rw == _origW && rh == _origH) {
      final rendered = await compute(_rotatePreviewIsolate, <String, dynamic>{
        'rgba': rgba,
        'w': rw,
        'h': rh,
        'angle': angle,
      });
      return (rendered[0] as Uint8List, rendered[1] as int, rendered[2] as int);
    }
    return _renderRotatedPng(angle, _origImage!);
  }

  /// 按任意角度旋转：从原图按累计角度、原生双线性采样重算，避免毛刺和累积转码。
  Future<void> _rotateBy(double degrees) async {
    if (_busy || _rotating || _origImage == null) return;
    if (degrees.abs() < 0.01) {
      if (mounted) setState(() => _previewAngle = 0);
      return;
    }
    setState(() => _rotating = true);
    try {
      final newAngle = _totalAngle + degrees;
      if (newAngle % 360 == 0) {
        if (!mounted) return;
        setState(() {
          _totalAngle = newAngle;
          _displayBytes = null;
          _srcW = _origW;
          _srcH = _origH;
          _previewAngle = 0;
          _scale = 1.0;
          _baseScale = 1.0;
          _panX = 0;
          _panY = 0;
          _cropX = -1;
          _cropY = -1;
        });
        return;
      }
      final rendered = await _renderRotatedPreview(newAngle);
      if (!mounted) return;
      setState(() {
        _totalAngle = newAngle;
        _displayBytes = rendered.$1;
        _srcW = rendered.$2;
        _srcH = rendered.$3;
        _previewAngle = 0;
        // 旋转后尺寸变了：缩放/平移复位、裁剪框重新居中
        _scale = 1.0;
        _baseScale = 1.0;
        _panX = 0;
        _panY = 0;
        _cropX = -1;
        _cropY = -1;
      });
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
    if (_srcW <= 0 || _srcH <= 0) return Rect.zero;
    final a = _srcW / _srcH;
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
    if (_busy || !_loaded || _origImage == null) return;
    setState(() => _busy = true);
    try {
      final bw = MediaQuery.of(context).size.width;
      final bh = MediaQuery.of(context).size.height - _topPad;
      final ir = _computeImgRect(bw, bh);
      final scaledW = ir.width * _scale;
      final scaledH = ir.height * _scale;
      final scaledLeft = ir.left - (scaledW - ir.width) / 2 + _panX;
      final scaledTop = ir.top - (scaledH - ir.height) / 2 + _panY;
      // 转成旋转后图片内的归一化裁剪区域
      final leftN = ((_cropX - scaledLeft) / scaledW).clamp(0.0, 1.0);
      final topN = ((_cropY - scaledTop) / scaledH).clamp(0.0, 1.0);
      final wN = (_cropW / scaledW).clamp(0.0, 1.0);
      final hN = (_cropW / scaledH).clamp(0.0, 1.0);

      // 原图 RGBA 在页面打开时就已经在后台 isolate 解码好了（见 _load）。
      // 这里只做纯 Dart 的旋转/裁剪/缩放/编码，不再调用原生 toImage/toByteData
      // —— 那条路在 iOS（Impeller）上 GPU 回读很慢（要等 2~4 秒）。
      final raw = await _ensureRawSource();
      final rgba = raw?[0] as Uint8List?;
      final rw = raw?[1] as int? ?? 0;
      final rh = raw?[2] as int? ?? 0;
      if (rgba == null || rw != _origW || rh != _origH) {
        // 后台解码失败，或 Dart 与原生解码方向不一致：退回原生画布裁剪
        await _doneNative(leftN, topN, wN, hN);
        return;
      }

      final result = await compute(_cropEncodeFromRgbaIsolate, <String, dynamic>{
        'rgba': rgba,
        'w': rw,
        'h': rh,
        'angle': _totalAngle,
        'leftN': leftN,
        'topN': topN,
        'wN': wN,
        'hN': hN,
      });
      await _finishCrop(result[0] as Uint8List, result[1] as String?);
    } catch (e, st) {
      if (!mounted) return;
      setState(() => _busy = false);
      await _showCropFailed(e, st);
    }
  }

  /// 兜底：用 Flutter 原生 GPU 画布裁剪（旧逻辑，只在后台解码异常时使用）。
  Future<void> _doneNative(
      double leftN, double topN, double wN, double hN) async {
    try {
      final src = _origImage!;
      final angle = _totalAngle;
      final sx = (leftN * _srcW).round().clamp(0, _srcW - 1);
      final sy = (topN * _srcH).round().clamp(0, _srcH - 1);
      final sw = (wN * _srcW).round().clamp(1, _srcW - sx);
      final sh = (hN * _srcH).round().clamp(1, _srcH - sy);

      // 原生 Canvas 裁剪 + 旋转 + 缩放到 800x800
      const outSize = 800;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final paint = Paint()..filterQuality = FilterQuality.high;
      canvas.scale(outSize / sw, outSize / sh);
      canvas.translate(-sx.toDouble(), -sy.toDouble());
      canvas.drawRect(
        Rect.fromLTWH(0, 0, _srcW.toDouble(), _srcH.toDouble()),
        Paint()..color = Colors.black,
      );
      canvas.translate(_srcW / 2, _srcH / 2);
      canvas.rotate(angle * math.pi / 180);
      canvas.drawImage(src, Offset(-src.width / 2, -src.height / 2), paint);
      final picture = recorder.endRecording();
      final croppedUi = await picture.toImage(outSize, outSize);
      picture.dispose();
      final rgbaData =
          await croppedUi.toByteData(format: ui.ImageByteFormat.rawRgba);
      croppedUi.dispose();
      if (rgbaData == null) throw StateError('裁剪图片生成失败');
      final rgba = Uint8List.fromList(
          rgbaData.buffer.asUint8List(rgbaData.offsetInBytes, rgbaData.lengthInBytes));

      final result = await compute(_encodeCropJpeg, <String, dynamic>{
        'rgba': rgba,
        'w': outSize,
        'h': outSize,
      });
      await _finishCrop(result[0] as Uint8List, result[1] as String?);
    } catch (e, st) {
      if (!mounted) return;
      setState(() => _busy = false);
      await _showCropFailed(e, st);
    }
  }

  /// 收尾：空白照片确认 → 写临时文件 → 返回给上一页。
  Future<void> _finishCrop(Uint8List jpg, String? blank) async {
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
    unawaited(RecentPhotosService.instance.addBytes(jpg));
    if (mounted) Navigator.pop(context, out.path);
  }

  /// 裁剪出错：原因可一键复制，留在裁剪页让用户重选或返回。
  Future<void> _showCropFailed(Object e, StackTrace st) async {
    final detail = '裁剪这张照片时出错，没有生成新照片（也没有提交任何东西）。\n\n'
        '照片：${widget.imagePath}\n'
        '裁剪框：x=${_cropX.toStringAsFixed(0)} y=${_cropY.toStringAsFixed(0)} '
        '边长=${_cropW.toStringAsFixed(0)} 缩放=${_scale.toStringAsFixed(2)} '
        '平移=(${_panX.toStringAsFixed(0)},${_panY.toStringAsFixed(0)})\n'
        '原图尺寸：$_origW x $_origH，旋转=${_totalAngle.toStringAsFixed(1)}°\n'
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
    if (_cropX < 0) { _cropX = (sw - _cropW) / 2; _cropY = (bh - _cropW) / 2; }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black, foregroundColor: Colors.white,
        title: const Text('裁剪 (拖动选框)'),
        actions: [
          IconButton(
            tooltip: '向左转 90°',
            onPressed: (_busy || _rotating || !_loaded || _origImage == null)
                ? null
                : () => _rotateBy(-90),
            icon: const Icon(Icons.rotate_left),
            color: Colors.white,
          ),
          IconButton(
            tooltip: '向右转 90°',
            onPressed: (_busy || _rotating || !_loaded || _origImage == null)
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
          : (_origImage == null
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
                          child: _displayBytes != null
                              ? Image.memory(
                                  _displayBytes!,
                                  fit: BoxFit.contain,
                                  width: c.maxWidth,
                                  height: c.maxHeight,
                                  gaplessPlayback: true,
                                )
                              : Image.file(File(widget.imagePath),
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
