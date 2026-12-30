// 主視窗 AI 任務控制器（純邏輯、不依賴 Flutter UI / FFI，便於單元測試）
import 'dart:async';
import 'dart:typed_data';

import '../mcp/mcp_dispatcher.dart';
import 'ai_agent_loop.dart';
import 'ai_provider.dart';
import 'ai_safety.dart';
import 'ai_stt.dart';
import 'ai_web_search.dart';

/// 單一工作階段進行中的 AI 任務紀錄
class _ActiveAiTask {
  /// 目前執行中的 Agent 實例（供 Stop 或 Take over 立即取消）
  final RustDeskAiAgent agent;

  /// 發起任務的遠端視窗 ID，用於推播狀態更新
  final int windowId;

  _ActiveAiTask({required this.agent, required this.windowId});
}

/// 單一工作階段因達最大輪數暫停的續跑脈絡
class _PausedAiTask {
  final List<Map<String, dynamic>> messages;
  final String prompt;
  final int display;
  final bool isMacRemote;

  _PausedAiTask({
    required this.messages,
    required this.prompt,
    required this.display,
    required this.isMacRemote,
  });
}

/// 主視窗端 AI 任務狀態推送格式（主視窗 → 遠端視窗）
class AiTaskStatePayload {
  final String sessionId;
  final bool running;
  final String status;
  final String? result;
  final String? error;

  /// 是否因達到單次最大輪數暫停，可由使用者一鍵續跑
  final bool canContinue;

  /// 本次任務使用的單次最大輪數（供 UI 顯示「繼續 (+N 輪)」）
  final int? maxRounds;

  const AiTaskStatePayload({
    required this.sessionId,
    required this.running,
    required this.status,
    this.result,
    this.error,
    this.canContinue = false,
    this.maxRounds,
  });

  /// 轉換為跨視窗傳遞的 JSON Map
  Map<String, dynamic> toJson() => {
        'session_id': sessionId,
        'running': running,
        'status': status,
        if (result != null) 'result': result,
        if (error != null) 'error': error,
        if (canContinue) 'can_continue': true,
        if (maxRounds != null) 'max_rounds': maxRounds,
      };
}

/// 可測試的 AI 任務控制器：負責單一工作階段互斥、控制權申請與歸還、以及取消處理
class AiHostController {
  /// 取得共用 MCP Backend（尚未啟用時回傳 null）
  final McpBackend? Function() backendProvider;

  /// 取得目前的 AI Provider 連線設定（尚未設定時回傳 null）
  final AiProviderConfig? Function() configProvider;

  /// 查詢指定工作階段目前的授權 grant_id（無控制權時回傳空字串）
  final String Function(String sessionId) grantProvider;

  /// 建立模型呼叫用戶端（測試時可注入假實作）
  final OpenAiCompatibleClient Function(AiProviderConfig config) clientFactory;

  /// 取得語音轉文字用戶端（測試時可注入假實作；未設定時依本機預設建立）
  final AiSttClient Function()? sttClientProvider;

  /// 將任務狀態推播給遠端視窗的回呼
  final Future<void> Function(int windowId, AiTaskStatePayload state)
      notifyRemote;

  /// 讀取目前的審批模式（預設 matters：僅高風險操作跳出人工確認）
  final AiReviewMode Function() reviewModeProvider;

  /// 讀取單次任務最大推論輪數（預設 kAiMaxRounds = 20）
  final int Function() maxRoundsProvider;

  /// 取得背景上網搜尋用戶端（回傳 null 表示停用上網工具）
  final AiWebSearchClient? Function() webSearchProvider;

  /// 向遠端視窗請求人工審批的回呼；未提供時由安全層預設拒絕高風險動作
  final Future<bool> Function(int windowId, AiApprovalRequest request)?
      requestApproval;

  /// 動作後等待畫面更新的時間
  final Duration settleDelay;

  /// 每個 sessionId 最多同時執行一個 AI 任務
  final Map<String, _ActiveAiTask> _activeTasks = {};

  /// 每個 sessionId 因達最大輪數暫停時保留的續跑脈絡
  final Map<String, _PausedAiTask> _pausedTasks = {};

  AiHostController({
    required this.backendProvider,
    required this.configProvider,
    required this.grantProvider,
    required this.notifyRemote,
    AiReviewMode Function()? reviewModeProvider,
    int Function()? maxRoundsProvider,
    AiWebSearchClient? Function()? webSearchProvider,
    this.requestApproval,
    this.sttClientProvider,
    OpenAiCompatibleClient Function(AiProviderConfig config)? clientFactory,
    this.settleDelay = const Duration(milliseconds: 800),
  })  : reviewModeProvider = reviewModeProvider ?? (() => AiReviewMode.matters),
        maxRoundsProvider = maxRoundsProvider ?? (() => kAiMaxRounds),
        webSearchProvider = webSearchProvider ?? (() => null),
        clientFactory =
            clientFactory ?? ((cfg) => OpenAiCompatibleClient(cfg));

  /// 指定工作階段目前是否有內建 AI 任務正在執行
  bool isRunning(String sessionId) => _activeTasks.containsKey(sessionId);

