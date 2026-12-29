import 'dart:ui';

import 'package:flutter/foundation.dart';

import 'diagram.dart';
import 'document.dart';
import 'shape_geometry.dart';

enum ZOrder { front, back, forward, backward }

enum AlignMode { left, center, right, top, middle, bottom }

class BoardController extends ChangeNotifier {
  BoardController(BoardDocument document)
    : _document = document,
      _pageId = document.pages.first.id {
    _reindex();
  }

  BoardDocument _document;
  String _pageId;
  final List<BoardDocument> _undo = [];
  final List<BoardDocument> _redo = [];
  final Set<String> selection = {};
  final SpatialIndex index = SpatialIndex();
  final Map<String, BoardLayer> _layers = {};

  BoardDocument get document => _document;
  BoardPage get page => _document.pages.firstWhere((p) => p.id == _pageId);
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  List<BoardObject> get selected =>
      page.objects.where((o) => selection.contains(o.id)).toList();

  bool isVisible(BoardObject object) =>
      _layers[object.layerId]?.visible ?? false;
  bool isEditable(BoardObject object) {
    final layer = _layers[object.layerId];
    return layer != null && layer.visible && !layer.locked;
  }

  /// Layer chosen as the drawing target on each page (session state; not
  /// saved, so switching layers never counts as an edit).
  final Map<String, String> _chosenLayers = {};

  /// Layer that new ink and shapes go to: the chosen one while it is visible
  /// and unlocked, otherwise the topmost such layer.
  String? get activeLayerId {
    final chosen = _layers[_chosenLayers[_pageId]];
    if (chosen != null &&
        chosen.id != handwritingLayerId &&
        chosen.visible &&
        !chosen.locked) {
      return chosen.id;
    }
    for (final layer in page.layers.reversed) {
      if (layer.visible && !layer.locked) return layer.id;
    }
    return null;
  }

  /// Makes [id] the drawing target of the current page. Returns false when
  /// the layer is hidden or locked: it becomes the target once it is shown
  /// and unlocked, until then ink goes to the topmost drawable layer.
  bool setActiveLayer(String id) {
    final layer = _layers[id];
    if (layer == null || id == handwritingLayerId) {
      throw StateError('このレイヤーには描画できません。');
    }
    _chosenLayers[_pageId] = id;
    notifyListeners();
    return layer.visible && !layer.locked;
  }

  void _reindex() {
    _layers
      ..clear()
      ..addEntries(page.layers.map((l) => MapEntry(l.id, l)));
    index.rebuild(page.objects);
    selection.removeWhere((id) {
      final object = index[id];
      return object == null || !isEditable(object);
    });
  }

  void commit(BoardDocument next) {
    _undo.add(_document);
    if (_undo.length > 100) _undo.removeAt(0);
    _redo.clear();
    _document = next.copyWith(revision: _document.revision + 1);
    if (!_document.pages.any((p) => p.id == _pageId)) {
      _pageId = _document.pages.first.id;
    }
    _reindex();
    notifyListeners();
  }

  BoardDocument withPage(BoardPage next) => _document.copyWith(
    pages: _document.pages.map((p) => p.id == next.id ? next : p).toList(),
  );

  void rename(String name) {
    if (name.trim().isEmpty || name.trim() == _document.name) return;
    commit(_document.copyWith(name: name.trim()));
  }

  /// Adds [objects]. Freehand ink passes `select: false` so drawing is not
  /// interrupted by a selection frame.
  void addObjects(List<BoardObject> objects, {bool select = true}) {
    if (objects.isEmpty) return;
    final existingIds = {
      for (final p in document.pages) ...p.objects.map((o) => o.id),
    };
    for (final object in objects) {
      BoardObject.fromJson(object.toJson());
      if (existingIds.contains(object.id) || !isEditable(object)) {
        throw StateError(
          'Cannot add duplicate objects or target locked layers',
        );
      }
    }
    if (objects.map((o) => o.id).toSet().length != objects.length) {
      throw StateError('Duplicate object IDs');
    }
    final ids = {...page.objects.map((o) => o.id), ...objects.map((o) => o.id)};
    if (objects.any(
      (o) =>
          ![...o.sourceIds, ...o.childIds].every(ids.contains) ||
          [
            o.startId,
            o.endId,
          ].any((id) => id != null && (id == o.id || !ids.contains(id))),
    )) {
      throw StateError('Missing object references');
    }
    _commitObjects([...page.objects, ...objects], objects.map((o) => o.id));
    if (select) this.select(objects.map((o) => o.id).toSet());
  }

