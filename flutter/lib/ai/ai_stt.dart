// 語音轉文字（STT）模組：支援明確 opt-in 的 Groq Whisper 與本機 whisper-server
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// 語音轉文字模式（預設僅使用本機 Whisper，絕不靜默切換至雲端）
enum AiSttMode { localWhisper, groqWhisper }

/// 語音轉文字設定
class AiSttConfig {
  final AiSttMode mode;
  final String localUrl;
  final String groqApiKey;
  final String groqModel;
  final String language;

  const AiSttConfig({
    this.mode = AiSttMode.localWhisper,
    this.localUrl = 'http://127.0.0.1:8178/inference',
    this.groqApiKey = '',
    this.groqModel = 'whisper-large-v3-turbo',
    this.language = 'auto',
  });
}

/// 統一的語音轉文字介面
abstract class AiSttClient {
  Future<String> transcribeWav(Uint8List wavBytes);
}

/// 支援本機 whisper-server 與 Groq Whisper API 的語音轉文字實作
class WhisperSttClient implements AiSttClient {
  final AiSttConfig config;
  final http.Client _http;

  WhisperSttClient(this.config, {http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  @override
  Future<String> transcribeWav(Uint8List wavBytes) async {
    if (config.mode == AiSttMode.groqWhisper) {
      if (config.groqApiKey.isEmpty) {
        throw StateError('Groq Whisper requires GROQ_API_KEY.');
      }
      return _postMultipart(
        Uri.parse('https://api.groq.com/openai/v1/audio/transcriptions'),
        wavBytes,
        headers: {'Authorization': 'Bearer ${config.groqApiKey}'},
        fields: {
          'model': config.groqModel,
          'response_format': 'json',
          'temperature': '0',
          if (config.language != 'auto' && config.language.isNotEmpty)
            'language': config.language,
        },
      );
    }

    return _postMultipart(
      Uri.parse(config.localUrl),
      wavBytes,
      fields: {
        'response_format': 'json',
        'temperature': '0',
        'language': config.language.isEmpty ? 'auto' : config.language,
      },
    );
  }

  Future<String> _postMultipart(
    Uri uri,
    Uint8List wavBytes, {
    Map<String, String> headers = const {},
    Map<String, String> fields = const {},
  }) async {
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(headers)
      ..fields.addAll(fields)
      ..files.add(http.MultipartFile.fromBytes(
        'file',
        wavBytes,
        filename: 'command.wav',
      ));

    final res = await _http
        .send(req)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 30));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Speech recognition failed (HTTP ${res.statusCode}).');
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is! Map || decoded['text'] is! String) {
      throw StateError('Missing transcript from speech service.');
    }
    return (decoded['text'] as String).replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}
