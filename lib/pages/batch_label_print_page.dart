import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/printer_config.dart';
import '../models/product_result.dart';
import '../models/store_config.dart';
import '../services/query_service.dart';
import '../utils/constants.dart';
import '../widgets/scanner_view.dart';

class BatchLabelItem {
  final String barcode;
  final String name;
  final String price;

  const BatchLabelItem({
    required this.barcode,
    required this.name,
    required this.price,
  });
}

/// 批量打印大价签：连续扫码/输入商品，最后一次发送到电脑打印。
class BatchLabelPrintPage extends StatefulWidget {
  final QueryService queryService;
  final List<StoreConfig> configs;
  final List<PrinterConfig> printerConfigs;

  const BatchLabelPrintPage({
    super.key,
    required this.queryService,
    required this.configs,
    required this.printerConfigs,
  });

  @override
  State<BatchLabelPrintPage> createState() => _BatchLabelPrintPageState();
}

class _BatchLabelPrintPageState extends State<BatchLabelPrintPage> {
  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  final List<BatchLabelItem> _items = [];
  bool _busy = false;
  String _status = '扫码或输入条码，逐个添加商品';

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    final barcode = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => ScannerView(
          onDetect: (b) => Navigator.pop(context, b),
          onClose: () => Navigator.pop(context),
        ),
      ),
    );
    if (barcode != null && barcode.isNotEmpty) {
      _ctrl.text = barcode;
      await _add(barcode);
    }
  }

  Future<void> _add(String raw) async {
    final code = raw.trim();
    if (code.isEmpty || _busy) return;
    final enabled = widget.configs.where((c) => c.enabled).toList();
    if (enabled.isEmpty) {
      setState(() => _status = '没有勾选任何搜索门店，请先到配置页勾选门店');
      return;
    }
    if (_items.any((e) => e.barcode == code)) {
      setState(() => _status = '列表里已经有这个条码：$code');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在查询 $code …';
    });
    try {
      final r = await widget.queryService.queryAllStores(enabled, code);
      ProductData? data;
      for (final s in r.stores.values) {
        if (s.data != null) {
          data = s.data;
          break;
        }
      }
      if (data == null) {
        if (mounted) setState(() => _status = '未找到商品：$code');
        return;
      }
      final item = BatchLabelItem(
        barcode: data.barcode.isNotEmpty ? data.barcode : code,
        name: data.name,
        price: data.sellPrice?.toStringAsFixed(2) ?? '',
      );
      if (!mounted) return;
      setState(() {
        _items.add(item);
        _status = '已添加：${item.name}';
        _ctrl.clear();
      });
      _focus.requestFocus();
    } catch (e) {
      if (mounted) setState(() => _status = '查询失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _printAll() async {
    if (_items.isEmpty || _busy) return;
    final p1 = widget.printerConfigs
        .where((p) => p.id == 'p1' && p.ip.trim().isNotEmpty)
        .firstOrNull;
    if (p1 == null) {
      setState(() => _status = '请先在配置页设置「大价签」打印机的电脑 IP');
      return;
    }
    HapticFeedback.mediumImpact();
    setState(() {
      _busy = true;
      _status = '正在发送打印…';
    });
    final addr = '${p1.ip.trim()}:18888';
    var ok = 0;
    for (final item in _items) {
      final json = jsonEncode({
        'barcode': item.barcode,
        'name': item.name,
        'price': item.price,
        'supplier': '',
        'unit': '',
        'templateId': 'p1',
        'showPrice': '1',
        'qty': '1',
      });
      final err = await _postJson(addr, json);
      if (err != null) {
        if (mounted) {
          setState(() => _status = '第 ${ok + 1} 张打印失败：$err');
        }
        return;
      }
      ok++;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (mounted) {
      setState(() => _status = '已发送 $ok / ${_items.length} 张到大价签打印机 ✓');
    }
  }

  Future<String?> _postJson(String addr, String json) async {
    try {
      final parts = addr.split(':');
      final ip = parts[0];
      final port = int.tryParse(parts.length > 1 ? parts[1] : '18888') ?? 18888;
      final body = utf8.encode(json);
      final all = utf8.encode('POST / HTTP/1.1\r\n'
              'Host: $addr\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              'Connection: close\r\n'
              '\r\n') +
          body;
      final socket =
          await Socket.connect(ip, port, timeout: const Duration(seconds: 5));
      socket.add(all);
      await socket.flush();
      await socket.close();
      return null;
    } catch (e) {
      return '连接失败: $e';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('批量打印价签')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    focusNode: _focus,
                    autofocus: true,
                    keyboardType: AppConstants.numberKeyboard(),
                    textInputAction: TextInputAction.done,
                    decoration: const InputDecoration(
                      hintText: '扫码或输入条码',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: _add,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: '扫码',
                  onPressed: _busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner),
                ),
                IconButton(
                  tooltip: '添加',
                  onPressed: _busy ? null : () => _add(_ctrl.text),
                  icon: const Icon(Icons.add_circle_outline),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _status,
                style: const TextStyle(
                    fontSize: 12, color: AppConstants.textSecondary),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _items.isEmpty
                ? const Center(
                    child: Text('还没有添加商品',
                        style: TextStyle(
                            fontSize: 13,
                            color: AppConstants.textSecondary)),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final e = _items[i];
                      return ListTile(
                        dense: true,
                        title: Text(e.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${e.barcode}  售价 ${e.price}'),
                        trailing: IconButton(
                          tooltip: '移除',
                          onPressed: _busy
                              ? null
                              : () => setState(() => _items.removeAt(i)),
                          icon: const Icon(Icons.close, size: 18),
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: (_items.isEmpty || _busy)
                          ? null
                          : () => setState(() => _items.clear()),
                      child: const Text('清空'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      onPressed: (_items.isEmpty || _busy) ? null : _printAll,
                      icon: const Icon(Icons.print, size: 18),
                      label: Text('批量打印大价签（${_items.length}）'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}