  void replaceObjects(List<BoardObject> objects) {
    if (objects.isEmpty) return;
    final replacements = {for (final o in objects) o.id: o};
    final ids = page.objects.map((o) => o.id).toSet();
    for (final object in objects) {
      final old = index[object.id];
      if (old == null || !isEditable(old) || !isEditable(object)) {
        throw StateError('Cannot edit missing or locked objects');
      }
      if ([
        object.startId,
        object.endId,
      ].any((id) => id != null && (id == object.id || !ids.contains(id)))) {
        throw StateError('Missing object references');
      }
      BoardObject.fromJson(
        object.toJson(),
        validateData: old.data != object.data,
      );
    }
    _commitObjects(
      page.objects.map((o) => replacements[o.id] ?? o).toList(),
      replacements.keys,
    );
  }

  /// Commits [objects] as the page content after re-gluing every connector
  /// attached to (or being) one of [changed]. Connector geometry is derived
  /// data, so it is updated even on locked layers.
  void _commitObjects(List<BoardObject> objects, Iterable<String> changed) {
    commit(withPage(page.copyWith(objects: _withConnectors(objects, changed))));
  }

  List<BoardObject> _withConnectors(
    List<BoardObject> objects,
    Iterable<String> changed,
  ) {
    final changedIds = changed.toSet();
    final byId = {for (final o in objects) o.id: o};
    return [
      for (final o in objects)
        (o.startId != null || o.endId != null) &&
                (changedIds.contains(o.id) ||
                    changedIds.contains(o.startId) ||
                    changedIds.contains(o.endId))
            ? resolveConnector(o, (id) => byId[id])
            : o,
    ];
  }

  /// [objects] plus every connector re-glued to them (for live previews).
  List<BoardObject> withConnectors(List<BoardObject> objects) {
    final replaced = {for (final o in objects) o.id: o};
    final changed = replaced.keys.toSet();
    final result = <BoardObject>[...objects];
    BoardObject? lookup(String id) => replaced[id] ?? index[id];
    for (final o in page.objects) {
      if (replaced.containsKey(o.id)) {
        if (o.startId != null || o.endId != null) {
          result[result.indexWhere((r) => r.id == o.id)] = resolveConnector(
            replaced[o.id]!,
            lookup,
          );
        }
      } else if (changed.contains(o.startId) || changed.contains(o.endId)) {
        result.add(resolveConnector(o, lookup));
      }
    }
    return result;
  }

  /// Selected objects moved by [delta]. A selected line whose glued target
  /// stays behind is detached from it (as in PowerPoint).
  List<BoardObject> movedSelection(Offset delta) {
    final moving = _withContents(selected);
    final ids = {for (final o in moving) o.id};
    return [
      for (final o in moving)
        o
            .translated(delta)
            .copyWith(
              startId: _staysGlued(o, o.startId, ids) ? o.startId : null,
              endId: _staysGlued(o, o.endId, ids) ? o.endId : null,
            ),
    ];
  }

  /// [objects] plus everything that lies inside the boundaries among them:
  /// an area of an architecture diagram moves as a whole. Lines that are
  /// glued to something outside follow by themselves.
  List<BoardObject> _withContents(List<BoardObject> objects) {
    final frames = [
      for (final o in objects)
        if (o.role == DiagramRole.boundary) o.bounds.inflate(0.5),
    ];
    if (frames.isEmpty) return objects;
    bool inside(Rect r) =>
        frames.any((f) => f.contains(r.topLeft) && f.contains(r.bottomRight));
    final ids = {for (final o in objects) o.id};
    final found = [
      for (final o in page.objects)
        if (!ids.contains(o.id) && isEditable(o) && inside(o.bounds)) o,
    ];
    ids.addAll([
      for (final o in found)
        if (!isLineObject(o)) o.id,
    ]);
    return [
      ...objects,
      for (final o in found)
        if (!isLineObject(o) ||
            [o.startId, o.endId].every((id) => id == null || ids.contains(id)))
          o,
    ];
  }

