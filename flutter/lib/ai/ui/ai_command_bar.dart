// 遠端桌面視窗懸浮可拖曳 AI 對話視窗（送出後自動清空、加大可捲動結果區、支援 Markdown 粗體與一鍵複製）
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../ai_voice_recorder.dart';
import 'ai_remote_bridge.dart';

/// 標準桌面麥克風錄音器：Windows / macOS 使用 Rust 原生 cpal，Linux 使用標準 arecord
class _NativeOrDesktopVoiceRecorder implements AiVoiceRecorder {
  final LinuxArecordVoiceRecorder _linuxRecorder = LinuxArecordVoiceRecorder();
  bool _recording = false;

  bool get _useNative => Platform.isWindows || Platform.isMacOS;

  @override
  bool get isRecording => _useNative ? _recording : _linuxRecorder.isRecording;

  @override
  Future<void> start() async {
    if (!_useNative) {
      await _linuxRecorder.start();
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
      return _linuxRecorder.stop();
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
      await _linuxRecorder.cancel();
      return;
    }
    _recording = false;
    await bind.mainAiVoiceCancel();
  }
}

/// 掛載於 RemotePage 外層 Stack 的可拖曳懸浮 AI 對話視窗，僅在啟用 `enable-ai-agent` 時顯示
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

  /// 對話紀錄捲動控制器（新訊息自動捲到底部）
  final ScrollController _scrollController = ScrollController();

  /// 麥克風錄音器（Windows / macOS 使用原生 WASAPI / CoreAudio，Linux 使用 arecord）
  final _NativeOrDesktopVoiceRecorder _recorder =
      _NativeOrDesktopVoiceRecorder();

  /// 是否正在收音與已收音秒數計時器
  bool _recording = false;
  int _recordSeconds = 0;
  Timer? _recordTimer;

  /// 使用者拖曳後的自訂視窗位置（null 時預設停靠於畫面下方置中）
  Offset? _panelPos;

  String get _sessionId => widget.ffi.sessionId.toString();

  ValueNotifier<bool> get _expandedNotifier =>
      AiRemoteBridge.instance.barExpandedFor(_sessionId);

  ValueNotifier<List<AiChatEntry>> get _historyNotifier =>
      AiRemoteBridge.instance.historyFor(_sessionId);

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleGlobalKey);
    _expandedNotifier.addListener(_onExpandedChanged);
    _focusNode.addListener(_onFocusChanged);
    _historyNotifier.addListener(_scrollToBottom);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleGlobalKey);
    _expandedNotifier.removeListener(_onExpandedChanged);
    _focusNode.removeListener(_onFocusChanged);
    _historyNotifier.removeListener(_scrollToBottom);
    _recordTimer?.cancel();
    if (_recorder.isRecording) {
      unawaited(_recorder.cancel());
    }
    _scrollController.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 有新對話訊息時自動捲動至底部
  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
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
      'ctrl+shift+k' => hasCtrl &&
          hasShift &&
          !hasAlt &&
          event.logicalKey == LogicalKeyboardKey.keyK,
      'alt+shift+a' => hasAlt &&
          hasShift &&
          !hasCtrl &&
          event.logicalKey == LogicalKeyboardKey.keyA,
      _ => hasCtrl &&
          hasAlt &&
          !hasShift &&
          event.logicalKey == LogicalKeyboardKey.keyA,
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
      'none' => translate('Hotkey disabled'),
      _ => 'Ctrl+Alt+A',
    };
  }

  /// 格式化麥克風收音錯誤訊息
  String _formatMicError(Object err) => '$err';

  /// 送出自然語言指令至主視窗執行；送出成功後立刻清空輸入框（比照一般對話介面）
  Future<void> _submit() async {
    final prompt = _controller.text.trim();
    if (prompt.isEmpty) return;
    final pi = widget.ffi.ffiModel.pi;
    final isMacRemote = pi.platform == kPeerPlatformMacOS;
    final display = pi.currentDisplay;
    final res = await AiRemoteBridge.instance.sendRun(
      sessionId: _sessionId,
      prompt: prompt,
      display: display,
      isMacRemote: isMacRemote,
    );
    if (mounted && res.accepted) {
      _controller.clear();
    }
  }

  /// 立即中止進行中的 AI 任務
  Future<void> _stop() async {
    await AiRemoteBridge.instance.sendStop(_sessionId);
  }

  /// 達最大輪數暫停時，保留脈絡再續跑一輪配額
  Future<void> _continueTask() async {
    await AiRemoteBridge.instance.sendContinue(_sessionId);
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
        if (mounted && res.accepted) {
          _controller.clear();
        }
      } catch (e) {
        final msg = _formatMicError(e);
        AiRemoteBridge.instance.stateFor(_sessionId).value = AiUiState(
          running: false,
          status: 'Mic Error',
          error: msg,
        );
        AiRemoteBridge.instance.appendHistory(
          _sessionId,
          AiChatEntry(role: 'error', text: 'Mic Error: $msg'),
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
      final msg = _formatMicError(e);
      AiRemoteBridge.instance.stateFor(_sessionId).value = AiUiState(
        running: false,
        status: 'Mic Error',
        error: msg,
      );
      AiRemoteBridge.instance.appendHistory(
        _sessionId,
        AiChatEntry(role: 'error', text: 'Mic Error: $msg'),
      );
    }
  }

  /// 解析基本 Markdown 粗體（`**文字**`）為可選取的富文字，讓長篇回覆更好讀
  TextSpan _buildRichText(String text, TextStyle baseStyle) {
    final spans = <TextSpan>[];
    final pattern = RegExp(r'\*\*(.+?)\*\*');
    var last = 0;
    for (final m in pattern.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      spans.add(TextSpan(
        text: m.group(1),
        style: baseStyle.copyWith(fontWeight: FontWeight.w700),
      ));
      last = m.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last)));
    }
    return TextSpan(style: baseStyle, children: spans);
  }

  /// 繪製單筆對話氣泡（使用者指令、AI 回覆含一鍵複製、或錯誤訊息）
  Widget _buildChatBubble(BuildContext context, AiChatEntry entry) {
    final theme = Theme.of(context);
    final isUser = entry.role == 'user';
    final isError = entry.role == 'error';

    if (isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 480),
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withOpacity(0.14),
            borderRadius: BorderRadius.circular(10),
          ),
          child: SelectableText(
            entry.text,
            style: TextStyle(
              fontSize: 13.5,
              height: 1.45,
              color: theme.colorScheme.onSurface,
            ),
          ),
        ),
      );
    }

    final textColor =
        isError ? Colors.redAccent : theme.colorScheme.onSurface;
    final bgColor = isError
        ? Colors.redAccent.withOpacity(0.08)
        : theme.colorScheme.surfaceContainerHighest.withOpacity(0.55);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: isError
            ? Border.all(color: Colors.redAccent.withOpacity(0.35))
            : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: SelectableText.rich(
              _buildRichText(
                entry.text,
                TextStyle(
                  fontSize: 13.5,
                  height: 1.55,
                  color: textColor,
                ),
              ),
            ),
          ),
          if (!isError)
            IconButton(
              tooltip: translate('Copy reply'),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              icon: Icon(
                Icons.copy_rounded,
                size: 15,
                color: theme.colorScheme.onSurface.withOpacity(0.6),
              ),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: entry.text));
                showToast(translate('Copied'));
              },
            ),
        ],
      ),
    );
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
                message: translate('Open AI command bar ({})')
                    .replaceFirst('{}', _hotkeyLabel()),
                child: FloatingActionButton.extended(
                  heroTag: 'ai-cmd-$_sessionId',
                  onPressed: () => _expandedNotifier.value = true,
                  icon: const Icon(Icons.auto_awesome, size: 18),
                  label: Text(translate('AI command')),
                ),
              ),
            );
          }

          return Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final maxW = constraints.maxWidth;
                final maxH = constraints.maxHeight;
                final panelWidth = math.min(640.0, math.max(320.0, maxW - 32));
                final estimatedHeight = _historyNotifier.value.isEmpty
                    ? 140.0
                    : math.min(480.0, maxH - 40);

                // 預設停靠在視窗下方置中；使用者拖曳後維持在安全邊界內
                final defaultLeft = (maxW - panelWidth) / 2;
                final defaultTop =
                    math.max(16.0, maxH - estimatedHeight - 24.0);
                final left = (_panelPos?.dx ?? defaultLeft)
                    .clamp(8.0, math.max(8.0, maxW - panelWidth - 8.0))
                    .toDouble();
                final top = (_panelPos?.dy ?? defaultTop)
                    .clamp(8.0, math.max(8.0, maxH - 120.0))
                    .toDouble();

                return Stack(
                  children: [
                    Positioned(
                      left: left,
                      top: top,
                      child: Material(
                        elevation: 12,
                        borderRadius: BorderRadius.circular(14),
                        color: Theme.of(context)
                            .colorScheme
                            .surface
                            .withOpacity(0.97),
                        child: Container(
                          width: panelWidth,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: Theme.of(context)
                                  .dividerColor
                                  .withOpacity(0.35),
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // 可拖曳標題列
                              MouseRegion(
                                cursor: SystemMouseCursors.grab,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onPanUpdate: (details) {
                                    setState(() {
                                      final curLeft = _panelPos?.dx ?? left;
                                      final curTop = _panelPos?.dy ?? top;
                                      _panelPos = Offset(
                                        (curLeft + details.delta.dx)
                                            .clamp(
                                              8.0,
                                              math.max(
                                                  8.0, maxW - panelWidth - 8.0),
                                            )
                                            .toDouble(),
                                        (curTop + details.delta.dy)
                                            .clamp(
                                              8.0,
                                              math.max(8.0, maxH - 120.0),
                                            )
                                            .toDouble(),
                                      );
                                    });
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.fromLTRB(
                                        12, 8, 6, 8),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .surfaceContainerHighest
                                          .withOpacity(0.45),
                                      borderRadius:
                                          const BorderRadius.vertical(
                                        top: Radius.circular(14),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        const Icon(Icons.drag_indicator,
                                            size: 16),
                                        const SizedBox(width: 4),
                                        const Icon(Icons.auto_awesome,
                                            size: 16),
                                        const SizedBox(width: 6),
                                        Text(
                                          translate(
                                              'AI remote assistant (drag to move)'),
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        const Spacer(),
                                        if (state.running &&
                                            state.status.isNotEmpty)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                                right: 8),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const SizedBox(
                                                  width: 12,
                                                  height: 12,
                                                  child:
                                                      CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  ),
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  state.status,
                                                  style: const TextStyle(
                                                      fontSize: 12),
                                                ),
                                              ],
                                            ),
                                          ),
                                        IconButton(
                                          tooltip:
                                              translate('Clear conversation'),
                                          visualDensity: VisualDensity.compact,
                                          icon: const Icon(
                                              Icons.delete_outline,
                                              size: 17),
                                          onPressed: () => AiRemoteBridge
                                              .instance
                                              .clearHistory(_sessionId),
                                        ),
                                        IconButton(
                                          tooltip: translate('Hide ({})')
                                              .replaceFirst(
                                                  '{}', _hotkeyLabel()),
                                          visualDensity: VisualDensity.compact,
                                          icon: const Icon(Icons.close,
                                              size: 18),
                                          onPressed: () =>
                                              _expandedNotifier.value = false,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),

                              // 加大可捲動的對話與結果呈現區
                              ValueListenableBuilder<List<AiChatEntry>>(
                                valueListenable: _historyNotifier,
                                builder: (context, history, _) {
                                  if (history.isEmpty) {
                                    return const SizedBox.shrink();
                                  }
                                  return ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxHeight:
                                          math.min(340.0, maxH * 0.48),
                                    ),
                                    child: ListView.builder(
                                      controller: _scrollController,
                                      shrinkWrap: true,
                                      padding: const EdgeInsets.fromLTRB(
                                          14, 12, 14, 4),
                                      itemCount: history.length,
                                      itemBuilder: (ctx, idx) =>
                                          _buildChatBubble(ctx, history[idx]),
                                    ),
                                  );
                                },
                              ),

                              // 達最大輪數暫停時顯示一鍵續跑列
                              if (!state.running && state.canContinue)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .primary
                                        .withOpacity(0.08),
                                    border: Border(
                                      top: BorderSide(
                                        color: Theme.of(context)
                                            .dividerColor
                                            .withOpacity(0.3),
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.pause_circle_outline,
                                          size: 16),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          translate(
                                              'Reached max rounds; continue with current context'),
                                          style:
                                              const TextStyle(fontSize: 12.5),
                                        ),
                                      ),
                                      ElevatedButton.icon(
                                        onPressed: _continueTask,
                                        icon: const Icon(Icons.play_arrow,
                                            size: 16),
                                        label: Text(
                                          translate('Continue (+{} rounds)')
                                              .replaceFirst(
                                                  '{}', '${state.maxRounds}'),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),

                              const Divider(height: 1),

                              // 底部輸入列（送出成功後自動清空）
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: TextField(
                                        controller: _controller,
                                        focusNode: _focusNode,
                                        enabled: !state.running && !_recording,
                                        style: const TextStyle(fontSize: 14),
                                        decoration: InputDecoration(
                                          hintText: _recording
                                              ? translate(
                                                      'Recording… ({}s, click mic again to send)')
                                                  .replaceFirst(
                                                      '{}', '$_recordSeconds')
                                              : translate(
                                                  'Enter AI command (Press Enter to send)'),
                                          isDense: true,
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                                  horizontal: 10, vertical: 10),
                                          border: OutlineInputBorder(
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            borderSide: BorderSide.none,
                                          ),
                                          filled: true,
                                        ),
                                        onSubmitted: (_) => _submit(),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    if (!state.running)
                                      IconButton(
                                        tooltip: translate(_recording
                                            ? 'Stop recording and send'
                                            : 'Voice input'),
                                        icon: Icon(
                                          _recording
                                              ? Icons.mic
                                              : Icons.mic_none,
                                          size: 20,
                                          color: _recording
                                              ? Colors.redAccent
                                              : null,
                                        ),
                                        onPressed: _toggleVoice,
                                      ),
                                    if (state.running)
                                      ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: Colors.red,
                                          foregroundColor: Colors.white,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 12, vertical: 10),
                                        ),
                                        onPressed: _stop,
                                        icon: const Icon(Icons.stop, size: 16),
                                        label: Text(translate('Stop')),
                                      )
                                    else
                                      IconButton(
                                        tooltip: translate('Send command'),
                                        icon: const Icon(Icons.send_rounded,
                                            size: 20),
                                        onPressed: _recording ? null : _submit,
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          );
        },
      ),
    );
  }
}
