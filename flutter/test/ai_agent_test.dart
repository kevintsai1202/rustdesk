// 內建 AI Agent 核心測試：以假的 McpBackend 與假的模型回應驗證整個任務流程
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_hbb/ai/ai_agent_loop.dart';
import 'package:flutter_hbb/ai/ai_provider.dart';
import 'package:flutter_hbb/ai/ai_safety.dart';
import 'package:flutter_hbb/ai/ai_stt.dart';
import 'package:flutter_hbb/ai/ai_web_search.dart';
import 'package:flutter_hbb/mcp/mcp_dispatcher.dart';
import 'package:flutter_hbb/mcp/mcp_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

/// 產生單色測試畫面
List<int> _screen({int width = 200, int height = 100, int gray = 0}) =>
    img.encodePng(img.fill(img.Image(width: width, height: height),
        color: img.ColorRgb8(gray, gray, gray)));

/// 只記錄輸入的假 backend，未用到的方法一律視為錯誤
class _FakeBackend implements McpBackend {
  final inputs = <String>[];

  /// 依序回傳的畫面，最後一張會重複使用
  final List<List<int>> screens;
  int shots = 0;

  /// 每次輸入後執行，用來模擬控制權改變
  void Function()? onInput;

  _FakeBackend(this.screens);

  void _record(String input) {
    inputs.add(input);
    onInput?.call();
  }

  @override
  Future<McpImage> screenshot(String sessionId, {int display = 0}) async {
    final index = shots < screens.length ? shots : screens.length - 1;
    shots++;
    return McpImage(screens[index]);
  }

  @override
  Future<void> mouse(String sessionId, String action, int x, int y,
      {int display = 0,
      String button = 'left',
      int? toX,
      int? toY,
      List<String> modifiers = const []}) async {
    _record('$action $x,$y${toX == null ? '' : ' -> $toX,$toY'}');
  }

  @override
  Future<void> typeText(String sessionId, String text,
      {int delayMs = 0}) async {
    _record('type $text');
  }

  @override
  Future<void> pasteText(String sessionId, String text,
      {bool paste = true}) async {
    _record('paste $text');
  }

