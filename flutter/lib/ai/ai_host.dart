// 主視窗單例：橋接 DesktopMultiWindow 事件與純邏輯的 [AiHostController]
import 'dart:async';
import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mcp/mcp_manager.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:uuid/uuid.dart';

import 'ai_agent_loop.dart';
import 'ai_host_controller.dart';
import 'ai_provider.dart';
import 'ai_safety.dart';
import 'ai_stt.dart';
import 'ai_web_search.dart';

export 'ai_host_controller.dart';

/// 解析本機選項中的審批模式字串，預設回傳 [AiReviewMode.matters]
AiReviewMode parseAiReviewMode(String raw) {
  switch (raw.trim()) {
    case 'all':
      return AiReviewMode.all;
    case 'never':
      return AiReviewMode.never;
    case 'matters':
    default:
      return AiReviewMode.matters;
  }
}

/// 解析本機選項中的單次任務最大輪數（非法或空白時回退至預設 20，並限制於安全區間內）
int parseAiMaxRounds(String raw) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null) return kAiMaxRounds;
  return parsed.clamp(kAiMinConfigurableRounds, kAiMaxConfigurableRounds);
}

/// 主視窗單例：負責讀取本機設定、共用 [McpServerManager.instance.backend] 並與遠端視窗通訊
class AiHostManager {
  AiHostManager._();
  static final AiHostManager instance = AiHostManager._();

  /// 核心任務控制器實例
  late final AiHostController controller = AiHostController(
    backendProvider: () => McpServerManager.instance.backend,
    configProvider: _readProviderConfig,
    grantProvider: (sessionId) =>
        bind.sessionGetAgentControl(sessionId: UuidValue(sessionId)),
    reviewModeProvider: () => parseAiReviewMode(
      bind.mainGetLocalOption(key: kOptionAiReviewMode),
    ),
    maxRoundsProvider: () => parseAiMaxRounds(
      bind.mainGetLocalOption(key: kOptionAiMaxRounds),
    ),
    webSearchProvider: _createWebSearchClient,
    requestApproval: _requestRemoteApproval,
    sttClientProvider: _createSttClient,
    notifyRemote: _notifyRemoteWindow,
  );

  /// 依本機設定建立背景上網搜尋用戶端（預設啟用，僅明確設為 'N' 時停用）
  AiWebSearchClient? _createWebSearchClient() {
    final enabledRaw =
        bind.mainGetLocalOption(key: kOptionAiEnableWebSearch).trim();
    if (enabledRaw == 'N') return null;
    final customUrl =
        bind.mainGetLocalOption(key: kOptionAiWebSearchUrl).trim();
    return AiWebSearchClient(customSearchUrl: customUrl);
  }

  /// 依本機設定建立語音轉文字用戶端（預設本機 whisper-server；僅明確選用時使用 Groq）
  AiSttClient _createSttClient() {
    final rawMode = bind.mainGetLocalOption(key: kOptionAiSttMode).trim();
    final mode = rawMode == 'groq'
        ? AiSttMode.groqWhisper
        : AiSttMode.localWhisper;
    final localUrl = bind.mainGetLocalOption(key: kOptionAiSttLocalUrl).trim();
    final groqKey = bind.mainGetLocalOption(key: kOptionAiGroqKey).trim();
    final language = bind.mainGetLocalOption(key: kOptionAiSttLanguage).trim();
    return WhisperSttClient(
      AiSttConfig(
        mode: mode,
        localUrl: localUrl.isEmpty
            ? 'http://127.0.0.1:8178/inference'
            : localUrl,
        groqApiKey: groqKey,
        language: language.isEmpty ? 'auto' : language,
      ),
    );
  }

  /// 從本機選項讀取目前的 AI Provider 設定（Phase 2B 會改接加密金鑰儲存）
  AiProviderConfig? _readProviderConfig() {
    final baseUrl = bind.mainGetLocalOption(key: kOptionAiBaseUrl).trim();
    final model = bind.mainGetLocalOption(key: kOptionAiModel).trim();
    final apiKey = bind.mainGetLocalOption(key: kOptionAiApiKey).trim();
    if (baseUrl.isEmpty || model.isEmpty) {
      return null;
    }
    return AiProviderConfig(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
    );
  }

  /// 將任務狀態透過 DesktopMultiWindow 推送給指定的遠端視窗
  Future<void> _notifyRemoteWindow(
      int windowId, AiTaskStatePayload state) async {
    await DesktopMultiWindow.invokeMethod(
      windowId,
      kWindowEventAiState,
      jsonEncode(state.toJson()),
    ).timeout(const Duration(seconds: 3));
  }

