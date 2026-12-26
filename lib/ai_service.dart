import 'dart:async';
import 'dart:typed_data';

import 'dart:ui' show Rect;

import 'board_controller.dart';
import 'document.dart';
import 'shape_geometry.dart';

enum AIProvider { githubCopilot, google, openAI, anthropic }

class AICancellation {
  final Completer<void> _completion = Completer<void>();
  bool get _cancelled => _completion.isCompleted;
  bool get isCancelled => _cancelled;
  Future<void> get whenCancelled => _completion.future;
  void cancel() {
    if (!_completion.isCompleted) _completion.complete();
  }

  void throwIfCancelled() {
    if (_cancelled) throw StateError('AI request cancelled');
  }
}

class AIRequest {
  AIRequest({
    required this.document,
    required this.pageId,
    required this.prompt,
    required Set<String> selectedIds,
    this.viewport,
    this.previous,
  }) : selectedIds = Set.unmodifiable(selectedIds);
  final BoardDocument document;
  final String pageId;
  final String prompt;
  final Set<String> selectedIds;

  /// Visible world area. New objects are placed here and the visible
  /// objects in it are sent as read-only context (AI Command mode).
  final Rect? viewport;

  /// The proposal being refined by a follow-up instruction.
  final AIProposal? previous;
}

abstract interface class AIService {
  AIProvider get provider;
  Future<AIProposal> propose(AIRequest request, AICancellation cancellation);
}

/// Speech-to-text for a single, explicitly chosen voice memo.
abstract interface class AudioTranscriber {
  String get displayName;

  /// Returns the transcript (possibly empty when nothing was said).
  Future<String> transcribe(
    Uint8List audio, {
    required String mimeType,
    required AICancellation cancellation,
  });
  void close();
}

enum AIOperationKind { create, update, delete }

class AIOperation {
  const AIOperation(this.kind, this.object, {this.label});
  final AIOperationKind kind;

  /// The new object, or for [AIOperationKind.delete] the object removed.
  final BoardObject object;

  /// Short human-readable summary such as "Add Camera".
  final String? label;

  Map<String, dynamic> toJson() => {
    'operation': kind.name,
    'object': object.toJson(),
    if (label != null) 'label': label,
  };

  factory AIOperation.fromJson(Map<String, dynamic> json) {
    final operation = switch (json['operation']) {
      'create' => AIOperationKind.create,
      'update' => AIOperationKind.update,
      'delete' => AIOperationKind.delete,
      _ => throw const FormatException('Unsupported AI operation'),
    };
    final object = json['object'];
    if (object is! Map<String, dynamic>) {
      throw const FormatException('Missing AI object');
    }
    return AIOperation(
      operation,
      BoardObject.fromJson(object),
      label: parseAILabel(json['label']),
    );
  }
}

/// A trimmed, length-limited operation label, or null when absent.
String? parseAILabel(Object? label) {
  if (label == null) return null;
  if (label is! String) {
    throw const FormatException('Invalid AI operation label');
  }
  final text = label.trim();
  return text.isEmpty ? null : clipAIText(text, 120);
}

String clipAIText(String text, int max) =>
    text.length <= max ? text : '${text.substring(0, max)}…';

/// The AI's reading of what an existing object means (e.g. "camera").
class AIInterpretation {
  const AIInterpretation(this.id, this.meaning);
  final String id;
  final String meaning;

  Map<String, dynamic> toJson() => {'id': id, 'meaning': meaning};

  static AIInterpretation? tryParse(Object? json) {
    if (json is! Map || json['id'] is! String || json['meaning'] is! String) {
      return null;
    }
    final meaning = (json['meaning'] as String).trim();
    if (meaning.isEmpty) return null;
    return AIInterpretation(json['id'] as String, clipAIText(meaning, 200));
  }
}

class AIProposal {
  AIProposal({
    required this.documentId,
    required this.pageId,
    required this.baseRevision,
    required List<AIOperation> operations,
    required this.explanation,
    Set<String> allowedUpdateIds = const {},
    Set<String> replaceableIds = const {},
    this.replaceSources = false,
    List<AIInterpretation> understanding = const [],
  }) : operations = List.unmodifiable(operations),
       allowedUpdateIds = Set.unmodifiable(allowedUpdateIds),
       replaceableIds = Set.unmodifiable(replaceableIds),
       understanding = List.unmodifiable(understanding);
  final String documentId;
  final String pageId;
  final int baseRevision;
  final List<AIOperation> operations;
  final String explanation;
  final Set<String> allowedUpdateIds;

