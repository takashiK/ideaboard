import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:http/http.dart' as http;

import 'ai_service.dart';
import 'document.dart';
import 'shape_geometry.dart';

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

/// Up to 100 visible, unselected shapes, texts, connectors and groups in
/// [viewport] that are sent as read-only context. Raw ink and media are
/// never included.
List<BoardObject> aiContextObjects(
  BoardPage page,
  Rect viewport,
  Set<String> selectedIds,
) {
  final visible = {
    for (final layer in page.layers)
      if (layer.visible) layer.id,
  };
  return page.objects
      .where(
        (o) =>
            !selectedIds.contains(o.id) &&
            visible.contains(o.layerId) &&
            (o.kind == ObjectKind.shape ||
                o.kind == ObjectKind.text ||
                o.kind == ObjectKind.connector ||
                o.kind == ObjectKind.group) &&
            o.bounds.inflate(1).overlaps(viewport),
      )
      .take(100)
      .toList();
}

/// Shared request scoping and response validation for cloud LLM providers.
/// The prompt contains only the explicitly selected objects; media payloads
/// and unrelated pages are never sent.
abstract class RemoteAIService implements AIService {
  static const systemPrompt = '''
You are an assistant for a vector whiteboard (a drawing and architecture
diagram tool). Return only a JSON object with the fields "explanation"
(string), "understanding" (array), "replaceSources" (boolean) and
"operations" (array). Each operation has "operation" ("create", "update" or
"delete") and a short "label" in the language of the request that describes
the change for a review list (for example "Camera を追加",
"Camera → Server を接続"). "create" and "update" also have "object", a
complete IdeaBoard BoardObject JSON object; preserve all unchanged object
fields. "delete" has only "id". Updates and deletes may target only the
supplied selected object IDs and may not target stroke, image, or audio
objects. Before deleting an object, delete or update every selected object
whose "children" or "sources" refer to it; a delete is rejected while an
object you do not change still refers to it.

BoardObject fields: id, kind, layer, x, y, w, h (world units, w/h >= 0),
color and textColor (ARGB integers such as 4280759117 = 0xFF27334D), fill
(ARGB integer or null), width (line width 0 < width <= 100), text, shape,
points, data (null), sources (source object IDs), children, fontSize, dash,
startHead, endHead, startId, endId, role (diagram role of an existing
object; keep it unchanged in updates and omit it for new objects).
kind: stroke, text, shape, connector, group. shape: rectangle, ellipse,
triangle, diamond, line, arrow, roundedRectangle, rightTriangle,
parallelogram, trapezoid, pentagon, hexagon, octagon, star, plus, cloud,
callout, cylinder, document, terminator, predefinedProcess, manualInput,
curve, elbow, person, queue. dash: solid, dashed, dotted, dashDot, longDash.
startHead/endHead: none, arrow, triangle, circle, diamond. A stroke is a
freehand polyline: its points are [{"x":..,"y":..}] relative to the object's
x/y (0..w, 0..h), and it needs at least 2 points. Use strokes with many
points for smooth artistic curves, and shapes with fill colours for filled
areas. A line, arrow, curve or elbow shape (or a connector) goes from its
first point to its last point; set "startId"/"endId" to the IDs of the
objects it connects and the app glues the ends to their outlines. A group
lists its member IDs in "children". Put a label inside a shape with the
shape's "text" instead of a separate text object.

"understanding" lists what existing objects mean, as
[{"id": object ID, "meaning": short description}], for example a box with a
lens drawn in it is "カメラ". Include it when the user asks to explain,
structure or tidy the diagram. "relations" in the input describe which
selected objects lie inside which selected shapes.

To structure or tidy a diagram (for example "システム構成図として整理",
"フローチャートにして", "整列して"): infer the meaning of each element, use
consistent shapes and sizes for elements of the same role, align them on a
grid with even spacing, connect related elements with arrows that use
"startId"/"endId", put text inside shapes, and group related elements.

Selected strokes are the user's raw handwriting. When the user asks to
transform, redraw, clean up, stylise or regenerate them (for example "変形して",
"清書して", "アーティスティックにして"), create new objects that realise the
requested result at about the same place, put the IDs of the strokes they
replace in each new object's "sources", and set "replaceSources" to true so
the app hides the original ink (the user can restore it later). Set
"replaceSources" to false when the new objects should be added next to the
original.

"contextObjects" are other objects visible on screen. They are read-only:
never update or delete them, but new connectors may attach to them with
"startId"/"endId" and new objects may be placed relative to them. When the
request names an element (for example "Camera") use the context or selected
object whose text or meaning matches. Place new objects inside
"placementArea" when it is given, avoiding overlaps. "previousProposal", when
present, is your earlier answer that the user wants changed; return a
complete new answer that applies the follow-up request to it.

New objects must use a unique id and an editable, visible layer ID from the
supplied list. Do not invent layer IDs. Keep all coordinates finite. Do not
create, modify or delete any object unless the user's request asks for it.
If the request cannot be done within these rules, return an empty
"operations" array and explain why in the language of the request. Write
"explanation", "label" and "meaning" in the language of the request. Never
return markdown fences.
''';

