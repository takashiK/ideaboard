import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/canvas_viewport.dart';
import 'package:ideaboard/color_picker.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/handwriting.dart';
import 'package:ideaboard/main.dart';
import 'package:ideaboard/secret_store.dart';
import 'package:ideaboard/shape_geometry.dart';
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
            secrets: MemorySecretStore(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('canvas-input')), findsOneWidget);
      if (find.textContaining('Google Gemini APIに接続').evaluate().isEmpty) {
        await tester.tap(find.byTooltip('プロパティ・AIパネル'));
        await tester.pumpAndSettle();
      }
      expect(find.textContaining('Google Gemini APIに接続'), findsOneWidget);
      await tester.ensureVisible(find.text('OpenAI'));
      await tester.tap(find.text('OpenAI'));
      await tester.pumpAndSettle();
      expect(find.textContaining('OpenAI APIに接続'), findsOneWidget);
      expect(find.text('OpenAI APIキー'), findsOneWidget);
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
    ShapePreset? preset,
    EraserMode eraserMode = EraserMode.partial,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CanvasViewport(
            controller: board,
            enabled: enabled,
            tool: tool,
            preset: preset ?? presetById('arrow'),
            style: const DrawStyle(color: 0xff27334d, width: 3),
            eraserMode: eraserMode,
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
          secrets: MemorySecretStore(),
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

  testWidgets('Pen does not select its stroke; partial eraser splits once', (
    tester,
  ) async {
    final board = BoardController(BoardDocument.empty());
    addTearDown(board.dispose);
    final view = ViewTransform();
    await mountCanvas(tester, board, view);
    final pen = await tester.startGesture(
      const Offset(100, 200),
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 1; i <= 20; i++) {
      await pen.moveTo(Offset(100 + i * 10.0, 200));
    }
    await pen.up();
    expect(board.page.objects, hasLength(1));
    expect(board.selection, isEmpty);
    await mountCanvas(tester, board, view, tool: BoardTool.eraser);
    final eraser = await tester.startGesture(
      const Offset(200, 170),
      kind: PointerDeviceKind.mouse,
    );
    await eraser.moveTo(const Offset(200, 230));
    await eraser.up();
    final pieces = board.page.objects;
    expect(pieces, hasLength(2));
    expect(pieces.every((o) => o.kind == ObjectKind.stroke), isTrue);
    final cut = view.toWorld(const Offset(200, 200)).dx;
    expect(pieces[0].bounds.right, lessThan(cut));
    expect(pieces[1].bounds.left, greaterThan(cut));
    board.undo();
    expect(board.page.objects, hasLength(1));
    expect(board.page.objects.single.bounds.width, closeTo(200, 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Color picker returns ARGB from HEX with alpha', (tester) async {
    ColorChoice? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async =>
                result = await showColorPicker(context, initial: 0xff000000),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('color-hex')),
      '#80FF0000',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('color-ok')));
    await tester.pumpAndSettle();
    expect(result?.color, 0x80ff0000);
  });

  testWidgets('Handwriting converts to text and can be restored', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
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
          secrets: MemorySecretStore(),
          recognizer: _FakeRecognizer(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tool-handwriting')));
    await tester.pump();
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    for (final dx in [0.0, 40.0]) {
      final gesture = await tester.startGesture(
        origin + Offset(300 + dx, 200),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(20, 30));
      await gesture.up();
      await tester.pump();
    }
    expect(latest!.pages.single.objects, hasLength(2));
    await tester.tap(find.byKey(const ValueKey('convert-pending')));
    await tester.pumpAndSettle();
    expect(find.text('アイデア'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('handwriting-apply')));
    await tester.pumpAndSettle();
    final page = latest!.pages.single;
    final text = page.objects.singleWhere((o) => o.kind == ObjectKind.text);
    expect(text.text, 'アイデア');
    expect(text.sourceIds, hasLength(2));
    final hidden = page.layers.singleWhere(
      (l) => l.id == BoardController.handwritingLayerId,
    );
    expect(hidden.visible, isFalse);
    expect(
      page.objects
          .where((o) => o.kind == ObjectKind.stroke)
          .every((o) => o.layerId == hidden.id),
      isTrue,
    );
    await tester.tap(find.byKey(const ValueKey('restore-handwriting')));
    await tester.pumpAndSettle();
    expect(
      latest!.pages.single.objects.where((o) => o.kind == ObjectKind.text),
      isEmpty,
    );
    expect(
      latest!.pages.single.objects.every((o) => o.layerId != hidden.id),
      isTrue,
    );
    final rewrite = await tester.startGesture(
      origin + const Offset(500, 300),
      kind: PointerDeviceKind.mouse,
    );
    await rewrite.moveBy(const Offset(20, 30));
    await rewrite.up();
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('convert-pending')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('handwriting-apply')));
    await tester.pumpAndSettle();
    final rewritten = latest!.pages.single.objects.singleWhere(
      (o) => o.kind == ObjectKind.text,
    );
    expect(rewritten.sourceIds, hasLength(1));
    expect(
      latest!.pages.single.objects.where(
        (o) => o.kind == ObjectKind.stroke && o.layerId != hidden.id,
      ),
      hasLength(2),
    );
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

class _FakeRecognizer implements HandwritingRecognizer {
  @override
  bool get isSupported => true;
  @override
  Future<List<String>> recognize(List<BoardObject> strokes) async => [
    'アイデア',
    'アイディア',
  ];
}