  /// Diagram lines are defined by what they connect, so they never detach
  /// by moving (a dragged message only changes its row).
  bool _staysGlued(BoardObject line, String? target, Set<String> moving) =>
      line.role != DiagramRole.none || moving.contains(target);

  void moveSelection(Offset delta) {
    if (selection.isEmpty || delta == Offset.zero) return;
    replaceObjects(movedSelection(delta));
  }

  /// Atomically replaces each key object by its pieces (possibly none) at the
  /// same z-position. Used by the partial eraser.
  void splitObjects(Map<String, List<BoardObject>> pieces) {
    if (pieces.isEmpty) return;
    for (final entry in pieces.entries) {
      final old = index[entry.key];
      if (old == null || !isEditable(old)) {
        throw StateError('Cannot edit missing or locked objects');
      }
      for (final piece in entry.value) {
        if (piece.layerId != old.layerId || index[piece.id] != null) {
          throw StateError('Invalid split result');
        }
        BoardObject.fromJson(piece.toJson());
      }
    }
    if (page.objects.any(
      (o) =>
          !pieces.containsKey(o.id) &&
          [...o.sourceIds, ...o.childIds].any(pieces.containsKey),
    )) {
      throw StateError('他のオブジェクトが参照しているため部分消去できません。');
    }
    final next = <BoardObject>[];
    for (final o in page.objects) {
      final replacement = pieces[o.id];
      if (replacement == null) {
        next.add(o);
      } else {
        next.addAll(replacement);
      }
    }
    final orphans = _orphanedSources(next, [
      for (final id in pieces.keys) ...index[id]!.sourceIds,
    ]);
    _commitObjects(
      next.where((o) => !orphans.contains(o.id)).toList(),
      pieces.keys,
    );
    selection.removeWhere(pieces.containsKey);
    notifyListeners();
  }

  /// Hidden handwriting originals among [candidates] that no object in
  /// [remaining] references any more; they would otherwise be unreachable.
  Set<String> _orphanedSources(
    List<BoardObject> remaining,
    Iterable<String> candidates,
  ) {
    final referenced = {for (final o in remaining) ...o.sourceIds};
    return {
      for (final id in candidates)
        if (index[id]?.layerId == handwritingLayerId &&
            !referenced.contains(id))
          id,
    };
  }

  void deleteSelection() {
    if (selection.isEmpty) return;
    final removed = Set<String>.of(selection);
    // A branch, message or lifeline means nothing without its ends.
    removed.addAll([
      for (final o in page.objects)
        if (o.role != DiagramRole.none &&
            (removed.contains(o.startId) || removed.contains(o.endId)) &&
            isEditable(o))
          o.id,
    ]);
    // Hidden handwriting originals go away with the last result generated
    // from them.
    removed.addAll(
      _orphanedSources(
        page.objects.where((o) => !removed.contains(o.id)).toList(),
        [
          for (final o in page.objects)
            if (removed.contains(o.id)) ...o.sourceIds,
        ],
      ),
    );
    // Referenced raw inputs are preserved until their semantic result is removed.
    if (page.objects.any(
      (o) =>
          !removed.contains(o.id) &&
          [...o.sourceIds, ...o.childIds].any(removed.contains),
    )) {
      throw StateError('他のオブジェクトが参照しています。関連する結果も選択してください。');
    }
    _commitObjects(
      page.objects.where((o) => !removed.contains(o.id)).toList(),
      removed,
    );
    selection.clear();
    notifyListeners();
  }

