import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image/image.dart' as img;
import '../widgets/crop_page.dart';
import '../models/restock_prefill_data.dart';
import '../models/store_config.dart';
import '../services/product_image_cache.dart';
import '../services/mode_service.dart';
import '../services/config_service.dart';
import '../services/restock_service.dart';
import '../services/query_service.dart';
import '../services/operation_log_service.dart';
import '../services/restock_log_service.dart';
import '../services/usage_log_service.dart';
import '../services/offline_queue_service.dart';
import '../services/photo_queue_service.dart';
import '../utils/constants.dart';
import '../utils/image_quality.dart';
import '../widgets/barcode_icon.dart';
import '../widgets/copyable_error_dialog.dart';
import '../widgets/scanner_view.dart';

/// 补货页面（日常补货 + 顾客预定 + 订单查询）
/// 在后台 isolate 里做「空白校验 + 压缩」：iPhone 上大图解压很慢，放主线程会卡住界面
({Uint8List? bytes, String? blank, String? error}) _prepareImageTask(
    Map<String, dynamic> arg) {
  final bytes = arg['bytes'] as Uint8List;
  final label = arg['label'] as String;
  final blank = ImageQuality.blankReason(bytes, label: label);
  if (blank != null) return (bytes: null, blank: blank, error: null);
  final (n, e) = ImageQuality.normalizeForUpload(bytes);
  return (bytes: n, blank: null, error: e);
}

Future<({Uint8List? bytes, String? blank, String? error})> _prepareImage(
    List<int> raw, String label) {
  return compute(_prepareImageTask,
      <String, dynamic>{'bytes': Uint8List.fromList(raw), 'label': label});
}
class RestockPage extends StatefulWidget {
  final RestockService restockService;
  final RestockPrefillData? prefillData;
  final VoidCallback? onPrefillConsumed;
  final VoidCallback? onSubmitted;
  final PageController? pageController;
  final QueryService? queryService;
  final List<StoreConfig>? configs;
  final void Function(String barcode, String imageUrl)? onImageUploaded;
  final void Function(String barcode, String supplier)? onSupplierSynced;

  const RestockPage({
    super.key,
    required this.restockService,
    this.prefillData,
    this.onPrefillConsumed,
    this.onSubmitted,
    this.pageController,
    this.queryService,
    this.configs,
    this.onImageUploaded,
    this.onSupplierSynced,
  });

  @override
  State<RestockPage> createState() => _RestockPageState();
}

