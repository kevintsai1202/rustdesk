// OpenAI-compatible 視覺與原生 Tool Calling 用戶端（預設內建 Muse AI / OpenAI / DeepSeek / Ollama）
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'ai_safety.dart';

/// 內建支援的 AI Provider 預設設定
class AiProviderPreset {
  final String id;
  final String label;
  final String baseUrl;
  final String defaultModel;

  const AiProviderPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.defaultModel,
  });
}

/// 內建 Provider 清單（包含 Meta Model API / Muse AI）
const List<AiProviderPreset> kAiProviderPresets = [
  AiProviderPreset(
    id: 'muse',
    label: 'Muse (Meta Model API)',
    baseUrl: 'https://api.meta.ai/v1',
    defaultModel: 'muse-ember-1.1',
  ),
  AiProviderPreset(
    id: 'openai',
    label: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o',
  ),
  AiProviderPreset(
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    defaultModel: 'deepseek-flash',
  ),
  AiProviderPreset(
    id: 'ollama',
    label: 'Ollama (Local)',
    baseUrl: 'http://127.0.0.1:11434/v1',
    defaultModel: 'qwen3-vl:2b-instruct',
  ),
];

/// 使用者目前的 AI 連線設定
class AiProviderConfig {
  final String baseUrl;
  final String apiKey;
  final String model;
  final String label;

  const AiProviderConfig({
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    this.label = 'AI Provider',
  });

  /// 正規化 `/chat/completions` 端點網址
  String get chatCompletionsUrl {
    final trimmed = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return trimmed.endsWith('/chat/completions')
        ? trimmed
        : '$trimmed/chat/completions';
  }
}

/// 模型單輪回覆結構（文字回答或單一工具呼叫：desktop / web_search / web_fetch）
class AiModelReply {
  final String? content;
  final String? toolName;
  final String? toolCallId;
  final Map<String, dynamic>? toolArguments;

  /// 同一則回覆中不會執行的其他 tool call，仍須逐一回覆，否則服務會拒絕下一輪請求
  final List<String> skippedToolCallIds;
  final Map<String, dynamic> rawAssistantMessage;

  const AiModelReply({
    this.content,
    this.toolName,
    this.toolCallId,
    this.toolArguments,
    this.skippedToolCallIds = const [],
    required this.rawAssistantMessage,
  });

  bool get hasToolCall => toolCallId != null && toolArguments != null;
}

/// 產生傳給模型的 `desktop` 工具 JSON Schema（含特寫 zoom 說明）
Map<String, dynamic> buildDesktopToolSchema() {
  return {
    'type': 'function',
    'function': {
      'name': 'desktop',
      'description':
          'Perform 1-$kAiMaxStepsPerBatch ordered actions on the remote desktop. '
          'All positions use 0 to 1000 on each axis. '
          'drag goes from x, y to to_x, to_y. '
          'paste replaces the remote clipboard and pastes text; prefer it for long text. '
          'If a small target is unclear, inspect it first using zoom alone in steps, '
          'e.g. [{"action":"zoom","x":400,"y":300,"w":200,"h":150,"effect":"none"}] '
          '(w and h between 10 and 500, at most 3 close-ups per request).',
      'parameters': {
        'type': 'object',
        'required': ['steps'],
        'properties': {
          'steps': {
            'type': 'array',
            'minItems': 1,
            'maxItems': kAiMaxStepsPerBatch,
            'items': {
              'type': 'object',
              'required': ['action', 'effect'],
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': [...kAiSupportedActions, 'zoom'],
                },
                'x': {'type': 'number', 'minimum': 0, 'maximum': 1000},
                'y': {'type': 'number', 'minimum': 0, 'maximum': 1000},
                'to_x': {'type': 'number', 'minimum': 0, 'maximum': 1000},
                'to_y': {'type': 'number', 'minimum': 0, 'maximum': 1000},
                'w': {'type': 'number', 'minimum': 10, 'maximum': 500},
                'h': {'type': 'number', 'minimum': 10, 'maximum': 500},
                'text': {'type': 'string'},
                'dy': {'type': 'integer', 'minimum': -3000, 'maximum': 3000},
                'seconds': {'type': 'number', 'minimum': 0.1, 'maximum': 10},
                'effect': {
                  'type': 'string',
                  'enum': AiEffect.values.map((e) => e.name).toList(),
                },
              },
            },
          },
        },
      },
    },
  };
}