  void reorderSelection(ZOrder order) {
    if (selection.isEmpty) return;
    final objects = List.of(page.objects);
    bool picked(BoardObject o) => selection.contains(o.id);
    switch (order) {
      case ZOrder.front:
        objects
          ..removeWhere(picked)
          ..addAll(page.objects.where(picked));
      case ZOrder.back:
        objects
          ..removeWhere(picked)
          ..insertAll(0, page.objects.where(picked));
      case ZOrder.forward:
        for (var i = objects.length - 2; i >= 0; i--) {
          if (picked(objects[i]) && !picked(objects[i + 1])) {
            final o = objects.removeAt(i);
            objects.insert(i + 1, o);
          }
        }
      case ZOrder.backward:
        for (var i = 1; i < objects.length; i++) {
          if (picked(objects[i]) && !picked(objects[i - 1])) {
            final o = objects.removeAt(i);
            objects.insert(i - 1, o);
          }
        }
    }
    if (List.generate(objects.length, (i) => objects[i].id).join('\n') ==
        page.objects.map((o) => o.id).join('\n')) {
      return;
    }
    commit(withPage(page.copyWith(objects: objects)));
  }

  /// Internal clipboard (copy / cut / paste / duplicate).
  List<BoardObject> clipboard = const [];

  void copySelection() {
    if (selection.isNotEmpty) clipboard = selected;
  }

  void cutSelection() {
    if (selection.isEmpty) return;
    final copied = selected;
    deleteSelection();
    clipboard = copied;
  }

  void paste({Offset offset = const Offset(24, 24)}) {
    if (clipboard.isEmpty) return;
    final pasted = cloneObjects(clipboard, offset);
    addObjects(pasted);
    clipboard = [for (final o in clipboard) o.translated(offset)];
  }

  void duplicateSelection() {
    if (selection.isEmpty) return;
    addObjects(cloneObjects(selected, const Offset(24, 24)));
  }

  /// Copies [objects] with fresh IDs. References inside the set are remapped;
  /// references outside it are kept only when the target still exists.
  List<BoardObject> cloneObjects(List<BoardObject> objects, Offset offset) {
    final layer = activeLayerId;
    final ids = {for (final o in objects) o.id: newId()};
    String? remap(String? id) =>
        id == null ? null : ids[id] ?? (index[id] != null ? id : null);
    return [
      for (final o in objects)
        o
            .withId(
              ids[o.id]!,
              startId: remap(o.startId),
              endId: remap(o.endId),
            )
            .copyWith(
              bounds: o.bounds.shift(offset),
              layerId: _layers[o.layerId] != null && isEditable(o)
                  ? o.layerId
                  : layer,
              sourceIds: [
                for (final id in o.sourceIds)
                  if (ids[id] != null) ids[id]!,
              ],
              childIds: [
                for (final id in o.childIds)
                  if (ids[id] != null) ids[id]!,
              ],
            ),
    ];
  }

  void alignSelection(AlignMode mode) {
    final objects = selected;
    if (objects.length < 2) return;
    final area = objects
        .map((o) => o.bounds)
        .reduce((a, b) => a.expandToInclude(b));
    replaceObjects([
      for (final o in objects)
        o.translated(switch (mode) {
          AlignMode.left => Offset(area.left - o.bounds.left, 0),
          AlignMode.center => Offset(area.center.dx - o.bounds.center.dx, 0),
          AlignMode.right => Offset(area.right - o.bounds.right, 0),
          AlignMode.top => Offset(0, area.top - o.bounds.top),
          AlignMode.middle => Offset(0, area.center.dy - o.bounds.center.dy),
          AlignMode.bottom => Offset(0, area.bottom - o.bounds.bottom),
        }),
    ]);
  }

  /// Equalises the gaps between three or more selected objects.
  void distributeSelection({required bool horizontal}) {
    final objects = selected
      ..sort(
        (a, b) => horizontal
            ? a.bounds.left.compareTo(b.bounds.left)
            : a.bounds.top.compareTo(b.bounds.top),
      );
    if (objects.length < 3) return;
    double start(Rect r) => horizontal ? r.left : r.top;
    double size(Rect r) => horizontal ? r.width : r.height;
    final first = objects.first.bounds;
    final last = objects.last.bounds;
    final total = objects.fold<double>(0, (s, o) => s + size(o.bounds));
    final gap =
        (start(last) + size(last) - start(first) - total) /
        (objects.length - 1);
    var cursor = start(first);
    final moved = <BoardObject>[];
    for (final o in objects) {
      final delta = cursor - start(o.bounds);
      moved.add(o.translated(horizontal ? Offset(delta, 0) : Offset(0, delta)));
      cursor += size(o.bounds) + gap;
    }
    replaceObjects(moved);
  }

