import 'dart:ui';

import 'package:flutter/foundation.dart';

import 'document.dart';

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

  String? get activeLayerId {
    for (final layer in page.layers.reversed) {
      if (layer.visible && !layer.locked) return layer.id;
    }
    return null;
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

  void addObjects(List<BoardObject> objects) {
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
      (o) => ![...o.sourceIds, ...o.childIds].every(ids.contains),
    )) {
      throw StateError('Missing object references');
    }
    commit(withPage(page.copyWith(objects: [...page.objects, ...objects])));
    select(objects.map((o) => o.id).toSet());
  }

  void replaceObjects(List<BoardObject> objects) {
    if (objects.isEmpty) return;
    final replacements = {for (final o in objects) o.id: o};
    for (final object in objects) {
      final old = index[object.id];
      if (old == null || !isEditable(old) || !isEditable(object)) {
        throw StateError('Cannot edit missing or locked objects');
      }
      BoardObject.fromJson(
        object.toJson(),
        validateData: old.data != object.data,
      );
    }
    commit(
      withPage(
        page.copyWith(
          objects: page.objects.map((o) => replacements[o.id] ?? o).toList(),
        ),
      ),
    );
  }

  void deleteSelection() {
    if (selection.isEmpty) return;
    final removed = Set<String>.of(selection);
    // Referenced raw inputs are preserved until their semantic result is removed.
    if (page.objects.any(
      (o) =>
          !removed.contains(o.id) &&
          [...o.sourceIds, ...o.childIds].any(removed.contains),
    )) {
      throw StateError('他のオブジェクトが参照しています。関連する結果も選択してください。');
    }
    commit(
      withPage(
        page.copyWith(
          objects: page.objects.where((o) => !removed.contains(o.id)).toList(),
        ),
      ),
    );
    selection.clear();
    notifyListeners();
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

  void addLayer() {
    commit(
      withPage(
        page.copyWith(
          layers: [
            ...page.layers,
            BoardLayer(newId(), 'レイヤー ${page.layers.length + 1}'),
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