/// 產生傳給模型的 `web_search` 背景搜尋工具 JSON Schema
Map<String, dynamic> buildWebSearchToolSchema() {
  return {
    'type': 'function',
    'function': {
      'name': 'web_search',
      'description':
          'Search the web in the background without touching the remote screen. '
          'Use this when stuck on an unfamiliar error message, command, shortcut, or procedure.',
      'parameters': {
        'type': 'object',
        'required': ['query'],
        'properties': {
          'query': {
            'type': 'string',
            'description': 'Concise search keywords.',
          },
        },
      },
    },
  };
}

/// 產生傳給模型的 `web_fetch` 背景讀取網頁純文字工具 JSON Schema
Map<String, dynamic> buildWebFetchToolSchema() {
  return {
    'type': 'function',
    'function': {
      'name': 'web_fetch',
      'description':
          'Fetch readable plain text from an http:// or https:// URL in the background '
          'when a search snippet is not detailed enough.',
      'parameters': {
        'type': 'object',
        'required': ['url'],
        'properties': {
          'url': {
            'type': 'string',
            'description': 'Target http:// or https:// URL.',
          },
        },
      },
    },
  };
}

/// OpenAI-compatible Chat Completions 用戶端（不洩漏金鑰至例外訊息）
class OpenAiCompatibleClient {
  final AiProviderConfig config;
  final http.Client _http;

  OpenAiCompatibleClient(this.config, {http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  /// 送出多輪對話與最新遠端畫面，回傳文字答案或工具呼叫
  Future<AiModelReply> complete(
    List<Map<String, dynamic>> messages, {
    bool enableWebTools = false,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (config.apiKey.isNotEmpty) 'Authorization': 'Bearer ${config.apiKey}',
    };
    final tools = <Map<String, dynamic>>[
      buildDesktopToolSchema(),
      if (enableWebTools) buildWebSearchToolSchema(),
      if (enableWebTools) buildWebFetchToolSchema(),
    ];
    final body = jsonEncode({
      'model': config.model,
      'messages': messages,
      'tools': tools,
      'parallel_tool_calls': false,
    });

    final response = await _http
        .post(Uri.parse(config.chatCompletionsUrl), headers: headers, body: body)
        .timeout(timeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError(
        '${config.label} returned HTTP ${response.statusCode}. Check model availability and API key.',
      );
    }

    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw AiInvalidPlanException('Invalid response from ${config.label}.');
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw AiInvalidPlanException('No response from ${config.label}.');
    }
    final choice = choices.first as Map;
    if (choice['finish_reason'] == 'length') {
      throw AiInvalidPlanException('The model response ended early.');
    }
    final message = choice['message'];
    if (message is! Map<String, dynamic>) {
      throw AiInvalidPlanException('No message from ${config.label}.');
    }

    final allowedTools = <String>{
      'desktop',
      if (enableWebTools) 'web_search',
      if (enableWebTools) 'web_fetch',
    };
    final toolCalls = message['tool_calls'];
    if (toolCalls is List && toolCalls.isNotEmpty) {
      final first = toolCalls.first;
      final firstFn = first is Map ? first['function'] : null;
      final toolName = firstFn is Map ? firstFn['name'] : null;
      if (first is! Map ||
          first['id'] is! String ||
          (first['id'] as String).isEmpty ||
          toolName is! String ||
          !allowedTools.contains(toolName)) {
        throw AiInvalidPlanException('Unknown or malformed tool call.');
      }
      final rawArgs = (firstFn as Map)['arguments'];
      Map<String, dynamic>? parsedArgs;
      try {
        final obj = rawArgs is String ? jsonDecode(rawArgs) : rawArgs;
        if (obj is Map<String, dynamic>) parsedArgs = obj;
      } catch (_) {
        parsedArgs = null;
      }
      if (parsedArgs == null) {
        throw AiInvalidPlanException('Invalid tool arguments from ${config.label}.');
      }
      final skippedIds = <String>[];
      for (final call in toolCalls.skip(1)) {
        final id = call is Map ? call['id'] : null;
        if (id is! String ||
            id.isEmpty ||
            id == first['id'] ||
            skippedIds.contains(id)) {
          throw AiInvalidPlanException('Unknown or malformed tool call.');
        }
        skippedIds.add(id);
      }
      return AiModelReply(
        toolName: toolName,
        toolCallId: first['id'] as String,
        toolArguments: parsedArgs,
        skippedToolCallIds: skippedIds,
        rawAssistantMessage: message,
      );
    }

    final content = message['content'];
    if (content is String && content.trim().isNotEmpty) {
      return AiModelReply(
        content: content.trim(),
        rawAssistantMessage: message,
      );
    }
    throw AiInvalidPlanException(
      'No answer from ${config.label}.',
      'Call desktop or answer in text if finished.',
    );
  }
}
