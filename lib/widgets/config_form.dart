import 'package:flutter/material.dart';
import '../models/store_config.dart';
import '../services/advanced_settings_service.dart';
import '../utils/constants.dart';

/// 门店配置表单（持久化控制器，不跳光标）
class ConfigForm extends StatefulWidget {
  final int index;
  final StoreConfig config;
  final bool canRemove;
  final ValueChanged<StoreConfig> onChanged;
  final VoidCallback? onRemove;

  const ConfigForm({
    super.key,
    required this.index,
    required this.config,
    required this.canRemove,
    required this.onChanged,
    this.onRemove,
  });

  @override
  State<ConfigForm> createState() => _ConfigFormState();
}

class _ConfigFormState extends State<ConfigForm> {
  late final _nameCtrl = TextEditingController(text: widget.config.name);
  late final _acctCtrl = TextEditingController(text: widget.config.account);
  late final _jobCtrl = TextEditingController(text: widget.config.cashierJobNumber);
  late final _pwdCtrl = TextEditingController(text: widget.config.password);

  @override
  void dispose() {
    _nameCtrl.dispose();
    _acctCtrl.dispose();
    _jobCtrl.dispose();
    _pwdCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppConstants.radiusMd)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.store, size: 18, color: AppConstants.primaryColor),
            const SizedBox(width: 6),
            Text('门店 ${widget.index + 1}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            const Spacer(),
            if (widget.canRemove && widget.onRemove != null)
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 20, color: AppConstants.errorColor),
                onPressed: widget.onRemove, tooltip: '删除此门店',
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
              ),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            const Text('登录方式',
                style: TextStyle(
                    fontSize: 13, color: AppConstants.textSecondary)),
            const Spacer(),
            ChoiceChip(
              label: const Text('账号密码登录', style: TextStyle(fontSize: 12)),
              selected: widget.config.loginMethod == 'account',
              onSelected: (_) => widget.onChanged(
                  widget.config.copyWith(loginMethod: 'account')),
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('员工工号登录', style: TextStyle(fontSize: 12)),
              selected: widget.config.loginMethod != 'account',
              onSelected: (_) => widget.onChanged(
                  widget.config.copyWith(loginMethod: 'job')),
              visualDensity: VisualDensity.compact,
            ),
          ]),
          const SizedBox(height: 10),
          _f('门店名称', _nameCtrl, '例如：总店', (v) => widget.onChanged(widget.config.copyWith(name: v))),
          const SizedBox(height: 8),
          _f('门店账号', _acctCtrl, '银豹门店账号', (v) => widget.onChanged(widget.config.copyWith(account: v))),
          const SizedBox(height: 8),
          if (widget.config.loginMethod != 'account') ...[
            _f('员工工号', _jobCtrl, '例如：1001', (v) => widget.onChanged(widget.config.copyWith(cashierJobNumber: v)), keyboardType: AppConstants.numberKeyboard()),
            const SizedBox(height: 8),
          ],
          _f(widget.config.loginMethod == 'account' ? '登录密码' : '工号密码', _pwdCtrl,
              widget.config.loginMethod == 'account'
                  ? '账号登录密码'
                  : '工号登录密码',
              (v) => widget.onChanged(widget.config.copyWith(password: v)),
              obscureText: true),
          const SizedBox(height: 6),
          Row(children: [
            Checkbox(
              value: widget.config.enabled,
              onChanged: (v) => widget.onChanged(widget.config.copyWith(enabled: v ?? true)),
              visualDensity: VisualDensity.compact,
            ),
            const Text('参与首页搜索', style: TextStyle(fontSize: 13)),
            const Spacer(),
            if (widget.config.storeId.isNotEmpty)
              Text('门店ID: ' + widget.config.storeId,
                  style: const TextStyle(fontSize: 11, color: AppConstants.textSecondary)),
          ]),
        ]),
      ),
    );
  }

  Widget _f(String label, TextEditingController ctrl, String hint, ValueChanged<String> onChanged,
      {bool obscureText = false, TextInputType keyboardType = TextInputType.text}) {
    return TextField(
      readOnly: AdvancedSettingsService.instance.lockConfig,
      controller: ctrl,
      decoration: InputDecoration(labelText: label, hintText: hint, isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(AppConstants.radiusSm)),
      ),
      obscureText: obscureText, keyboardType: keyboardType,
      style: const TextStyle(fontSize: 14),
      onChanged: onChanged,
    );
  }
}