  static const handwritingLayerId = 'handwriting-source';

  static List<BoardLayer> withHandwritingLayer(List<BoardLayer> layers) =>
      layers.any((l) => l.id == handwritingLayerId)
      ? layers
      : [
          const BoardLayer(
            handwritingLayerId,
            '手書き原本（非表示）',
            visible: false,
            locked: true,
          ),
          ...layers,
        ];

  /// Whether [object] was generated from ink that is kept as a hidden
  /// source and can therefore be restored.
  bool isRestorable(BoardObject object) =>
      object.layerId != handwritingLayerId &&
      object.sourceIds.any((id) => index[id]?.layerId == handwritingLayerId);

  /// Replaces handwritten [strokeIds] by [text]. The ink is kept as the
  /// recognition source on a hidden, locked layer so it can be restored.
  void convertHandwriting(
    List<String> strokeIds,
    BoardObject text, {
    bool select = true,
  }) {
    if (strokeIds.isEmpty) throw StateError('変換する手書きがありません。');
    final strokes = <String>{};
    for (final id in strokeIds) {
      final object = index[id];
      if (object == null ||
          object.kind != ObjectKind.stroke ||
          !isEditable(object)) {
        throw StateError('変換できない手書きが含まれています。');
      }
      strokes.add(id);
    }
    if (page.objects.any(
      (o) => [
        ...o.sourceIds,
        ...o.childIds,
        o.startId,
        o.endId,
      ].any(strokes.contains),
    )) {
      throw StateError('他のオブジェクトが参照している手書きは変換できません。');
    }
    final textLayer = text.layerId;
    if (_layers[textLayer] == null || !isEditable(text)) {
      throw StateError('Cannot add text to a locked layer');
    }
    final result = text.copyWith(sourceIds: strokes.toList());
    BoardObject.fromJson(result.toJson());
    if (index[result.id] != null) throw StateError('Duplicate object IDs');
    final layers = withHandwritingLayer(page.layers);
    commit(
      withPage(
        page.copyWith(
          layers: layers,
          objects: [
            for (final o in page.objects)
              strokes.contains(o.id)
                  ? o.copyWith(layerId: handwritingLayerId)
                  : o,
            result,
          ],
        ),
      ),
    );
    if (select) this.select({result.id});
  }

  /// Applies a diagram edit as one undo step. The [ink] it was recognised
  /// from is kept on the hidden handwriting layer and linked to the results.
  void applyDiagram(DiagramEdit edit, {List<BoardObject> ink = const []}) {
    if (edit.isEmpty) return;
    for (final id in [...edit.replaced.keys, ...edit.removed]) {
      final old = index[id];
      if (old == null || !isEditable(old)) {
        throw StateError('図の一部がロックされているか、見つかりません。');
      }
    }
    final keepsInk = ink.isNotEmpty && edit.inked.isNotEmpty;
    final inkIds = [
      if (keepsInk)
        for (final s in ink) s.id,
    ];
    BoardObject link(BoardObject o) => keepsInk && edit.inked.contains(o.id)
        ? o.copyWith(sourceIds: inkIds)
        : o;
    final added = [for (final o in edit.added) link(o)];
    for (final o in [...added, ...edit.replaced.values]) {
      if (!isEditable(o)) {
        throw StateError('表示中の編集可能なレイヤーがありません。');
      }
      BoardObject.fromJson(o.toJson());
    }
    final ids = {for (final p in document.pages) ...p.objects.map((o) => o.id)};
    if ([...edit.added, if (keepsInk) ...ink].any((o) => ids.contains(o.id))) {
      throw StateError('Duplicate object IDs');
    }
    var objects = [
      if (keepsInk)
        for (final s in ink) s.copyWith(layerId: handwritingLayerId),
      for (final o in added)
        if (edit.behind.contains(o.id)) o,
      for (final o in page.objects)
        if (!edit.removed.contains(o.id)) link(edit.replaced[o.id] ?? o),
      for (final o in added)
        if (!edit.behind.contains(o.id)) o,
    ];
    if (objects.any(
      (o) => [...o.sourceIds, ...o.childIds].any(edit.removed.contains),
    )) {
      throw StateError('他のオブジェクトが参照しています。関連する結果も選択してください。');
    }
    final orphans = _orphanedSources(objects, [
      for (final id in [...edit.replaced.keys, ...edit.removed])
        ...index[id]!.sourceIds,
    ]);
    objects = objects.where((o) => !orphans.contains(o.id)).toList();
    commit(
      withPage(
        page.copyWith(
          layers: keepsInk ? withHandwritingLayer(page.layers) : null,
          objects: _withConnectors(objects, [
            for (final o in added) o.id,
            ...edit.replaced.keys,
            ...edit.removed,
          ]),
        ),
      ),
    );
  }