  /// 指定工作階段目前是否有可續跑的暫停任務
  bool hasPausedTask(String sessionId) => _pausedTasks.containsKey(sessionId);

  /// 接收遠端視窗錄製的 WAV 語音，先於主視窗轉成文字再自動啟動 [startTask]
  Future<({bool accepted, String? transcript, String? error})> startVoiceTask({
    required String sessionId,
    required int windowId,
    required Uint8List wavBytes,
    int display = 0,
    bool isMacRemote = false,
  }) async {
    if (wavBytes.isEmpty) {
      return (accepted: false, transcript: null, error: 'Empty audio.');
    }
    if (_activeTasks.containsKey(sessionId)) {
      return (
        accepted: false,
        transcript: null,
        error: 'An AI task is already running on this session.',
      );
    }
    final sttFactory = sttClientProvider;
    if (sttFactory == null) {
      return (
        accepted: false,
        transcript: null,
        error: 'Speech recognition is not configured.',
      );
    }

    await _safeNotify(
      windowId,
      AiTaskStatePayload(
        sessionId: sessionId,
        running: true,
        status: 'Transcribing…',
      ),
    );

    final String transcript;
    try {
      transcript = (await sttFactory().transcribeWav(wavBytes)).trim();
    } catch (e) {
      final msg = '$e';
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: 'Speech Error',
          error: msg,
        ),
      );
      return (accepted: false, transcript: null, error: msg);
    }

    if (transcript.isEmpty) {
      const msg = 'No speech detected.';
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: 'Stopped',
          error: msg,
        ),
      );
      return (accepted: false, transcript: '', error: msg);
    }

    await _safeNotify(
      windowId,
      AiTaskStatePayload(
        sessionId: sessionId,
        running: true,
        status: 'Heard: $transcript',
      ),
    );

    final started = await startTask(
      sessionId: sessionId,
      windowId: windowId,
      prompt: transcript,
      display: display,
      isMacRemote: isMacRemote,
    );
    if (!started.accepted) {
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: 'Rejected',
          error: started.error,
        ),
      );
    }
    return (
      accepted: started.accepted,
      transcript: transcript,
      error: started.error,
    );
  }

  /// 啟動一個自然語言操作任務；立即回傳是否受理，實際執行於背景並透過 [notifyRemote] 回報進度
  Future<({bool accepted, String? error})> startTask({
    required String sessionId,
    required int windowId,
    required String prompt,
    int display = 0,
    bool isMacRemote = false,
  }) async {
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return (accepted: false, error: 'Prompt is empty.');
    }
    if (_activeTasks.containsKey(sessionId)) {
      return (
        accepted: false,
        error: 'An AI task is already running on this session.',
      );
    }

    final backend = backendProvider();
    if (backend == null) {
      return (
        accepted: false,
        error: 'AI agent backend is not enabled.',
      );
    }

    // 互斥檢查：若外部 MCP Agent 已經佔用此工作階段的控制權，拒絕啟動內建 AI
    final existingGrant = grantProvider(sessionId);
    if (existingGrant.isNotEmpty) {
      return (
        accepted: false,
        error: 'Session is currently controlled by another agent.',
      );
    }

    final config = configProvider();
    if (config == null ||
        config.baseUrl.trim().isEmpty ||
        config.model.trim().isEmpty) {
      return (
        accepted: false,
        error: 'AI provider is not configured (base URL / model required).',
      );
    }

    final client = clientFactory(config);
    final maxRounds = maxRoundsProvider();
    final approveFn = requestApproval;
    final agent = RustDeskAiAgent(
      backend: backend,
      modelClient: client,
      reviewMode: reviewModeProvider(),
      onApprovalRequired: approveFn == null
          ? null
          : (request) => approveFn(windowId, request),
      isMacRemote: isMacRemote,
      maxRounds: maxRounds,
      webSearchClient: webSearchProvider(),
      settleDelay: settleDelay,
      currentGrant: grantProvider,
      onStatus: (status) {
        unawaited(_safeNotify(
          windowId,
          AiTaskStatePayload(
            sessionId: sessionId,
            running: true,
            status: status,
          ),
        ));
      },
    );

    _pausedTasks.remove(sessionId);
    _activeTasks[sessionId] = _ActiveAiTask(agent: agent, windowId: windowId);
    unawaited(_executeTask(
      sessionId: sessionId,
      windowId: windowId,
      prompt: trimmedPrompt,
      display: display,
      isMacRemote: isMacRemote,
      maxRounds: maxRounds,
      backend: backend,
      agent: agent,
    ));
    return (accepted: true, error: null);
  }

  /// 接續因達到最大輪數而暫停的 AI 任務，保留既有對話與搜尋脈絡再跑一輪配額
  Future<({bool accepted, int maxRounds, String? error})> continueTask({
    required String sessionId,
    required int windowId,
  }) async {
    final maxRounds = maxRoundsProvider();
    if (_activeTasks.containsKey(sessionId)) {
      return (
        accepted: false,
        maxRounds: maxRounds,
        error: 'An AI task is already running on this session.',
      );
    }
    final paused = _pausedTasks[sessionId];
    if (paused == null) {
      return (
        accepted: false,
        maxRounds: maxRounds,
        error: 'No paused AI task to continue on this session.',
      );
    }
    final backend = backendProvider();
    if (backend == null) {
      return (
        accepted: false,
        maxRounds: maxRounds,
        error: 'AI agent backend is not enabled.',
      );
    }
    final existingGrant = grantProvider(sessionId);
    if (existingGrant.isNotEmpty) {
      return (
        accepted: false,
        maxRounds: maxRounds,
        error: 'Session is currently controlled by another agent.',
      );
    }
    final config = configProvider();
    if (config == null ||
        config.baseUrl.trim().isEmpty ||
        config.model.trim().isEmpty) {
      return (
        accepted: false,
        maxRounds: maxRounds,
        error: 'AI provider is not configured (base URL / model required).',
      );
    }

    _pausedTasks.remove(sessionId);
    final client = clientFactory(config);
    final approveFn = requestApproval;
    final agent = RustDeskAiAgent(
      backend: backend,
      modelClient: client,
      reviewMode: reviewModeProvider(),
      onApprovalRequired: approveFn == null
          ? null
          : (request) => approveFn(windowId, request),
      isMacRemote: paused.isMacRemote,
      maxRounds: maxRounds,
      webSearchClient: webSearchProvider(),
      settleDelay: settleDelay,
      currentGrant: grantProvider,
      onStatus: (status) {
        unawaited(_safeNotify(
          windowId,
          AiTaskStatePayload(
            sessionId: sessionId,
            running: true,
            status: status,
          ),
        ));
      },
    );

    _activeTasks[sessionId] = _ActiveAiTask(agent: agent, windowId: windowId);
    unawaited(_executeTask(
      sessionId: sessionId,
      windowId: windowId,
      prompt: paused.prompt,
      display: paused.display,
      isMacRemote: paused.isMacRemote,
      maxRounds: maxRounds,
      backend: backend,
      agent: agent,
      resumeMessages: paused.messages,
    ));
    return (accepted: true, maxRounds: maxRounds, error: null);
  }

  /// 背景執行完整任務流程：申請控制權 → 執行 Agent Loop → 無論成敗一律歸還控制權
  Future<void> _executeTask({
    required String sessionId,
    required int windowId,
    required String prompt,
    required int display,
    required bool isMacRemote,
    required int maxRounds,
    required McpBackend backend,
    required RustDeskAiAgent agent,
    List<Map<String, dynamic>>? resumeMessages,
  }) async {
    bool controlRequested = false;
    try {
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: true,
          status: 'Requesting control…',
        ),
      );
      await backend.requestControl(sessionId);
      controlRequested = true;

      final outcome = await agent.runDetailed(
        sessionId,
        prompt,
        display: display,
        resumeMessages: resumeMessages,
      );
      if (outcome.reachedMaxRounds) {
        _pausedTasks[sessionId] = _PausedAiTask(
          messages: outcome.messages,
          prompt: prompt,
          display: display,
          isMacRemote: isMacRemote,
        );
      } else {
        _pausedTasks.remove(sessionId);
      }
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: outcome.reachedMaxRounds ? 'Paused' : 'Done',
          result: outcome.message,
          canContinue: outcome.reachedMaxRounds,
          maxRounds: maxRounds,
        ),
      );
    } on McpToolException catch (e) {
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: 'Stopped',
          error: e.message,
        ),
      );
    } catch (e) {
      await _safeNotify(
        windowId,
        AiTaskStatePayload(
          sessionId: sessionId,
          running: false,
          status: 'Error',
          error: '$e',
        ),
      );
    } finally {
      _activeTasks.remove(sessionId);
      if (controlRequested) {
        try {
          await backend.releaseControl(sessionId);
        } catch (_) {
          // 若控制權已被真人 Take over 或連線已關閉，忽略釋放錯誤
        }
      }
    }
  }

  /// 使用者按下 Stop 按鈕時立即中止指定工作階段的任務
  Future<void> stopTask(String sessionId) async {
    _pausedTasks.remove(sessionId);
    final task = _activeTasks[sessionId];
    if (task == null) return;
    task.agent.cancel();
    await _safeNotify(
      task.windowId,
      AiTaskStatePayload(
        sessionId: sessionId,
        running: false,
        status: 'Stopping…',
      ),
    );
  }

  /// 使用者在官方橫幅按下 Take over 時呼叫，立即中止該工作階段的內建 AI 任務
  void onControlTakenOver(String sessionId) {
    _pausedTasks.remove(sessionId);
    _activeTasks[sessionId]?.agent.cancel();
  }

  /// 停用 AI 或關閉程式時中止所有進行中的任務
  void stopAll() {
    _pausedTasks.clear();
    for (final task in _activeTasks.values) {
      task.agent.cancel();
    }
  }

  /// 安全推播狀態至遠端視窗，避免視窗已關閉時拋出未捕捉例外
  Future<void> _safeNotify(int windowId, AiTaskStatePayload state) async {
    try {
      await notifyRemote(windowId, state);
    } catch (_) {
      // 視窗已關閉時忽略推播錯誤
    }
  }
}
