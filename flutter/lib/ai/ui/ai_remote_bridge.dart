// 遠端視窗端 AI 狀態橋接：接收主視窗推播的任務狀態，並封裝呼叫主視窗啟動／停止任務
import 'dart:convert';
import 'dart:typed_data';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/main.dart' show kWindowId;

import 'ai_approval_dialog.dart';

/// 對話紀錄單筆項目（使用者指令、AI 回覆或錯誤訊息）
class AiChatEntry {
  final String role; // 'user' | 'assistant' | 'error'
  final String text;

  const AiChatEntry({required this.role, required this.text});
}

/// 遠端視窗指令列顯示用的 AI 任務狀態
class AiUiState {
  final bool running;
  final String status;
  final String? result;
  final String? error;

  /// 是否因達到單次最大輪數暫停而可點擊續跑
  final bool canContinue;

  /// 續跑按鈕顯示的輪數配額
  final int maxRounds;

  const AiUiState({
    this.running = false,
    this.status = '',
    this.result,
    this.error,
    this.canContinue = false,
    this.maxRounds = 20,
  });

  /// 從主視窗推播的 JSON Map 建立狀態物件
  factory AiUiState.fromJson(Map<String, dynamic> json) => AiUiState(
        running: json['running'] == true,
        status: json['status'] as String? ?? '',
        result: json['result'] as String?,
        error: json['error'] as String?,
        canContinue: json['can_continue'] == true,
        maxRounds: json['max_rounds'] is int ? json['max_rounds'] as int : 20,
      );
}

/// 遠端視窗單例：維護各 session 的 [AiUiState] 並負責與主視窗進行跨視窗通訊
class AiRemoteBridge {
  AiRemoteBridge._();
  static final AiRemoteBridge instance = AiRemoteBridge._();

  /// 依 sessionId 儲存對應的狀態通知器，讓不同分頁互不干擾
  final Map<String, ValueNotifier<AiUiState>> _states = {};

  /// 依 sessionId 儲存指令列展開狀態，供頂部工具列按鈕、右下角按鈕與快捷鍵同步切換
  final Map<String, ValueNotifier<bool>> _barExpanded = {};

  /// 依 sessionId 儲存對話紀錄，支援一般聊天式多輪檢視
  final Map<String, ValueNotifier<List<AiChatEntry>>> _history = {};

  /// 取得指定工作階段的狀態通知器（不存在時自動建立初始狀態）
  ValueNotifier<AiUiState> stateFor(String sessionId) =>
      _states.putIfAbsent(sessionId, () => ValueNotifier(const AiUiState()));

  /// 取得指定工作階段的對話紀錄通知器
  ValueNotifier<List<AiChatEntry>> historyFor(String sessionId) =>
      _history.putIfAbsent(
          sessionId, () => ValueNotifier<List<AiChatEntry>>(const []));

  /// 新增一筆對話紀錄至指定工作階段
  void appendHistory(String sessionId, AiChatEntry entry) {
    final notifier = historyFor(sessionId);
    notifier.value = [...notifier.value, entry];
  }

  /// 清空指定工作階段的對話紀錄與殘留狀態文字
  void clearHistory(String sessionId) {
    historyFor(sessionId).value = const [];
    final current = stateFor(sessionId).value;
    if (!current.running) {
      stateFor(sessionId).value = const AiUiState();
    }
  }

  /// 取得指定工作階段的指令列展開狀態通知器
  ValueNotifier<bool> barExpandedFor(String sessionId) =>
      _barExpanded.putIfAbsent(sessionId, () => ValueNotifier(false));

  /// 指定工作階段的 AI 指令列目前是否展開（用於暫停遠端鍵盤搶焦）
  bool isBarOpen(String sessionId) => _barExpanded[sessionId]?.value == true;

  /// 切換指定工作階段的 AI 指令列展開／收合
  void toggleBar(String sessionId) {
    final notifier = barExpandedFor(sessionId);
    notifier.value = !notifier.value;
  }

  /// 移除已關閉分頁的狀態通知器，避免記憶體殘留
  void disposeSession(String sessionId) {
    _states.remove(sessionId)?.dispose();
    _barExpanded.remove(sessionId)?.dispose();
    _history.remove(sessionId)?.dispose();
  }

  /// 處理主視窗透過 DesktopMultiWindow 推播的 `kWindowEventAiState`
  void handleStateEvent(dynamic arguments) {
    try {
      final json = arguments is String
          ? jsonDecode(arguments) as Map<String, dynamic>
          : (arguments as Map).cast<String, dynamic>();
      final sessionId = json['session_id'] as String? ?? '';
      if (sessionId.isEmpty) return;
      final next = AiUiState.fromJson(json);
      stateFor(sessionId).value = next;
      if (!next.running) {
        if (next.error != null && next.error!.trim().isNotEmpty) {
          appendHistory(
            sessionId,
            AiChatEntry(role: 'error', text: '${next.status}: ${next.error}'),
          );
        } else if (next.result != null && next.result!.trim().isNotEmpty) {
          appendHistory(
            sessionId,
            AiChatEntry(role: 'assistant', text: next.result!.trim()),
          );
        }
      }
    } catch (e) {
      debugPrint('Failed to parse AI state event: $e');
    }
  }