  /// Human-readable provider name used in error messages.
  String get displayName;

  static const transcriptionPrompt =
      'Transcribe the speech in this audio verbatim in its original language. '
      'Output only the transcript text, without any preface, explanation, '
      'speaker labels or timestamps. If nothing intelligible is said, output '
      'nothing.';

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
    final viewport = request.viewport;
    if (selected.length > 30 || (selected.isEmpty && viewport == null)) {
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
    final context = viewport == null
        ? const <BoardObject>[]
        : aiContextObjects(page.single, viewport, request.selectedIds);
    final previous = request.previous;
    final content = jsonEncode({
      'request': prompt,
      'document': {'id': request.document.id, 'name': request.document.name},
      'page': {'id': request.pageId, 'name': page.single.name},
      'editableLayerIds': layers,
      'selectedObjects': selectedJson,
      if (selected.length > 1) 'relations': _relations(selected),
      if (viewport != null)
        'placementArea': {
          'x': viewport.left.roundToDouble(),
          'y': viewport.top.roundToDouble(),
          'w': viewport.width.roundToDouble(),
          'h': viewport.height.roundToDouble(),
        },
      if (context.isNotEmpty)
        'contextObjects': [for (final o in context) _summary(o)],
      if (previous != null)
        'previousProposal': {
          'explanation': previous.explanation,
          'operations': [
            for (final operation in previous.operations)
              operation.kind == AIOperationKind.delete
                  ? {'operation': 'delete', 'id': operation.object.id}
                  : {
                      'operation': operation.kind.name,
                      'label': ?operation.label,
                      'object': _summary(operation.object),
                    },
          ],
        },
      'responseFormat': {
        'explanation': 'string',
        'understanding': [
          {'id': 'existing object ID', 'meaning': 'string'},
        ],
        'replaceSources': 'boolean',
        'operations': [
          {
            'operation': 'create or update',
            'label': 'string',
            'object': 'complete BoardObject JSON',
          },
          {'operation': 'delete', 'label': 'string', 'id': 'selected ID'},
        ],
      },
    });
    if (utf8.encode(content).length > 512 * 1024) {
      throw const AIServiceException('選択内容が大きすぎます。選択数を減らしてください。');
    }
    final text = await generate(content, cancellation, maxOutputTokens: 32768);
    cancellation.throwIfCancelled();
    final decoded = decodeJson(text);
    if (decoded is! Map<String, dynamic> ||
        decoded['explanation'] is! String ||
        decoded['operations'] is! List ||
        (decoded['understanding'] != null &&
            decoded['understanding'] is! List)) {
      throw const AIServiceException('AI応答のJSON形式が不正です。');
    }
    final allowedUpdateIds = {
      for (final object in selected)
        if (object.kind != ObjectKind.stroke &&
            object.kind != ObjectKind.image &&
            object.kind != ObjectKind.audio)
          object.id,
    };
    final rawOperations = decoded['operations'] as List;
    final operations = <AIOperation>[];
    for (var i = 0; i < rawOperations.length; i++) {
      final operation = rawOperations[i];
      if (operation is! Map<String, dynamic>) {
        throw const AIServiceException('AI操作案の形式が不正です。');
      }
      try {
        if (operation['operation'] == 'delete') {
          final object = operation['object'];
          final id = operation['id'] ?? (object is Map ? object['id'] : null);
          final target = selected.where((o) => o.id == id).firstOrNull;
          if (target == null || !allowedUpdateIds.contains(target.id)) {
            throw const AIServiceException('AIが選択範囲外のオブジェクトを削除しようとしました。');
          }
          operations.add(
            AIOperation(
              AIOperationKind.delete,
              target,
              label: parseAILabel(operation['label']),
            ),
          );
          continue;
        }
        operations.add(AIOperation.fromJson(_withInkDefaults(operation)));
      } on FormatException catch (error) {
        throw AIServiceException(
          'AI操作案の${i + 1}件目を読み込めません: ${error.message}\n'
          '依頼内容を変えるか、もう一度試してください。',
        );
      }
    }
    if (operations.any(
      (operation) =>
          operation.kind == AIOperationKind.update &&
          !allowedUpdateIds.contains(operation.object.id),
    )) {
      throw const AIServiceException('AIが選択範囲外のオブジェクトを変更しようとしました。');
    }
    final replace = decoded['replaceSources'];
    if (replace != null && replace is! bool) {
      throw const AIServiceException('AI応答のJSON形式が不正です。');
    }
    final selectedInk = [
      for (final object in selected)
        if (object.kind == ObjectKind.stroke) object.id,
    ];
    // A regeneration must stay restorable, so unlinked new objects are tied
    // to the selected ink they replace.
    if (replace == true && selectedInk.isNotEmpty) {
      for (var i = 0; i < operations.length; i++) {
        final operation = operations[i];
        if (operation.kind == AIOperationKind.create &&
            operation.object.sourceIds.isEmpty) {
          operations[i] = AIOperation(
            operation.kind,
            operation.object.copyWith(sourceIds: selectedInk),
            label: operation.label,
          );
        }
      }
    }
    final linked = {
      for (final operation in operations)
        if (operation.kind == AIOperationKind.create)
          ...operation.object.sourceIds,
    };
    final replaceableIds = selectedInk.where(linked.contains).toSet();
    final known = {
      for (final o in selected) o.id,
      for (final o in context) o.id,
    };
    return AIProposal(
      documentId: request.document.id,
      pageId: request.pageId,
      baseRevision: request.document.revision,
      explanation: decoded['explanation'] as String,
      operations: operations,
      allowedUpdateIds: allowedUpdateIds,
      replaceableIds: replaceableIds,
      replaceSources: replace == true && replaceableIds.isNotEmpty,
      understanding: [
        for (final item in (decoded['understanding'] as List? ?? const []))
          if (AIInterpretation.tryParse(item) case final parsed?
              when known.contains(parsed.id))
            parsed,
      ].take(100).toList(),
    );
  }

