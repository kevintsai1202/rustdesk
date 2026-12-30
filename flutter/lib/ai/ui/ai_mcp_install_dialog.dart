// AI Agent MCP 安裝確認對話框：啟動時偵測新安裝或路徑過期的 Agent 並詢問一鍵寫入，亦可從設定頁隨時重開
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../ai_mcp_installer.dart';

/// 啟動時自動檢查：若 MCP Server 已開啟，且發現新偵測到或路徑過期的 Agent，則彈出詢問一次
Future<void> maybePromptAiMcpInstall(BuildContext context) async {
  if (!mainGetLocalBoolOptionSync(kOptionEnableMcpServer)) return;
  if (bind.isIncomingOnly()) return;
  final installer = AiMcpInstaller.defaultInstance();
  final detections = installer.scan();
  final lastSig = bind.mainGetLocalOption(key: kOptionAiMcpPromptSig);
  if (!installer.shouldPromptOnStartup(detections, lastSig)) return;
  if (!context.mounted) return;
  await showAiMcpInstallDialog(context, fromStartup: true);
}

/// 顯示勾選視窗，讓使用者將目前執行的 RustDesk MCP 安裝、更新或移除於各已偵測的 AI Agent
Future<void> showAiMcpInstallDialog(
  BuildContext context, {
  bool fromStartup = false,
}) async {
  final installer = AiMcpInstaller.defaultInstance();
  final detections = installer.scan();
  final detected = detections.where((d) => d.detected).toList();
  final initialSig = installer.pendingSignature(detections);

  // 預設勾選：已安裝的維持勾選；新偵測與路徑過期的預設勾選方便一鍵套用
  final selected = <String>{
    for (final d in detected) d.target.id,
  };

  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) {
        return AlertDialog(
          title: Text(translate('Install RustDesk MCP to AI agents')),
          content: SizedBox(
            width: 520,
            child: detected.isEmpty
                ? Text(translate('ai-mcp-no-agents-tip'))
                : SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          translate(fromStartup
                              ? 'ai-mcp-startup-tip'
                              : 'ai-mcp-manage-tip'),
                          style: const TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 12),
                        for (final d in detected)
                          CheckboxListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            value: selected.contains(d.target.id),
                            onChanged: (v) {
                              setState(() {
                                if (v == true) {
                                  selected.add(d.target.id);
                                } else {
                                  selected.remove(d.target.id);
                                }
                              });
                            },
                            title: Row(
                              children: [
                                Text(d.target.name),
                                const SizedBox(width: 8),
                                _statusBadge(d.status),
                              ],
                            ),
                            subtitle: Text(
                              d.target.configPath,
                              style: const TextStyle(fontSize: 11),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate(fromStartup ? 'Skip' : 'Cancel')),
            ),
            if (detected.isNotEmpty)
              ElevatedButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(translate('Apply')),
              ),
          ],
        );
      },
    ),
  );

  // 無論使用者按套用或略過，都記下本次待處理指紋；下次僅在有「新偵測或過期」變化時才會再彈出
  if (confirmed == true && detected.isNotEmpty) {
    final results = await installer.apply(
      selectedIds: selected,
      removeUnselected: !fromStartup,
    );
    final updatedSig = installer.pendingSignature(installer.scan());
    await bind.mainSetLocalOption(
      key: kOptionAiMcpPromptSig,
      value: updatedSig,
    );
    final failed = results.where((r) => !r.ok).toList();
    if (failed.isEmpty) {
      showToast(
        translate(
          'Updated MCP config for {} AI agent(s) (restart the agent to reload)',
        ).replaceFirst('{}', '${results.length}'),
      );
    } else {
      showToast(
        translate('Some updates failed: {}').replaceFirst(
          '{}',
          failed.map((f) => '${f.agentName}(${f.message})').join(', '),
        ),
      );
    }
  } else if (fromStartup && initialSig.isNotEmpty) {
    await bind.mainSetLocalOption(
      key: kOptionAiMcpPromptSig,
      value: initialSig,
    );
  }
}

/// 依安裝狀態顯示對應顏色標籤
Widget _statusBadge(AiAgentMcpStatus status) {
  final (label, color) = switch (status) {
    AiAgentMcpStatus.installed => (translate('Installed'), Colors.green),
    AiAgentMcpStatus.outdated => (translate('Outdated'), Colors.orange),
    AiAgentMcpStatus.notInstalled => (translate('Not installed'), Colors.grey),
  };
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: color.withOpacity(0.15),
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: color.withOpacity(0.5)),
    ),
    child: Text(
      label,
      style: TextStyle(fontSize: 11, color: color),
    ),
  );
}
