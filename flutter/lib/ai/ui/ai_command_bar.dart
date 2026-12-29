// 遠端桌面視窗懸浮 AI 指令列（文字／語音收音、即時狀態、紅色 Stop 按鈕、可自訂快捷鍵切換）
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../ai_voice_recorder.dart';
import 'ai_remote_bridge.dart';

/// 優先走 Rust 原生 cpal（Windows WASAPI / macOS CoreAudio 共享模式），Linux 回退至 arecord
class _NativeOrDesktopVoiceRecorder implements AiVoiceRecorder {
  final DesktopAiVoiceRecorder _fallback = DesktopAiVoiceRecorder();
  bool _recording = false;

  bool get _useNative => Platform.isWindows || Platform.isMacOS;

  @override
  bool get isRecording => _useNative ? _recording : _fallback.isRecording;

  @override
  Future<void> start() async {
    if (!_useNative) {
      await _fallback.start();
      return;
    }
    final err = await bind.mainAiVoiceStart();
    if (err.isNotEmpty) {
      throw StateError(err);
    }
    _recording = true;
  }

  @override
  Future<Uint8List> stop() async {
    if (!_useNative) {
      return _fallback.stop();
    }
    _recording = false;
    final res = await bind.mainAiVoiceStop();
    if (res.startsWith('OK:')) {
      return base64Decode(res.substring(3));
    }
    final msg = res.startsWith('ERR:') ? res.substring(4) : res;
    throw StateError(msg.isEmpty ? 'Failed to capture microphone audio.' : msg);
  }

  @override
  Future<void> cancel() async {
    if (!_useNative) {
      await _fallback.cancel();
      return;
    }
    _recording = false;
    await bind.mainAiVoiceCancel();
  }
}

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

  /// 麥克風錄音器（Windows / macOS 使用原生 WASAPI / CoreAudio，Linux 使用 arecord）
  final _NativeOrDesktopVoiceRecorder _recorder =
      _NativeOrDesktopVoiceRecorder();

  /// 是否正在收音與已收音秒數計時器
  bool _recording = false;
  int _recordSeconds = 0;
  Timer? _recordTimer;

  String get _sessionId => widget.ffi.sessionId.toString();

  ValueNotifier<bool> get _expandedNotifier =>
      AiRemoteBridge.instance.barExpandedFor(_sessionId);

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleGlobalKey);
    _expandedNotifier.addListener(_onExpandedChanged);
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleGlobalKey);
    _expandedNotifier.removeListener(_onExpandedChanged);
    _focusNode.removeListener(_onFocusChanged);
    _recordTimer?.cancel();
    if (_recorder.isRecording) {
      unawaited(_recorder.cancel());
    }
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 輸入框取得焦點時，確保原生遠端鍵盤攔截已暫停
  void _onFocusChanged() {
    if (_focusNode.hasFocus) {
      widget.ffi.inputModel.enterOrLeave(false);
    }
  }

  /// 展開時釋放遠端鍵盤攔截並將焦點移入指令輸入框
  void _onExpandedChanged() {
    if (_expandedNotifier.value && mounted) {
      widget.ffi.inputModel.enterOrLeave(false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusNode.requestFocus();
      });
    }
  }

  /// 全域快捷鍵：依設定選項切換指令列顯示（預設 Ctrl+Alt+A，避免與 Claude 的 Ctrl+Shift+Space 衝突）
  bool _handleGlobalKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final hotkey = _currentHotkeyId();
    if (hotkey == 'none') return false;
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final hasCtrl = pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight);
    final hasAlt = pressed.contains(LogicalKeyboardKey.altLeft) ||
        pressed.contains(LogicalKeyboardKey.altRight);
    final hasShift = pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight);
    final matched = switch (hotkey) {
      'ctrl+shift+k' =>
        hasCtrl && hasShift && !hasAlt && event.logicalKey == LogicalKeyboardKey.keyK,
      'alt+shift+a' =>
        hasAlt && hasShift && !hasCtrl && event.logicalKey == LogicalKeyboardKey.keyA,
      _ => // ctrl+alt+a（預設）
        hasCtrl && hasAlt && !hasShift && event.logicalKey == LogicalKeyboardKey.keyA,
    };
    if (!matched) return false;
    if (!mainGetLocalBoolOptionSync(kOptionEnableAiAgent)) return false;
    AiRemoteBridge.instance.toggleBar(_sessionId);
    return true;
  }

  /// 讀取目前設定的快捷鍵識別碼
  String _currentHotkeyId() {
    final raw = bind.mainGetLocalOption(key: kOptionAiHotkey).trim();
    return raw.isEmpty ? 'ctrl+alt+a' : raw;
  }

  /// 將快捷鍵識別碼轉成顯示用文字
  String _hotkeyLabel() {
    return switch (_currentHotkeyId()) {
      'ctrl+shift+k' => 'Ctrl+Shift+K',
      'alt+shift+a' => 'Alt+Shift+A',
      'none' => '已停用熱鍵',
      _ => 'Ctrl+Alt+A',
    };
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
    return ValueListenableBuilder<bool>(
      valueListenable: _expandedNotifier,
      builder: (context, expanded, _) => ValueListenableBuilder<AiUiState>(
        valueListenable: stateNotifier,
        builder: (context, state, _) {
          if (!expanded && !state.running) {
            return Positioned(
              bottom: 16,
              right: 16,
              child: Tooltip(
                message: '開啟 AI 指令列 (${_hotkeyLabel()})',
                child: FloatingActionButton.extended(
                  heroTag: 'ai-cmd-$_sessionId',
                  onPressed: () => _expandedNotifier.value = true,
                  icon: const Icon(Icons.auto_awesome, size: 18),
                  label: const Text('AI 指令'),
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
                          tooltip: '隱藏 (${_hotkeyLabel()})',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => _expandedNotifier.value = false,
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
      ),
    );
  }
}
