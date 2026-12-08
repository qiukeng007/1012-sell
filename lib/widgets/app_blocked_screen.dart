import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../utils/constants.dart';

/// 停用全屏屏蔽页（全功能版、销售版共用同一套样式）。
class AppBlockedScreen extends StatelessWidget {
  final String machineCode;

  const AppBlockedScreen({super.key, this.machineCode = ''});

  static const String authorWechat = 'qiu99252057';

  @override
  Widget build(BuildContext context) {
    final code = machineCode.trim();
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: AppConstants.primaryColor,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.block, color: Colors.white, size: 48),
                  const SizedBox(height: 12),
                  const Text(
                    '本APP已被停用',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '请联系作者获取最新版本',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  if (code.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    SelectableText(
                      code,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SelectableText(
                        '作者微信：qiu99252057',
                        style:
                            TextStyle(color: Colors.white70, fontSize: 13),
                      ),
                      const SizedBox(width: 4),
                      TextButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(
                              const ClipboardData(
                                  text: AppBlockedScreen.authorWechat));
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('微信号已复制')),
                          );
                        },
                        icon: const Icon(Icons.copy,
                            size: 16, color: Colors.white),
                        label: const Text(
                          '复制',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: () => SystemNavigator.pop(),
                    child: const Text('退出'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
