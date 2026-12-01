import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../utils/constants.dart';
import '../services/operation_log_service.dart';
import '../services/query_logger.dart';

class RecordsPage extends StatefulWidget {
  final int refreshTick;

  const RecordsPage({super.key, this.refreshTick = 0});

  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

class _RecordsPageState extends State<RecordsPage> {
  List<OperationLog> _logs = [];
  Set<String> _favorites = {};
  Map<String, String> _favReasons = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(RecordsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshTick != widget.refreshTick) {
      _load();
    }
  }

  Future<void> _load() async {
    final logs = await OperationLogService.getAll();
    final favorites = await OperationLogService.getFavoriteIds();
    final reasons = await OperationLogService.getFavoriteReasons();
    if (mounted) {
      setState(() {
        _favorites = favorites;
        _favReasons = reasons;
        _logs = _sortedLogs(logs, favorites);
        _loading = false;
      });
    }
  }

  /// 收藏（按记录）的条目置顶，其余保持原有先后顺序
  List<OperationLog> _sortedLogs(
      List<OperationLog> logs, Set<String> favorites) {
    final fav = <OperationLog>[];
    final rest = <OperationLog>[];
    for (final log in logs) {
      (favorites.contains(log.id) ? fav : rest).add(log);
    }
    return [...fav, ...rest];
  }