  /// Selected raw ink that the created objects were generated from.
  final Set<String> replaceableIds;

  /// When set, [replaceableIds] move to the hidden handwriting-source layer
  /// on apply, so the result replaces the ink and can be restored later.
  final bool replaceSources;

  /// What the AI understood the existing objects to mean.
  final List<AIInterpretation> understanding;

  AIProposal withReplaceSources(bool value) => AIProposal(
    documentId: documentId,
    pageId: pageId,
    baseRevision: baseRevision,
    operations: operations,
    explanation: explanation,
    allowedUpdateIds: allowedUpdateIds,
    replaceableIds: replaceableIds,
    replaceSources: value,
    understanding: understanding,
  );

  /// This proposal without the operations at [excluded] indices. Ink that
  /// no remaining operation was generated from is no longer replaced.
  AIProposal without(Set<int> excluded) {
    if (excluded.isEmpty) return this;
    final kept = [
      for (var i = 0; i < operations.length; i++)
        if (!excluded.contains(i)) operations[i],
    ];
    final linked = {
      for (final operation in kept)
        if (operation.kind == AIOperationKind.create)
          ...operation.object.sourceIds,
    };
    final replaceable = replaceableIds.where(linked.contains).toSet();
    return AIProposal(
      documentId: documentId,
      pageId: pageId,
      baseRevision: baseRevision,
      operations: kept,
      explanation: explanation,
      allowedUpdateIds: allowedUpdateIds,
      replaceableIds: replaceable,
      replaceSources: replaceSources && replaceable.isNotEmpty,
      understanding: understanding,
    );
  }

  Map<String, dynamic> toJson() => {
    'documentId': documentId,
    'pageId': pageId,
    'baseRevision': baseRevision,
    'explanation': explanation,
    'operations': operations.map((o) => o.toJson()).toList(),
    'allowedUpdateIds': allowedUpdateIds.toList(),
    'replaceableIds': replaceableIds.toList(),
    'replaceSources': replaceSources,
    'understanding': understanding.map((u) => u.toJson()).toList(),
  };

  factory AIProposal.fromJson(Map<String, dynamic> json) {
    final allowedUpdateIds = json['allowedUpdateIds'];
    final replaceableIds = json['replaceableIds'];
    bool isIdList(Object? value) =>
        value == null ||
        (value is List<dynamic> && value.every((id) => id is String));
    if (json['documentId'] is! String ||
        json['pageId'] is! String ||
        json['baseRevision'] is! int ||
        json['explanation'] is! String ||
        json['operations'] is! List<dynamic> ||
        !isIdList(allowedUpdateIds) ||
        !isIdList(replaceableIds) ||
        (json['replaceSources'] != null && json['replaceSources'] is! bool) ||
        (json['understanding'] != null && json['understanding'] is! List)) {
      throw const FormatException('Invalid AI proposal envelope');
    }
    return AIProposal(
      documentId: json['documentId'] as String,
      pageId: json['pageId'] as String,
      baseRevision: json['baseRevision'] as int,
      explanation: json['explanation'] as String,
      allowedUpdateIds: allowedUpdateIds is List<dynamic>
          ? allowedUpdateIds.cast<String>().toSet()
          : const {},
      replaceableIds: replaceableIds is List<dynamic>
          ? replaceableIds.cast<String>().toSet()
          : const {},
      replaceSources: json['replaceSources'] == true,
      understanding: [
        for (final item in json['understanding'] as List? ?? const [])
          ?AIInterpretation.tryParse(item),
      ],
      operations: (json['operations'] as List<dynamic>).map((o) {
        if (o is! Map<String, dynamic>) {
          throw const FormatException('Invalid AI operation');
        }
        return AIOperation.fromJson(o);
      }).toList(),
    );
  }