class _RestockPageState extends State<RestockPage>
    with SingleTickerProviderStateMixin, AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  late TabController _tabController;

  // 顾客预定提交成功后递增，强制重建表单实现彻底清空
  int _bookingResetTick = 0;

  static const _tabColors = [
    Color(0xFF007bff), // 日常补货 蓝
    Color(0xFF28a745), // 顾客预定 绿
    Color(0xFF6f42c1), // 订单查询 紫
  ];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _openBookingIfNeeded();
  }

  @override
  void didUpdateWidget(covariant RestockPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.prefillData != null &&
        widget.prefillData != oldWidget.prefillData) {
      _openBookingIfNeeded();
    }
  }

  /// 从查询页过来：补货 → 第 1 个页签，预订 → 第 2 个页签
  void _openBookingIfNeeded() {
    final data = widget.prefillData;
    if (data == null) return;
    final target = data.booking ? 1 : 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tabController.index != target) {
        _tabController.animateTo(target);
      }
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  Widget _buildTab(int index, String label) {
    final active = _tabController.index == index;
    return Expanded(
      child: GestureDetector(
        onTap: () => _tabController.animateTo(index),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: active ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            boxShadow: active
                ? [BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 4, offset: const Offset(0, 2))]
                : null,
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: active ? _tabColors[index] : const Color(0xFF666666),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final config = widget.restockService;
    if (!config.serverUrl.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.warning_amber,
                  size: 48, color: AppConstants.warningColor),
              const SizedBox(height: 16),
              const Text(
                '请先在配置页面设置补货服务器地址',
                style: TextStyle(fontSize: 16, color: AppConstants.textSecondary),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        // Tab 切换栏 + 左右滑动切主Tab
        Padding(
          padding: const EdgeInsets.all(12),
          child: GestureDetector(
            onHorizontalDragEnd: (details) {
              if (details.primaryVelocity == null) return;
              if (details.primaryVelocity! > 500) {
                // 右滑 → 回到查询页
                widget.pageController?.animateToPage(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
              } else if (details.primaryVelocity! < -500) {
                // 左滑 → 到配置页
                widget.pageController?.animateToPage(2, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
              }
            },
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFFe9ecef),
                borderRadius: BorderRadius.circular(12),
              ),
              padding: const EdgeInsets.all(4),
              // 页签高亮只重建这一行，不整页 setState（动画中每帧重建会卡）
              child: AnimatedBuilder(
                animation: _tabController,
                builder: (ctx, _) => Row(
                  children: [
                    _buildTab(0, '日常补货'),
                    _buildTab(1, '顾客预定'),
                    _buildTab(2, '订单查询'),
                  ],
                ),
              ),
            ),
          ),
        ),
        // Tab 内容（边界滑动 → 切主Tab）
        Expanded(
          child: NotificationListener<OverscrollNotification>(
            onNotification: (n) {
              if (n.overscroll < 0 && _tabController.index == 0) {
                widget.pageController?.animateToPage(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
                return true;
              }
              if (n.overscroll > 0 && _tabController.index == 2) {
                widget.pageController?.animateToPage(2, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
                return true;
              }
              return false;
            },
            child: TabBarView(
                controller: _tabController,
                children: [
              _ReplenishForm(
                service: widget.restockService,
                prefillData: widget.prefillData,
                onPrefillConsumed: widget.onPrefillConsumed,
                onSubmitted: widget.onSubmitted,
                queryService: widget.queryService,
                configs: widget.configs,
                onImageUploaded: widget.onImageUploaded,
                onSupplierSynced: widget.onSupplierSynced,
              ),
              _BookingForm(
                key: ValueKey(_bookingResetTick),
                service: widget.restockService,
                prefillData: widget.prefillData,
                onPrefillConsumed: widget.onPrefillConsumed,
                onSubmitted: () {
                  setState(() => _bookingResetTick++);
                  widget.onSubmitted?.call();
                },
              ),
              _OrderList(service: widget.restockService),
            ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 日常补货表单
class _ReplenishForm extends StatefulWidget {
  final RestockService service;
  final RestockPrefillData? prefillData;
  final VoidCallback? onPrefillConsumed;
  final VoidCallback? onSubmitted;
  final QueryService? queryService;
  final List<StoreConfig>? configs;
  final void Function(String barcode, String imageUrl)? onImageUploaded;
  final void Function(String barcode, String supplier)? onSupplierSynced;
  const _ReplenishForm({
    required this.service,
    this.prefillData,
    this.onPrefillConsumed,
    this.onSubmitted,
    this.queryService,
    this.configs,
    this.onImageUploaded,
    this.onSupplierSynced,
  });

  @override
  State<_ReplenishForm> createState() => _ReplenishFormState();
}

class _ReplenishFormState extends State<_ReplenishForm>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  // 本次查询/补货的当前门店（照片以它为源店上传再同步其他门店）
  StoreConfig? _activeStore;
  final _formKey = GlobalKey<FormState>();
  String? _selectedShop;
  /// 预填时的原始供货商（用于检测补货时是否被修改）
  String? _originalSupplier;
  final _shopCtrl = TextEditingController();
  final _barcodeCtrl = TextEditingController();
  final _qtyCtrl = TextEditingController(text: '36');
  final _descCtrl = TextEditingController();
  final _qtyFocus = FocusNode();
  final _descFocus = FocusNode();
  final _barcodeFocus = FocusNode();
  /// 条码框默认数字键盘；点小键盘图标可切成字母/中文键盘
  bool _barcodeLetters = false;
  File? _imageFile;
  /// 预填照片正在下载/压缩，用于显示「照片加载中…」
  bool _imageLoading = false;
  bool _submitting = false;
  /// 用户是否在补货界面手动上传/拍照了新图片（需要同步到银豹，覆盖旧图）
  bool _imageFromUser = false;
  /// 当前表单条码对应的商品唯一ID（多条匹配时按ID精准同步，避免改错商品）
  String? _productUid;

  // 条码查询结果
  double? _buyPrice;
  double? _sellPrice;
  String? _productName;
  bool _lookingUp = false;
  Timer? _lookupTimer;
  /// 当前进价是属于哪个条码的（换了条码后不能用旧价写库存进价说明）
  String? _priceBarcode;

  @override
  void initState() {
    super.initState();
    // 「顾客预订」带过来的预填不在这里用（那边自己会填）
    if (widget.prefillData != null && !widget.prefillData!.booking) {
      _applyPrefill(widget.prefillData!);
    }
  }

  void _applyPrefill(RestockPrefillData data) {
    setState(() {
      _selectedShop = data.supplier.isNotEmpty ? data.supplier : null;
      _originalSupplier = data.supplier.isNotEmpty ? data.supplier : null;
      _buyPrice = data.buyPrice;
      _sellPrice = data.sellPrice;
      _productName = data.productName.isNotEmpty ? data.productName.replaceAll('&', '') : null;
      _productUid = data.uid;
    });
    _shopCtrl.text = data.supplier;
    _barcodeCtrl.text = data.barcode;
    _priceBarcode = data.barcode.trim();
    // 换商品：描述直接覆盖成新商品名
    _descCtrl.text = data.productName;
    // 页面常驻后必须清掉上一件商品的照片，否则会把上一张发给后台
    _imageFile = null;
    _imageFromUser = false;
    final localBytes = data.imageBytes;
    if (localBytes != null && localBytes.isNotEmpty) {
      // 这张照片已经在后台队列里同步银豹了，不能当成「用户新拍的照片」再排一次队
      _imageFromUser = false;
      // 等切页动画走完再处理图片，避免大图解码卡住动画
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (mounted) {
          setState(() => _imageLoading = true);
          unawaited(_useLocalPrefillImage(localBytes, data.imageUrl)
              .whenComplete(() {
            if (mounted) setState(() => _imageLoading = false);
          }));
        }
      });
    } else if (data.imageUrl != null && data.imageUrl!.isNotEmpty) {
      // 查询结果有图片时自动下载填入图片框（保留重新上传）
      // 预填图片来自银豹，标记为非手动上传（除非用户之后重新上传）
      _imageFromUser = false;
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!mounted) return;
        setState(() => _imageLoading = true);
        _downloadPrefillImage(data.imageUrl!).whenComplete(() {
          if (mounted) setState(() => _imageLoading = false);
        });
      });
    }
  }

  void _toggleBarcodeKeyboard() {
    HapticFeedback.mediumImpact();
    setState(() => _barcodeLetters = !_barcodeLetters);
    // 已经聚焦时系统不会换键盘：先收起来，下一帧再聚焦
    _barcodeFocus.unfocus();
    Future<void>.delayed(const Duration(milliseconds: 80), () {
      if (mounted) _barcodeFocus.requestFocus();
    });
  }

  /// 直接用队列里那张刚提交的照片填进图片框。
  /// 不重新下载银豹上的旧图，也不重复入队（银豹那边队列已经在传了）。
  Future<void> _useLocalPrefillImage(
      List<int> bytes, String? fallbackUrl) async {
    final prep = await _prepareImage(bytes, '刚提交的照片');
    final blank = prep.blank;
    if (blank != null) {
      // 本地这张不能用就退回银豹上的图（有的话）
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        _downloadPrefillImage(fallbackUrl);
      } else if (mounted) {
        _showMsg('刚提交的照片不可用，请重新拍照');
      }
      return;
    }
    final normalized = prep.bytes;
    final use = normalized ?? bytes;
    try {
      final out = File(
          '${Directory.systemTemp.path}/prefill_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(use, flush: true);
      if (!mounted) return;
      setState(() => _imageFile = out);
    } catch (e) {
      if (mounted) _showMsg('照片写入失败：$e');
    }
  }

  /// 优先使用查询时预下载的缓存图片，未命中再现场下载。
  ///
  /// 拿到后立刻处理两件事：
  /// 1）空白图/损坏图/占位图 → 不当照片用，给可复制提示，让用户手动拍一张；
  /// 2）统一转成「标准 JPEG 小图」（和拍照裁剪出来的一致）。
  ///    银豹 CDN 上的原图常常是几 MB 的原始大图，直接提交给补货服务器
  ///    容易被截断/存成空白图片 —— 这就是「自动获取的照片是空白」的原因。
  Future<void> _downloadPrefillImage(String url) async {
    final path = await ProductImageCache.ensureDownloaded(url);
    if (!mounted || path == null) return;
    List<int>? raw;
    try {
      raw = await File(path).readAsBytes();
    } catch (_) {
      raw = null;
    }
    if (!mounted || raw == null || raw.isEmpty) return;

    final prep = await _prepareImage(raw, '自动获取的照片');
    final blank = prep.blank;
    if (blank != null) {
      _showCopyableError('自动获取的照片不可用', '$blank\n\n来源：$url');
      return;
    }
    final normalized = prep.bytes;
    final normErr = prep.error;
    if (normalized == null) {
      _showCopyableError(
          '自动获取的照片不可用', '${normErr ?? '无法解析这张照片'}\n\n来源：$url');
      return;
    }
    try {
      final out = File(
          '${Directory.systemTemp.path}/prefill_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(normalized, flush: true);
      if (!mounted) return;
      setState(() => _imageFile = out);
    } catch (_) {
      // 写临时文件失败就退回原始缓存文件
      if (mounted) setState(() => _imageFile = File(path));
    }
  }

  @override
  void dispose() {
    _lookupTimer?.cancel();
    _shopCtrl.dispose();
    _barcodeCtrl.dispose();
    _qtyCtrl.dispose();
    _descCtrl.dispose();
    _qtyFocus.dispose();
    _descFocus.dispose();
    _barcodeFocus.dispose();
    super.dispose();
  }

  /// 条码输入后延迟查询进价/售价
  void _onBarcodeChanged(String value) {
    _lookupTimer?.cancel();
    if (value.length < 6) {
      setState(() {
        _buyPrice = null;
        _sellPrice = null;
        _productName = null;
        _priceBarcode = null;
      });
      return;
    }
    _lookupTimer = Timer(const Duration(milliseconds: 500), () => _lookupBarcode(value));
  }

  Future<void> _lookupBarcode(String barcode) async {
    if (widget.queryService == null || widget.configs == null) return;
    // 用任意勾选的有效门店配置查询（总账号模式优先使用带门店ID的门店）
    StoreConfig? storeConfig;
    for (final c in widget.configs!) {
      if (c.enabled && (c.storeId.isNotEmpty || c.isValid)) {
        storeConfig = c;
        break;
      }
    }
    if (storeConfig == null) return;
    _activeStore = storeConfig;

    setState(() => _lookingUp = true);
    try {
      final result = await widget.queryService!.queryByBarcode(storeConfig, barcode);
      if (!mounted) return;
      if (result.ok && result.data != null) {
        final data = result.data!;
        setState(() {
          _buyPrice = data.buyPrice;
          _sellPrice = data.sellPrice;
          _productName = data.name.isNotEmpty ? data.name.replaceAll('&', '') : null;
          _productUid = data.uid?.toString();
          _priceBarcode = barcode.trim();
          _lookingUp = false;
        });
        // 自动填充备注为商品名称
        if (_productName != null && _descCtrl.text.isEmpty) {
          _descCtrl.text = _productName!;
        }
      } else {
        setState(() {
          _buyPrice = null;
          _sellPrice = null;
          _productName = null;
          _priceBarcode = null;
          _lookingUp = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _lookingUp = false);
    }
  }

  @override
  void didUpdateWidget(covariant _ReplenishForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.prefillData != null &&
        !widget.prefillData!.booking &&
        widget.prefillData != oldWidget.prefillData) {
      _applyPrefill(widget.prefillData!);
      widget.onPrefillConsumed?.call();
    }
  }

  Future<void> _pickImage() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text('拍照'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('从相册选择'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );

    if (source == null) return;

    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(source: source, maxWidth: 1200, maxHeight: 1200);
      if (picked == null || !mounted) return;

      // 进入裁剪页面
      final croppedPath = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => CropPage(imagePath: picked.path)),
      );
      if (!mounted) return;
      if (croppedPath != null) {
        setState(() => _imageFile = File(croppedPath));
        // 用户手动上传的新图片 → 提交补货后同步到银豹（覆盖旧图）
        _imageFromUser = true;
      }
      // 裁剪页面返回后延后收键盘，等路由动画完成
      WidgetsBinding.instance.addPostFrameCallback((_) {
        FocusManager.instance.primaryFocus?.unfocus();
      });
    } catch (e) {
      if (mounted) _showMsg('获取图片失败：$e');
    }
  }

  /// 记录「这个条码上次补货时间」到服务器公共文件。
  /// 失败不阻断补货：只提示一句，完整原因写进操作记录（可复制）。
  Future<void> _recordRestockTime(String barcode, String store) async {
    final err = await RestockLogService.instance.record(
      widget.service.serverUrl,
      barcode,
      store: store,
      operator: widget.service.operatorName.trim(),
    );
    if (err == null) return;
    if (mounted) _showMsg('补货时间记录未更新（补货已提交）');
    unawaited(OperationLogService.add(
      store: store,
      action: '补货时间记录未写入',
      barcode: barcode,
      detail: '补货已提交，但服务器上的「补货时间记录」没写进去（不影响补货本身）',
      errorDetail: err,
    ));
  }

  /// 提交给服务器的「库存进价说明」，用逗号连成一行：
  /// 进价：13.5，新店库存：12，老店库存：1
  Future<String> _buildStockPriceNote() async {
    final lines = <String>[];
    final code = _barcodeCtrl.text.trim();
    // 进价/库存都必须对应当前条码：换了条码后不能用上一件商品的旧数据
    final price = _buyPrice;
    if (price != null && _priceBarcode == code) {
      lines.add('进价：${_fmtQty(price)}');
    }
    // 查询页带过来的各店库存优先（就是用户看到的那份），
    // 手动进补货页没带库存时，提交前重新查一次
    final prefill = widget.prefillData;
    var stocks = (prefill != null && prefill.barcode.trim() == code)
        ? prefill.storeStocks
        : const <String, String>{};
    if (stocks.isEmpty) stocks = await _queryStoreStocks();
    stocks.forEach((name, qty) {
      final v = qty.trim();
      if (v.isEmpty || v == '—') return;
      lines.add('${name}库存：$v');
    });
    return lines.join('，');
  }

  /// 手动进补货页时：提交前查一次所有勾选门店的库存
  Future<Map<String, String>> _queryStoreStocks() async {
    final qs = widget.queryService;
    final configs = widget.configs;
    final code = _barcodeCtrl.text.trim();
    if (qs == null || configs == null || code.isEmpty) return const {};
    try {
      final enabled = configs.where((c) => c.enabled).toList();
      if (enabled.isEmpty) return const {};
      // 最多等 8 秒：断网/掉登录时不能把补货提交卡死（拿不到就不写库存行）
      final result = await qs
          .queryAllStores(enabled, code)
          .timeout(const Duration(seconds: 8));
      final out = <String, String>{};
      // 按 store1/store2… 排，跟首页门店顺序一致（并发完成顺序不能直接用）
      final entries = result.stores.entries.toList()
        ..sort((a, b) => _storeKeyOrder(a.key).compareTo(_storeKeyOrder(b.key)));
      for (final e in entries) {
        final st = e.value.data?.stock;
        if (st != null) out[e.value.storeName] = _fmtQty(st);
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  /// 数字显示：去掉多余的小数（13.50→13.5，12.00→12）
  String _fmtQty(double v) {
    var s = v.toStringAsFixed(2);
    if (s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '');
      s = s.replaceFirst(RegExp(r'\.$'), '');
    }
    return s;
  }

  /// store1/store2… 的门店顺序（并发查询完成顺序 ≠ 首页门店顺序）
  int _storeKeyOrder(String key) {
    final m = RegExp(r'\d+').firstMatch(key);
    return m == null ? 9999 : int.tryParse(m.group(0)!) ?? 9999;
  }

  Future<void> _submit() async {
    HapticFeedback.mediumImpact();
    if (!_formKey.currentState!.validate()) return;
    if (_selectedShop == null || _selectedShop!.isEmpty) {
      _showMsg('请填写供货商');
      return;
    }
    if (_imageFile == null) {
      _showMsg('请拍照上传照片');
      return;
    }
    // 检查操作员姓名
    if (widget.service.operatorName.isEmpty) {
      await _askOperatorName();
    }

    setState(() => _submitting = true);
    try {
      final imageBytes = await _imageFile!.readAsBytes();
      final stockNote = await _buildStockPriceNote();
      final res = await widget.service.submitReplenish(
        shopName: _selectedShop!,
        barcode: _barcodeCtrl.text,
        quantity: _qtyCtrl.text.trim(),
        desc: _descCtrl.text,
        stockPriceNote: stockNote,
        imageBytes: imageBytes,
        imageName: 'IMG_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      final ok = res.ok;

      if (mounted) {
        // 银豹同步（不阻断补货流程）：供货商即时同步；新照片改走后台队列
        // 补货服务器断线不影响银豹，无论提交成败都执行
        final syncMsgs = <String>[];
        final originalSupplier = _originalSupplier?.trim() ?? '';
        final currentSupplier = _selectedShop?.trim() ?? '';
        final supplierChanged = originalSupplier.isNotEmpty &&
            currentSupplier.isNotEmpty &&
            currentSupplier != originalSupplier;
        final imageChanged = _imageFromUser && _imageFile != null;
        String? supplierErr;
        if (supplierChanged) {
          supplierErr = await _syncSupplierToPospal(currentSupplier);
          syncMsgs.add((supplierErr == null || supplierErr.isEmpty)
              ? '供货商已同步'
              : '供货商同步失败：$supplierErr');
        }
        if (imageChanged) {
          try {
            final imgBytes = await _imageFile!.readAsBytes();
            final stores =
                PhotoQueueService.photoTargetStores(widget.configs ?? []);
            await PhotoQueueService.instance.enqueue(
              type: PhotoJobType.restock,
              barcode: _barcodeCtrl.text,
              productName: _productName ?? '',
              productUid: _productUid,
              sourceStore: _activeStore,
              imageBytes: imgBytes,
              opName: widget.service.operatorName.trim(),
              writeDesc: true,
              stores: stores,
            );
            syncMsgs.add('照片已加入队列，自动同步${stores.length}个门店');
          } on PhotoBlankException catch (e) {
            // 照片本身是空白的（镜头被挡/选到空图）：不提交，银豹里的原有照片保持不动
            syncMsgs.add('照片未同步（照片是空白的）');
            _showCopyableError('照片是空白的，已停止同步', e.detail);
          } catch (e) {
            syncMsgs.add('照片入队失败：$e');
          }
        }
        if (ok) {
          final resultMsg = syncMsgs.isEmpty
              ? '提交成功！'
              : '提交成功，${syncMsgs.join('，')}';
          _showMsg(resultMsg);
          OperationLogService.add(
            store: _selectedShop!,
            action: '补货',
            barcode: _barcodeCtrl.text,
            detail: '数量: ${_qtyCtrl.text.trim()}',
            errorDetail: res.detail.isEmpty ? null : res.detail,
          );
          // 服务器受理了，但照片有问题（例如拿到的不是标准 JPEG）：给出可复制的取证
          if (res.detail.isNotEmpty) {
            _showCopyableError('照片可能无法显示（补货已受理）', res.detail);
          }
          final submittedBarcode = _barcodeCtrl.text;
          _resetForm();
          widget.onSubmitted?.call();
          if (supplierChanged &&
              (supplierErr == null || supplierErr.isEmpty)) {
            widget.onSupplierSynced?.call(submittedBarcode, currentSupplier);
          }
          // 把这个条码的补货时间写进服务器公共记录（所有手机共享，
          // 搜索到该商品时补货按钮会显示这个日期）。写失败不影响补货本身。
          unawaited(_recordRestockTime(submittedBarcode, currentSupplier));
          // 供货商操作记录描述（失败不阻断）；照片操作记录由后台队列写入
          final opName = widget.service.operatorName.trim();
          if (opName.isNotEmpty &&
              supplierChanged &&
              (supplierErr == null || supplierErr.isEmpty)) {
            for (final store in (widget.configs ?? [])
                .where((c) =>
                    c.enabled && (c.storeId.isNotEmpty || c.isValid))) {
              await widget.queryService?.updateProductOperationNote(
                store,
                submittedBarcode,
                opName,
                '更新供货商$currentSupplier（原供货商$originalSupplier）',
                productUid: _productUid,
                matchLabel: '更新供货商',
              );
            }
          }
        } else {
          final saved = await _saveReplenishOffline(imageBytes, stockNote);
          final head = res.shortReason.isNotEmpty
              ? res.shortReason
              : (res.networkFailure ? '连不上补货服务器' : '补货服务器返回错误');
          final baseMsg = res.networkFailure
              ? (saved ? '$head，已保存到本地，服务器恢复后自动提交' : '$head，本地保存也失败')
              : '$head，提交失败';
          if (syncMsgs.isNotEmpty) {
            _showMsg('$baseMsg，${syncMsgs.join('，')}');
          } else {
            _showMsg(baseMsg);
          }
          // 完整取证：弹可复制窗口，并写进操作记录（之后还能从记录里点开复制）
          unawaited(OperationLogService.add(
            store: _selectedShop ?? '',
            action: '补货',
            barcode: _barcodeCtrl.text,
            detail: '数量: ${_qtyCtrl.text.trim()}（提交补货服务器失败）',
            errorDetail: res.detail,
          ));
          // 已经存进离线队列的（服务器/隧道没起来那种）不再弹窗 —— 每次点都弹一下太吵，
          // 而且它并不算"白提交"：完整取证已经写进操作记录，点开就能复制。
          // 真失败（连离线都存不下 / 服务器自己报错）才弹。
          if (!saved) {
            _showCopyableError(
                res.networkFailure ? '连不上补货服务器' : '补货服务器提交失败', res.detail);
          }
          if (saved) {
            // 数据已保存到本地，等同提交成功处理：清空表单、返回首页（照片已入后台队列）
            final submittedBarcode = _barcodeCtrl.text;
            _resetForm();
            widget.onSubmitted?.call();
            if (supplierChanged &&
                (supplierErr == null || supplierErr.isEmpty)) {
              widget.onSupplierSynced?.call(submittedBarcode, currentSupplier);
            }
          }
        }
      }
    } catch (e) {
      if (mounted) _showMsg('提交出错：$e');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  /// 补货提交失败时保存到离线队列（内容相同的不重复保存）
  Future<bool> _saveReplenishOffline(List<int> imageBytes,
      [String stockPriceNote = '']) async {
    try {
      final items = await OfflineQueueService.instance.getItems();
      final barcode = _barcodeCtrl.text;
      final quantity = _qtyCtrl.text.trim();
      final desc = _descCtrl.text;
      for (final item in items) {
        if (item.type == 'replenish' &&
            item.shopName == _selectedShop &&
            item.barcode == barcode &&
            item.quantity == quantity &&
            item.desc == desc) {
          return true; // 已有相同待提交记录，避免重复保存
        }
      }
      return await OfflineQueueService.instance.addItem(
        OfflineQueueItem(
          id: 'q${DateTime.now().millisecondsSinceEpoch}',
          type: 'replenish',
          shopName: _selectedShop!,
          barcode: barcode,
          quantity: quantity,
          desc: desc,
          stockPriceNote: stockPriceNote,
          imageBase64: base64Encode(imageBytes),
          imageName: 'IMG_${DateTime.now().millisecondsSinceEpoch}.jpg',
          createdAt: DateTime.now().toIso8601String(),
        ),
      );
    } catch (_) {
      return false;
    }
  }

  /// 总部模式：用官方「同步商品到门店」一次把供货商推给全部门店（含未勾选门店）。
  /// 返回 handled=false 表示当前不是总部模式、或同步不可用，由逐店方式兜底。
  Future<({bool handled, String? error})> _syncSupplierToAllStores(
      String newSupplierName) async {
    await ModeService.instance.ensureLoaded();
    if (!ModeService.instance.isHqMode) return (handled: false, error: null);
    final queryService = widget.queryService;
    final all =
        (widget.configs ?? []).where((c) => c.storeId.isNotEmpty).toList();
    if (queryService == null || all.length < 2) {
      return (handled: false, error: null);
    }
    var source = all.first;
    for (final c in all) {
      if (c.enabled) {
        source = c;
        break;
      }
    }
    final targets = all.where((c) => c.storeKey != source.storeKey).toList();
    final original = _originalSupplier?.trim() ?? '';
    final note = original.isEmpty
        ? '更新供货商$newSupplierName'
        : '更新供货商$newSupplierName（原供货商$original）';
    try {
      final (globalErr, results) =
          await queryService.syncProductSupplierToStores(
        source: source,
        targets: targets,
        barcode: _barcodeCtrl.text,
        newSupplierName: newSupplierName,
        productUid: _productUid,
        noteOperatorName: widget.service.operatorName.trim(),
        noteActionLabel: note,
        noteMatchLabel: '更新供货商',
      );
      if (globalErr != null) return (handled: false, error: null);
      final errors = <String>[
        for (final r in results)
          if (r.$2 != null) '${r.$1.name}：${r.$2}',
      ];
      if (errors.isNotEmpty) return (handled: false, error: null);
      return (handled: true, error: null);
    } catch (_) {
      return (handled: false, error: null);
    }
  }

  /// 把补货界面修改后的供货商同步到银豹
  /// 总部模式一次同步全部门店；门店模式只同步勾选门店
  /// 返回 null 表示全部同步成功，否则返回错误信息（补货不受影响）
  Future<String?> _syncSupplierToPospal(String newSupplierName) async {
    final queryService = widget.queryService;
    if (queryService == null || widget.configs == null) {
      return '未配置门店，无法同步';
    }
    // 总部模式：供货商一次同步到全部门店
    final hq = await _syncSupplierToAllStores(newSupplierName);
    if (hq.handled) return hq.error;
    // 门店模式（或总部同步不可用时兜底）只同步到勾选（enabled）门店
    final configs = widget.configs!
        .where((c) => c.enabled && (c.storeId.isNotEmpty || c.isValid))
        .toList();
    if (configs.isEmpty) return '没有勾选的有效门店，无法同步';
    final errors = <String>[];
    var syncedCount = 0;
    for (final store in configs) {
      try {
        final err = await queryService.updateProductSupplier(
          store,
          _barcodeCtrl.text,
          newSupplierName,
          productUid: _productUid,
        );
        if (err == null) {
          syncedCount++;
        } else if (err != '未登录') {
          errors.add('${store.name}：$err');
        }
      } catch (e) {
        errors.add('${store.name}：$e');
      }
    }
    if (errors.isEmpty) {
      if (syncedCount == 0) return '没有已登录的门店，无法同步';
      return null;
    }
    return errors.join('；');
  }

  Future<void> _askOperatorName() async {
    final ctrl = TextEditingController();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('操作员姓名'),
        content: TextField(controller: ctrl, decoration: const InputDecoration(hintText: '请输入操作员姓名', border: OutlineInputBorder())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('确认')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (name.isNotEmpty) {
      await widget.service.updateOperatorName(name);
    }
  }

  void _resetForm() {
    _shopCtrl.clear();
    _barcodeCtrl.clear();
    _qtyCtrl.text = '36';
    _descCtrl.clear();
    setState(() {
      _imageFile = null;
      _selectedShop = null;
      _imageFromUser = false;
    });
  }

  /// 报错一律用「可选中文本 + 一键复制」的弹窗，方便复制发出来（不要一闪而过的提示）
  void _showCopyableError(String title, String detail) {
    if (!mounted) return;
    unawaited(showCopyableError(context, title, detail));
  }

  void _showMsg(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 供货商
            const Text('供货商 *',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            _buildShopDropdown(),
            const SizedBox(height: 12),
            // 条码
            const Text('商品条码',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextFormField(
                    controller: _barcodeCtrl,
                    focusNode: _barcodeFocus,
                    decoration: _inputDecoration(hint: '手动输入或扫码').copyWith(
                      suffixIcon: IconButton(
                        onPressed: _toggleBarcodeKeyboard,
                        tooltip: _barcodeLetters ? '切换数字键盘' : '切换字母键盘',
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints:
                            const BoxConstraints(minWidth: 36, minHeight: 36),
                        icon: Icon(
                          _barcodeLetters ? Icons.dialpad : Icons.keyboard_alt_outlined,
                          size: 20,
                        ),
                      ),
                    ),
                    // 默认数字键盘；切换后走普通英文键盘（邮箱变体，不走安全键盘、能粘贴）
                    keyboardType: _barcodeLetters
                        ? TextInputType.emailAddress
                        : AppConstants.numberKeyboard(),
                    enableSuggestions: false,
                    autocorrect: false,
                    onChanged: _onBarcodeChanged,
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 70,
                  height: 42,
                  child: ElevatedButton(
                    onPressed: () {
                      // 扫码功能 - 使用 mobile_scanner
                      _scanBarcode();
                    },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.grey,
                      foregroundColor: Colors.white,
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: BarcodeIcon(size: 18, color: Colors.white),
                  ),
                ),
              ],
            ),
            // 进价/售价显示
            if (_lookingUp)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Row(children: [
                  SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: 8),
                  Text('查询中…', style: TextStyle(fontSize: 12, color: AppConstants.textSecondary)),
                ]),
              )
            else if (_buyPrice != null || _sellPrice != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(children: [
                  if (_sellPrice != null) ...[
                    const Icon(Icons.monetization_on, size: 16, color: Colors.red),
                    const SizedBox(width: 4),
                    Text('售价 R${_sellPrice!.toStringAsFixed(2)}',
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.red)),
                  ],
                  if (_sellPrice != null && _buyPrice != null) const SizedBox(width: 16),
                  if (_buyPrice != null) ...[
                    const Icon(Icons.shopping_cart, size: 14, color: Color(0xFF8B4513)),
                    const SizedBox(width: 4),
                    Text('进价 R${_buyPrice!.toStringAsFixed(2)}',
                        style: const TextStyle(fontSize: 13, color: Color(0xFF8B4513))),
                  ],
                ]),
              ),
            const SizedBox(height: 12),
            // 数量和备注
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('数量 *',
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: AppConstants.textSecondary)),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _qtyCtrl,
                        focusNode: _qtyFocus,
                        decoration: _inputDecoration(),
                        // 默认数字键盘，但要能切字母/中文
                        keyboardType: AppConstants.numberKeyboard(),
                        onTap: () {
                          // 先收起当前键盘，再弹出输入键盘
                          FocusScope.of(context).unfocus();
                          Future.delayed(const Duration(milliseconds: 50), () {
                            if (mounted) _qtyFocus.requestFocus();
                          });
                          _qtyCtrl.selection = TextSelection(
                            baseOffset: 0, extentOffset: _qtyCtrl.text.length,
                          );
                        },
                        validator: (v) {
                          if (v == null || v.trim().isEmpty) return '必填';
                          return null;
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('备注',
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: AppConstants.textSecondary)),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _descCtrl,
                        focusNode: _descFocus,
                        decoration: _inputDecoration(hint: '颜色、货号等'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // 照片上传
            const Text('照片上传 *',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                FocusManager.instance.primaryFocus?.unfocus();
                _pickImage();
              },
              child: Container(
                height: 180,
                decoration: BoxDecoration(
                  border: Border.all(
                    color: _imageFile != null
                        ? AppConstants.primaryColor
                        : Colors.grey.shade300,
                    width: 2,
                    style: _imageFile != null ? BorderStyle.solid : BorderStyle.solid,
                  ),
                  borderRadius: BorderRadius.circular(10),
                  color: AppConstants.bgColor,
                ),
                child: _imageFile != null
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.file(
                          _imageFile!,
                          fit: BoxFit.contain,
                          width: double.infinity,
                          cacheWidth: 900,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.low,
                        ),
                      )
                    : _imageLoading
                        ? const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                SizedBox(
                                    width: 22,
                                    height: 22,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2)),
                                SizedBox(height: 8),
                                Text('照片加载中…',
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: AppConstants.textSecondary)),
                              ],
                            ),
                          )
                        : const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.camera_alt,
                                size: 40, color: AppConstants.textSecondary),
                            SizedBox(height: 8),
                            Text(
                              '点击拍照 / 选图 (必传)',
                              style: TextStyle(
                                  fontSize: 13, color: AppConstants.textSecondary),
                            ),
                          ],
                        ),
                      ),
            ),
            ),
            const SizedBox(height: 16),
            // 提交按钮
            SizedBox(
              width: double.infinity,
              height: 46,
              child: ElevatedButton(
                onPressed: _submitting ? null : _submit,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(23),
                  ),
                  elevation: 0,
                ),
                child: _submitting
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('提交补货',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _scanBarcode() {
    HapticFeedback.mediumImpact();
    // 使用 Navigator 打开扫码页面，返回条码结果
    Navigator.of(context)
        .push(MaterialPageRoute(
      builder: (_) => const _ScanPage(),
    ))
        .then((result) {
      if (result != null && result is String) {
        _barcodeCtrl.text = result;
      }
    });
  }

  /// 供货商选择弹窗（和查询页一样）：最上面是「最近选择」，下面是可搜索列表
  Future<String?> _pickSupplier(List<String> options) async {
    var recents = const <String>[];
    try {
      final saved = await ConfigService.loadRecentSuppliers();
      recents = saved.where(options.contains).toList();
    } catch (_) {}
    if (!mounted) return null;
    var selected = _selectedShop ?? '';
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        var keyword = '';
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            // 名字可能很长：最近选择的按钮最多占半行，超出省略（长按看全称）
            final chipMaxW = (MediaQuery.of(ctx).size.width - 32) / 2 - 6;
            final filtered = keyword.trim().isEmpty
                ? options
                : options.where((o) => o.contains(keyword.trim())).toList();
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  left: 16,
                  right: 16,
                  top: 16,
                  bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('选择供货商',
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                    if (recents.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: const [
                          Icon(Icons.history,
                              size: 14, color: AppConstants.textSecondary),
                          SizedBox(width: 4),
                          Text('最近选择',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: AppConstants.textSecondary)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: recents
                            .map((r) => Tooltip(
                                  message: r,
                                  child: GestureDetector(
                                    onTap: () =>
                                        setSheetState(() => selected = r),
                                    child: ConstrainedBox(
                                      constraints:
                                          BoxConstraints(maxWidth: chipMaxW),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 6),
                                        decoration: BoxDecoration(
                                          color: r == selected
                                              ? const Color(0xFF28a745)
                                                  .withValues(alpha: 0.12)
                                              : AppConstants.bgColor,
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          border: Border.all(
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.dividerColor,
                                          ),
                                        ),
                                        child: Text(
                                          r,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ))
                            .toList(),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      decoration: const InputDecoration(
                        hintText: '搜索供货商',
                        prefixIcon: Icon(Icons.search),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (v) => setSheetState(() => keyword = v),
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView(
                        shrinkWrap: true,
                        children: filtered.isEmpty
                            ? const [
                                Padding(
                                  padding: EdgeInsets.all(16),
                                  child: Text('无匹配供货商',
                                      style: TextStyle(
                                          color: AppConstants.textSecondary)),
                                ),
                              ]
                            : filtered
                                .map((o) => ListTile(
                                      dense: true,
                                      leading: Icon(
                                        o == selected
                                            ? Icons.radio_button_checked
                                            : Icons.radio_button_off,
                                        color: o == selected
                                            ? const Color(0xFF28a745)
                                            : AppConstants.textSecondary,
                                      ),
                                      title: Text(o,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      selected: o == selected,
                                      onTap: () =>
                                          setSheetState(() => selected = o),
                                    ))
                                .toList(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                          foregroundColor: Colors.white,
                        ),
                        onPressed: selected.isEmpty
                            ? null
                            : () => Navigator.pop(ctx, selected),
                        child: const Text('确定'),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
  Widget _buildShopDropdown() {
    final configSuppliers = widget.service.suppliers;
    // 合并配置列表 + 当前选中值（支持从查询结果预填的供货商）
    final options = <String>[...configSuppliers];
    if (_selectedShop != null &&
        _selectedShop!.isNotEmpty &&
        !options.contains(_selectedShop)) {
      options.insert(0, _selectedShop!);
    }

    return FormField<String>(
      initialValue: _selectedShop,
      validator: (v) {
        if (v == null || v.trim().isEmpty) return '请选择供货商';
        return null;
      },
      builder: (field) {
        final text = _selectedShop ?? '';
        return InkWell(
          onTap: () async {
            final picked = await _pickSupplier(options);
            if (picked == null || picked.isEmpty) return;
            // 记一笔最近选择（最多留 5 个），下次直接点
            unawaited(ConfigService.addRecentSupplier(picked));
            setState(() {
              _selectedShop = picked;
              _shopCtrl.text = picked;
            });
            field.didChange(picked);
          },
          child: InputDecorator(
            decoration:
                _inputDecoration().copyWith(errorText: field.errorText),
            isEmpty: text.isEmpty,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    text.isEmpty ? '-- 请选择供货商 --' : text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      color: text.isEmpty
                          ? AppConstants.textSecondary
                          : AppConstants.textPrimary,
                    ),
                  ),
                ),
                const Icon(Icons.arrow_drop_down,
                    color: AppConstants.textSecondary),
              ],
            ),
          ),
        );
      },
    );
  }

  InputDecoration _inputDecoration({String hint = ''}) {
    return InputDecoration(
      hintText: hint,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Colors.grey),
      ),
    );
  }
}

/// 顾客预定表单
class _BookingForm extends StatefulWidget {
  final RestockService service;
  final RestockPrefillData? prefillData;
  final VoidCallback? onPrefillConsumed;
  final VoidCallback? onSubmitted;
  const _BookingForm({
    super.key,
    required this.service,
    this.prefillData,
    this.onPrefillConsumed,
    this.onSubmitted,
  });

  @override
  State<_BookingForm> createState() => _BookingFormState();
}

class _BookingFormState extends State<_BookingForm>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  final _formKey = GlobalKey<FormState>();
  String? _selectedShop;
  final _shopCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _barcodeCtrl = TextEditingController();
  final _qtyCtrl = TextEditingController(text: '1');
  final _descCtrl = TextEditingController();
  /// 从查询页点「顾客预订」进来时，电话框自动拿焦点（手机号键盘直接弹出来）
  final _phoneFocus = FocusNode();
  File? _imageFile;
  /// 预填照片正在下载/压缩，用于显示「照片加载中…」
  bool _imageLoading = false;
  bool _submitting = false;

  @override
  void dispose() {
    _shopCtrl.dispose();
    _phoneCtrl.dispose();
    _barcodeCtrl.dispose();
    _qtyCtrl.dispose();
    _descCtrl.dispose();
    _phoneFocus.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // 从查询页点「顾客预订」直接进来：预填已经在身上了，这里补一次
    final data = widget.prefillData;
    if (data != null && data.booking) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _applyPrefill(data);
        widget.onPrefillConsumed?.call();
      });
    }
  }

  @override
  void didUpdateWidget(covariant _BookingForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.prefillData != null &&
        widget.prefillData!.booking &&
        widget.prefillData != oldWidget.prefillData) {
      _applyPrefill(widget.prefillData!);
      widget.onPrefillConsumed?.call();
    }
  }

  /// 把查询页带过来的商品信息填进表单：
  /// 供货商 / 条码 / 规格说明（商品名 + 规格）/ 图片，最后把光标放到「顾客电话」上。
  void _applyPrefill(RestockPrefillData data) {
    setState(() {
      _selectedShop = data.supplier.isNotEmpty ? data.supplier : null;
    });
    _shopCtrl.text = data.supplier;
    _barcodeCtrl.text = data.barcode;
    final parts = <String>[
      if (data.productName.isNotEmpty) data.productName,
      if (data.specification.isNotEmpty && data.specification != '-')
        data.specification,
    ];
    _descCtrl.text = parts.join(' ');
    // 换商品先清掉上一张照片，避免串货
    _imageFile = null;
    final localBytes = data.imageBytes;
    if (localBytes != null && localBytes.isNotEmpty) {
      // 等切页动画走完再处理图片
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (mounted) {
          setState(() => _imageLoading = true);
          unawaited(_useLocalImage(localBytes, data.imageUrl)
              .whenComplete(() {
            if (mounted) setState(() => _imageLoading = false);
          }));
        }
      });
    } else if (data.imageUrl != null && data.imageUrl!.isNotEmpty) {
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!mounted) return;
        setState(() => _imageLoading = true);
        unawaited(_downloadImage(data.imageUrl!).whenComplete(() {
          if (mounted) setState(() => _imageLoading = false);
        }));
      });
    }
    // 电话框自动拿焦点 → 系统直接弹出手机号键盘
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _phoneFocus.requestFocus();
    });
  }

  /// 队列里刚提交、还没同步完的照片：直接用本地字节
  Future<void> _useLocalImage(List<int> bytes, String? fallbackUrl) async {
    final prep = await _prepareImage(bytes, '刚提交的照片');
    final blank = prep.blank;
    if (blank != null) {
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        await _downloadImage(fallbackUrl);
      } else if (mounted) {
        _showMsg('刚提交的照片不可用，请重新拍照');
      }
      return;
    }
    final normalized = prep.bytes;
    final use = normalized ?? bytes;
    try {
      final out = File(
          '${Directory.systemTemp.path}/prefill_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(use, flush: true);
      if (!mounted) return;
      setState(() => _imageFile = out);
    } catch (e) {
      if (mounted) _showMsg('照片写入失败：$e');
    }
  }

  /// 查询结果里的商品图：下载 → 校验/压缩 → 填进图片框
  Future<void> _downloadImage(String url) async {
    final path = await ProductImageCache.ensureDownloaded(url);
    if (!mounted || path == null) return;
    List<int>? raw;
    try {
      raw = await File(path).readAsBytes();
    } catch (_) {
      raw = null;
    }
    if (!mounted || raw == null || raw.isEmpty) return;
    final prep = await _prepareImage(raw, '自动获取的照片');
    final blank = prep.blank;
    if (blank != null) {
      _showMsg('自动获取的照片不可用，请重新拍照');
      return;
    }
    final normalized = prep.bytes;
    final use = normalized ?? raw;
    try {
      final out = File(
          '${Directory.systemTemp.path}/prefill_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(use, flush: true);
      if (!mounted) return;
      setState(() => _imageFile = out);
    } catch (_) {
      if (mounted) setState(() => _imageFile = File(path));
    }
  }

  Future<void> _pickImage() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text('拍照'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('从相册选择'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );

    if (source == null) return;

    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(source: source, maxWidth: 1200, maxHeight: 1200);
      if (picked == null || !mounted) return;

      // 进入裁剪页面
      final croppedPath = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => CropPage(imagePath: picked.path)),
      );
      if (!mounted) return;
      if (croppedPath != null) setState(() => _imageFile = File(croppedPath));
      // 裁剪页面返回后延后收键盘，等路由动画完成
      WidgetsBinding.instance.addPostFrameCallback((_) {
        FocusManager.instance.primaryFocus?.unfocus();
      });
    } catch (e) {
      if (mounted) _showMsg('获取图片失败：$e');
    }
  }

  Future<void> _submit() async {
    HapticFeedback.mediumImpact();
    if (!_formKey.currentState!.validate()) return;
    if (_phoneCtrl.text.trim().isEmpty) {
      _showMsg('请输入顾客电话');
      return;
    }
    if (_descCtrl.text.trim().isEmpty) {
      _showMsg('请输入规格说明');
      return;
    }
    if (_imageFile == null) {
      _showMsg('请拍照上传照片');
      return;
    }
    if (widget.service.operatorName.isEmpty) {
      await _askOperatorName();
    }

    setState(() => _submitting = true);
    try {
      final imageBytes = await _imageFile!.readAsBytes();
      final res = await widget.service.submitBooking(
        shopName: _selectedShop,
        phone: _phoneCtrl.text.trim(),
        barcode: _barcodeCtrl.text,
        quantity: _qtyCtrl.text.trim(),
        desc: _descCtrl.text.trim(),
        imageBytes: imageBytes,
        imageName: 'IMG_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      final ok = res.ok;

      if (mounted) {
        if (ok) {
          _showMsg('预定提交成功！');
          try {
            OperationLogService.add(
              store: _selectedShop ?? '',
              action: '预定',
              barcode: _barcodeCtrl.text,
              detail: '数量: ${_qtyCtrl.text.trim()}',
            );
          } catch (_) {
            // 日志失败不影响提交结果
          }
          _resetForm();
          widget.onSubmitted?.call();
        } else {
          final saved = await OfflineQueueService.instance.addItem(
            OfflineQueueItem(
              id: 'q${DateTime.now().millisecondsSinceEpoch}',
              type: 'booking',
              shopName: _selectedShop ?? '',
              barcode: _barcodeCtrl.text,
              quantity: _qtyCtrl.text.trim(),
              desc: _descCtrl.text.trim(),
              phone: _phoneCtrl.text.trim(),
              imageBase64: base64Encode(imageBytes),
              imageName: 'IMG_${DateTime.now().millisecondsSinceEpoch}.jpg',
              createdAt: DateTime.now().toIso8601String(),
            ),
          );
          _showMsg(saved
              ? '连不上补货服务器，已保存到本地，连接服务器后自动提交'
              : (res.shortReason.isNotEmpty
                  ? '${res.shortReason}，提交失败'
                  : '提交失败，请检查网络和服务器地址'));
          // 完整取证：弹可复制窗口，并写进操作记录
          unawaited(OperationLogService.add(
            store: _selectedShop ?? '',
            action: '预定',
            barcode: _barcodeCtrl.text,
            detail: '数量: ${_qtyCtrl.text.trim()}（提交补货服务器失败）',
            errorDetail: res.detail,
          ));
          if (!saved) {
            _showCopyableError(
                res.networkFailure ? '连不上补货服务器' : '补货服务器提交失败', res.detail);
          }
        }
      }
    } catch (e) {
      if (mounted) _showMsg('提交出错：$e');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _askOperatorName() async {
    final ctrl = TextEditingController();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('操作员姓名'),
        content: TextField(controller: ctrl, decoration: const InputDecoration(hintText: '请输入操作员姓名', border: OutlineInputBorder())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('确认')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (name.isNotEmpty) {
      await widget.service.updateOperatorName(name);
    }
  }

  void _resetForm() {
    _shopCtrl.clear();
    _phoneCtrl.clear();
    _barcodeCtrl.clear();
    _qtyCtrl.text = '1';
    _descCtrl.clear();
    setState(() {
      _imageFile = null;
      _selectedShop = null;
    });
  }

  /// 报错用「可选中文本 + 一键复制」的弹窗
  void _showCopyableError(String title, String detail) {
    if (!mounted) return;
    unawaited(showCopyableError(context, title, detail));
  }

  void _showMsg(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 供货商
            const Text('供货商',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            _buildShopDropdown(),
            const SizedBox(height: 12),
            // 顾客电话
            const Text('顾客电话 *',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            TextFormField(
              controller: _phoneCtrl,
              focusNode: _phoneFocus,
              decoration: _inputDecoration(hint: '手机号'),
              keyboardType: AppConstants.phoneKeyboard,
              validator: (v) {
                if (v == null || v.trim().isEmpty) return '必填';
                return null;
              },
            ),
            const SizedBox(height: 12),
            // 条码
            const Text('条码',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextFormField(
                    controller: _barcodeCtrl,
                    decoration: _inputDecoration(hint: '选填'),
                    keyboardType: AppConstants.numberKeyboard(),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 70,
                  height: 42,
                  child: ElevatedButton(
                    onPressed: () => _scanBarcode(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.grey,
                      foregroundColor: Colors.white,
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: BarcodeIcon(size: 18, color: Colors.white),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // 数量和规格
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('数量 *',
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: AppConstants.textSecondary)),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _qtyCtrl,
                        decoration: _inputDecoration(),
                        // 默认数字键盘，但要能切字母/中文
                        keyboardType: AppConstants.numberKeyboard(),
                        validator: (v) {
                          if (v == null || v.trim().isEmpty) return '必填';
                          return null;
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('规格说明 *',
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: AppConstants.textSecondary)),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _descCtrl,
                        decoration: _inputDecoration(hint: '颜色规格 (必填)'),
                        validator: (v) {
                          if (v == null || v.trim().isEmpty) return '必填';
                          return null;
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // 照片上传
            const Text('照片上传 *',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppConstants.textSecondary)),
            const SizedBox(height: 6),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                FocusManager.instance.primaryFocus?.unfocus();
                _pickImage();
              },
              child: Container(
                height: 180,
                decoration: BoxDecoration(
                  border: Border.all(
                    color: _imageFile != null
                        ? AppConstants.primaryColor
                        : Colors.grey.shade300,
                    width: 2,
                  ),
                  borderRadius: BorderRadius.circular(10),
                  color: AppConstants.bgColor,
                ),
                child: _imageFile != null
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.file(
                          _imageFile!,
                          fit: BoxFit.contain,
                          width: double.infinity,
                          cacheWidth: 900,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.low,
                        ),
                      )
                    : _imageLoading
                        ? const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                SizedBox(
                                    width: 22,
                                    height: 22,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2)),
                                SizedBox(height: 8),
                                Text('照片加载中…',
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: AppConstants.textSecondary)),
                              ],
                            ),
                          )
                        : const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.camera_alt,
                                size: 40, color: AppConstants.textSecondary),
                            SizedBox(height: 8),
                            Text(
                              '点击拍照 / 选图 (必传)',
                              style: TextStyle(
                                  fontSize: 13, color: AppConstants.textSecondary),
                            ),
                          ],
                        ),
                      ),
            ),
            ),
            const SizedBox(height: 16),
            // 提交按钮
            SizedBox(
              width: double.infinity,
              height: 46,
              child: ElevatedButton(
                onPressed: _submitting ? null : _submit,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF43A047),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(23),
                  ),
                  elevation: 0,
                ),
                child: _submitting
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('提交预定',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _scanBarcode() {
    HapticFeedback.mediumImpact();
    Navigator.of(context)
        .push(MaterialPageRoute(
      builder: (_) => const _ScanPage(),
    ))
        .then((result) {
      if (result != null && result is String) {
        _barcodeCtrl.text = result;
      }
    });
  }

  /// 供货商选择弹窗（和查询页一样）：最上面是「最近选择」，下面是可搜索列表
  Future<String?> _pickSupplier(List<String> options) async {
    var recents = const <String>[];
    try {
      final saved = await ConfigService.loadRecentSuppliers();
      recents = saved.where(options.contains).toList();
    } catch (_) {}
    if (!mounted) return null;
    var selected = _selectedShop ?? '';
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        var keyword = '';
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            // 名字可能很长：最近选择的按钮最多占半行，超出省略（长按看全称）
            final chipMaxW = (MediaQuery.of(ctx).size.width - 32) / 2 - 6;
            final filtered = keyword.trim().isEmpty
                ? options
                : options.where((o) => o.contains(keyword.trim())).toList();
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  left: 16,
                  right: 16,
                  top: 16,
                  bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('选择供货商',
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                    if (recents.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: const [
                          Icon(Icons.history,
                              size: 14, color: AppConstants.textSecondary),
                          SizedBox(width: 4),
                          Text('最近选择',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: AppConstants.textSecondary)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: recents
                            .map((r) => Tooltip(
                                  message: r,
                                  child: GestureDetector(
                                    onTap: () =>
                                        setSheetState(() => selected = r),
                                    child: ConstrainedBox(
                                      constraints:
                                          BoxConstraints(maxWidth: chipMaxW),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 6),
                                        decoration: BoxDecoration(
                                          color: r == selected
                                              ? const Color(0xFF28a745)
                                                  .withValues(alpha: 0.12)
                                              : AppConstants.bgColor,
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          border: Border.all(
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.dividerColor,
                                          ),
                                        ),
                                        child: Text(
                                          r,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: r == selected
                                                ? const Color(0xFF28a745)
                                                : AppConstants.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ))
                            .toList(),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      decoration: const InputDecoration(
                        hintText: '搜索供货商',
                        prefixIcon: Icon(Icons.search),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (v) => setSheetState(() => keyword = v),
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView(
                        shrinkWrap: true,
                        children: filtered.isEmpty
                            ? const [
                                Padding(
                                  padding: EdgeInsets.all(16),
                                  child: Text('无匹配供货商',
                                      style: TextStyle(
                                          color: AppConstants.textSecondary)),
                                ),
                              ]
                            : filtered
                                .map((o) => ListTile(
                                      dense: true,
                                      leading: Icon(
                                        o == selected
                                            ? Icons.radio_button_checked
                                            : Icons.radio_button_off,
                                        color: o == selected
                                            ? const Color(0xFF28a745)
                                            : AppConstants.textSecondary,
                                      ),
                                      title: Text(o,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      selected: o == selected,
                                      onTap: () =>
                                          setSheetState(() => selected = o),
                                    ))
                                .toList(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppConstants.primaryColor.withValues(alpha: 0.82),
                          foregroundColor: Colors.white,
                        ),
                        onPressed: selected.isEmpty
                            ? null
                            : () => Navigator.pop(ctx, selected),
                        child: const Text('确定'),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
  Widget _buildShopDropdown() {
    final configSuppliers = widget.service.suppliers;
    final options = <String>[...configSuppliers];
    if (_selectedShop != null &&
        _selectedShop!.isNotEmpty &&
        !options.contains(_selectedShop)) {
      options.insert(0, _selectedShop!);
    }

    return FormField<String>(
      initialValue: _selectedShop,
      builder: (field) {
        final text = _selectedShop ?? '';
        return InkWell(
          onTap: () async {
            final picked = await _pickSupplier(options);
            if (picked == null || picked.isEmpty) return;
            // 记一笔最近选择（最多留 5 个），下次直接点
            unawaited(ConfigService.addRecentSupplier(picked));
            setState(() {
              _selectedShop = picked;
              _shopCtrl.text = picked;
            });
            field.didChange(picked);
          },
          child: InputDecorator(
            decoration:
                _inputDecoration().copyWith(errorText: field.errorText),
            isEmpty: text.isEmpty,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    text.isEmpty ? '-- (选填) --' : text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      color: text.isEmpty
                          ? AppConstants.textSecondary
                          : AppConstants.textPrimary,
                    ),
                  ),
                ),
                const Icon(Icons.arrow_drop_down,
                    color: AppConstants.textSecondary),
              ],
            ),
          ),
        );
      },
    );
  }

  InputDecoration _inputDecoration({String hint = ''}) {
    return InputDecoration(
      hintText: hint,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Colors.grey),
      ),
    );
  }
}

/// 订单查询列表
class _OrderList extends StatefulWidget {
  final RestockService service;
  const _OrderList({required this.service});

  @override
  State<_OrderList> createState() => _OrderListState();
}

class _OrderListState extends State<_OrderList>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  List<OrderRecord> _orders = [];
  bool _loading = false;
  String _searchKey = '';
  String _filterShop = '';
  String _sortMode = 'date';

  @override
  void initState() {
    super.initState();
    _loadOrders();
  }

  Future<void> _loadOrders() async {
    setState(() => _loading = true);
    try {
      final orders = await widget.service.queryOrders(searchKey: _searchKey);
      if (mounted) {
        setState(() {
          _orders = orders;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<OrderRecord> get _sortedOrders {
    var filtered = _orders.where((o) {
      // 供货商过滤
      if (_filterShop.isNotEmpty && o.shopname != _filterShop) return false;
      // 搜索过滤（电话、条码、说明）
      if (_searchKey.isNotEmpty) {
        final key = _searchKey.toLowerCase();
        final phone = (o.customerPhone ?? '').toLowerCase();
        final barcode = (o.productBarcode ?? '').toLowerCase();
        final desc = (o.productDesc ?? '').toLowerCase();
        if (!phone.contains(key) && !barcode.contains(key) && !desc.contains(key)) {
          return false;
        }
      }
      return true;
    }).toList();

    if (_sortMode == 'qty') {
      filtered.sort((a, b) => (int.tryParse(b.orderQty ?? '0') ?? 0) -
          (int.tryParse(a.orderQty ?? '0') ?? 0));
    } else {
      filtered.sort((a, b) {
        final da = DateTime.tryParse(a.orderTime ?? '');
        final db = DateTime.tryParse(b.orderTime ?? '');
        if (da == null && db == null) return 0;
        if (da == null) return 1;
        if (db == null) return -1;
        return db.compareTo(da);
      });
    }
    return filtered;
  }

  Future<void> _finishOrder(String id) async {
    if (id.isEmpty || id == 'undefined') {
      _showMsg('订单ID无效');
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认完结'),
        content: const Text('确定要完结此订单吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认完结'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      final ok = await widget.service.finishOrder(id);
      if (mounted) {
        if (ok) {
          _showMsg('订单已成功完结！');
          _loadOrders();
        } else {
          _showMsg('完结失败');
        }
      }
    }
  }

  void _showMsg(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Column(
      children: [
        // 搜索和排序
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Column(
            children: [
              // 供货商筛选
              DropdownButtonFormField<String>(
                value: _filterShop.isEmpty ? null : _filterShop,
                decoration: _inputDecoration(hint: '-- 全部供货商 --'),
                isExpanded: true,
                items: [
                  const DropdownMenuItem<String>(
                    value: '',
                    child: Text('-- 全部供货商 --', style: TextStyle(fontSize: 14)),
                  ),
                  ...widget.service.suppliers.map((s) =>
                      DropdownMenuItem<String>(value: s, child: Text(s, style: const TextStyle(fontSize: 14)))),
                ],
                onChanged: (v) => setState(() => _filterShop = v ?? ''),
              ),
              const SizedBox(height: 8),
              // 搜索框
              TextField(
                decoration: _inputDecoration(hint: '搜电话、条码、说明'),
                style: const TextStyle(fontSize: 14),
                onChanged: (v) => setState(() => _searchKey = v),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _buildSortButton('date', '按时间 ↓'),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _buildSortButton('qty', '按数量 ↓'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 订单列表
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _orders.isEmpty
                  ? const Center(
                      child: Text('无记录',
                          style: TextStyle(
                              color: AppConstants.textSecondary, fontSize: 14)),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: _sortedOrders.length,
                      itemBuilder: (context, index) {
                        final order = _sortedOrders[index];
                        return _buildOrderItem(order);
                      },
                    ),
        ),
      ],
    );
  }

  Widget _buildSortButton(String mode, String label) {
    final active = _sortMode == mode;
    return OutlinedButton(
      onPressed: () {
        setState(() => _sortMode = mode);
      },
      style: OutlinedButton.styleFrom(
        foregroundColor: active ? const Color(0xFF6f42c1) : AppConstants.textSecondary,
        backgroundColor: active ? const Color(0xFFf0ebf8) : null,
        side: BorderSide(
          color: active ? const Color(0xFF6f42c1) : Colors.grey.shade300,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        padding: const EdgeInsets.symmetric(vertical: 6),
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Widget _buildOrderItem(OrderRecord order) {
    final imgSrc = order.displayImageUrl.isNotEmpty
        ? '${widget.service.serverUrl}${order.displayImageUrl}'
        : '';

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Color(0xFFf2f2f2))),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 图片（点击放大）
          GestureDetector(
            onTap: () {
              if (imgSrc.isNotEmpty) {
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => _ZoomPage(imageUrl: imgSrc),
                ));
              }
            },
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: imgSrc.isNotEmpty
                  ? Image.network(
                      imgSrc,
                      width: 70,
                      height: 70,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        width: 70,
                        height: 70,
                        color: Colors.grey.shade200,
                        child: const Icon(Icons.image, color: Colors.grey),
                      ),
                    )
                  : Container(
                      width: 70,
                      height: 70,
                      color: Colors.grey.shade200,
                      child: const Icon(Icons.image, color: Colors.grey),
                    ),
            ),
          ),
          const SizedBox(width: 10),
          // 信息
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 第一行：电话 + 完结按钮
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '📞 ${order.customerPhone ?? '日常补货'}',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF333333),
                        ),
                      ),
                    ),
                    SizedBox(
                      height: 28,
                      child: ElevatedButton(
                        onPressed: () => _finishOrder(order.id ?? ''),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppConstants.successColor,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: const Text('完结',
                            style: TextStyle(
                                fontSize: 12, fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                // 第二行：条码 + 供货商
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '条码: ${order.productBarcode ?? '未录入'}',
                        style: const TextStyle(
                            fontSize: 12, color: Color(0xFF777777)),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: const Color(0xFFf3e8ff),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        order.shopname ?? '无供货商',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF6f42c1),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                // 第三行：说明
                Text(
                  '说明: ${order.productDesc ?? '无说明'}',
                  style: const TextStyle(
                      fontSize: 12, color: Color(0xFF444444)),
                ),
                const SizedBox(height: 4),
                // 第四行：数量 + 时间
                Row(
                  children: [
                    Text(
                      'x ${order.orderQty ?? 1}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFd9534f),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      order.orderTime ?? '',
                      style: const TextStyle(
                          fontSize: 11, color: AppConstants.textSecondary),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  InputDecoration _inputDecoration({String hint = ''}) {
    return InputDecoration(
      hintText: hint,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Colors.grey),
      ),
    );
  }
}

/// 裁剪页面（Flutter 原生实现，无第三方原生依赖）
class _CropPage extends StatefulWidget {
  final String imagePath;
  const _CropPage({required this.imagePath});

  @override
  State<_CropPage> createState() => _CropPageState();
}

class _CropPageState extends State<_CropPage> {
  bool _busy = false;
  double _cropSize = 0;
  Offset _cropCenter = Offset.zero;

  @override
  void initState() {
    super.initState();
    final sw = MediaQuery.of(context).size.width;
    _cropSize = sw - 80;
    _cropCenter = Offset(sw / 2, MediaQuery.of(context).size.height / 2);
  }

  Future<void> _done() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final srcBytes = await File(widget.imagePath).readAsBytes();
      final src = ImageQuality.tryDecode(srcBytes);
      if (src == null) { Navigator.pop(context, widget.imagePath); return; }

      final sw = MediaQuery.of(context).size.width;
      final sh = MediaQuery.of(context).size.height;
      // 图片按 contain 方式显示，计算显示区域
      final imgAspect = src.width / src.height;
      final viewAspect = sw / sh;
      double dispW, dispH, offsetX, offsetY;
      if (imgAspect > viewAspect) {
        dispW = sw; dispH = sw / imgAspect;
        offsetX = 0; offsetY = (sh - dispH) / 2;
      } else {
        dispH = sh; dispW = sh * imgAspect;
        offsetX = (sw - dispW) / 2; offsetY = 0;
      }

      final scaleX = src.width / dispW;
      final scaleY = src.height / dispH;
      final sx = ((_cropCenter.dx - offsetX - _cropSize / 2) * scaleX).round().clamp(0, src.width);
      final sy = ((_cropCenter.dy - offsetY - _cropSize / 2) * scaleY).round().clamp(0, src.height);
      final cropW = (_cropSize * scaleX).round().clamp(1, src.width - sx);
      final cropH = (_cropSize * scaleY).round().clamp(1, src.height - sy);

      final cropped = img.copyCrop(src, sx, sy, cropW, cropH);
      final resized = img.copyResize(cropped, width: 800, height: 800);
      final jpg = img.encodeJpg(resized, quality: 85);
      final out = File('${Directory.systemTemp.path}/crop_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await out.writeAsBytes(jpg);
      if (mounted) Navigator.pop(context, out.path);
    } catch (_) {
      if (mounted) Navigator.pop(context, widget.imagePath);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sw = MediaQuery.of(context).size.width;
    final sh = MediaQuery.of(context).size.height;
    if (_cropCenter == Offset.zero) _cropCenter = Offset(sw / 2, sh / 2);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black, foregroundColor: Colors.white,
        title: const Text('裁剪图片 (拖动框+双指缩放)'),
        actions: [
          TextButton(
            onPressed: _busy ? null : _done,
            child: Text(_busy ? '处理中…' : '确认 ✓',
                style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
      body: GestureDetector(
        onPanUpdate: (d) => setState(() => _cropCenter += d.delta),
        child: Stack(
          children: [
            // 图片 - 全屏展示
            Image.file(File(widget.imagePath), fit: BoxFit.contain, width: sw, height: sh),
            // 遮罩 + 裁剪框
            CustomPaint(
              size: Size(sw, sh),
              painter: _CropOverlayPainter2(_cropCenter, _cropSize),
            ),
            if (_busy)
              const Center(child: CircularProgressIndicator(color: Colors.white)),
          ],
        ),
      ),
    );
  }
}

class _CropOverlayPainter2 extends CustomPainter {
  final Offset center;
  final double size;
  _CropOverlayPainter2(this.center, this.size);

  @override
  void paint(Canvas canvas, Size canvasSize) {
    final rect = Rect.fromLTWH(0, 0, canvasSize.width, canvasSize.height);
    final cropRect = Rect.fromCenter(center: center, width: size, height: size);
    canvas.drawPath(
      Path.combine(PathOperation.difference, Path()..addRect(rect), Path()..addRect(cropRect)),
      Paint()..color = Colors.black54,
    );
    canvas.drawRect(cropRect, Paint()..color = Colors.white..style = PaintingStyle.stroke..strokeWidth = 2.0);
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter2 old) =>
      old.center != center || old.size != size;
}

class _CropOverlayPainter extends CustomPainter {
  final double cropSize;
  _CropOverlayPainter(this.cropSize);

  @override
  void paint(Canvas canvas, Size size) {
    final fullRect = Rect.fromLTWH(0, 0, size.width, size.height);
    final cropRect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: cropSize,
      height: cropSize,
    );

    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addRect(fullRect),
        Path()..addRect(cropRect),
      ),
      Paint()..color = Colors.black54,
    );
    canvas.drawRect(
      cropRect,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );
  }

  @override
  bool shouldRepaint(_CropOverlayPainter old) => old.cropSize != cropSize;
}

/// 图片放大查看页面
class _ZoomPage extends StatelessWidget {
  final String imageUrl;
  const _ZoomPage({required this.imageUrl});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: GestureDetector(
        onTap: () => Navigator.pop(context),
        child: Center(
          child: InteractiveViewer(
            minScale: 1.0,
            maxScale: 4.0,
            child: Image.network(
              imageUrl,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Icon(Icons.broken_image,
                  size: 64, color: Colors.white54),
            ),
          ),
        ),
      ),
    );
  }
}

/// 扫码页面
class _ScanPage extends StatelessWidget {
  const _ScanPage();

  @override
  Widget build(BuildContext context) {
    return ScannerView(
      onDetect: (barcode) {
        // 后台留一条「使用扫描」记录（每个进程只记一次）
        unawaited(UsageLogService.instance.reportScanUsage());
        Navigator.pop(context, barcode);
      },
      onClose: () => Navigator.pop(context),
    );
  }
}