  /// Puts plain ink on page [pageId], which need not be the current one.
  void addStrokes(String pageId, List<BoardObject> strokes) {
    final target = document.pages.where((p) => p.id == pageId).firstOrNull;
    if (target == null || strokes.isEmpty) return;
    final layers = target.layers.where((l) => l.id != handwritingLayerId);
    String layerOf(BoardObject s) =>
        layers.any((l) => l.id == s.layerId) ? s.layerId : layers.last.id;
    commit(
      withPage(
        target.copyWith(
          objects: [
            ...target.objects,
            for (final s in strokes) s.copyWith(layerId: layerOf(s)),
          ],
        ),
      ),
    );
  }

  /// Undoes a handwriting or AI conversion: the original ink returns to the
  /// result's layer and every object generated from that ink is removed.
  void restoreHandwriting(String resultId) {
    final result = index[resultId];
    if (result == null || !isEditable(result)) {
      throw StateError('Cannot edit missing or locked objects');
    }
    final sources = result.sourceIds
        .where((id) => index[id]?.layerId == handwritingLayerId)
        .toSet();
    if (sources.isEmpty) throw StateError('手書きの原本が見つかりません。');
    // Expand until closed so no hidden ink loses its last referencing result.
    final derived = <String>{};
    var changed = true;
    while (changed) {
      changed = false;
      for (final o in page.objects) {
        if (derived.contains(o.id) ||
            o.layerId == handwritingLayerId ||
            !o.sourceIds.any(sources.contains)) {
          continue;
        }
        derived.add(o.id);
        changed = true;
        sources.addAll(
          o.sourceIds.where((id) => index[id]?.layerId == handwritingLayerId),
        );
      }
    }
    if (derived.any((id) => !isEditable(index[id]!))) {
      throw StateError('同じ手書きから作られたオブジェクトにロック中のものがあります。');
    }
    if (page.objects.any(
      (o) =>
          !derived.contains(o.id) &&
          [
            ...o.sourceIds,
            ...o.childIds,
            o.startId,
            o.endId,
          ].any(derived.contains),
    )) {
      throw StateError('他のオブジェクトが変換結果を参照しているため戻せません。');
    }
    commit(
      withPage(
        page.copyWith(
          objects: [
            for (final o in page.objects)
              if (!derived.contains(o.id))
                sources.contains(o.id)
                    ? o.copyWith(layerId: result.layerId)
                    : o,
          ],
        ),
      ),
    );
    select(sources);
  }

  void select(Set<String> ids) {
    selection
      ..clear()
      ..addAll(
        ids.where((id) {
          final object = index[id];
          return object != null && isEditable(object);
        }),
      );
    notifyListeners();
  }

  BoardObject? hitTest(Offset point, double tolerance) {
    final objects = index.queryObjects(
      Rect.fromCircle(center: point, radius: tolerance + 1),
    );
    for (final object in objects.reversed) {
      if (isEditable(object) && hitTestObject(object, point, tolerance)) {
        return object;
      }
    }
    return null;
  }

