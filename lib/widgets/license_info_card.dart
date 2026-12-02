import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/license_service.dart';
import '../services/trial_service.dart';
import '../utils/constants.dart';

/// 配置页底部「注册信息」卡片：显示状态 / 剩余试用天数 / 机器码，可复制、可注册。
class LicenseInfoCard extends StatefulWidget {
  const LicenseInfoCard({super.key});

  @override
  State<LicenseInfoCard> createState() => _LicenseInfoCardState();
}

class _LicenseInfoCardState extends State<LicenseInfoCard> {
  bool _loading = true;
  bool _activated = false;
  String _machine = '';
  bool _trialActive = false;
  int _trialLeft = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    var activated = false;
    var machine = '';
    try {
      activated = await LicenseService.instance.isActivated();
    } catch (_) {}
    try {
      machine = await LicenseService.instance.getMachineCode();
    } catch (_) {}
    // 试用期以机器码为准（服务器记录，卸载重装不重置）
    var trialActive = false;
    var left = 0;
    if (machine.isNotEmpty) {
      try {
        final startMs = await TrialService.trialStartMs(machine);
        left = TrialService.daysLeft(startMs);
        trialActive = left > 0;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _activated = activated;
      _machine = machine;
      _trialActive = trialActive;
      _trialLeft = left;
      _loading = false;
    });
  }

  Future<void> _copyMachine() async {
    if (_machine.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _machine));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('机器码已复制，请发给开发人员')),
    );
  }

  Future<void> _register() async {
    final ctrl = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('输入注册码', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          minLines: 2,
          maxLines: 4,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          decoration: const InputDecoration(
            hintText: '粘贴开发人员提供的注册码',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: const Text('确定')),
        ],
      ),
    );
    if (code == null || code.trim().isEmpty) return;
    try {
      await LicenseService.instance.activate(code);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('注册成功'), backgroundColor: AppConstants.successColor),
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('注册失败'),
          content: SingleChildScrollView(
            child: SelectableText('$e', style: const TextStyle(fontSize: 13)),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _activated
        ? '已注册'
        : (_trialActive ? '试用中（剩 $_trialLeft 天）' : '未注册（试用已到期）');
    final statusColor = _activated
        ? AppConstants.successColor
        : (_trialActive ? AppConstants.warningColor : AppConstants.errorColor);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: AppConstants.bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppConstants.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: _loading
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(children: [
                    Icon(Icons.verified_user_outlined,
                        size: 16, color: AppConstants.primaryColor),
                    SizedBox(width: 6),
                    Text('注册信息',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppConstants.primaryColor)),
                  ]),
                  const SizedBox(height: 8),
                  Row(children: [
                    const Text('状态：',
                        style: TextStyle(
                            fontSize: 12, color: AppConstants.textSecondary)),
                    Text(status,
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: statusColor)),
                  ]),
                  const SizedBox(height: 6),
                  SelectableText(
                    '机器码：${_machine.isEmpty ? '读取中…' : _machine}',
                    style: const TextStyle(
                        fontSize: 11, fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 8),
                  Row(children: [
                    OutlinedButton.icon(
                      onPressed: _machine.isEmpty ? null : _copyMachine,
                      icon: const Icon(Icons.copy, size: 16),
                      label: const Text('复制机器码', style: TextStyle(fontSize: 12)),
                    ),
                    const SizedBox(width: 8),
                    if (!_activated)
                      FilledButton.icon(
                        onPressed: _register,
                        icon: const Icon(Icons.lock_open, size: 16),
                        label: const Text('去注册', style: TextStyle(fontSize: 12)),
                      ),
                  ]),
                ],
              ),
      ),
    );
  }
}