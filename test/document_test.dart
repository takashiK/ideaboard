import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/painting.dart' as painting;
import 'package:flutter_test/flutter_test.dart';
import 'package:ideaboard/ai_preview.dart';
import 'package:ideaboard/ai_service.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/canvas_viewport.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/handwriting.dart';
import 'package:ideaboard/shape_geometry.dart';
import 'package:ideaboard/storage.dart';

BoardObject rectangle(
  String id, {
  double x = 10,
  double y = 20,
  String layer = 'ink',
  List<String> sources = const [],
}) => BoardObject(
  id: id,
  kind: ObjectKind.shape,
  layerId: layer,
  bounds: Rect.fromLTWH(x, y, 100, 60),
  sourceIds: sources,
);

void main() {
  test('Save failure cannot resurrect an older queued revision', () async {
    final store = _ControlledStore();
    final errors = <FileSystemException>[];
    final queue = DocumentSaveQueue(store, onError: errors.add);
    final first = BoardDocument.empty().copyWith(revision: 1);
    queue.enqueue(first);
    final failing = queue.flush();
    final latest = first.copyWith(name: 'latest', revision: 2);
    queue.enqueue(latest);
    store.writes.first.completeError(const FileSystemException('disk full'));
    expect(await failing, false);
    expect(queue.hasPending, true);
    expect(errors, hasLength(1));
    final retry = queue.flush();
    expect(store.attempts.last.revision, 2);
    store.writes.last.complete();
    expect(await retry, true);
    expect(queue.hasPending, false);
    expect(await queue.flush(), true);
    expect(store.attempts.map((d) => d.revision), [1, 2]);
    expect(() => queue.enqueue(first), throwsStateError);
  });

  test(
    'Flush drains edits added while storage is awaiting completion',
    () async {
      final store = _ControlledStore();
      final queue = DocumentSaveQueue(store);
      final first = BoardDocument.empty().copyWith(revision: 1);
      queue.enqueue(first);
      final flushed = queue.flush();
      queue.enqueue(first.copyWith(revision: 2));
      store.writes.first.complete();
      await Future<void>.delayed(Duration.zero);
      expect(store.attempts.map((d) => d.revision), [1, 2]);
      store.writes.last.complete();
      expect(await flushed, true);
      expect(queue.hasPending, false);
    },
  );

  test(
    'Decoded image cache enforces byte budget and disposes offscreen entries',
    () async {
      final cache = DecodedImageCache(maxBytes: 32);
      addTearDown(cache.dispose);
      Future<Image> image() {
        final recorder = PictureRecorder();
        Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 2, 2), Paint());
        final picture = recorder.endRecording();
        return picture.toImage(2, 2).whenComplete(picture.dispose);
      }

      cache.put('a', await image());
      cache.put('b', await image());
      cache.put('c', await image());
      expect(cache.bytes, 32);
      expect(cache.images.keys, ['b', 'c']);
      cache.retain({'b'});
      expect(cache.images.keys, ['b']);
      expect(cache.bytes, 16);
    },
  );

  test('Portable JSON preserves media, vector data and original links', () {
    final raw = BoardObject(
      id: 'raw',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(-100, 50, 80, 60),
      points: [
        const InkPoint(
          Offset.zero,
          pressure: 0.4,
          tilt: 0.2,
          timestamp: 123,
          device: 'stylus',
        ),
        const InkPoint(Offset(80, 60)),
      ],
    );
    final image = BoardObject(
      id: 'photo',
      kind: ObjectKind.image,
      bounds: const Rect.fromLTWH(100, 200, 50, 50),
      data: base64Encode([1, 2, 3]),
    );
    final doc = BoardDocument.empty().copyWith(
      pages: [
        BoardPage(
          id: 'p1',
          name: '図',
          objects: [
            raw,
            rectangle('semantic', sources: ['raw']),
            image,
          ],
        ),
        BoardPage(
          id: 'p2',
          name: 'メモ',
          layers: [const BoardLayer('l2', 'Locked', locked: true)],
        ),
      ],
    );
    final restored = BoardDocument.decode(doc.encode());
    expect(restored.encode(), doc.encode());
    expect(restored.pages.first.objects.first.points.first.pressure, 0.4);
    expect(restored.pages.first.objects[1].sourceIds, ['raw']);
    expect(base64Decode(restored.pages.first.objects.last.data!), [1, 2, 3]);
    expect(restored.pages.last.layers.single.locked, true);
  });

  test('JSON rejects unsupported versions, unsafe IDs, invalid coordinates and references', () {
    final source = BoardDocument.empty()
        .copyWith(
          pages: [
            BoardPage(id: 'page', name: 'Page', objects: [rectangle('box')]),
          ],
        )
        .encode();
    for (final change in <void Function(Map<String, dynamic>)>[
      (j) => j['version'] = 2,
      (j) => j['id'] = '..\\outside',
      (j) => j['pages'] = [],
      (j) => j['pages'][0]['objects'][0]['w'] = -1,
      (j) => j['pages'][0]['objects'][0]['x'] = 1e12,
      (j) => j['pages'][0]['objects'][0]['layer'] = 'missing',
      (j) => j['pages'][0]['objects'][0]['sources'] = ['missing'],
      (j) => j['pages'][0]['objects'].add(j['pages'][0]['objects'][0]),
    ]) {
      final json = jsonDecode(source) as Map<String, dynamic>;
      change(json);
      expect(
        () => BoardDocument.decode(jsonEncode(json)),
        throwsFormatException,
      );
    }
  });

  test('Index finds negative, zero-width and oversized objects among 10,000 vectors', () {
    final index = SpatialIndex();
    final objects = List.generate(
      10000,
      (i) => rectangle('o$i', x: (i % 100) * 600, y: (i ~/ 100) * 600),
    );
    index.rebuild([
      ...objects,
      rectangle('negative', x: -600, y: -600),
      BoardObject(
        id: 'large',
        kind: ObjectKind.shape,
        bounds: const Rect.fromLTWH(-10000, -10000, 100000, 100000),
      ),
      BoardObject(
        id: 'vertical',
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        bounds: const Rect.fromLTWH(-100, 0, 0, 100),
      ),
    ]);
    expect(index.query(const Rect.fromLTWH(-610, -610, 150, 100)), {
      'negative',
      'large',
    });
    expect(index.query(const Rect.fromLTWH(-105, 30, 10, 10)), {
      'vertical',
      'large',
    });
    expect(index.query(const Rect.fromLTWH(0, 0, 200, 200)), {'o0', 'large'});
    final stopwatch = Stopwatch()..start();
    for (var i = 0; i < 1000; i++) {
      expect(
        index.queryObjects(const Rect.fromLTWH(0, 0, 800, 600)).length,
        lessThan(10),
      );
    }
    stopwatch.stop();
    // This measures spatial query, not GPU frame time on a target device.
    // ignore: avoid_print
    print(
      '10,000-vector spatial query: ${stopwatch.elapsedMicroseconds / 1000} us/query',
    );
  });

  test('World/screen transform preserves zoom anchor and clamps zoom', () {
    final view = ViewTransform()..translation = const Offset(-120, 80);
    const screen = Offset(300, 200);
    final anchor = view.toWorld(screen);
    view.zoomAt(screen, 3);
    expect(view.toWorld(screen), anchor);
    expect(view.toScreen(anchor), screen);
    view.zoomAt(screen, 1000);
    expect(view.scale, 8);
    expect(view.toWorld(screen), anchor);
    view.zoomAt(screen, 0.00001);
    expect(view.scale, 0.05);
  });

  test('Hit testing follows actual ink and reversed line endpoints', () {
    final ink = BoardObject(
      id: 'ink',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(100, 100, 100, 100),
      points: [const InkPoint(Offset.zero), const InkPoint(Offset(100, 100))],
    );
    expect(hitTestObject(ink, const Offset(150, 150), 3), true);
    expect(hitTestObject(ink, const Offset(100, 200), 3), false);
    final reverse = BoardObject(
      id: 'reverse',
      kind: ObjectKind.shape,
      shape: ShapeKind.arrow,
      bounds: const Rect.fromLTWH(0, 0, 100, 100),
      points: [const InkPoint(Offset(100, 0)), const InkPoint(Offset(0, 100))],
    );
    expect(hitTestObject(reverse, const Offset(90, 10), 3), true);
    expect(hitTestObject(reverse, const Offset(90, 90), 3), false);
  });

  test('Marquee and clicks follow a diagonal, not its bounding box', () {
    final diagonal = BoardObject(
      id: 'd',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(0, 0, 400, 400),
      width: 8,
      points: [const InkPoint(Offset.zero), const InkPoint(Offset(400, 400))],
    );
    // Empty corners of the bounding box.
    expect(
      objectTouchesRect(diagonal, const Rect.fromLTWH(300, 20, 80, 80)),
      isFalse,
    );
    expect(
      objectTouchesRect(diagonal, const Rect.fromLTWH(20, 300, 80, 80)),
      isFalse,
    );
    // Crossing the ink, or just reaching its visible edge.
    expect(
      objectTouchesRect(diagonal, const Rect.fromLTWH(150, 100, 20, 200)),
      isTrue,
    );
    expect(
      objectTouchesRect(diagonal, const Rect.fromLTWH(203, 197, 10, 2)),
      isTrue,
    );
    // Clicks reach the visible edge (half the width) plus the tolerance.
    expect(hitTestObject(diagonal, const Offset(204, 196), 3), true);
    expect(hitTestObject(diagonal, const Offset(206.5, 193.5), 3), false);
    final arrow = BoardObject(
      id: 'a',
      kind: ObjectKind.shape,
      shape: ShapeKind.arrow,
      bounds: const Rect.fromLTWH(0, 0, 200, 200),
      width: 2,
      endHead: ArrowHead.arrow,
      points: [const InkPoint(Offset.zero), const InkPoint(Offset(200, 200))],
    );
    // The arrowhead wings are selectable.
    expect(hitTestObject(arrow, const Offset(198, 192), 2), isTrue);
    expect(
      objectTouchesRect(
        BoardObject(
          id: 'e',
          kind: ObjectKind.shape,
          shape: ShapeKind.ellipse,
          bounds: const Rect.fromLTWH(0, 0, 200, 200),
        ),
        const Rect.fromLTWH(0, 0, 25, 25),
      ),
      isFalse,
    );
  });

  test('Multi-object move and delete are atomic; redo increments revision', () {
    final controller = BoardController(BoardDocument.empty());
    addTearDown(controller.dispose);
    controller.addObjects([rectangle('a'), rectangle('b', x: 300)]);
    controller.replaceObjects(
      controller.selected
          .map((o) => o.translated(const Offset(-50, 80)))
          .toList(),
    );
    final movedRevision = controller.document.revision;
    controller.undo();
    expect(controller.page.objects.first.bounds.topLeft, const Offset(10, 20));
    controller.redo();
    expect(
      controller.page.objects.first.bounds.topLeft,
      const Offset(-40, 100),
    );
    expect(controller.document.revision, greaterThan(movedRevision));
    controller.select({'a', 'b'});
    controller.deleteSelection();
    expect(controller.page.objects, isEmpty);
    controller.undo();
    expect(controller.page.objects, hasLength(2));
  });

  test(
    'Locked/hidden layers cannot be edited; page undo restores a valid page',
    () {
      final controller = BoardController(BoardDocument.empty());
      addTearDown(controller.dispose);
      controller.addObjects([rectangle('a')]);
      controller.updateLayer(
        controller.page.layers.single.copyWith(locked: true),
      );
      expect(controller.hitTest(const Offset(20, 30), 3), isNull);
      expect(controller.activeLayerId, isNull);
      expect(controller.selection, isEmpty);
      expect(
        () => controller.replaceObjects([rectangle('a', x: 50)]),
        throwsStateError,
      );
      controller.undo();
      controller.addPage();
      expect(controller.document.pages, hasLength(2));
      controller.undo();
      expect(controller.page.objects.single.id, 'a');
      controller.redo();
      expect(controller.document.pages, hasLength(2));
    },
  );

  test('AI proposals are read-only until approval, reject stale edits and preserve raw input', () {
    final controller = BoardController(BoardDocument.empty());
    addTearDown(controller.dispose);
    final raw = BoardObject(
      id: 'raw',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(0, 0, 10, 10),
      points: [const InkPoint(Offset.zero), const InkPoint(Offset(10, 10))],
    );
    controller.addObjects([raw]);
    final proposal = AIProposal(
      documentId: controller.document.id,
      pageId: controller.page.id,
      baseRevision: controller.document.revision,
      explanation: 'recognize',
      operations: [
        AIOperation(
          AIOperationKind.create,
          rectangle('semantic', sources: ['raw']),
        ),
      ],
    );
    final decoded = AIProposal.fromJson(proposal.toJson());
    expect(decoded.preview(controller).pages.single.objects, hasLength(2));
    expect(controller.page.objects, hasLength(1));
    decoded.apply(controller);
    expect(controller.page.objects, hasLength(2));
    expect(() => decoded.apply(controller), throwsStateError);
    controller.select({'raw'});
    expect(controller.deleteSelection, throwsStateError);
    final overwrite = AIProposal(
      documentId: controller.document.id,
      pageId: controller.page.id,
      baseRevision: controller.document.revision,
      explanation: 'bad',
      operations: [
        AIOperation(
          AIOperationKind.update,
          raw.translated(const Offset(10, 20)),
        ),
      ],
    );
    expect(() => overwrite.preview(controller), throwsStateError);
    controller.undo();
    expect(controller.page.objects.single.id, 'raw');
    final token = AICancellation()..cancel();
    expect(token.throwIfCancelled, throwsStateError);
  });

  test(
    'AI command API rejects malformed operations and locked layer creation',
    () {
      expect(
        () => AIOperation.fromJson({'operation': 'delete_everything'}),
        throwsFormatException,
      );
      final controller = BoardController(BoardDocument.empty());
      addTearDown(controller.dispose);
      controller.updateLayer(
        controller.page.layers.single.copyWith(locked: true),
      );
      final proposal = AIProposal(
        documentId: controller.document.id,
        pageId: controller.page.id,
        baseRevision: controller.document.revision,
        explanation: 'locked',
        operations: [AIOperation(AIOperationKind.create, rectangle('new'))],
      );
      expect(() => proposal.preview(controller), throwsStateError);
    },
  );

  test('AI proposals cannot update objects outside their selected IDs', () {
    final controller = BoardController(BoardDocument.empty());
    addTearDown(controller.dispose);
    final selected = rectangle('selected');
    final unselected = rectangle('unselected', x: 200);
    controller.addObjects([selected, unselected]);
    final proposal = AIProposal(
      documentId: controller.document.id,
      pageId: controller.page.id,
      baseRevision: controller.document.revision,
      explanation: 'out-of-scope update',
      allowedUpdateIds: {'selected'},
      operations: [
        AIOperation(
          AIOperationKind.update,
          unselected.translated(const Offset(10, 0)),
        ),
      ],
    );

    expect(() => proposal.preview(controller), throwsStateError);
  });

  test('AI delete and partial apply leave no dangling references', () {
    final controller = BoardController(BoardDocument.empty());
    addTearDown(controller.dispose);
    BoardObject box(String id, double x) => BoardObject(
      id: id,
      kind: ObjectKind.shape,
      bounds: Rect.fromLTWH(x, 0, 100, 100),
    );
    final line = withLinePoints(
      BoardObject(
        id: 'line',
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        bounds: Rect.zero,
        startId: 'a',
        endId: 'b',
      ),
      const [Offset(100, 50), Offset(300, 50)],
    );
    final group = BoardObject(
      id: 'group',
      kind: ObjectKind.group,
      bounds: const Rect.fromLTWH(0, 0, 400, 100),
      childIds: const ['a', 'b'],
    );
    controller.addObjects([box('a', 0), box('b', 300), line, group]);
    final proposal = AIProposal(
      documentId: controller.document.id,
      pageId: controller.page.id,
      baseRevision: controller.document.revision,
      explanation: 'restructure',
      allowedUpdateIds: {'a', 'b', 'line', 'group'},
      operations: [
        AIOperation(AIOperationKind.delete, box('b', 300), label: 'remove b'),
        AIOperation(
          AIOperationKind.update,
          box('a', 0).translated(const Offset(0, 200)),
        ),
        AIOperation(
          AIOperationKind.create,
          rectangle('note', sources: ['a']),
          label: 'note',
        ),
        AIOperation(AIOperationKind.update, group),
      ],
      understanding: [AIInterpretation('a', 'server')],
    );
    final decoded = AIProposal.fromJson(
      jsonDecode(jsonEncode(proposal.toJson())) as Map<String, dynamic>,
    );
    expect(decoded.operations.first.kind, AIOperationKind.delete);
    expect(decoded.operations.first.label, 'remove b');
    expect(decoded.understanding.single.meaning, 'server');

    final preview = decoded.preview(controller).pages.single.objects;
    final byId = {for (final o in preview) o.id: o};
    expect(byId.containsKey('b'), isFalse);
    expect(byId['group']!.childIds, ['a']);
    expect(byId['line']!.endId, isNull);
    expect(byId['line']!.startId, 'a');
    // The line start follows the moved shape.
    expect(lineControlPoints(byId['line']!).first.dy, greaterThan(200));
    expect(controller.page.objects.any((o) => o.id == 'b'), isTrue);

    // Leaving out the update keeps 'a' where it was; leaving out the create
    // drops it entirely.
    final partial = decoded.without({1, 2});
    expect(
      [for (final o in partial.operations) o.kind],
      [AIOperationKind.delete, AIOperationKind.update],
    );
    // The group still lists 'b', so it must be part of the proposal.
    expect(() => decoded.without({3}).preview(controller), throwsStateError);
    final kept = {
      for (final o in partial.preview(controller).pages.single.objects) o.id: o,
    };
    expect(kept.containsKey('note'), isFalse);
    expect(lineControlPoints(kept['line']!).first.dy, closeTo(50, 1));
    partial.apply(controller);
    expect(controller.page.objects.any((o) => o.id == 'b'), isFalse);
    controller.undo();
    expect(controller.page.objects.any((o) => o.id == 'b'), isTrue);
  });

  test(
    'AI session previews, applies chosen operations and goes stale',
    () async {
      final board = BoardController(BoardDocument.empty());
      addTearDown(board.dispose);
      final session = AISession(board);
      addTearDown(session.dispose);
      board.addObjects([rectangle('old')]);
      AIProposal proposal() => AIProposal(
        documentId: board.document.id,
        pageId: board.page.id,
        baseRevision: board.document.revision,
        explanation: 'replace',
        allowedUpdateIds: {'old'},
        operations: [
          AIOperation(AIOperationKind.create, rectangle('new', x: 300)),
          AIOperation(AIOperationKind.delete, rectangle('old')),
        ],
      );

      final pending = Completer<AIProposal>();
      final running = session.propose((_) => pending.future);
      expect(session.busy, isTrue);
      session.cancel();
      pending.complete(proposal());
      await running;
      expect(session.proposal, isNull);
      expect(session.busy, isFalse);

      await session.propose((_) async => proposal());
      session.showPreview(true);
      final overlay = session.overlay!;
      expect(overlay.changedIds, {'new'});
      expect([for (final o in overlay.removed) o.id], ['old']);
      expect(board.page.objects.map((o) => o.id), ['old']);

      session.toggle(1);
      expect(session.overlay!.removed, isEmpty);
      expect(session.apply(), isTrue);
      expect(board.page.objects.map((o) => o.id).toSet(), {'old', 'new'});
      expect(session.proposal, isNull);
      board.undo();
      expect(board.page.objects.map((o) => o.id), ['old']);

      await session.propose((_) async => proposal());
      session.showPreview(true);
      board.addObjects([rectangle('other', x: 600)]);
      expect(session.stale, isTrue);
      expect(session.previewing, isFalse);
      expect(session.apply(), isFalse);
    },
  );

  test('AI cannot delete raw ink or unselected objects', () {
    final controller = BoardController(BoardDocument.empty());
    addTearDown(controller.dispose);
    final ink = BoardObject(
      id: 'ink',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(0, 0, 10, 10),
      points: [const InkPoint(Offset.zero), const InkPoint(Offset(10, 10))],
    );
    controller.addObjects([ink, rectangle('other')]);
    AIProposal deleting(BoardObject target) => AIProposal(
      documentId: controller.document.id,
      pageId: controller.page.id,
      baseRevision: controller.document.revision,
      explanation: 'delete',
      allowedUpdateIds: {'ink'},
      operations: [AIOperation(AIOperationKind.delete, target)],
    );
    expect(() => deleting(ink).preview(controller), throwsStateError);
    expect(
      () => deleting(rectangle('other')).preview(controller),
      throwsStateError,
    );
  });

  test('Store saves, replaces and recovers interrupted replacement without data loss', () async {
    final directory = await Directory.systemTemp.createTemp('ideaboard-store-');
    addTearDown(() => directory.delete(recursive: true));
    final store = DocumentStore(directory);
    final document = BoardDocument.empty();
    await store.save(document);
    final next = document.copyWith(name: 'updated', revision: 1);
    await store.save(next);
    expect((await store.loadAll()).single.name, 'updated');
    final target = File(
      '${directory.path}${Platform.pathSeparator}${document.id}.json',
    );
    await target.rename(
      '${directory.path}${Platform.pathSeparator}${document.id}.bak',
    );
    expect((await store.loadAll()).single.revision, 1);
    await store.save(next.copyWith(revision: 2));
    expect((await store.loadAll()).single.revision, 2);
    expect(await directory.list().length, 1);
    await target.writeAsBytes([0xff, 0xfe, 0x00]);
    final other = BoardDocument.empty().copyWith(name: 'other');
    await store.save(other);
    final loaded = await store.loadAll();
    expect(loaded.single.name, 'other');
    expect(store.quarantined, ['${document.id}.json']);
    expect(await target.exists(), isFalse);
    final kept = await Directory(
      '${directory.path}${Platform.pathSeparator}quarantine',
    ).list().toList();
    expect(kept, hasLength(1));
  });

  test('New vector style fields round-trip; legacy arrows keep a head', () {
    final line = BoardObject(
      id: 'l1',
      kind: ObjectKind.shape,
      shape: ShapeKind.curve,
      bounds: const Rect.fromLTWH(0, 0, 100, 50),
      points: const [
        InkPoint(Offset(0, 50)),
        InkPoint(Offset(50, 0)),
        InkPoint(Offset(100, 50)),
      ],
      fillColor: 0x80ff0000,
      textColor: 0xff112233,
      fontSize: 24,
      dash: LineDash.dashDot,
      startHead: ArrowHead.circle,
      endHead: ArrowHead.diamond,
    );
    final decoded = BoardObject.fromJson(
      jsonDecode(jsonEncode(line.toJson())) as Map<String, dynamic>,
    );
    expect(decoded.fillColor, 0x80ff0000);
    expect(decoded.textColor, 0xff112233);
    expect(decoded.fontSize, 24);
    expect(decoded.dash, LineDash.dashDot);
    expect(decoded.startHead, ArrowHead.circle);
    expect(decoded.endHead, ArrowHead.diamond);
    final legacy =
        BoardObject(
            id: 'a1',
            kind: ObjectKind.shape,
            shape: ShapeKind.arrow,
            bounds: const Rect.fromLTWH(0, 0, 10, 10),
            points: const [InkPoint(Offset.zero), InkPoint(Offset(10, 10))],
          ).toJson()
          ..remove('endHead')
          ..remove('startHead')
          ..remove('dash');
    final old = BoardObject.fromJson(legacy);
    expect(old.endHead, ArrowHead.arrow);
    expect(old.dash, LineDash.solid);
  });

  test('Connectors follow moved shapes and detach when the target is gone', () {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    BoardObject box(String id, double x) => BoardObject(
      id: id,
      kind: ObjectKind.shape,
      bounds: Rect.fromLTWH(x, 0, 100, 100),
    );
    final line = withLinePoints(
      BoardObject(
        id: 'line',
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        bounds: Rect.zero,
        endHead: ArrowHead.triangle,
        startId: 'a',
        endId: 'b',
      ),
      const [Offset(100, 50), Offset(300, 50)],
    );
    board.addObjects([box('a', 0), box('b', 300), line]);
    board.select({'b'});
    board.moveSelection(const Offset(100, 0));
    var moved = board.index['line']!;
    // The arrowhead touches the outer edge of the target's outline.
    final edge = 400 - box('b', 0).width / 2;
    expect(lineControlPoints(moved).last.dx, closeTo(edge, 0.5));
    expect(lineControlPoints(moved).first.dx, closeTo(100, 0.5));
    board.undo();
    expect(
      lineControlPoints(board.index['line']!).last.dx,
      closeTo(edge - 100, 0.5),
    );
    board.select({'b'});
    board.deleteSelection();
    moved = board.index['line']!;
    expect(moved.endId, isNull);
    expect(moved.startId, 'a');
  });

  test('Z-order, duplicate and align edit the selection atomically', () {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    board.addObjects([
      for (final (i, x) in [(1, 0.0), (2, 50.0), (3, 120.0)])
        BoardObject(
          id: 's$i',
          kind: ObjectKind.shape,
          bounds: Rect.fromLTWH(x, i * 10.0, 20 + i * 10.0, 20),
        ),
    ]);
    board.select({'s1'});
    board.reorderSelection(ZOrder.front);
    expect(board.page.objects.last.id, 's1');
    board.reorderSelection(ZOrder.back);
    expect(board.page.objects.first.id, 's1');
    board.select({'s1', 's2', 's3'});
    board.alignSelection(AlignMode.left);
    expect(board.page.objects.map((o) => o.bounds.left).toSet(), {0.0});
    board.undo();
    expect(board.index['s3']!.bounds.left, 120);
    board.select({'s2'});
    board.duplicateSelection();
    expect(board.page.objects, hasLength(4));
    final copy = board.selected.single;
    expect(copy.id, isNot('s2'));
    expect(
      copy.bounds.topLeft,
      board.index['s2']!.bounds.topLeft + const Offset(24, 24),
    );
  });

  test('Eraser splits strokes into separate pieces', () {
    final stroke = strokeFromWorld(
      BoardObject(id: 't', kind: ObjectKind.stroke, bounds: Rect.zero),
      [for (var x = 0; x <= 100; x += 10) InkPoint(Offset(x.toDouble(), 0))],
      'stroke',
    );
    expect(
      eraseStroke(stroke, const Offset(50, 100), const Offset(50, 90), 5),
      isNull,
    );
    final pieces = eraseStroke(
      stroke,
      const Offset(50, -20),
      const Offset(50, 20),
      5,
    )!;
    expect(pieces, hasLength(2));
    expect(pieces.map((p) => p.id).toSet(), hasLength(2));
    expect(pieces.first.bounds.right, lessThan(50));
    expect(pieces.last.bounds.left, greaterThan(50));
    expect(
      eraseStroke(stroke, const Offset(-10, 0), const Offset(110, 0), 5),
      isEmpty,
    );
  });

  test('Handwriting segments are combined into ranked candidates', () {
    expect(
      combineSegments([
        ['会議', '会儀'],
        ['AI'],
        ['plan', 'p1an'],
      ]),
      ['会議AI plan', '会儀AI plan', '会議AI p1an'],
    );
    expect(combineSegments([[], []]), isEmpty);
  });

  test('Handwriting alternatives prefer dictionary words', () async {
    const words = {'会議', 'AI', 'plan', 'ideaboard'};
    Future<List<int>> score(List<String> texts) async => [
      for (final t in texts)
        t.split(RegExp(r'(?<=議|儀)|\s')).where((w) => !words.contains(w)).length,
    ];
    // The recogniser's best reading stays first; its word-checked version
    // follows, then the other readings by how word-like they are.
    expect(
      await rankCandidates([
        ['会儀', '会議', '解儀'],
        ['AI'],
        ['p1an', 'pIan', 'plan'],
      ], score),
      ['会儀AI p1an', '会議AI plan', '会議AI p1an', '会儀AI plan', '会儀AI pIan'],
    );
    // A reading that is already fine is not duplicated.
    expect(
      await rankCandidates([
        ['ideaboard', 'ideab0ard'],
      ], score),
      ['ideaboard', 'ideab0ard'],
    );
    // Words missing from the dictionary are still offered first.
    expect(
      (await rankCandidates([
        ['Qwzx', 'plan'],
      ], score)).first,
      'Qwzx',
    );
    // ML Kit gives whole-text readings: one segment of alternatives.
    expect(
      await rankCandidates([
        ['会儀', '解儀', '会議'],
      ], score),
      ['会儀', '会議', '解儀'],
    );
  });

  test('Recognised text matches the handwriting and never wraps', () {
    BoardObject ink(Rect bounds) => BoardObject(
      id: newId(),
      kind: ObjectKind.stroke,
      bounds: bounds,
      points: [
        InkPoint(Offset.zero),
        InkPoint(bounds.size.bottomRight(Offset.zero)),
      ],
    );
    int paintedLines(BoardObject text) {
      // Laid out as the canvas paints text boxes.
      final painter = painting.TextPainter(
        text: painting.TextSpan(
          text: text.text,
          style: painting.TextStyle(fontSize: text.width),
        ),
        textDirection: painting.TextDirection.ltr,
      )..layout(maxWidth: text.bounds.width);
      final lines = painter.computeLineMetrics().length;
      painter.dispose();
      return lines;
    }

    // Sized by the height when the text fits the handwriting's width.
    final fits = recognizedText(
      [ink(const Rect.fromLTWH(10, 20, 300, 60))],
      '会議',
      'l',
    );
    expect(fits.width, 42);
    expect(fits.bounds.topLeft, const Offset(10, 20));
    expect(paintedLines(fits), 1);
    // Shrunk to about the handwriting's width instead of wrapping.
    final wide = recognizedText(
      [ink(const Rect.fromLTWH(0, 0, 300, 60))],
      'ホワイトボード会議',
      'l',
    );
    expect(wide.width, lessThan(42));
    expect(wide.bounds.width, lessThanOrEqualTo(300 * 1.1 + 8));
    expect(paintedLines(wide), 1);
    // Even at the smallest size the text stays on one line.
    final tiny = recognizedText(
      [ink(const Rect.fromLTWH(0, 0, 60, 30))],
      'ABCDEFGHIJKLMNOP',
      'l',
    );
    expect(tiny.width, 12);
    expect(paintedLines(tiny), 1);
    // Explicit line breaks are kept, each line sized by its share of height.
    final twoLines = recognizedText(
      [ink(const Rect.fromLTWH(0, 0, 300, 120))],
      '会議\n資料',
      'l',
    );
    expect(twoLines.width, 42);
    expect(paintedLines(twoLines), 2);
  });

  test('Pages can be deleted (undoably) but never the last one', () {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    final first = board.page.id;
    expect(() => board.deletePage(first), throwsStateError);
    board.addPage();
    final second = board.page.id;
    board.addObjects([rectangle('r')]);
    board.deletePage(second);
    expect(board.document.pages.map((p) => p.id), [first]);
    expect(board.page.id, first);
    expect(board.selection, isEmpty);
    board.undo();
    expect(board.document.pages.map((p) => p.id), [first, second]);
    board.switchPage(second);
    expect(board.index['r'], isNotNull);
  });

  test('Tapped layer becomes the drawing target; new layers too', () {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    board.addLayer();
    final added = board.page.layers.last.id;
    expect(board.activeLayerId, added);
    expect(board.setActiveLayer('ink'), isTrue);
    expect(board.activeLayerId, 'ink');
    board.updateLayer(board.page.layers.first.copyWith(locked: true));
    // A locked choice falls back to the topmost drawable layer...
    expect(board.activeLayerId, added);
    expect(board.setActiveLayer('ink'), isFalse);
    board.updateLayer(board.page.layers.first.copyWith(locked: false));
    // ...and is the target again once unlocked.
    expect(board.activeLayerId, 'ink');
    expect(
      () => board.setActiveLayer(BoardController.handwritingLayerId),
      throwsStateError,
    );
  });

  test('Deleting a layer removes its objects and dangling references', () {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    board.addLayer();
    final top = board.page.layers.last.id;
    final ink = strokeFromWorld(
      BoardObject(
        id: 'tmp',
        kind: ObjectKind.stroke,
        layerId: top,
        bounds: Rect.zero,
      ),
      const [InkPoint(Offset(0, 0)), InkPoint(Offset(40, 10))],
      'ink1',
    );
    board.addObjects([
      rectangle('kept'),
      rectangle('gone', layer: top, x: 300),
      ink,
      withLinePoints(
        BoardObject(
          id: 'link',
          kind: ObjectKind.shape,
          shape: ShapeKind.line,
          bounds: Rect.zero,
          startId: 'kept',
          endId: 'gone',
        ),
        const [Offset(110, 50), Offset(300, 50)],
      ),
    ]);
    board.convertHandwriting(
      ['ink1'],
      BoardObject(
        id: 'text',
        kind: ObjectKind.text,
        layerId: top,
        text: 'memo',
        bounds: const Rect.fromLTWH(0, 0, 60, 20),
      ),
    );
    expect(board.index['ink1']!.layerId, BoardController.handwritingLayerId);
    expect(
      () => board.deleteLayer(BoardController.handwritingLayerId),
      throwsStateError,
    );
    board.deleteLayer(top);
    expect(board.page.layers.map((l) => l.id), [
      BoardController.handwritingLayerId,
      'ink',
    ]);
    expect(board.index['gone'], isNull);
    expect(board.index['text'], isNull);
    // The hidden original of the deleted text goes with it.
    expect(board.index['ink1'], isNull);
    expect(board.index['link']!.startId, 'kept');
    expect(board.index['link']!.endId, isNull);
    expect(() => board.deleteLayer('ink'), throwsStateError);
    board.undo();
    expect(board.index['gone'], isNotNull);
    expect(board.index['link']!.endId, 'gone');
  });

  test('Deleting a board moves its files to trash', () async {
    final directory = await Directory.systemTemp.createTemp('ideaboard-del-');
    addTearDown(() => directory.delete(recursive: true));
    final store = DocumentStore(directory);
    final doomed = BoardDocument.empty();
    final other = BoardDocument.empty().copyWith(name: 'other');
    await store.save(doomed);
    await store.save(other);
    await store.delete(doomed.id);
    expect((await store.loadAll()).map((d) => d.id), [other.id]);
    final trash = await Directory(
      '${directory.path}${Platform.pathSeparator}trash',
    ).list().toList();
    expect(trash, hasLength(1));
    expect(trash.single.path, endsWith('-${doomed.id}.json'));
  });
}

class _ControlledStore extends DocumentStore {
  _ControlledStore() : super(Directory('unused-test-store'));
  final List<BoardDocument> attempts = [];
  final List<Completer<void>> writes = [];
  @override
  Future<void> save(BoardDocument document) {
    attempts.add(document);
    final completion = Completer<void>();
    writes.add(completion);
    return completion.future;
  }
}
