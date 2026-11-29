import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'ai_service.dart';
import 'document.dart';

class AIServiceException implements Exception {
  const AIServiceException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Gemini API adapter. The prompt contains only the explicitly selected
/// objects; media payloads and unrelated pages are never sent.
class GeminiAIService implements AIService {
  GeminiAIService({
    required this.apiKey,
    this.model = 'gemini-3.8-flash',
    http.Client? client,
    this.timeout = const Duration(seconds: 90),
  }) : _ownsClient = client == null,
       client = client ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client client;
  final bool _ownsClient;
  final Duration timeout;

  void close() {
    if (_ownsClient) client.close();
  }

  static const _base = 'https://generativelanguage.googleapis.com/v1beta';
  static const _systemPrompt = '''
You are an assistant for a vector whiteboard. Return only a JSON object with
exactly these fields: "explanation" (string) and "operations" (array). Each
operation has "operation" ("create" or "update") and "object", a complete
IdeaBoard BoardObject JSON object. Preserve all unchanged object fields.
Updates may target only the supplied selected object IDs and may not update
stroke, image, or audio objects. To convert raw input, create a linked result
with its id in sourceIds. New objects must use a unique id and an editable,
visible layer ID from the supplied list. Do not invent layer IDs. Keep all
coordinates finite and sizes positive. Available object kinds are stroke,
text, shape, connector, image, group, audio, aiResult; shape and line styles
must use their serialized enum names. Do not create or modify any object
unless the user's request asks for it. Never return markdown fences.
''';

  @override
  AIProvider get provider => AIProvider.google;

  Future<void> checkConnection(AICancellation cancellation) async {
    final response = await _generate(
      'Return this exact JSON: {"ok":true}',
      cancellation,
      maxOutputTokens: 64,
    );
    final decoded = _decodeJson(response);
    if (decoded is! Map || decoded['ok'] != true) {
      throw const AIServiceException('Gemini APIから想定外の応答がありました。');
    }
  }

  @override
  Future<AIProposal> propose(
    AIRequest request,
    AICancellation cancellation,
  ) async {
    cancellation.throwIfCancelled();
    final prompt = request.prompt.trim();
    if (prompt.isEmpty || prompt.length > 4000) {
      throw const AIServiceException('依頼文は1〜4000文字で入力してください。');
    }
    final page = request.document.pages.where((p) => p.id == request.pageId);
    if (page.isEmpty) throw const AIServiceException('対象ページが見つかりません。');
    final selected = page.single.objects
        .where((object) => request.selectedIds.contains(object.id))
        .toList();
    if (selected.isEmpty || selected.length > 30) {
      throw const AIServiceException('選択するオブジェクトは1〜30個にしてください。');
    }
    if (selected.any(
      (object) =>
          object.kind == ObjectKind.image || object.kind == ObjectKind.audio,
    )) {
      throw const AIServiceException('画像・音声はまだAIに送信できません。選択から外してください。');
    }
    final layers = page.single.layers
        .where((layer) => layer.visible && !layer.locked)
        .map((layer) => {'id': layer.id})
        .toList();
    if (layers.isEmpty) throw const AIServiceException('編集可能なレイヤーがありません。');
    final selectedJson = [
      for (final object in selected)
        {
          ...object.toJson(),
          'data': null,
          'points': [
            for (final point in object.points)
              {'x': point.position.dx, 'y': point.position.dy},
          ],
        },
    ];
    final content = jsonEncode({
      'request': prompt,
      'document': {'id': request.document.id, 'name': request.document.name},
      'page': {'id': request.pageId, 'name': page.single.name},
      'editableLayerIds': layers.map((layer) => layer['id']).toList(),
      'selectedObjects': selectedJson,
      'responseFormat': {
        'explanation': 'string',
        'operations': [
          {
            'operation': 'create or update',
            'object': 'complete BoardObject JSON',
          },
        ],
      },
    });
    if (utf8.encode(content).length > 512 * 1024) {
      throw const AIServiceException('選択内容が大きすぎます。選択数を減らしてください。');
    }
    final text = await _generate(content, cancellation);
    cancellation.throwIfCancelled();
    final decoded = _decodeJson(text);
    if (decoded is! Map<String, dynamic> ||
        decoded['explanation'] is! String ||
        decoded['operations'] is! List) {
      throw const AIServiceException('AI応答のJSON形式が不正です。');
    }
    final operations = (decoded['operations'] as List).map((operation) {
      if (operation is! Map<String, dynamic>) {
        throw const AIServiceException('AI操作案の形式が不正です。');
      }
      return AIOperation.fromJson(operation);
    }).toList();
    final allowedUpdateIds = {
      for (final object in selected)
        if (object.kind != ObjectKind.stroke &&
            object.kind != ObjectKind.image &&
            object.kind != ObjectKind.audio)
          object.id,
    };
    if (operations.any(
      (operation) =>
          operation.kind == AIOperationKind.update &&
          !allowedUpdateIds.contains(operation.object.id),
    )) {
      throw const AIServiceException('AIが選択範囲外のオブジェクトを変更しようとしました。');
    }
    return AIProposal(
      documentId: request.document.id,
      pageId: request.pageId,
      baseRevision: request.document.revision,
      explanation: decoded['explanation'] as String,
      operations: operations,
      allowedUpdateIds: allowedUpdateIds,
    );
  }