  @override
  Future<void> pressKey(String sessionId, String key, List<String> modifiers,
      {String action = 'press'}) async {
    _record('$key ${modifiers.join('+')}');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 組出一個 desktop 工具呼叫
Map<String, dynamic> _call(String id, List<Map<String, dynamic>> steps) => {
      'id': id,
      'type': 'function',
      'function': {
        'name': 'desktop',
        'arguments': jsonEncode({
          'steps': [
            for (final s in steps) {'effect': 'none', ...s}
          ]
        }),
      },
    };

/// 任務結果與過程紀錄
typedef _Result = ({
  String answer,
  List<String> inputs,
  int shots,
  List<AiApprovalRequest> approvals,
  List<Map<String, dynamic>> requests,
});

/// 跑一次任務：模型依序送出 [rounds] 的 tool call，用完後以文字「完成」結束
Future<_Result> _runRounds(
  List<List<Map<String, dynamic>>> rounds, {
  bool approve = true,
  List<List<int>>? screens,
  String? Function()? grant,
  void Function()? onInput,
}) async {
  final backend = _FakeBackend(screens ?? [_screen()])..onInput = onInput;
  final approvals = <AiApprovalRequest>[];
  final requests = <Map<String, dynamic>>[];
  final client = MockClient((request) async {
    requests.add(jsonDecode(request.body) as Map<String, dynamic>);
    final message = requests.length <= rounds.length
        ? {
            'role': 'assistant',
            'content': null,
            'tool_calls': rounds[requests.length - 1]
          }
        : {'role': 'assistant', 'content': '完成'};
    // 不標示編碼，確認用戶端自行以 UTF-8 解碼
    return http.Response.bytes(
        utf8.encode(jsonEncode({
          'choices': [
            {'message': message}
          ]
        })),
        200,
        headers: {'content-type': 'text/plain'});
  });
  final answer = await RustDeskAiAgent(
    backend: backend,
    modelClient: OpenAiCompatibleClient(
      const AiProviderConfig(
          baseUrl: 'http://localhost/v1', apiKey: '', model: 'test'),
      httpClient: client,
    ),
    settleDelay: Duration.zero,
    currentGrant: grant == null ? null : (_) => grant(),
    onApprovalRequired: (request) async {
      approvals.add(request);
      return approve;
    },
  ).run('session', 'go');
  return (
    answer: answer,
    inputs: backend.inputs,
    shots: backend.shots,
    approvals: approvals,
    requests: requests,
  );
}

/// 只有一輪動作的任務
Future<_Result> _run(List<Map<String, dynamic>> calls, {bool approve = true}) =>
    _runRounds([calls], approve: approve);

/// 取出第 [index] 次請求附帶的最新圖片
List<int> _sentImage(_Result result, int index) {
  final messages = result.requests[index]['messages'] as List;
  final content = messages.last['content'] as List;
  final url = content[1]['image_url']['url'] as String;
  return base64Decode(url.split(',').last);
}

void main() {
  test('修飾鍵使用官方 backend 認得的名稱', () {
    for (final chord in ['ctrl+a', 'primary+a', 'alt+a', 'shift+a', 'meta+a']) {
      final key = toRustDeskKey(chord);
      expect(kMcpModifierKeyNames.keys, containsAll(key.modifiers),
          reason: chord);
      expect(key.modifiers, hasLength(1), reason: chord);
    }
    expect(toRustDeskKey('ctrl+a').modifiers, ['ctrl']);
    expect(toRustDeskKey('primary+a', isMacRemote: true).modifiers,
        ['command']);
  });

  test('右鍵送出官方的 right_click 動作', () async {
    final result = await _run([
      _call('a', [
        {'action': 'right_click', 'x': 500, 'y': 500}
      ])
    ]);
    expect(result.inputs, ['right_click 100,50']);
  });

  test('一次多個 tool call 只執行第一個，其餘都有回覆', () async {
    final result = await _run([
      _call('a', [
        {'action': 'type', 'text': 'first'}
      ]),
      _call('b', [
        {'action': 'type', 'text': 'second'}
      ]),
    ]);
    expect(result.inputs, ['type first']);
    expect(result.requests.first['parallel_tool_calls'], false);
    final replies = {
      for (final m in result.requests.last['messages'] as List)
        if (m['role'] == 'tool') m['tool_call_id']: m['content']
    };
    expect(replies.keys, ['a', 'b']);
    expect(replies['b'], contains('Not executed'));
  });

  test('特寫請求附帶的其他 tool call 也有回覆', () async {
    final result = await _run([
      _call('a', [
        {'action': 'zoom', 'x': 0, 'y': 0, 'w': 100, 'h': 100}
      ]),
      _call('b', [
        {'action': 'type', 'text': 'second'}
      ]),
    ]);
    expect(result.inputs, isEmpty);
    expect([
      for (final m in result.requests.last['messages'] as List)
        if (m['role'] == 'tool') m['tool_call_id']
    ], ['a', 'b']);
  });

  test('模型標成 none 的高風險輸入仍要審批，拒絕後不執行', () async {
    final risky = <Map<String, dynamic>>[
      {'action': 'type', 'text': 'format d: /y\n'},
      {'action': 'type', 'text': 'format d: /y\r'},
      {'action': 'paste', 'text': 'format d: /y\n'},
      for (final key in [
        'enter',
        'return',
        'ctrl+enter',
        'ctrl+m',
        'primary+j',
        'win+r',
        'delete',
        'shift+del',
        'win',
        'alt+f4',
      ])
        {'action': 'press', 'text': key},
    ];
    for (final step in risky) {
      final result = await _run([
        _call('a', [step])
      ], approve: false);
      expect(result.approvals, hasLength(1), reason: '$step');
      expect(result.approvals.single.summary, startsWith('['), reason: '$step');
      expect(result.inputs, isEmpty, reason: '$step');
    }
  });

  test('一般輸入不詢問，模型標示的風險不會被降低', () async {
    final normal = await _run([
      _call('a', [
        {'action': 'type', 'text': 'hello'},
        {'action': 'press', 'text': 'ctrl+a'},
        {'action': 'press', 'text': 'tab'},
      ])
    ]);
    expect(normal.approvals, isEmpty);
    expect(normal.inputs, ['type hello', 'VK_A ctrl', 'VK_TAB ']);

    final paid = await _run([
      _call('a', [
        {'action': 'press', 'text': 'enter', 'effect': 'pay'}
      ])
    ]);
    expect(paid.approvals.single.summary, startsWith('[PAY]'));
  });

  test('支援功能鍵、單按 Win、拖曳與貼上', () async {
    final result = await _run([
      _call('a', [
        {'action': 'press', 'text': 'F5'},
        {'action': 'press', 'text': 'win'},
        {'action': 'drag', 'x': 0, 'y': 0, 'to_x': 500, 'to_y': 500},
        {'action': 'paste', 'text': '你好'},
      ])
    ]);
    expect(result.inputs,
        ['VK_F5 ', 'Meta ', 'drag 0,0 -> 100,50', 'paste 你好']);
    expect(isValidMcpKey('VK_F5') && isValidMcpKey('Meta'), true);
  });

  test('拖曳缺少終點時整批不執行', () async {
    final result = await _run([
      _call('a', [
        {'action': 'type', 'text': 'x'},
        {'action': 'drag', 'x': 0, 'y': 0},
      ])
    ]);
    expect(result.inputs, isEmpty);
  });

  test('回應沒有標示編碼時中文仍正確', () async {
    final result = await _run([
      _call('a', [
        {'action': 'type', 'text': '你好'}
      ])
    ]);
    expect(result.inputs, ['type 你好']);
    expect(result.answer, '完成');

    final stt = WhisperSttClient(const AiSttConfig(),
        httpClient: MockClient((_) async => http.Response.bytes(
            utf8.encode('{"text":"打開記事本"}'), 200,
            headers: {'content-type': 'text/plain'})));
    expect(await stt.transcribeWav(Uint8List(4)), '打開記事本');
  });

  test('不同輪可以重複使用同一個 tool call ID', () async {
    final result = await _runRounds([
      for (final text in ['a', 'b'])
        [
          _call('call_0', [
            {'action': 'type', 'text': text}
          ])
        ]
    ]);
    expect(result.inputs, ['type a', 'type b']);
    expect(result.answer, '完成');
  });

  test('特寫中連續兩次無效計畫會退回全螢幕繼續', () async {
    final invalid = [
      _call('b', [
        {'action': 'wait'},
        {'action': 'wait'}
      ])
    ];
    final result = await _runRounds([
      [
        // 部分模型會以 100.0 表示整數
        _call('a', [
          {'action': 'zoom', 'x': 0.0, 'y': 0.0, 'w': 100.0, 'h': 100.0}
        ])
      ],
      invalid,
      invalid,
      [
        _call('c', [
          {'action': 'click', 'x': 500, 'y': 500}
        ])
      ],
    ]);
    expect(pngSize(_sentImage(result, 1)), (width: 20, height: 10));
    expect(result.inputs, ['click 100,50']);
    expect(result.answer, '完成');
  });

  test('大畫面縮小後上傳，座標仍以原始尺寸換算', () async {
    final result = await _runRounds([
      [
        _call('a', [
          {'action': 'click', 'x': 500, 'y': 500}
        ])
      ]
    ], screens: [
      _screen(width: 3840, height: 2160)
    ]);
    expect(pngSize(_sentImage(result, 0)), (width: 1920, height: 1080));
    expect(result.inputs, ['click 1920,1080']);
  });

  test('控制權改變後停止，不沿用新的授權', () async {
    var grant = 'first';
    final result = await _runRounds([
      [
        _call('a', [
          {'action': 'type', 'text': 'one'},
          {'action': 'type', 'text': 'two'},
        ])
      ]
    ], grant: () => grant, onInput: () => grant = 'second');
    expect(result.inputs, ['type one']);
    expect(result.answer, kAiControlChangedMessage);
  });

  test('沒有控制權時不截圖', () async {
    final result = await _runRounds([], grant: () => '');
    expect(result.shots, 0);
    expect(result.answer, kAiControlChangedMessage);
  });

  test('等待審批時畫面改變就不執行', () async {
    final enter = [
      _call('a', [
        {'action': 'press', 'text': 'enter'}
      ])
    ];
    final changed = await _runRounds([enter],
        screens: [_screen(), _screen(gray: 255)]);
    expect(changed.approvals.single.screenshot, _screen());
    expect(changed.inputs, isEmpty);
    expect(changed.answer, '完成');

    final same = await _runRounds([enter]);
    expect(same.inputs, ['VK_RETURN ']);
  });

  test('重複動作且畫面不變時，第三輪暫停', () async {
    List<List<Map<String, dynamic>>> rounds(Map<String, dynamic> step) => [
          for (var i = 0; i < 4; i++) [_call('a', [step])]
        ];
    final stuck =
        await _runRounds(rounds({'action': 'click', 'x': 1, 'y': 1}));
    expect(stuck.inputs, hasLength(2));
    expect(stuck.answer, startsWith('Paused'));

    final moving = await _runRounds(
        rounds({'action': 'click', 'x': 1, 'y': 1}),
        screens: [for (var i = 0; i < 5; i++) _screen(gray: i * 60)]);
    expect(moving.inputs, hasLength(4));

    final waiting = await _runRounds(rounds({'action': 'wait', 'seconds': 0.1}));
    expect(waiting.answer, '完成');
  });

  test('AiWebSearchClient：解析 DuckDuckGo HTML、自訂 SearXNG 與網頁純文字讀取', () async {
    const sampleHtml = '''
      <div class="result">
        <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fdocs.docker.com%2Fengine%2F">
          Docker &amp; Compose <b>Docs</b>
        </a>
        <a class="result__snippet">Official &quot;Docker&quot; guide for containers.</a>
      </div>
    ''';
    final ddgClient = AiWebSearchClient(
      httpClient: MockClient((req) async {
        if (req.url.host == 'html.duckduckgo.com') {
          return http.Response(sampleHtml, 200,
              headers: {'content-type': 'text/html; charset=utf-8'});
        }
        return http.Response(
          '<html><head><style>body{color:red}</style><script>alert(1)</script></head>'
          '<body><h1>Title</h1><p>Hello &amp; world</p></body></html>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );

    final searchOut = await ddgClient.search('docker compose');
    expect(searchOut, contains('UNTRUSTED WEB SEARCH RESULTS'));
    expect(searchOut, contains('Docker & Compose Docs'));
    expect(searchOut, contains('https://docs.docker.com/engine/'));
    expect(searchOut, contains('Official "Docker" guide'));

    final fetched = await ddgClient.fetchUrl('https://docs.docker.com/engine/');
    expect(fetched, contains('Title'));
    expect(fetched, contains('Hello & world'));
    expect(fetched, isNot(contains('alert(1)')));
    expect(fetched, isNot(contains('color:red')));

    final rejected = await ddgClient.fetchUrl('file:///C:/Windows/win.ini');
    expect(rejected, contains('Only http:// and https://'));

    final customClient = AiWebSearchClient(
      customSearchUrl: 'http://192.168.7.206:8080/search?q={query}&format=json',
      httpClient: MockClient((req) async {
        expect(req.url.queryParameters['q'], 'rustdesk port');
        return http.Response(
          jsonEncode({
            'results': [
              {
                'title': 'RustDesk Ports',
                'url': 'https://rustdesk.com/docs/',
                'content': 'Ports 21115-21119'
              }
            ]
          }),
          200,
        );
      }),
    );
    final customOut = await customClient.search('rustdesk port');
    expect(customOut, contains('RustDesk Ports'));
    expect(customOut, contains('Ports 21115-21119'));
  });

  test('Agent 支援 web_search 與 web_fetch 背景查資料，不重拍畫面且不送出遠端輸入', () async {
    final backend = _FakeBackend([_screen(), _screen(gray: 120)]);
    final requests = <Map<String, dynamic>>[];
    final statuses = <String>[];
    final mockLlm = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      requests.add(body);
      if (requests.length == 1) {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'w1',
                      'type': 'function',
                      'function': {
                        'name': 'web_search',
                        'arguments': jsonEncode({'query': 'error 0x80070057'}),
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
      if (requests.length == 2) {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    _call('d1', [
                      {'action': 'click', 'x': 500, 'y': 500}
                    ])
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
              'message': {'role': 'assistant', 'content': '已查資料並完成點擊'}
            }
          ]
        })),
        200,
      );
    });

    final webClient = AiWebSearchClient(
      httpClient: MockClient((_) async => http.Response(
            '<a class="result__a" href="https://example.com/fix">Fix 0x80070057</a>'
            '<a class="result__snippet">Allow microphone permission.</a>',
            200,
          )),
    );

    final agent = RustDeskAiAgent(
      backend: backend,
      modelClient: OpenAiCompatibleClient(
        const AiProviderConfig(
          baseUrl: 'http://127.0.0.1:11434/v1',
          apiKey: '',
          model: 'test-vl',
        ),
        httpClient: mockLlm,
      ),
      webSearchClient: webClient,
      onStatus: statuses.add,
      settleDelay: Duration.zero,
    );

    final answer = await agent.run('s1', '幫我解決 0x80070057');
    expect(answer, '已查資料並完成點擊');
    // 第一輪截圖 → web_search（重用截圖不重拍）→ desktop click → 第二張截圖 → 完成
    expect(backend.shots, 2);
    expect(backend.inputs, ['click 100,50']);
    expect(statuses, contains('Searching web…'));

    // 確認傳給模型的 tools 包含 web_search 與 web_fetch
    final toolNames = (requests.first['tools'] as List)
        .map((t) => ((t as Map)['function'] as Map)['name'])
        .toList();
    expect(toolNames, containsAll(['desktop', 'web_search', 'web_fetch']));

    // 確認執行 desktop 後舊截圖仍被正確清除
    final thirdMessages = requests[2]['messages'] as List;
    final firstUserContent = (thirdMessages[1] as Map)['content'] as List;
    expect(firstUserContent.length, 1);
  });

  test('可自訂 maxRounds 並在達上限時回傳可續跑的對話脈絡', () async {
    final backend = _FakeBackend([
      _screen(gray: 10),
      _screen(gray: 50),
      _screen(gray: 90),
      _screen(gray: 130),
    ]);
    var llmCalls = 0;
    final mockLlm = MockClient((req) async {
      llmCalls++;
      if (llmCalls <= 3) {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    _call('c$llmCalls', [
                      {'action': 'click', 'x': 100 * llmCalls, 'y': 200}
                    ])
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
              'message': {'role': 'assistant', 'content': '續跑完成'}
            }
          ]
        })),
        200,
      );
    });

    final client = OpenAiCompatibleClient(
      const AiProviderConfig(
        baseUrl: 'http://127.0.0.1:11434/v1',
        apiKey: '',
        model: 'test-vl',
      ),
      httpClient: mockLlm,
    );

    final agent = RustDeskAiAgent(
      backend: backend,
      modelClient: client,
      maxRounds: 2,
      settleDelay: Duration.zero,
    );

    final paused = await agent.runDetailed('s1', '多步驟任務');
    expect(paused.reachedMaxRounds, isTrue);
    expect(paused.message, contains('maximum rounds (2)'));
    expect(paused.messages, isNotEmpty);

    final resumed = await agent.runDetailed(
      's1',
      '多步驟任務',
      resumeMessages: paused.messages,
    );
    expect(resumed.reachedMaxRounds, isFalse);
    expect(resumed.message, '續跑完成');
  });
}
