import 'package:http/http.dart' as http;

import 'ai_service.dart';
import 'remote_ai_service.dart';

export 'remote_ai_service.dart' show AIServiceException;

/// OpenAI Responses API adapter.
class OpenAIAIService extends RemoteAIService {
  OpenAIAIService({
    required this.apiKey,
    this.model = defaultModel,
    http.Client? client,
    this.timeout = const Duration(seconds: 180),
  }) : _ownsClient = client == null,
       client = client ?? http.Client();

  static const defaultModel = 'gpt-6.2-sol';
  static final _endpoint = Uri.https('api.openai.com', '/v1/responses');

  final String apiKey;
  final String model;
  final http.Client client;
  final bool _ownsClient;
  final Duration timeout;

  @override
  void close() {
    if (_ownsClient) client.close();
  }

  @override
  AIProvider get provider => AIProvider.openAI;

  @override
  String get displayName => 'OpenAI API';

  @override
  Future<String> generate(
    String prompt,
    AICancellation cancellation, {
    required int maxOutputTokens,
    bool connectionTest = false,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw const AIServiceException('OpenAI APIキーを設定してください。');
    }
    if (!aiModelNamePattern.hasMatch(model)) {
      throw const AIServiceException('OpenAIモデル名が不正です。');
    }
    final envelope = await postJson(
      client,
      _endpoint,
      {'authorization': 'Bearer $apiKey'},
      {
        'model': model,
        if (!connectionTest) 'instructions': RemoteAIService.systemPrompt,
        'input': prompt,
        'text': {
          'format': {'type': 'json_object'},
        },
        'max_output_tokens': maxOutputTokens,
        // Board content must not be retained server-side for later retrieval.
        'store': false,
      },
      cancellation,
      timeout,
    );
    final status = envelope['status'];
    if (status == 'incomplete') {
      throw const AIServiceException('AIの回答が途中で終了しました。選択数や依頼内容を減らして再試行してください。');
    }
    if (status is String && status != 'completed') {
      throw AIServiceException('OpenAI APIの処理が完了しませんでした ($status)。');
    }
    final output = envelope['output'];
    if (output is! List) {
      throw const AIServiceException('OpenAI APIの応答に本文がありません。');
    }
    final buffer = StringBuffer();
    for (final item in output.whereType<Map>()) {
      if (item['type'] != 'message' || item['content'] is! List) continue;
      for (final part in (item['content'] as List).whereType<Map>()) {
        if (part['type'] == 'refusal') {
          throw const AIServiceException('AIがこの依頼への回答を拒否しました。');
        }
        if (part['type'] == 'output_text' && part['text'] is String) {
          buffer.write(part['text']);
        }
      }
    }
    if (buffer.isEmpty) {
      throw const AIServiceException('AIから回答がありません。依頼内容を短くして再試行してください。');
    }
    return buffer.toString();
  }
}