  /// 向遠端視窗送出高風險操作審批請求並等待使用者回應（預設 65 秒逾時即拒絕）
  Future<bool> _requestRemoteApproval(
      int windowId, AiApprovalRequest request) async {
    try {
      final payload = {
        'session_id': request.sessionId,
        'summary': request.summary,
        'screenshot_b64': base64Encode(request.screenshot),
        'steps': [
          for (final s in request.steps)
            {
              'action': s.action,
              'effect': s.effect.name,
              if (s.x != null) 'x': s.x,
              if (s.y != null) 'y': s.y,
              if (s.toX != null) 'to_x': s.toX,
              if (s.toY != null) 'to_y': s.toY,
              if (s.text != null) 'text': s.text,
              if (s.dy != null) 'dy': s.dy,
              if (s.waitMs != null) 'wait_ms': s.waitMs,
            },
        ],
      };
      final reply = await DesktopMultiWindow.invokeMethod(
        windowId,
        kWindowEventAiApprove,
        jsonEncode(payload),
      ).timeout(const Duration(seconds: 65));
      return reply == true || reply == 'allow';
    } catch (_) {
      return false;
    }
  }

  /// 處理遠端視窗發來的 `kWindowEventAiRun` 呼叫
  Future<String> handleRunCall(dynamic arguments, int fromWindowId) async {
    final args = arguments is String
        ? jsonDecode(arguments) as Map<String, dynamic>
        : (arguments as Map).cast<String, dynamic>();
    final sessionId = args['session_id'] as String? ?? '';
    final prompt = args['prompt'] as String? ?? '';
    final display = args['display'] is int ? args['display'] as int : 0;
    final isMacRemote = args['is_mac_remote'] == true;
    final windowId =
        args['window_id'] is int ? args['window_id'] as int : fromWindowId;

    // 確保 backend 已啟動（若使用者剛切換選項）
    if (McpServerManager.instance.backend == null) {
      await McpServerManager.instance.sync();
    }

    final res = await controller.startTask(
      sessionId: sessionId,
      windowId: windowId,
      prompt: prompt,
      display: display,
      isMacRemote: isMacRemote,
    );
    return jsonEncode({
      'accepted': res.accepted,
      if (res.error != null) 'error': res.error,
    });
  }

  /// 處理遠端視窗發來的 `kWindowEventAiStop` 呼叫
  Future<void> handleStopCall(dynamic arguments) async {
    final args = arguments is String
        ? jsonDecode(arguments) as Map<String, dynamic>
        : (arguments as Map).cast<String, dynamic>();
    final sessionId = args['session_id'] as String? ?? '';
    if (sessionId.isNotEmpty) {
      await controller.stopTask(sessionId);
    }
  }

  /// 處理遠端視窗發來的 `kWindowEventAiVoice` 語音指令呼叫
  Future<String> handleVoiceCall(dynamic arguments, int fromWindowId) async {
    final args = arguments is String
        ? jsonDecode(arguments) as Map<String, dynamic>
        : (arguments as Map).cast<String, dynamic>();
    final sessionId = args['session_id'] as String? ?? '';
    final wavB64 = args['wav_b64'] as String? ?? '';
    final display = args['display'] is int ? args['display'] as int : 0;
    final isMacRemote = args['is_mac_remote'] == true;
    final windowId =
        args['window_id'] is int ? args['window_id'] as int : fromWindowId;

    if (McpServerManager.instance.backend == null) {
      await McpServerManager.instance.sync();
    }

    final wavBytes = base64Decode(wavB64);
    final res = await controller.startVoiceTask(
      sessionId: sessionId,
      windowId: windowId,
      wavBytes: wavBytes,
      display: display,
      isMacRemote: isMacRemote,
    );
    return jsonEncode({
      'accepted': res.accepted,
      if (res.transcript != null) 'transcript': res.transcript,
      if (res.error != null) 'error': res.error,
    });
  }

  /// 處理遠端視窗發來的 `kWindowEventAiContinue` 續跑請求
  Future<String> handleContinueCall(dynamic arguments, int fromWindowId) async {
    final args = arguments is String
        ? jsonDecode(arguments) as Map<String, dynamic>
        : (arguments as Map).cast<String, dynamic>();
    final sessionId = args['session_id'] as String? ?? '';
    final windowId =
        args['window_id'] is int ? args['window_id'] as int : fromWindowId;

    if (McpServerManager.instance.backend == null) {
      await McpServerManager.instance.sync();
    }

    final res = await controller.continueTask(
      sessionId: sessionId,
      windowId: windowId,
    );
    return jsonEncode({
      'accepted': res.accepted,
      'max_rounds': res.maxRounds,
      if (res.error != null) 'error': res.error,
    });
  }
}
