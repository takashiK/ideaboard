import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show TextEditingController;

import 'ai_service.dart';
import 'board_controller.dart';
import 'document.dart';
import 'remote_ai_service.dart';

/// What the canvas paints while an AI proposal is previewed.
class AIPreviewOverlay {
  const AIPreviewOverlay({
    required this.page,
    required this.changedIds,
    required this.removed,
  });

  /// The page as it would look after applying.
  final BoardPage page;

  /// Created or updated objects, outlined on the canvas.
  final Set<String> changedIds;

  /// Objects the proposal deletes, drawn faded.
  final List<BoardObject> removed;
}

/// The AI request, its proposal and the review state for one open page.
/// It outlives the AI panel (a bottom sheet on phones) so a request keeps
/// running and a proposal can be previewed with the panel closed.
class AISession extends ChangeNotifier {
  AISession(this.board) {
    board.addListener(_boardChanged);
  }

  final BoardController board;
  final prompt = TextEditingController();

  AIProposal? _proposal;
  bool _disposed = false;
  Set<int> _excluded = {};
  bool _previewing = false;
  bool _listening = false;
  AICancellation? _cancellation;
  String? _error;
  ({int revision, String pageId, AIProposal proposal})? _cacheKey;
  ({BoardDocument? document, String? error})? _cache;

  AIProposal? get proposal => _proposal;
  Set<int> get excluded => Set.unmodifiable(_excluded);
  bool get busy => _cancellation != null;
  bool get previewing => _previewing && !stale && _proposal != null;
  String? get error => _error;

  /// Recording a spoken AI command.
  bool get listening => _listening;
  set listening(bool value) {
    if (_listening == value) return;
    _listening = value;
    notifyListeners();
  }

  /// The proposal without the operations the user unchecked.
  AIProposal? get effective => _proposal?.without(_excluded);

  bool get stale {
    final p = _proposal;
    return p != null &&
        (p.documentId != board.document.id ||
            p.pageId != board.page.id ||
            p.baseRevision != board.document.revision);
  }

  void _boardChanged() {
    if (_previewing && stale) {
      _previewing = false;
      notifyListeners();
    }
  }

  void cancel() => _cancellation?.cancel();

  /// Runs [request] and keeps its proposal for review. Errors are kept in
  /// [error] instead of being thrown.
  Future<void> propose(
    Future<AIProposal> Function(AICancellation cancellation) request,
  ) async {
    if (busy) return;
    final cancellation = AICancellation();
    _cancellation = cancellation;
    _error = null;
    notifyListeners();
    try {
      final proposal = await request(cancellation);
      if (cancellation.isCancelled || _disposed) return;
      if (proposal.operations.isNotEmpty) proposal.preview(board);
      _proposal = proposal;
      _excluded = {};
      _previewing = false;
    } on AIServiceException catch (error) {
      if (!_disposed) _error = error.message;
    } on FormatException catch (error) {
      if (!_disposed) _error = 'AI応答を処理できません: ${error.message}';
    } on StateError catch (error) {
      if (!cancellation.isCancelled && !_disposed) _error = error.message;
    } finally {
      if (identical(_cancellation, cancellation)) _cancellation = null;
      if (!_disposed) notifyListeners();
    }
  }

  void setError(String? message) {
    _error = message;
    notifyListeners();
  }

  void toggle(int index) {
    final p = _proposal;
    if (p == null || index < 0 || index >= p.operations.length) return;
    final next = {..._excluded};
    if (!next.remove(index)) next.add(index);
    _excluded = next;
    notifyListeners();
  }

  void setReplaceSources(bool value) {
    final p = _proposal;
    if (p == null) return;
    _proposal = p.withReplaceSources(value);
    notifyListeners();
  }

  /// Validates and renders the effective proposal; returns the error text
  /// when it can't be applied as is.
  ({BoardDocument? document, String? error}) _evaluate() {
    final p = effective;
    if (p == null) return (document: null, error: null);
    final key = (
      revision: board.document.revision,
      pageId: board.page.id,
      proposal: p,
    );
    final cached = _cache;
    if (cached != null &&
        _cacheKey?.revision == key.revision &&
        _cacheKey?.pageId == key.pageId &&
        _sameProposal(_cacheKey!.proposal, p)) {
      return cached;
    }
    ({BoardDocument? document, String? error}) result;
    if (p.operations.isEmpty) {
      result = (document: null, error: '適用する操作が選ばれていません。');
    } else {
      try {
        result = (document: p.preview(board), error: null);
      } on StateError catch (error) {
        result = (document: null, error: error.message);
      } on FormatException catch (error) {
        result = (document: null, error: 'AI操作案を適用できません: ${error.message}');
      }
    }
    _cacheKey = key;
    _cache = result;
    return result;
  }

  static bool _sameProposal(AIProposal a, AIProposal b) =>
      a.replaceSources == b.replaceSources &&
      listEquals(a.operations, b.operations);

  /// Why the current selection of operations can't be applied, if so.
  String? get applyError => stale ? null : _evaluate().error;

  AIPreviewOverlay? get overlay {
    if (!previewing) return null;
    final document = _evaluate().document;
    final p = effective;
    if (document == null || p == null) return null;
    final page = document.pages.firstWhere((page) => page.id == p.pageId);
    final ids = {for (final o in page.objects) o.id};
    return AIPreviewOverlay(
      page: page,
      changedIds: {
        for (final operation in p.operations)
          if (operation.kind != AIOperationKind.delete) operation.object.id,
      },
      removed: [
        for (final o in board.page.objects)
          if (!ids.contains(o.id) &&
              o.layerId != BoardController.handwritingLayerId)
            o,
      ],
    );
  }

  void showPreview(bool value) {
    if (value && (stale || _proposal == null || applyError != null)) return;
    if (_previewing == value) return;
    _previewing = value;
    notifyListeners();
  }

  /// Commits the effective proposal as one undoable step.
  bool apply() {
    final p = effective;
    if (p == null || stale) return false;
    final result = _evaluate();
    if (result.document == null) {
      _error = result.error;
      notifyListeners();
      return false;
    }
    board.commit(result.document!);
    _clear();
    return true;
  }

  void reject() => _clear();

  void _clear() {
    _proposal = null;
    _excluded = {};
    _previewing = false;
    _error = null;
    _cache = null;
    _cacheKey = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancellation?.cancel();
    board.removeListener(_boardChanged);
    prompt.dispose();
    super.dispose();
  }
}
