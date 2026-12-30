// Phase 2A 主視窗 AI 任務控制器單元測試：驗證控制權申請與歸還、互斥、Stop 與 Take over 中止
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_hbb/ai/ai_host_controller.dart';
import 'package:flutter_hbb/ai/ai_provider.dart';
import 'package:flutter_hbb/ai/ai_stt.dart';
import 'package:flutter_hbb/ai/ai_voice_recorder.dart';
import 'package:flutter_hbb/mcp/mcp_dispatcher.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

/// 建立可測 10x10 PNG 截圖位元組
Uint8List _solidPng(int r, int g, int b) {
  final picture = img.Image(width: 10, height: 10);
  img.fill(picture, color: img.ColorRgb8(r, g, b));
  return Uint8List.fromList(img.encodePng(picture));
}

/// 假 McpBackend：記錄 requestControl / releaseControl 與執行動作
class _FakeBackend implements McpBackend {
  final List<String> calls = [];
  String grant = '';
  bool failRequestControl = false;

  @override
  Future<String> requestControl(String sessionId) async {
    calls.add('requestControl:$sessionId');
    if (failRequestControl) {
      throw McpToolException('Control denied');
    }
    grant = 'grant-1';
    return 'granted';
  }

  @override
  Future<String> releaseControl(String sessionId) async {
    calls.add('releaseControl:$sessionId');
    grant = '';
    return 'released';
  }

  @override
  Future<McpImage> screenshot(String sessionId, {int display = 0}) async {
    calls.add('screenshot:$sessionId');
    return McpImage(_solidPng(20, 40, 60));
  }

  @override
  Future<Map<String, dynamic>> connect(String peerId) async => {};
  @override
  Future<void> disconnect(String sessionId) async {}
  @override
  Future<Map<String, dynamic>> getSession(String sessionId,
          {int waitMs = 0}) async =>
      {};
  @override
  Future<List<Map<String, dynamic>>> listAgentSessions() async => [];
  @override
  Future<void> mouse(String sessionId, String action, int x, int y,
      {int display = 0,
      String button = 'left',
      int? toX,
      int? toY,
      List<String> modifiers = const []}) async {
    calls.add('mouse:$action');
  }

  @override
  Future<void> pasteText(String sessionId, String text,
      {bool paste = true}) async {}
  @override
  Future<void> pressKey(String sessionId, String key, List<String> modifiers,
      {String action = 'press'}) async {}
  @override
  Future<void> remoteAction(String sessionId, String action) async {}
  @override
  Future<void> scroll(
      String sessionId, int x, int y, String direction, int amount,
      {int display = 0, List<String> modifiers = const []}) async {}
  @override
  Future<void> typeText(String sessionId, String text,
      {int delayMs = 0}) async {}
}

/// 建立回傳單純文字回覆的假 OpenAiCompatibleClient
OpenAiCompatibleClient _fakeClient(
  AiProviderConfig config, {
  Future<http.Response> Function(http.Request)? handler,
}) {
  final mock = MockClient(handler ??
      (req) async => http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'All done!'}
                }
              ]
            }),
            200,
          ));
  return OpenAiCompatibleClient(config, httpClient: mock);
}

/// 假 STT 用戶端：直接回傳預設辨識結果
class _FakeSttClient implements AiSttClient {
  final String transcript;
  _FakeSttClient(this.transcript);

  @override
  Future<String> transcribeWav(Uint8List wavBytes) async => transcript;
}

/// 產生最小合法 44 bytes RIFF/WAVE 標頭供測試
Uint8List _minimalWav() {
  final b = Uint8List(44);
  b.setRange(0, 4, [0x52, 0x49, 0x46, 0x46]); // RIFF
  b.setRange(8, 12, [0x57, 0x41, 0x56, 0x45]); // WAVE
  return b;
}