  /// 收藏/编辑收藏原因
  Future<void> _editFavorite(OperationLog log) async {
    if (log.id.isEmpty) return;
    final fav = _favorites.contains(log.id);
    final ctrl = TextEditingController(text: _favReasons[log.id] ?? '');
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title:
            Text(fav ? '收藏原因' : '收藏这条记录', style: const TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('可以写一下为什么要收藏（可不填）：',
                style:
                    TextStyle(fontSize: 12, color: AppConstants.textSecondary)),
            const SizedBox(height: 8),
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLines: 3,
              minLines: 1,
              decoration: const InputDecoration(
                hintText: '例如：待补货 / 客户预订',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          if (fav)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'remove'),
              child: const Text('取消收藏',
                  style: TextStyle(color: AppConstants.errorColor)),
            ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: Text(fav ? '保存' : '收藏'),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'remove') {
      final updated = await OperationLogService.toggleFavoriteId(log.id);
      if (!mounted) return;
      setState(() {
        _favorites = updated;
        _favReasons.remove(log.id);
        _logs = _sortedLogs(_logs, updated);
      });
      return;
    }
    final updated =
        await OperationLogService.setFavoriteReason(log.id, ctrl.text);
    if (!mounted) return;
    setState(() {
      _favorites = updated;
      if (ctrl.text.trim().isEmpty) {
        _favReasons.remove(log.id);
      } else {
        _favReasons[log.id] = ctrl.text.trim();
      }
      _logs = _sortedLogs(_logs, updated);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('操作记录',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
        actions: [
          if (_logs.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              tooltip: '清空记录',
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('清空操作记录'),
                    content: const Text('确定要清空所有操作记录吗？'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('取消')),
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('清空',
                              style:
                                  TextStyle(color: AppConstants.errorColor))),
                    ],
                  ),
                );
                if (ok == true) {
                  await OperationLogService.clear();
                  _load();
                }
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _logs.isEmpty
              ? Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.history,
                      size: 48, color: AppConstants.textSecondary),
                  const SizedBox(height: 12),
                  const Text('暂无操作记录',
                      style: TextStyle(color: AppConstants.textSecondary)),
                  const SizedBox(height: 4),
                  const Text('搜索商品、补货等操作会自动记录',
                      style: TextStyle(
                          fontSize: 12, color: AppConstants.textSecondary)),
                ]))
              : ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: _logs.length,
                  itemBuilder: (_, i) {
                    final log = _logs[i];
                    final fav = _favorites.contains(log.id);
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      color: fav ? const Color(0xFFFFF8E1) : null,
                      child: InkWell(
                        onTap: () {
                          HapticFeedback.mediumImpact();
                          Clipboard.setData(ClipboardData(text: log.barcode));
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                                content: Text('已复制: ${log.barcode}',
                                    style: const TextStyle(fontSize: 13)),
                                duration: const Duration(seconds: 1),
                                behavior: SnackBarBehavior.floating,
                                width: 300),
                          );
                        },
                        borderRadius:
                            BorderRadius.circular(AppConstants.radiusSm),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // Row 1: action + store + time
                              Row(children: [
                                _actionIcon(log.action),
                                const SizedBox(width: 8),
                                Text(log.action,
                                    style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600)),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: AppConstants.primaryColor
                                        .withValues(alpha: 0.1),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(log.store,
                                      style: const TextStyle(
                                          fontSize: 10,
                                          color: AppConstants.primaryColor)),
                                ),
                                const Spacer(),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 32, minHeight: 32),
                                  tooltip: fav ? '取消收藏' : '收藏这条（置顶）',
                                  icon: Icon(
                                    fav ? Icons.star : Icons.star_border,
                                    size: 20,
                                    color: fav
                                        ? Colors.amber
                                        : AppConstants.textSecondary,
                                  ),
                                  onPressed: () => _editFavorite(log),
                                ),
                                Text(log.time,
                                    style: const TextStyle(
                                        fontSize: 11,
                                        color: AppConstants.textSecondary)),
                              ]),
                              const SizedBox(height: 6),
                              // Row 2: barcode (clickable to copy)
                              Row(children: [
                                const Icon(Icons.qr_code,
                                    size: 14,
                                    color: AppConstants.textSecondary),
                                const SizedBox(width: 4),
                                Expanded(
                                    child: Text('${log.barcode}  📋点击复制',
                                        style: const TextStyle(
                                            fontSize: 12,
                                            color:
                                                AppConstants.textSecondary))),
                              ]),
                              if (fav &&
                                  (_favReasons[log.id]?.isNotEmpty ??
                                      false)) ...[
                                const SizedBox(height: 4),
                                InkWell(
                                  onTap: () => _editFavorite(log),
                                  child: Row(children: [
                                    const Icon(Icons.star,
                                        size: 13, color: Colors.amber),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        '收藏原因：${_favReasons[log.id]}',
                                        style: const TextStyle(
                                            fontSize: 11,
                                            color: Color(0xFF8A6D00)),
                                      ),
                                    ),
                                    const Icon(Icons.edit,
                                        size: 13,
                                        color: AppConstants.textSecondary),
                                  ]),
                                ),
                              ],
                              // 商品名称/中文翻译/库存快照（搜索结果记录附带信息）
                              if (log.name != null && log.name!.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                _kvRow('名称', log.name!),
                              ],
                              if (log.transName != null &&
                                  log.transName!.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                _kvRow('翻译', log.transName!),
                              ],
                              if (log.stocks != null &&
                                  log.stocks!.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                _kvRow('库存', log.stocks!),
                              ],
                              // Row 3: detail (if present)
                              if (log.detail != null &&
                                  log.detail!.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(log.detail!,
                                    style: const TextStyle(
                                        fontSize: 11,
                                        color: AppConstants.textSecondary)),
                              ],
                              if (log.errorDetail != null &&
                                  log.errorDetail!.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                InkWell(
                                  onTap: () => _showFullError(log),
                                  child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: const [
                                        Icon(Icons.error_outline,
                                            size: 13,
                                            color: AppConstants.errorColor),
                                        SizedBox(width: 4),
                                        Text('查看/复制完整报错',
                                            style: TextStyle(
                                                fontSize: 11,
                                                color: AppConstants.errorColor,
                                                decoration:
                                                    TextDecoration.underline)),
                                      ]),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
      // 导出诊断日志按钮
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => QueryLogger().exportAndShare(),
        icon: const Icon(Icons.bug_report, size: 18),
        label: const Text('导出诊断', style: TextStyle(fontSize: 12)),
        backgroundColor: Colors.orange,
        foregroundColor: Colors.white,
        elevation: 2,
      ),
    );
  }

  /// 完整报错（含原始返回内容）单独弹窗：可全选/一键复制，关掉后还能再打开
  void _showFullError(OperationLog log) {
    final text = log.errorDetail ?? '';
    if (text.isEmpty) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('完整报错', style: TextStyle(fontSize: 16)),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: SelectableText(text,
                style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              HapticFeedback.mediumImpact();
              Clipboard.setData(ClipboardData(text: text));
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('已复制完整报错', style: TextStyle(fontSize: 13)),
                duration: Duration(seconds: 1),
                behavior: SnackBarBehavior.floating,
                width: 240,
              ));
            },
            child: const Text('复制全部'),
          ),
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _actionIcon(String action) {
    IconData icon;
    Color color;
    if (action.contains('查询')) {
      icon = Icons.search;
      color = AppConstants.primaryColor;
    } else if (action.contains('补货')) {
      icon = Icons.add_shopping_cart;
      color = AppConstants.warningColor;
    } else if (action.contains('调货')) {
      icon = Icons.swap_horiz;
      color = AppConstants.successColor;
    } else if (action.contains('打印')) {
      icon = Icons.print;
      color = AppConstants.primaryColor;
    } else {
      icon = Icons.circle;
      color = AppConstants.textSecondary;
    }
    return Icon(icon, size: 20, color: color);
  }

  Widget _kvRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$label：',
            style: const TextStyle(
                fontSize: 11, color: AppConstants.textSecondary)),
        Expanded(
          child: Text(value,
              style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFF333333),
                  fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}
