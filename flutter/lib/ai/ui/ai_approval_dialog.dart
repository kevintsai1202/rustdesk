// 高風險 AI 操作人工審批彈窗：顯示目標截圖與點擊標記、步驟細節（明示換行）、1 秒防誤觸延遲與 Esc 拒絕
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/mcp/mcp_utils.dart';

/// 顯示高風險 AI 操作審批對話框；回傳 true 表示允許執行，false 表示拒絕或逾時
Future<bool> showAiApprovalDialog(
  BuildContext context,
  Map<String, dynamic> payload,
) async {
  final summary =
      payload['summary'] as String? ?? translate('AI requests a sensitive action');
  final rawSteps =
      (payload['steps'] as List? ?? const []).whereType<Map>().toList();
  final b64 = payload['screenshot_b64'] as String? ?? '';
  Uint8List? pngBytes;
  if (b64.isNotEmpty) {
    try {
      pngBytes = base64Decode(b64);
    } catch (_) {}
  }

  // 找出第一個含座標的步驟，於截圖上繪製紅點標記
  double? targetX;
  double? targetY;
  for (final s in rawSteps) {
    final x = s['x'];
    final y = s['y'];
    if (x is num && y is num) {
      targetX = x.toDouble().clamp(0.0, 1000.0);
      targetY = y.toDouble().clamp(0.0, 1000.0);
      break;
    }
  }

  final shown = Stopwatch()..start();
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _AiApprovalDialogBody(
      summary: summary,
      steps: rawSteps,
      pngBytes: pngBytes,
      targetX: targetX,
      targetY: targetY,
      shown: shown,
    ),
  );

  final allowed = await navigator
      .push(route)
      .then<bool>((v) => v ?? false)
      .timeout(const Duration(seconds: 60), onTimeout: () {
    if (route.isActive) navigator.removeRoute(route);
    return false;
  });
  return allowed;
}

class _AiApprovalDialogBody extends StatefulWidget {
  final String summary;
  final List<Map> steps;
  final Uint8List? pngBytes;
  final double? targetX;
  final double? targetY;
  final Stopwatch shown;

  const _AiApprovalDialogBody({
    required this.summary,
    required this.steps,
    required this.pngBytes,
    required this.targetX,
    required this.targetY,
    required this.shown,
  });

  @override
  State<_AiApprovalDialogBody> createState() => _AiApprovalDialogBodyState();
}

class _AiApprovalDialogBodyState extends State<_AiApprovalDialogBody> {
  /// 1 秒延遲倒數完成後才啟用允許按鈕，避免誤按
  bool _canAllow = false;
  Timer? _delayTimer;

  @override
  void initState() {
    super.initState();
    final remaining = mcpApprovalDelay - widget.shown.elapsed;
    if (remaining <= Duration.zero) {
      _canAllow = true;
    } else {
      _delayTimer = Timer(remaining, () {
        if (mounted) setState(() => _canAllow = true);
      });
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    super.dispose();
  }

  /// 格式化步驟說明，將換行字元明確標示避免隱藏執行命令
  String _describeStep(Map step) {
    final action = step['action']?.toString() ?? 'unknown';
    final effect = step['effect']?.toString() ?? 'none';
    final parts = <String>['[$effect] $action'];
    if (step['x'] is num && step['y'] is num) {
      parts.add('(${(step['x'] as num).round()}, ${(step['y'] as num).round()})');
    }
    if (step['to_x'] is num && step['to_y'] is num) {
      parts.add(
          '→ (${(step['to_x'] as num).round()}, ${(step['to_y'] as num).round()})');
    }
    if (step['text'] is String && (step['text'] as String).isNotEmpty) {
      final visible = (step['text'] as String)
          .replaceAll('\r\n', ' [Enter] ')
          .replaceAll('\n', ' [Enter] ')
          .replaceAll('\r', ' [Enter] ');
      parts.add('"$visible"');
    }
    return parts.join(' ');
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(false),
      },
      child: Focus(
        autofocus: true,
        child: AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.shield_outlined, color: Colors.orange),
              const SizedBox(width: 8),
              Text(translate('Confirm high-risk AI action')),
            ],
          ),
          content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.summary,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  if (widget.pngBytes != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: LayoutBuilder(
                        builder: (ctx, constraints) {
                          return Stack(
                            children: [
                              Image.memory(
                                widget.pngBytes!,
                                width: constraints.maxWidth,
                                fit: BoxFit.contain,
                              ),
                              if (widget.targetX != null &&
                                  widget.targetY != null)
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: CustomPaint(
                                      painter: _TargetMarkerPainter(
                                        normX: widget.targetX! / 1000.0,
                                        normY: widget.targetY! / 1000.0,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest
                          .withOpacity(0.5),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var i = 0; i < widget.steps.length; i++)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Text(
                              '${i + 1}. ${_describeStep(widget.steps[i])}',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(translate('Deny (Esc)')),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
                foregroundColor: Colors.white,
              ),
              onPressed: _canAllow
                  ? () {
                      if (widget.shown.elapsed < mcpApprovalDelay) return;
                      Navigator.of(context).pop(true);
                    }
                  : null,
              child: Text(
                  translate(_canAllow ? 'Allow action' : 'Please review…')),
            ),
          ],
        ),
      ),
    );
  }
}

/// 在審批截圖預覽上繪製紅色準星，標示 AI 即將點擊的位置
class _TargetMarkerPainter extends CustomPainter {
  final double normX;
  final double normY;

  _TargetMarkerPainter({required this.normX, required this.normY});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * normX, size.height * normY);
    final ringPaint = Paint()
      ..color = Colors.redAccent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    final fillPaint = Paint()
      ..color = Colors.redAccent.withOpacity(0.25)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 16, fillPaint);
    canvas.drawCircle(center, 16, ringPaint);
    canvas.drawLine(
        Offset(center.dx - 22, center.dy), Offset(center.dx + 22, center.dy), ringPaint);
    canvas.drawLine(
        Offset(center.dx, center.dy - 22), Offset(center.dx, center.dy + 22), ringPaint);
  }

  @override
  bool shouldRepaint(covariant _TargetMarkerPainter oldDelegate) =>
      oldDelegate.normX != normX || oldDelegate.normY != normY;
}