  /// 處理主視窗發來的高風險操作審批請求（`kWindowEventAiApprove`），回傳 `'allow'` 或 `'deny'`
  Future<String> handleApproveEvent(
      BuildContext context, dynamic arguments) async {
    try {
      final payload = arguments is String
          ? jsonDecode(arguments) as Map<String, dynamic>
          : (arguments as Map).cast<String, dynamic>();
      if (!context.mounted) return 'deny';
      final allowed = await showAiApprovalDialog(context, payload);
      return allowed ? 'allow' : 'deny';
    } catch (e) {
      debugPrint('Failed to handle AI approval event: $e');
      return 'deny';
    }
  }

  /// 向主視窗送出啟動 AI 任務請求
  Future<({bool accepted, String? error})> sendRun({
    required String sessionId,
    required String prompt,
    int display = 0,
    bool isMacRemote = false,
  }) async {
    final notifier = stateFor(sessionId);
    notifier.value = const AiUiState(running: true, status: 'Starting…');
    try {
      final raw = await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventAiRun,
        jsonEncode({
          'session_id': sessionId,
          'window_id': kWindowId,
          'prompt': prompt,
          'display': display,
          'is_mac_remote': isMacRemote,
        }),
      ).timeout(const Duration(seconds: 5));
      final map = raw is String
          ? jsonDecode(raw) as Map<String, dynamic>
          : (raw as Map).cast<String, dynamic>();
      final accepted = map['accepted'] == true;
      final error = map['error'] as String?;
      if (accepted) {
        appendHistory(sessionId, AiChatEntry(role: 'user', text: prompt));
      } else {
        final msg = error ?? 'Failed to start AI task.';
        notifier.value = AiUiState(
          running: false,
          status: 'Rejected',
          error: msg,
        );
        appendHistory(sessionId, AiChatEntry(role: 'error', text: msg));
      }
      return (accepted: accepted, error: error);
    } catch (e) {
      final msg = '$e';
      notifier.value = AiUiState(
        running: false,
        status: 'Error',
        error: msg,
      );
      return (accepted: false, error: msg);
    }
  }

  /// 向主視窗送出立即停止 AI 任務請求
  Future<void> sendStop(String sessionId) async {
    try {
      await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventAiStop,
        jsonEncode({'session_id': sessionId}),
      ).timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint('Failed to send AI stop request: $e');
    }
  }

  /// 將遠端視窗錄製的 WAV 語音送往主視窗進行 STT 辨識並自動執行指令
  Future<({bool accepted, String? transcript, String? error})> sendVoice({
    required String sessionId,
    required Uint8List wavBytes,
    int display = 0,
    bool isMacRemote = false,
  }) async {
    final notifier = stateFor(sessionId);
    notifier.value = const AiUiState(running: true, status: 'Transcribing…');
    try {
      final raw = await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventAiVoice,
        jsonEncode({
          'session_id': sessionId,
          'window_id': kWindowId,
          'wav_b64': base64Encode(wavBytes),
          'display': display,
          'is_mac_remote': isMacRemote,
        }),
      ).timeout(const Duration(seconds: 35));
      final map = raw is String
          ? jsonDecode(raw) as Map<String, dynamic>
          : (raw as Map).cast<String, dynamic>();
      final accepted = map['accepted'] == true;
      final transcript = map['transcript'] as String?;
      final error = map['error'] as String?;
      if (accepted && transcript != null && transcript.trim().isNotEmpty) {
        appendHistory(
            sessionId, AiChatEntry(role: 'user', text: transcript.trim()));
      } else if (!accepted) {
        final msg = error ?? 'Failed to start voice command.';
        notifier.value = AiUiState(
          running: false,
          status: 'Speech Error',
          error: msg,
        );
        appendHistory(sessionId, AiChatEntry(role: 'error', text: msg));
      }
      return (accepted: accepted, transcript: transcript, error: error);
    } catch (e) {
      final msg = '$e';
      notifier.value = AiUiState(
        running: false,
        status: 'Speech Error',
        error: msg,
      );
      return (accepted: false, transcript: null, error: msg);
    }
  }

  /// 向主視窗送出續跑請求（達最大輪數暫停後，延續原對話脈絡再跑一輪配額）
  Future<({bool accepted, String? error})> sendContinue(
      String sessionId) async {
    final notifier = stateFor(sessionId);
    notifier.value = const AiUiState(running: true, status: 'Continuing…');
    try {
      final raw = await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventAiContinue,
        jsonEncode({
          'session_id': sessionId,
          'window_id': kWindowId,
        }),
      ).timeout(const Duration(seconds: 5));
      final map = raw is String
          ? jsonDecode(raw) as Map<String, dynamic>
          : (raw as Map).cast<String, dynamic>();
      final accepted = map['accepted'] == true;
      final maxRounds =
          map['max_rounds'] is int ? map['max_rounds'] as int : 20;
      final error = map['error'] as String?;
      if (accepted) {
        appendHistory(
          sessionId,
          AiChatEntry(
            role: 'user',
            text: translate('Continue (+{} rounds)')
                .replaceFirst('{}', '$maxRounds'),
          ),
        );
      } else {
        final msg = error ?? 'Failed to continue AI task.';
        notifier.value = AiUiState(
          running: false,
          status: 'Rejected',
          error: msg,
        );
        appendHistory(sessionId, AiChatEntry(role: 'error', text: msg));
      }
      return (accepted: accepted, error: error);
    } catch (e) {
      final msg = '$e';
      notifier.value = AiUiState(
        running: false,
        status: 'Error',
        error: msg,
      );
      return (accepted: false, error: msg);
    }
  }
}
