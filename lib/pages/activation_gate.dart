import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_features.dart';
import '../services/auth_service.dart';
import '../services/license_service.dart';
import '../services/trial_service.dart';
import '../services/device_status_service.dart';
import '../services/usage_log_service.dart';
import '../utils/constants.dart';

/// 出售版启动门禁：未激活时只能看到注册对话框。
class ActivationGate extends StatefulWidget {
  final Widget child;

  const ActivationGate({super.key, required this.child});

  @override
  State<ActivationGate> createState() => _ActivationGateState();
}

class _ActivationGateState extends State<ActivationGate> {
  final _licenseCtrl = TextEditingController();
  final _operatorCtrl = TextEditingController();
  bool _checking = true;
  bool _licenseValid = false;
  bool _operatorReady = false;
  bool _activating = false;
  bool _activated = false;
  String _machineCode = '';
  String _error = '';
  bool _blocked = false;
  String _blockedReason = '';
  bool _trialActive = false;
  int _trialDaysLeft = 0;

  @override
  void initState() {
    super.initState();
    _checkActivation();
  }

  @override
  void dispose() {
    _licenseCtrl.dispose();
    _operatorCtrl.dispose();
    super.dispose();
  }

  Future<void> _checkActivation() async {
    if (!AppFeatures.requireLicense) {
      if (mounted) setState(() => _activated = true);
      return;
    }
    final active = await LicenseService.instance.isActivated();
    final prefs = await SharedPreferences.getInstance();


    final operator = AuthService(prefs).operatorName.trim();

    // 机器码 + 后台停用检查
    var machineCode = '';
    var blocked = false;
    var blockedReason = '';
    try {
      machineCode = await LicenseService.instance.getMachineCode();
      final st = await DeviceStatusService.check(machineCode);
      blocked = !st.enabled;
      blockedReason = st.reason;
    } catch (_) {}

    // 试用期以「机器码」为准：服务器有记录就用服务器的（卸载重装不重置）
    var trialActive = false;
    var trialLeft = 0;
    if (machineCode.isNotEmpty) {
      try {
        final startMs = await TrialService.trialStartMs(machineCode);
        trialLeft = TrialService.daysLeft(startMs);
        trialActive = trialLeft > 0;
      } catch (_) {}
    }

    // 自动把本机登记到 device_status.txt（已存在则不重复）
    if (!blocked && machineCode.isNotEmpty && operator.isNotEmpty) {
      unawaited(DeviceStatusService.syncRegistry(operator, machineCode));
    }

    if (!mounted) return;
    setState(() {
      _licenseValid = active;
      _operatorReady = operator.isNotEmpty;
      _operatorCtrl.text = operator;
      _machineCode = machineCode;
      _blocked = blocked;
      _blockedReason = blockedReason;
      _trialActive = trialActive && !active;
      _trialDaysLeft = trialLeft;
      // 试用期内直接进入 App，不弹注册；到期后才强制注册
      _activated = (active || trialActive) && operator.isNotEmpty;
      _checking = false;
    });
    if (machineCode.isEmpty && !active && operator.isNotEmpty) {
      unawaited(_loadMachineCode());
    }
  }
  Future<void> _loadMachineCode() async {
    try {
      final code = await LicenseService.instance.getMachineCode();
      if (!mounted) return;
      setState(() {
        _machineCode = code;
        _error = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    }
  }

  Future<void> _saveOperator() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final operator = _operatorCtrl.text.trim();
    if (operator.isEmpty) {
      setState(() => _error = '请填写操作员姓名，便于后台区分数据');
      return;
    }
    setState(() {
      _activating = true;
      _error = '';
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await AuthService(prefs).saveOperator(operator);
      await prefs.setString('sale_operator_name_v1', operator);
      if (_licenseValid) {
        unawaited(UsageLogService.instance.report(
          account: '',
          employee: '',
          password: '',
          operator: operator,
          event: '补填操作员',
        ));
      }
      if (!mounted) return;
      if (_licenseValid) {
        setState(() => _activated = true);
      } else {
        setState(() => _operatorReady = true);
        await _loadMachineCode();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _activating = false);
    }
  }

  Future<void> _activateLicense() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_licenseCtrl.text.trim().isEmpty) {
      setState(() => _error = '请填写销售方提供的注册码');
      return;
    }
    setState(() {
      _activating = true;
      _error = '';
    });
    try {
      await LicenseService.instance.activate(_licenseCtrl.text);
      final operator = _operatorCtrl.text.trim();
      unawaited(UsageLogService.instance.report(
        account: '',
        employee: '',
        password: '',
        operator: operator,
        event: '激活界面',
      ));
      if (!mounted) return;
      setState(() {
        _licenseValid = true;
        _activated = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _activating = false);
    }
  }

  Future<void> _copyMachineCode() async {
    if (_machineCode.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _machineCode));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('机器码已复制，请发送给销售方')),
    );
  }

  Widget _buildOperatorOnly() {
    return Scaffold(
      backgroundColor: AppConstants.primaryColor,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Dialog(
              insetPadding: EdgeInsets.zero,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '填写操作员',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        '操作员姓名会随使用记录提交到后台，请填写真实姓名或门店称呼。'
                        '之后可在配置页修改。',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: AppConstants.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: _operatorCtrl,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: '操作员姓名',
                          hintText: '例如：张三 / 城南店小燕',
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => _saveOperator(),
                      ),
                      if (_error.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        SelectableText(
                          _error,
                          style: const TextStyle(
                            color: AppConstants.errorColor,
                            fontSize: 12,
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: _activating ? null : _saveOperator,
                          child: Text(_activating
                              ? '正在保存…'
                              : (_licenseValid ? '保存并进入' : '保存，下一步')),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBlocked() {
    return Scaffold(
      backgroundColor: AppConstants.primaryColor,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.block, color: Colors.white, size: 48),
                const SizedBox(height: 12),
                const Text('本机已被停用',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                SelectableText(
                  _blockedReason.isEmpty ? '请联系销售方开通' : _blockedReason,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 8),
                SelectableText(_machineCode,
                    style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                        fontFamily: 'monospace')),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => SystemNavigator.pop(),
                  child: const Text('退出'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_blocked) return _buildBlocked();
    if (_activated) return widget.child;
    if (_checking) {
      return const Scaffold(
        backgroundColor: AppConstants.primaryColor,
        body: Center(
          child: CircularProgressIndicator(color: Colors.white),
        ),
      );
    }
    if (!_operatorReady) return _buildOperatorOnly();

    return Scaffold(
      backgroundColor: AppConstants.primaryColor,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Dialog(
              insetPadding: EdgeInsets.zero,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.verified_user_outlined,
                              color: AppConstants.primaryColor, size: 26),
                          SizedBox(width: 8),
                          Text(
                            '激活界面',
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        '请把以下的机器码复制给开发人员，获取注册码。',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: AppConstants.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppConstants.bgColor,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '本机机器码',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            SelectableText(
                              _machineCode.isEmpty ? '正在读取…' : _machineCode,
                              style: const TextStyle(
                                fontSize: 16,
                                fontFamily: 'monospace',
                                fontWeight: FontWeight.bold,
                                letterSpacing: 0,
                              ),
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: _machineCode.isEmpty
                                  ? null
                                  : _copyMachineCode,
                              icon: const Icon(Icons.copy, size: 17),
                              label: const Text('复制机器码'),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: _licenseCtrl,
                        minLines: 2,
                        maxLines: 4,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                        ),
                        decoration: const InputDecoration(
                          labelText: '注册码',
                          hintText: '粘贴销售方提供的完整注册码',
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => _activateLicense(),
                      ),
                      if (_error.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color:
                                AppConstants.errorColor.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: AppConstants.errorColor
                                  .withValues(alpha: 0.3),
                            ),
                          ),
                          child: SelectableText(
                            _error,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppConstants.errorColor,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _activating ? null : _activateLicense,
                          icon: _activating
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.lock_open),
                          label: Text(_activating ? '正在验证…' : '验证并激活'),
                        ),
                      ),
                      if (_trialActive) ...[
                        const SizedBox(height: 10),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: AppConstants.primaryColor
                                .withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '试用期剩余 $_trialDaysLeft 天，到期后必须注册才能继续使用。',
                            style:
                                const TextStyle(fontSize: 12, height: 1.5),
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () =>
                                setState(() => _activated = true),
                            icon: const Icon(Icons.timer_outlined, size: 18),
                            label: Text('先试用（剩 $_trialDaysLeft 天）'),
                          ),
                        ),
                      ],
                      if (_machineCode.isEmpty) ...[
                        const SizedBox(height: 8),
                        TextButton.icon(
                          onPressed: _loadMachineCode,
                          icon: const Icon(Icons.refresh, size: 17),
                          label: const Text('重新读取机器码'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
