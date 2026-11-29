import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'ai_service.dart';
import 'document.dart';

/// Failure categories that indicate the provider's load state.
enum AIFailureKind { overloaded, rateLimited, timeout, other }

class AIServiceException implements Exception {
  const AIServiceException(
    this.message, {
    this.kind = AIFailureKind.other,
    this.statusCode,
  });
  final String message;
  final AIFailureKind kind;
  final int? statusCode;

  @override
  String toString() => message;
}

final aiModelNamePattern = RegExp(r'^[a-zA-Z0-9._-]{1,100}$');

/// Shared request scoping and response validation for cloud LLM providers.
/// The prompt contains only the explicitly selected objects; media payloads
/// and unrelated pages are never sent.
abstract class RemoteAIService implements AIService {
  static const systemPrompt = '''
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

  /// Human-readable provider name used in error messages.
  String get displayName;

  void close();

  /// Sends [prompt] with [systemPrompt] and returns the model's JSON text.
  /// For a [connectionTest] the board instructions are omitted and an
  /// implementation may use a faster model than the configured one.
  Future<String> generate(
    String prompt,
    AICancellation cancellation, {
    required int maxOutputTokens,
    bool connectionTest = false,
  });

  /// Non-generative check that the configured model exists.
  Future<void> verifyModel(AICancellation cancellation) async {}

  Future<void> checkConnection(AICancellation cancellation) async {
    await verifyModel(cancellation);
    final response = await generate(
      'Reply with this exact JSON and nothing else: {"ok":true}',
      cancellation,
      maxOutputTokens: 1024,
      connectionTest: true,
    );
    final decoded = decodeJson(response);
    if (decoded is! Map || decoded['ok'] != true) {
      throw AIServiceException('$displayNameから想定外の応答がありました。');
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
        .map((layer) => layer.id)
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
      'editableLayerIds': layers,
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
    final text = await generate(content, cancellation, maxOutputTokens: 16384);
    cancellation.throwIfCancelled();
    final decoded = decodeJson(text);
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

  /// POSTs [body] as JSON and returns the decoded success envelope.
  Future<Map<String, dynamic>> postJson(
    http.Client client,
    Uri uri,
    Map<String, String> headers,
    Map<String, Object?> body,
    AICancellation cancellation,
    Duration timeout,
  ) => sendJson(client, 'POST', uri, headers, body, cancellation, timeout);

  Future<Map<String, dynamic>> sendJson(
    http.Client client,
    String method,
    Uri uri,
    Map<String, String> headers,
    Map<String, Object?>? body,
    AICancellation cancellation,
    Duration timeout,
  ) async {
    final request = http.AbortableRequest(
      method,
      uri,
      abortTrigger: cancellation.whenCancelled,
    )..headers.addAll(headers);
    if (body != null) {
      request
        ..headers['content-type'] = 'application/json'
        ..body = jsonEncode(body);
    }
    try {
      // Non-streaming endpoints hold headers until generation finishes, so
      // the timeout must cover send() as well as the body read.
      final response = await Future(
        () async => http.Response.fromStream(await client.send(request)),
      ).timeout(timeout);
      cancellation.throwIfCancelled();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final message = errorMessage(response.body);
        final kind = switch (response.statusCode) {
          502 || 503 || 504 => AIFailureKind.overloaded,
          429 => AIFailureKind.rateLimited,
          _ => AIFailureKind.other,
        };
        final hint = switch (kind) {
          AIFailureKind.overloaded => '\nモデルが混雑しています。数分おいて再試行してください。',
          AIFailureKind.rateLimited =>
            '\n利用上限（レート制限・クォータ）に達しました。時間をおくか、利用プランを確認してください。',
          _ => '',
        };
        throw AIServiceException(
          '$displayName エラー (${response.statusCode})'
          '${message == null ? '' : ': $message'}$hint',
          kind: kind,
          statusCode: response.statusCode,
        );
      }
      final envelope = decodeJson(response.body);
      if (envelope is! Map<String, dynamic>) {
        throw AIServiceException('$displayNameの応答形式が不正です。');
      }
      return envelope;
    } on TimeoutException {
      cancellation.cancel();
      throw AIServiceException(
        'AIの応答が${timeout.inSeconds}秒以内に返りませんでした（タイムアウト）。'
        'モデルが混雑している可能性があります。',
        kind: AIFailureKind.timeout,
      );
    } on http.RequestAbortedException {
      cancellation.throwIfCancelled();
      rethrow;
    } on SocketException catch (error) {
      throw AIServiceException('AIに接続できません: ${error.message}');
    } on http.ClientException catch (error) {
      throw AIServiceException('AIに接続できません: ${error.message}');
    }
  }

  Object? decodeJson(String source) {
    try {
      return jsonDecode(source);
    } on FormatException {
      throw const AIServiceException('AI応答のJSONを読み取れませんでした。');
    }
  }

  String? errorMessage(String body) {
    final Object? decoded;
    try {
      decoded = decodeJson(body);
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