  /// A compact, read-only description of [object] for context.
  static Map<String, Object?> _summary(BoardObject object) {
    final b = object.bounds;
    return {
      'id': object.id,
      'kind': object.kind.name,
      if (object.kind == ObjectKind.shape) 'shape': object.shape.name,
      if (object.text.isNotEmpty) 'text': clipAIText(object.text, 200),
      'x': b.left.roundToDouble(),
      'y': b.top.roundToDouble(),
      'w': b.width.roundToDouble(),
      'h': b.height.roundToDouble(),
      'startId': ?object.startId,
      'endId': ?object.endId,
      if (object.childIds.isNotEmpty) 'children': object.childIds,
    };
  }

  /// Containment of selected objects in the smallest enclosing selected
  /// closed shape, which hints at structure such as "camera inside room".
  static List<Map<String, String>> _relations(List<BoardObject> selected) {
    final containers = selected.where(isClosedShape).toList();
    final result = <Map<String, String>>[];
    for (final object in selected) {
      BoardObject? best;
      for (final c in containers) {
        if (c.id == object.id ||
            !c.bounds.inflate(1).contains(object.bounds.topLeft) ||
            !c.bounds.inflate(1).contains(object.bounds.bottomRight) ||
            c.bounds.width * c.bounds.height <=
                object.bounds.width * object.bounds.height) {
          continue;
        }
        if (best == null ||
            c.bounds.width * c.bounds.height <
                best.bounds.width * best.bounds.height) {
          best = c;
        }
      }
      if (best != null) result.add({'id': object.id, 'insideOf': best.id});
    }
    return result;
  }

  /// The model only receives `{x, y}` per ink point, so fill in the metadata
  /// it cannot know before strict validation.
  static Map<String, dynamic> _withInkDefaults(Map<String, dynamic> operation) {
    final object = operation['object'];
    if (object is! Map<String, dynamic> || object['points'] is! List) {
      return operation;
    }
    return {
      ...operation,
      'object': {
        ...object,
        'points': [
          for (final point in object['points'] as List)
            point is Map<String, dynamic>
                ? {
                    'pressure': 1.0,
                    'tilt': 0.0,
                    'timestamp': 0,
                    'device': 'ai',
                    ...point,
                  }
                : point,
        ],
      },
    };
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
  ) {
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
    return sendRequest(client, request, cancellation, timeout);
  }

  /// Sends [request] (which must abort on [cancellation]) and returns the
  /// decoded JSON success envelope, mapping failures to [AIServiceException].
  Future<Map<String, dynamic>> sendRequest(
    http.Client client,
    http.BaseRequest request,
    AICancellation cancellation,
    Duration timeout,
  ) async {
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