void main() {
  const testConfig = AiProviderConfig(
    baseUrl: 'http://127.0.0.1:11434/v1',
    apiKey: '',
    model: 'qwen3-vl:2b-instruct',
  );

  test('完整任務流程：申請控制權 → 截圖 → 完成並歸還控制權', () async {
    final backend = _FakeBackend();
    final states = <AiTaskStatePayload>[];
    final done = Completer<void>();

    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      settleDelay: Duration.zero,
      clientFactory: (cfg) => _fakeClient(cfg),
      notifyRemote: (_, state) async {
        states.add(state);
        if (!state.running && !done.isCompleted) done.complete();
      },
    );

    final res = await controller.startTask(
      sessionId: 's1',
      windowId: 2,
      prompt: 'check screen',
    );
    expect(res.accepted, isTrue);
    await done.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(backend.calls, [
      'requestControl:s1',
      'screenshot:s1',
      'releaseControl:s1',
    ]);
    expect(states.last.running, isFalse);
    expect(states.last.result, 'All done!');
    expect(controller.isRunning('s1'), isFalse);
  });

  test('互斥保護：外部 MCP 已佔用控制權時拒絕啟動內建 AI', () async {
    final backend = _FakeBackend()..grant = 'external-mcp-grant';
    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      notifyRemote: (_, __) async {},
    );

    final res = await controller.startTask(
      sessionId: 's1',
      windowId: 2,
      prompt: 'click ok',
    );
    expect(res.accepted, isFalse);
    expect(res.error, contains('another agent'));
    expect(backend.calls, isEmpty);
  });

  test('Take over 立即中止執行中的任務並歸還控制權', () async {
    final backend = _FakeBackend();
    final modelEntered = Completer<void>();
    final modelRelease = Completer<void>();
    final done = Completer<void>();
    final states = <AiTaskStatePayload>[];

    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      settleDelay: Duration.zero,
      clientFactory: (cfg) => _fakeClient(
        cfg,
        handler: (_) async {
          modelEntered.complete();
          await modelRelease.future;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'late reply'}
                }
              ]
            }),
            200,
          );
        },
      ),
      notifyRemote: (_, state) async {
        states.add(state);
        if (!state.running && !done.isCompleted) done.complete();
      },
    );

    final res = await controller.startTask(
      sessionId: 's1',
      windowId: 2,
      prompt: 'long task',
    );
    expect(res.accepted, isTrue);
    await modelEntered.future.timeout(const Duration(seconds: 5));

    // 模擬使用者在官方橫幅按下 Take over
    backend.grant = '';
    controller.onControlTakenOver('s1');
    modelRelease.complete();

    await done.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(states.last.running, isFalse);
    expect(states.last.result, 'Cancelled.');
    expect(backend.calls.last, 'releaseControl:s1');
  });

  test('未設定 Provider 時拒絕啟動且不申請控制權', () async {
    final backend = _FakeBackend();
    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => null,
      grantProvider: (_) => '',
      notifyRemote: (_, __) async {},
    );

    final res = await controller.startTask(
      sessionId: 's1',
      windowId: 2,
      prompt: 'hello',
    );
    expect(res.accepted, isFalse);
    expect(res.error, contains('not configured'));
    expect(backend.calls, isEmpty);
  });

  test('預設 matters 審批模式：高風險動作觸發審批回呼，拒絕時不執行動作', () async {
    final backend = _FakeBackend();
    final done = Completer<void>();
    var approvalCalled = false;
    var round = 0;

    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      settleDelay: Duration.zero,
      requestApproval: (winId, req) async {
        approvalCalled = true;
        expect(winId, 2);
        expect(req.sessionId, 's1');
        return false; // 使用者拒絕
      },
      clientFactory: (cfg) => _fakeClient(
        cfg,
        handler: (_) async {
          round++;
          if (round == 1) {
            return http.Response(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'role': 'assistant',
                      'tool_calls': [
                        {
                          'id': 'call_1',
                          'type': 'function',
                          'function': {
                            'name': 'desktop',
                            'arguments': jsonEncode({
                              'steps': [
                                {
                                  'action': 'type',
                                  'text': 'rm -rf /\n',
                                  'effect': 'none',
                                }
                              ]
                            }),
                          }
                        }
                      ]
                    }
                  }
                ]
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'Stopped by user.'}
                }
              ]
            }),
            200,
          );
        },
      ),
      notifyRemote: (_, state) async {
        if (!state.running && !done.isCompleted) done.complete();
      },
    );

    final res = await controller.startTask(
      sessionId: 's1',
      windowId: 2,
      prompt: 'run command',
    );
    expect(res.accepted, isTrue);
    await done.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(approvalCalled, isTrue);
    expect(backend.calls, isNot(contains('mouse:click')));
    expect(backend.calls.last, 'releaseControl:s1');
  });

  test('Phase 3 語音任務流程：WAV → STT 辨識 → 申請控制權 → 執行並歸還', () async {
    final backend = _FakeBackend();
    final states = <AiTaskStatePayload>[];
    final done = Completer<void>();

    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      settleDelay: Duration.zero,
      sttClientProvider: () => _FakeSttClient('打開記事本'),
      clientFactory: (cfg) => _fakeClient(cfg),
      notifyRemote: (_, state) async {
        states.add(state);
        if (!state.running && !done.isCompleted) done.complete();
      },
    );

    final wav = buildPcm16MonoWav(Uint8List(64), sampleRate: 16000);
    expect(isValidWavBytes(wav), isTrue);
    expect(wav.length, 44 + 64);
    expect(isValidWavBytes(Uint8List(10)), isFalse);

    final res = await controller.startVoiceTask(
      sessionId: 's1',
      windowId: 2,
      wavBytes: wav,
    );
    expect(res.accepted, isTrue);
    expect(res.transcript, '打開記事本');

    await done.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(states.any((s) => s.status == 'Transcribing…'), isTrue);
    expect(states.any((s) => s.status == 'Heard: 打開記事本'), isTrue);
    expect(backend.calls, [
      'requestControl:s1',
      'screenshot:s1',
      'releaseControl:s1',
    ]);
  });

  test('Phase 3 語音辨識失敗或無語音時不申請控制權並回報錯誤', () async {
    final backend = _FakeBackend();
    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => '',
      sttClientProvider: () => _FakeSttClient('   '),
      notifyRemote: (_, __) async {},
    );

    final res = await controller.startVoiceTask(
      sessionId: 's1',
      windowId: 2,
      wavBytes: _minimalWav(),
    );
    expect(res.accepted, isFalse);
    expect(res.error, contains('No speech'));
    expect(backend.calls, isEmpty);
  });

  test('達到 maxRounds 暫停後推播 canContinue，呼叫 continueTask 可保留脈絡續跑完成',
      () async {
    final backend = _FakeBackend();
    final states = <AiTaskStatePayload>[];
    var pausedDone = Completer<void>();
    var resumedDone = Completer<void>();
    var llmCalls = 0;

    final controller = AiHostController(
      backendProvider: () => backend,
      configProvider: () => testConfig,
      grantProvider: (_) => backend.grant,
      maxRoundsProvider: () => 1,
      settleDelay: Duration.zero,
      clientFactory: (cfg) => _fakeClient(
        cfg,
        handler: (_) async {
          llmCalls++;
          if (llmCalls == 1) {
            return http.Response(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'role': 'assistant',
                      'content': null,
                      'tool_calls': [
                        {
                          'id': 't1',
                          'type': 'function',
                          'function': {
                            'name': 'desktop',
                            'arguments': jsonEncode({
                              'steps': [
                                {
                                  'action': 'wait',
                                  'seconds': 0.1,
                                  'effect': 'none'
                                }
                              ]
                            }),
                          }
                        }
                      ]
                    }
                  }
                ]
              }),
              200,
            );
          }
          return http.Response.bytes(
            utf8.encode(jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': '續跑任務完成'}
                }
              ]
            })),
            200,
          );
        },
      ),
      notifyRemote: (_, state) async {
        states.add(state);
        if (!state.running && state.canContinue && !pausedDone.isCompleted) {
          pausedDone.complete();
        } else if (!state.running &&
            !state.canContinue &&
            pausedDone.isCompleted &&
            !resumedDone.isCompleted) {
          resumedDone.complete();
        }
      },
    );

    final startRes = await controller.startTask(
      sessionId: 's1',
      windowId: 7,
      prompt: '長任務',
    );
    expect(startRes.accepted, isTrue);
    await pausedDone.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(controller.hasPausedTask('s1'), isTrue);
    expect(states.last.canContinue, isTrue);
    expect(states.last.maxRounds, 1);

    final contRes = await controller.continueTask(sessionId: 's1', windowId: 7);
    expect(contRes.accepted, isTrue);
    expect(contRes.maxRounds, 1);
    await resumedDone.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(controller.hasPausedTask('s1'), isFalse);
    expect(states.last.result, '續跑任務完成');
    expect(states.last.canContinue, isFalse);
  });
}
