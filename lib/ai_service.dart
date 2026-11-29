import 'dart:async';

import 'board_controller.dart';
import 'document.dart';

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
  }) : selectedIds = Set.unmodifiable(selectedIds);
  final BoardDocument document;
  final String pageId;
  final String prompt;
  final Set<String> selectedIds;
}

abstract interface class AIService {
  AIProvider get provider;
  Future<AIProposal> propose(AIRequest request, AICancellation cancellation);
}

enum AIOperationKind { create, update }

class AIOperation {
  const AIOperation(this.kind, this.object);
  final AIOperationKind kind;
  final BoardObject object;

  Map<String, dynamic> toJson() => {
    'operation': kind.name,
    'object': object.toJson(),
  };

  factory AIOperation.fromJson(Map<String, dynamic> json) {
    final operation = switch (json['operation']) {
      'create' => AIOperationKind.create,
      'update' => AIOperationKind.update,
      _ => throw const FormatException('Unsupported AI operation'),
    };
    final object = json['object'];
    if (object is! Map<String, dynamic>) {
      throw const FormatException('Missing AI object');
    }
    return AIOperation(operation, BoardObject.fromJson(object));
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
  }) : operations = List.unmodifiable(operations),
       allowedUpdateIds = Set.unmodifiable(allowedUpdateIds);
  final String documentId;
  final String pageId;
  final int baseRevision;
  final List<AIOperation> operations;
  final String explanation;
  final Set<String> allowedUpdateIds;

  Map<String, dynamic> toJson() => {
    'documentId': documentId,
    'pageId': pageId,
    'baseRevision': baseRevision,
    'explanation': explanation,
    'operations': operations.map((o) => o.toJson()).toList(),
    'allowedUpdateIds': allowedUpdateIds.toList(),
  };

  factory AIProposal.fromJson(Map<String, dynamic> json) {
    final allowedUpdateIds = json['allowedUpdateIds'];
    if (json['documentId'] is! String ||
        json['pageId'] is! String ||
        json['baseRevision'] is! int ||
        json['explanation'] is! String ||
        json['operations'] is! List<dynamic> ||
        (allowedUpdateIds != null &&
            (allowedUpdateIds is! List<dynamic> ||
                allowedUpdateIds.any((id) => id is! String)))) {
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
    for (final operation in operations) {
      final object = operation.object;
      if (!touched.add(object.id)) {
        throw const FormatException('Duplicate AI target');
      }
      final layer = controller.page.layers.where((l) => l.id == object.layerId);
      if (layer.isEmpty || !layer.first.visible || layer.first.locked) {
        throw StateError('AI operation targets a locked or hidden layer');
      }
      switch (operation.kind) {
        case AIOperationKind.create:
          if (objects.containsKey(object.id)) {
            throw StateError('AI object already exists');
          }
        case AIOperationKind.update:
          if (!allowedUpdateIds.contains(object.id)) {
            throw StateError('AI operation targets an unselected object');
          }
          final original = objects[object.id];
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
      objects[object.id] = object;
    }
    return BoardDocument.decode(
      controller
          .withPage(controller.page.copyWith(objects: objects.values.toList()))
          .encode(),
    );
  }

  // Calling preview is read-only. Only explicit user approval calls apply.
  void apply(BoardController controller) =>
      controller.commit(preview(controller));
}