  void switchPage(String id) {
    if (!document.pages.any((p) => p.id == id)) {
      throw StateError('Unknown page');
    }
    _pageId = id;
    selection.clear();
    _reindex();
    notifyListeners();
  }

  void addPage() {
    final next = BoardPage(
      id: newId(),
      name: 'ページ ${document.pages.length + 1}',
    );
    commit(document.copyWith(pages: [...document.pages, next]));
    switchPage(next.id);
  }

  /// Deletes page [id] (undoable). The last page cannot be deleted. When the
  /// current page goes, its neighbour is shown.
  void deletePage(String id) {
    final pages = document.pages;
    final at = pages.indexWhere((p) => p.id == id);
    if (at < 0) throw StateError('Unknown page');
    if (pages.length < 2) throw StateError('最後のページは削除できません。');
    if (id == _pageId) {
      _pageId = pages[at > 0 ? at - 1 : 1].id;
      selection.clear();
    }
    _chosenLayers.remove(id);
    commit(document.copyWith(pages: [...pages]..removeAt(at)));
  }

  void addLayer() {
    final layer = BoardLayer(newId(), 'レイヤー ${page.layers.length + 1}');
    _chosenLayers[_pageId] = layer.id;
    commit(withPage(page.copyWith(layers: [...page.layers, layer])));
  }

  /// Deletes layer [id] of the current page with its objects (undoable).
  /// References to them from other layers (connectors, sources, group
  /// members) are dropped, as are hidden handwriting originals that only the
  /// deleted objects were made from.
  void deleteLayer(String id) {
    final layer = _layers[id];
    if (layer == null) throw StateError('Unknown layer');
    if (id == handwritingLayerId) {
      throw StateError('手書き原本のレイヤーは削除できません。');
    }
    if (layer.locked) throw StateError('ロック中のレイヤーは削除できません。');
    if (!page.layers.any((l) => l.id != id && l.id != handwritingLayerId)) {
      throw StateError('最後のレイヤーは削除できません。');
    }
    final removed = {
      for (final o in page.objects)
        if (o.layerId == id) o.id,
    };
    removed.addAll(
      _orphanedSources(
        page.objects.where((o) => !removed.contains(o.id)).toList(),
        [
          for (final o in page.objects)
            if (removed.contains(o.id)) ...o.sourceIds,
        ],
      ),
    );
    final objects = [
      for (final o in page.objects)
        if (!removed.contains(o.id))
          [
                ...o.sourceIds,
                ...o.childIds,
                o.startId,
                o.endId,
              ].any(removed.contains)
              ? o.copyWith(
                  sourceIds: [
                    for (final s in o.sourceIds)
                      if (!removed.contains(s)) s,
                  ],
                  childIds: [
                    for (final c in o.childIds)
                      if (!removed.contains(c)) c,
                  ],
                  startId: removed.contains(o.startId) ? null : o.startId,
                  endId: removed.contains(o.endId) ? null : o.endId,
                )
              : o,
    ];
    if (_chosenLayers[_pageId] == id) _chosenLayers.remove(_pageId);
    commit(
      withPage(
        page.copyWith(
          objects: objects,
          layers: [
            for (final l in page.layers)
              if (l.id != id) l,
          ],
        ),
      ),
    );
  }

  void updateLayer(BoardLayer layer) => commit(
    withPage(
      page.copyWith(
        layers: page.layers.map((l) => l.id == layer.id ? layer : l).toList(),
      ),
    ),
  );

  void _restore(BoardDocument snapshot) {
    _document = snapshot.copyWith(revision: _document.revision + 1);
    if (!_document.pages.any((p) => p.id == _pageId)) {
      _pageId = _document.pages.first.id;
    }
    selection.clear();
    _reindex();
    notifyListeners();
  }

  void undo() {
    if (!canUndo) return;
    _redo.add(_document);
    _restore(_undo.removeLast());
  }

  void redo() {
    if (!canRedo) return;
    _undo.add(_document);
    _restore(_redo.removeLast());
  }
}
