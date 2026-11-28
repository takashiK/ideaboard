import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/canvas_viewport.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/main.dart';
import 'package:ideaboard/storage.dart';

void main() {
  testWidgets('Home creates a board and drawing is persisted when returning', (
    tester,
  ) async {
    final store = _MemoryStore();
    await tester.pumpWidget(MyApp(store: store));
    await tester.pumpAndSettle();
    expect(find.text('新しいボード'), findsOneWidget);
    await tester.tap(find.text('新しいボード'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('canvas-input')), findsOneWidget);
    final start =
        tester.getTopLeft(find.byKey(const ValueKey('canvas-input'))) +
        const Offset(120, 120);
    final gesture = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(80, 60));
    await gesture.up();
    await tester.pump();
    expect(find.textContaining('1個'), findsOneWidget);
    await tester.tap(find.byTooltip('ボード一覧へ'));
    await tester.pumpAndSettle();
    final loaded = await store.loadAll();
    expect(loaded.single.pages.single.objects.single.kind, ObjectKind.stroke);
    expect(find.text('最近のボード'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final width in [390.0, 800.0, 1280.0]) {
    testWidgets('Adaptive canvas has no overflow at width $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: CanvasPage(
            document: BoardDocument.empty(),
            onChanged: (_) {},
            onBack: () async {},
            onSave: () async => true,
            onError: (e) => fail('$e'),
            saveLabel: '保存済み',
            saveFailed: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('canvas-input')), findsOneWidget);
      await tester.tap(find.byTooltip('AIアシスタント'));
      await tester.pumpAndSettle();
      expect(find.textContaining('AI連携は未接続'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> mountCanvas(
    WidgetTester tester,
    BoardController board,
    ViewTransform view, {
    BoardTool tool = BoardTool.pen,
    bool finger = false,
    bool enabled = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CanvasViewport(
            controller: board,
            enabled: enabled,
            tool: tool,
            shape: ShapeKind.arrow,
            color: 0xff27334d,
            penWidth: 3,
            fingerDrawing: finger,
            transform: view,
            onTransform: () {},
            onEditText: (_, _) {},
            onError: (error) => fail('$error'),
          ),
        ),
      ),
    );
  }

  testWidgets('Zooming refreshes a thumbnail to full image resolution', (
    tester,
  ) async {
    final bytes = (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawRect(
        const ui.Rect.fromLTWH(0, 0, 320, 160),
        ui.Paint()..color = const ui.Color(0xff6366f1),
      );
      final picture = recorder.endRecording();
      final image = await picture.toImage(320, 160);
      picture.dispose();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data!.buffer.asUint8List();
    }))!;
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    board.addObjects([
      BoardObject(
        id: 'image',
        kind: ObjectKind.image,
        bounds: const Rect.fromLTWH(0, 0, 320, 160),
        data: base64Encode(bytes),
      ),
    ]);
    final view = ViewTransform()..scale = 0.05;
    await mountCanvas(tester, board, view);

    Future<int> waitForImage(int minimumWidth) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        final painter =
            tester
                    .widget<CustomPaint>(
                      find.byWidgetPredicate(
                        (w) => w is CustomPaint && w.painter is BoardPainter,
                      ),
                    )
                    .painter!
                as BoardPainter;
        final image = painter.images['image'];
        if (image != null && image.width >= minimumWidth) return image.width;
      }
      fail('Image resolution did not update');
    }

    expect(await waitForImage(1), lessThanOrEqualTo(32));
    view.scale = 1;
    await mountCanvas(tester, board, view);
    expect(await waitForImage(320), 320);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Disabling the canvas cancels an active stroke during shutdown', (
    tester,
  ) async {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    final view = ViewTransform();
    await mountCanvas(tester, board, view);
    final pen = await tester.startGesture(
      const Offset(200, 200),
      kind: PointerDeviceKind.mouse,
    );
    await pen.moveBy(const Offset(30, 30));
    await mountCanvas(tester, board, view, enabled: false);
    await pen.up();
    expect(board.page.objects, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Touch pans; stylus draws pressure and cancellation commits nothing',
    (tester) async {
      final board = BoardController(BoardDocument.empty());
      addTearDown(board.dispose);
      final view = ViewTransform();
      await mountCanvas(tester, board, view);
      final touch = await tester.startGesture(const Offset(200, 200));
      await touch.moveBy(const Offset(80, 40));
      await touch.up();
      expect(board.page.objects, isEmpty);
      expect(view.translation, const Offset(160, 120));
      final pen = await tester.startGesture(
        const Offset(250, 250),
        kind: PointerDeviceKind.stylus,
      );
      await pen.moveBy(const Offset(30, 30));
      await pen.up();
      expect(board.page.objects, hasLength(1));
      expect(board.page.objects.single.points.first.device, 'stylus');
      expect(board.page.objects.single.bounds.topLeft, const Offset(90, 130));
      final cancelled = await tester.startGesture(
        const Offset(400, 300),
        kind: PointerDeviceKind.stylus,
      );
      await cancelled.moveBy(const Offset(20, 20));
      await cancelled.cancel();
      expect(board.page.objects, hasLength(1));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Pinch cancels finger ink and keeps world anchor', (
    tester,
  ) async {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    final view = ViewTransform();
    await mountCanvas(tester, board, view, finger: true);
    final first = await tester.startGesture(const Offset(200, 200), pointer: 1);
    final second = await tester.startGesture(
      const Offset(300, 200),
      pointer: 2,
    );
    await second.moveTo(const Offset(400, 200));
    await first.up();
    await second.up();
    expect(view.scale, closeTo(2, 0.01));
    expect(view.toWorld(const Offset(300, 200)), const Offset(170, 120));
    expect(board.page.objects, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Reverse arrow, move, delete and keyboard undo are single transactions',
    (tester) async {
      final board = BoardController(BoardDocument.empty());
      addTearDown(board.dispose);
      final view = ViewTransform();
      await mountCanvas(tester, board, view, tool: BoardTool.shape);
      final shape = await tester.startGesture(
        const Offset(350, 200),
        kind: PointerDeviceKind.mouse,
      );
      await shape.moveTo(const Offset(200, 350));
      await shape.up();
      expect(
        board.page.objects.single.points.first.position,
        const Offset(150, 0),
      );
      await mountCanvas(tester, board, view, tool: BoardTool.select);
      final move = await tester.startGesture(
        const Offset(275, 275),
        kind: PointerDeviceKind.mouse,
      );
      await move.moveBy(const Offset(30, 10));
      await move.up();
      expect(board.page.objects.single.bounds.topLeft, const Offset(150, 130));
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      expect(board.page.objects, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(board.page.objects, hasLength(1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(board.page.objects.single.bounds.topLeft, const Offset(120, 120));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Text editor adds text and undo removes it', (tester) async {
    BoardDocument? latest;
    await tester.pumpWidget(
      MaterialApp(
        home: CanvasPage(
          document: BoardDocument.empty(),
          onChanged: (doc) => latest = doc,
          onBack: () async {},
          onSave: () async => true,
          onError: (e) => fail('$e'),
          saveLabel: '保存済み',
          saveFailed: false,
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('tool-text')));
    await tester.pump();
    final position =
        tester.getTopLeft(find.byKey(const ValueKey('canvas-input'))) +
        const Offset(180, 180);
    final gesture = await tester.startGesture(
      position,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'editable idea');
    await tester.tap(find.text('適用'));
    await tester.pumpAndSettle();
    expect(latest!.pages.single.objects.single.text, 'editable idea');
    await tester.tap(find.byTooltip('元に戻す'));
    await tester.pumpAndSettle();
    expect(latest!.pages.single.objects, isEmpty);
    expect(tester.takeException(), isNull);
  });
}

class _MemoryStore extends DocumentStore {
  _MemoryStore() : super(Directory('unused-widget-store'));
  final Map<String, BoardDocument> _documents = {};
  @override
  Future<List<BoardDocument>> loadAll() async => _documents.values.toList();
  @override
  Future<void> save(BoardDocument document) async {
    _documents[document.id] = BoardDocument.decode(document.encode());
  }
}
