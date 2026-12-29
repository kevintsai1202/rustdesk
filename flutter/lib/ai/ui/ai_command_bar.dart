// 遠端桌面視窗懸浮 AI 指令列（文字／語音收音、即時狀態、紅色 Stop 按鈕、Ctrl+Shift+Space 切換）
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';

import '../ai_voice_recorder.dart';
import 'ai_remote_bridge.dart';

/// 掛載於 RemotePage 的懸浮 AI 指令列，僅在啟用 `enable-ai-agent` 時顯示
class AiCommandBar extends StatefulWidget {
  final FFI ffi;

  const AiCommandBar({Key? key, required this.ffi}) : super(key: key);

  @override
  State<AiCommandBar> createState() => _AiCommandBarState();
}

class _AiCommandBarState extends State<AiCommandBar> {
  /// 指令輸入框控制器
  final TextEditingController _controller = TextEditingController();

  /// 指令輸入框焦點（展開時自動聚焦）
  final FocusNode _focusNode = FocusNode();

  /// 指令列是否展開（預設收合為角落小按鈕，可按 Ctrl+Shift+Space 或點擊切換）
  bool _expanded = false;

  /// 桌面端麥克風錄音器
  final DesktopAiVoiceRecorder _recorder = DesktopAiVoiceRecorder();

  /// 是否正在收音與已收音秒數計時器
  bool _recording = false;
  int _recordSeconds = 0;
  Timer? _recordTimer;

  String get _sessionId => widget.ffi.sessionId.toString();

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleGlobalKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleGlobalKey);
    _recordTimer?.cancel();
    if (_recorder.isRecording) {
      unawaited(_recorder.cancel());
    }
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 全域快捷鍵：Ctrl + Shift + Space 切換指令列顯示（避開中文輸入法常用的 Ctrl + Space）
  bool _handleGlobalKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.space) return false;
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final hasCtrl = pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight);
    final hasShift = pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight);
    if (!hasCtrl || !hasShift) return false;
    if (!mainGetLocalBoolOptionSync(kOptionEnableAiAgent)) return false;
    setState(() => _expanded = !_expanded);
    if (_expanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusNode.requestFocus();
      });
    }
    return true;
  }

  /// 送出自然語言指令至主視窗執行
  Future<void> _submit() async {
    final prompt = _controller.text.trim();
    if (prompt.isEmpty) return;
    final pi = widget.ffi.ffiModel.pi;
    final isMacRemote = pi.platform == kPeerPlatformMacOS;
    final display = pi.currentDisplay;
    await AiRemoteBridge.instance.sendRun(
      sessionId: _sessionId,
      prompt: prompt,
      display: display,
      isMacRemote: isMacRemote,
    );
  }

  /// 立即中止進行中的 AI 任務
  Future<void> _stop() async {
    await AiRemoteBridge.instance.sendStop(_sessionId);
  }

  /// 切換麥克風收音：開始錄音 → 再按一次停止並送往主視窗進行語音轉文字與執行
  Future<void> _toggleVoice() async {
    if (_recording) {
      _recordTimer?.cancel();
      _recordTimer = null;
      setState(() => _recording = false);
      try {
        final wavBytes = await _recorder.stop();
        final pi = widget.ffi.ffiModel.pi;
        final res = await AiRemoteBridge.instance.sendVoice(
          sessionId: _sessionId,
          wavBytes: wavBytes,
          display: pi.currentDisplay,
          isMacRemote: pi.platform == kPeerPlatformMacOS,
        );
        if (mounted &&
            res.transcript != null &&
            res.transcript!.trim().isNotEmpty) {
          _controller.text = res.transcript!;
        }
      } catch (e) {
        AiRemoteBridge.instance.stateFor(_sessionId).value = AiUiState(
          running: false,
          status: 'Mic Error',
          error: '$e',
        );
      }
      return;
    }

    try {
      await _recorder.start();
      if (!mounted) return;
      setState(() {
        _recording = true;
        _recordSeconds = 0;
      });
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _recordSeconds++);
      });
    } catch (e) {
      AiRemoteBridge.instance.stateFor(_sessionId).value = AiUiState(
        running: false,
        status: 'Mic Error',
        error: '$e',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!mainGetLocalBoolOptionSync(kOptionEnableAiAgent)) {
      return const Offstage();
    }
    final stateNotifier = AiRemoteBridge.instance.stateFor(_sessionId);
    return ValueListenableBuilder<AiUiState>(
      valueListenable: stateNotifier,
      builder: (context, state, _) {
        if (!_expanded && !state.running) {
          return Positioned(
            bottom: 16,
            right: 16,
            child: Tooltip(
              message: 'AI Command (Ctrl+Shift+Space)',
              child: FloatingActionButton.small(
                heroTag: 'ai-cmd-$_sessionId',
                onPressed: () {
                  setState(() => _expanded = true);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _focusNode.requestFocus();
                  });
                },
                child: const Icon(Icons.auto_awesome, size: 18),
              ),
            ),
          );
        }

        return Positioned(
          bottom: 16,
          left: 0,
          right: 0,
          child: Center(
            child: Material(
              elevation: 8,
              borderRadius: BorderRadius.circular(12),
              color: Theme.of(context).colorScheme.surface.withOpacity(0.95),
              child: Container(
                width: 560,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.auto_awesome, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: _controller,
                            focusNode: _focusNode,
                            enabled: !state.running && !_recording,
                            decoration: InputDecoration(
                              hintText: _recording
                                  ? '錄音中…（${_recordSeconds}s，再按一次麥克風送出）'
                                  : '輸入 AI 指令或按麥克風說話（例如：打開記事本並輸入 hello）',
                              isDense: true,
                              border: InputBorder.none,
                            ),
                            onSubmitted: (_) => _submit(),
                          ),
                        ),
                        if (!state.running)
                          IconButton(
                            tooltip: _recording ? '停止錄音並送出' : '語音輸入',
                            icon: Icon(
                              _recording ? Icons.mic : Icons.mic_none,
                              size: 20,
                              color: _recording ? Colors.redAccent : null,
                            ),
                            onPressed: _toggleVoice,
                          ),
                        if (state.running)
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.red,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 8),
                            ),
                            onPressed: _stop,
                            icon: const Icon(Icons.stop, size: 16),
                            label: const Text('Stop'),
                          )
                        else
                          IconButton(
                            tooltip: 'Send',
                            icon: const Icon(Icons.send, size: 18),
                            onPressed: _recording ? null : _submit,
                          ),
                        IconButton(
                          tooltip: 'Hide (Ctrl+Shift+Space)',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => setState(() => _expanded = false),
                        ),
                      ],
                    ),
                    if (state.status.isNotEmpty ||
                        state.result != null ||
                        state.error != null) ...[
                      const Divider(height: 10),
                      Text(
                        state.error != null
                            ? '${state.status}: ${state.error}'
                            : (state.result ?? state.status),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: state.error != null
                              ? Colors.redAccent
                              : Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.color,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