  Future<String> _generate(
    String prompt,
    AICancellation cancellation, {
    int maxOutputTokens = 8192,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw const AIServiceException('Gemini APIキーを設定してください。');
    }
    if (!RegExp(r'^[a-zA-Z0-9._-]{1,100}$').hasMatch(model)) {
      throw const AIServiceException('Geminiモデル名が不正です。');
    }
    final uri = Uri.parse('$_base/models/$model:generateContent');
    final request =
        http.AbortableRequest(
            'POST',
            uri,
            abortTrigger: cancellation.whenCancelled,
          )
          ..headers['content-type'] = 'application/json'
          ..headers['x-goog-api-key'] = apiKey
          ..body = jsonEncode({
            'systemInstruction': {
              'parts': [
                {'text': _systemPrompt},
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
          });
    try {
      final response = await http.Response.fromStream(
        await client.send(request),
      ).timeout(timeout);
      cancellation.throwIfCancelled();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final message = _errorMessage(response.body);
        throw AIServiceException(
          'Gemini API エラー (${response.statusCode})'
          '${message == null ? '' : ': $message'}',
        );
      }
      final envelope = _decodeJson(response.body);
      if (envelope is! Map<String, dynamic>) {
        throw const AIServiceException('Gemini APIの応答形式が不正です。');
      }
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
    } on TimeoutException {
      cancellation.cancel();
      throw const AIServiceException('AIへの接続がタイムアウトしました。');
    } on http.RequestAbortedException {
      cancellation.throwIfCancelled();
      rethrow;
    } on SocketException catch (error) {
      throw AIServiceException('AIに接続できません: ${error.message}');
    } on http.ClientException catch (error) {
      throw AIServiceException('AIに接続できません: ${error.message}');
    }
  }

  Object? _decodeJson(String source) {
    try {
      return jsonDecode(source);
    } on FormatException {
      throw const AIServiceException('AI応答のJSONを読み取れませんでした。');
    }
  }

  String? _errorMessage(String body) {
    final Object? decoded;
    try {
      decoded = _decodeJson(body);
    } on AIServiceException {
      return null;
    }
    if (decoded is! Map) return null;
    final error = decoded['error'];
    if (error is! Map || error['message'] is! String) return null;
    final message = (error['message'] as String).replaceAll(
      RegExp(r'[\r\n]+'),
      ' ',
    );
    return message.length <= 240 ? message : '${message.substring(0, 240)}…';
  }
}