  BoardDocument preview(BoardController controller) {
    if (controller.document.id != documentId ||
        controller.page.id != pageId ||
        controller.document.revision != baseRevision) {
      throw StateError('ボードが変更されました。AI操作案を再生成してください。');
    }
    if (operations.isEmpty || operations.length > 1000) {
      throw const FormatException('Invalid AI operation count');
    }
    final objects = {
      for (final object in controller.page.objects) object.id: object,
    };
    final touched = <String>{};
    final deleted = <String>{};
    void checkExisting(String id) {
      if (!allowedUpdateIds.contains(id)) {
        throw StateError('AI operation targets an unselected object');
      }
      final original = objects[id];
      if (original == null || !controller.isEditable(original)) {
        throw StateError('AI target missing or locked');
      }
      if (original.kind == ObjectKind.stroke ||
          original.kind == ObjectKind.audio ||
          original.kind == ObjectKind.image) {
        throw StateError(
          'Raw input must be preserved; create a linked result instead',
        );
      }
    }

    for (final operation in operations) {
      final object = operation.object;
      if (!touched.add(object.id)) {
        throw const FormatException('Duplicate AI target');
      }
      if (operation.kind == AIOperationKind.delete) {
        checkExisting(object.id);
        objects.remove(object.id);
        deleted.add(object.id);
        continue;
      }
      final layer = controller.page.layers.where((l) => l.id == object.layerId);
      if (layer.isEmpty || !layer.first.visible || layer.first.locked) {
        throw StateError('AI operation targets a locked or hidden layer');
      }
      if (operation.kind == AIOperationKind.create) {
        if (objects.containsKey(object.id)) {
          throw StateError('AI object already exists');
        }
      } else {
        checkExisting(object.id);
      }
      objects[object.id] = object;
    }
    // Like a manual delete, objects outside the proposal that still refer to
    // a deleted object block it instead of being rewritten silently.
    if (deleted.isNotEmpty) {
      for (final o in objects.values) {
        if (touched.contains(o.id)) continue;
        if ([...o.sourceIds, ...o.childIds].any(deleted.contains)) {
          throw StateError('削除対象を他のオブジェクトが参照しています。参照元（グループ等）も選択して依頼してください。');
        }
      }
    }
    // Hidden handwriting originals go away with the last result generated
    // from them.
    if (deleted.isNotEmpty) {
      final referenced = {for (final o in objects.values) ...o.sourceIds};
      for (final o in controller.page.objects) {
        if (!deleted.contains(o.id)) continue;
        for (final id in o.sourceIds) {
          if (objects[id]?.layerId == BoardController.handwritingLayerId &&
              !referenced.contains(id)) {
            objects.remove(id);
            deleted.add(id);
          }
        }
      }
    }
    var layers = controller.page.layers;
    if (replaceSources && replaceableIds.isNotEmpty) {
      final created = {
        for (final operation in operations)
          if (operation.kind == AIOperationKind.create) operation.object.id,
      };
      final linked = {for (final id in created) ...objects[id]!.sourceIds};
      for (final id in replaceableIds) {
        final source = objects[id];
        if (source == null ||
            source.kind != ObjectKind.stroke ||
            !controller.isEditable(source) ||
            touched.contains(id) ||
            !linked.contains(id)) {
          throw StateError('置き換える手書き線が見つからないか、編集できません。');
        }
        objects[id] = source.copyWith(
          layerId: BoardController.handwritingLayerId,
        );
      }
      layers = BoardController.withHandwritingLayer(layers);
    }
    // Deleted objects and operations left out of a partial apply must not
    // leave dangling references behind.
    for (final entry in objects.entries.toList()) {
      final o = entry.value;
      if ([...o.sourceIds, ...o.childIds].every(objects.containsKey)) continue;
      objects[entry.key] = o.copyWith(
        sourceIds: o.sourceIds.where(objects.containsKey).toList(),
        childIds: o.childIds.where(objects.containsKey).toList(),
      );
    }
    // Re-glue connectors whose line or attached shapes changed.
    final moved = {...touched, ...deleted};
    for (final entry in objects.entries.toList()) {
      final o = entry.value;
      if (o.startId == null && o.endId == null) continue;
      if (!moved.contains(o.id) &&
          !moved.contains(o.startId) &&
          !moved.contains(o.endId)) {
        continue;
      }
      objects[entry.key] = isLineObject(o)
          ? resolveConnector(o, (id) => objects[id])
          : o.copyWith(startId: null, endId: null);
    }
    return BoardDocument.decode(
      controller
          .withPage(
            controller.page.copyWith(
              layers: layers,
              objects: objects.values.toList(),
            ),
          )
          .encode(),
    );
  }

  // Calling preview is read-only. Only explicit user approval calls apply.
  void apply(BoardController controller) =>
      controller.commit(preview(controller));
}
