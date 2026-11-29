import 'package:http/http.dart' as http;

import 'ai_service.dart';
import 'remote_ai_service.dart';

export 'remote_ai_service.dart' show AIServiceException;

class GeminiAIService extends RemoteAIService {
  GeminiAIService({
    required this.apiKey,
    this.model = defaultModel,
    http.Client? client,
    this.timeout = const Duration(seconds: 90),
  }) : _ownsClient = client == null,
       client = client ?? http.Client();

  static const defaultModel = 'gemini-3.8-flash';
  static const _base = 'https://generativelanguage.googleapis.com/v1beta';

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
  AIProvider get provider => AIProvider.google;

  @override
  String get displayName => 'Gemini API';

  @override
  Future<String> generate(
    String prompt,
    AICancellation cancellation, {
    required int maxOutputTokens,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw const AIServiceException('Gemini APIキーを設定してください。');
    }
    if (!aiModelNamePattern.hasMatch(model)) {
      throw const AIServiceException('Geminiモデル名が不正です。');
    }
    final envelope = await postJson(
      client,
      Uri.parse('$_base/models/$model:generateContent'),
      {'x-goog-api-key': apiKey},
      {
        'systemInstruction': {
          'parts': [
            {'text': RemoteAIService.systemPrompt},
          ],
        },
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': prompt},
            ],
          },
        ],
        'generationConfig': {
          'responseMimeType': 'application/json',
          'maxOutputTokens': maxOutputTokens,
        },
      },
      cancellation,
      timeout,
    );
    final candidates = envelope['candidates'];
    if (candidates is! List || candidates.isEmpty) {
      throw const AIServiceException('AIから回答がありません。依頼内容を短くして再試行してください。');
    }
    final candidate = candidates.first;
    final parts = candidate is Map ? candidate['content'] : null;
    final textParts = parts is Map ? parts['parts'] : null;
    if (textParts is! List) {
      throw const AIServiceException('Gemini APIの応答に本文がありません。');
    }
    return textParts
        .whereType<Map>()
        .map((part) => part['text'])
        .whereType<String>()
        .join();
  }
}
