import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ideaboard/ai_service.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/canvas_viewport.dart';
import 'package:ideaboard/color_picker.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/handwriting.dart';
import 'package:ideaboard/main.dart';
import 'package:ideaboard/secret_store.dart';
import 'package:ideaboard/shape_geometry.dart';
import 'package:ideaboard/storage.dart';
import 'package:ideaboard/voice_memo.dart';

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

  testWidgets('Layers are chosen by tap; boards and layers can be deleted', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = _MemoryStore();
    await tester.pumpWidget(MyApp(store: store));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新しいボード'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('レイヤーを追加'));
    await tester.pumpAndSettle();
    ListTile tile(String id) =>
        tester.widget<ListTile>(find.byKey(ValueKey('layer-$id')));
    expect(tile('ink').selected, isFalse);
    await tester.tap(find.byKey(const ValueKey('layer-ink')));
    await tester.pumpAndSettle();
    expect(tile('ink').selected, isTrue);
    final added = find.byWidgetPredicate(
      (w) =>
          w is ListTile &&
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('layer-') &&
          w.key != const ValueKey('layer-ink'),
    );
    final addedKey =
        (tester.widget<ListTile>(added).key! as ValueKey<String>).value;
    await tester.tap(
      find.byKey(ValueKey(addedKey.replaceFirst('layer-', 'delete-layer-'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-delete')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey(addedKey)), findsNothing);
    expect(
      tester
          .widget<IconButton>(find.byKey(const ValueKey('delete-layer-ink')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('ボード一覧へ'));
    await tester.pumpAndSettle();
    final id = store._documents.keys.single;
    await tester.tap(find.byKey(ValueKey('delete-board-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('キャンセル'));
    await tester.pumpAndSettle();
    expect(store._documents, hasLength(1));
    await tester.tap(find.byKey(ValueKey('delete-board-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-delete')));
    await tester.pumpAndSettle();
    expect(store._documents, isEmpty);
    expect(find.text('最初のアイデアから始めましょう。'), findsOneWidget);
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

  testWidgets('Right click / pen barrel accepts text or toggles the tool', (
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
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    bool selected(String tool) =>
        tester
            .widget<IconButton>(find.byKey(ValueKey('tool-$tool')))
            .isSelected ==
        true;
    Future<void> secondary(
      Offset at,
      PointerDeviceKind kind,
      int buttons, {
      Offset move = Offset.zero,
    }) async {
      final gesture = await tester.startGesture(
        origin + at,
        kind: kind,
        buttons: buttons,
      );
      if (move != Offset.zero) await gesture.moveBy(move);
      await gesture.up();
      await tester.pump();
      await tester.pump();
    }

    expect(selected('pen'), isTrue);
    // A right drag neither draws nor switches.
    await secondary(
      const Offset(300, 200),
      PointerDeviceKind.mouse,
      kSecondaryMouseButton,
      move: const Offset(120, 60),
    );
    expect(latest?.pages.single.objects ?? const [], isEmpty);
    expect(selected('pen'), isTrue);
    // With nothing to accept, a right click switches pen ⇄ handwriting.
    await secondary(
      const Offset(300, 200),
      PointerDeviceKind.mouse,
      kSecondaryMouseButton,
    );
    expect(selected('handwriting'), isTrue);
    final write = await tester.startGesture(
      origin + const Offset(300, 200),
      kind: PointerDeviceKind.stylus,
    );
    await write.moveBy(const Offset(20, 30));
    await write.up();
    await tester.pump();
    await tester.pump();
    expect(find.text('「アイデア」に変換'), findsOneWidget);
    // The barrel button applies the best candidate.
    await secondary(
      const Offset(500, 300),
      PointerDeviceKind.stylus,
      kStylusContact | kPrimaryStylusButton,
    );
    expect(
      latest!.pages.single.objects
          .singleWhere((o) => o.kind == ObjectKind.text)
          .text,
      'アイデア',
    );
    expect(selected('handwriting'), isTrue);
    await secondary(
      const Offset(500, 300),
      PointerDeviceKind.stylus,
      kStylusContact | kPrimaryStylusButton,
    );
    expect(selected('pen'), isTrue);
  });

  testWidgets('While recognising, the barrel button still switches tools', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recognizer = _PendingRecognizer();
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
          recognizer: recognizer,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tool-handwriting')));
    await tester.pump();
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    final write = await tester.startGesture(
      origin + const Offset(300, 200),
      kind: PointerDeviceKind.stylus,
    );
    await write.moveBy(const Offset(20, 30));
    await write.up();
    await tester.pump();
    expect(find.text('認識中…'), findsOneWidget);
    final barrel = await tester.startGesture(
      origin + const Offset(500, 300),
      kind: PointerDeviceKind.stylus,
      buttons: kStylusContact | kPrimaryStylusButton,
    );
    await barrel.up();
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.byKey(const ValueKey('tool-pen')))
          .isSelected,
      isTrue,
    );
    recognizer.done.complete(const ['アイデア']);
    await tester.pump();
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('Diagram tool converts writing after a pause at width $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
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
      await tester.tap(find.byKey(const ValueKey('tool-diagram')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('diagram-kind-flowchart')),
      );
      await tester.tap(find.byKey(const ValueKey('diagram-kind-flowchart')));
      await tester.pumpAndSettle();
      final origin = tester.getTopLeft(
        find.byKey(const ValueKey('canvas-input')),
      );
      Future<TestGesture> stroke(double y) async {
        final pen = await tester.startGesture(
          origin + Offset(150, y),
          kind: PointerDeviceKind.stylus,
        );
        await pen.moveBy(const Offset(40, 24));
        return pen;
      }

      await (await stroke(200)).up();
      // The pause does not run out while the pen is down.
      await tester.pump(const Duration(milliseconds: 600));
      final second = await stroke(204);
      await tester.pump(const Duration(seconds: 2));
      expect(latest, isNull);
      await second.up();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      List<BoardObject> shapes() => [
        for (final o in latest!.pages.single.objects)
          if (o.kind == ObjectKind.shape) o,
      ];
      expect(shapes().single.text, 'アイデア');
      await (await stroke(290)).up();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(shapes(), hasLength(3));
      expect(shapes().where((o) => o.role == DiagramRole.flow), hasLength(1));
      // One tap swaps in the other reading.
      await tester.tap(find.byKey(const ValueKey('diagram-alternative-0')));
      await tester.pumpAndSettle();
      expect(shapes().where((o) => o.text == 'アイディア'), hasLength(1));
      expect(tester.takeException(), isNull);
    });
  }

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
    await tester.pump();
    // Undoing a pending stroke recognises the remaining ink again.
    final extra = await tester.startGesture(
      origin + const Offset(540, 300),
      kind: PointerDeviceKind.mouse,
    );
    await extra.moveBy(const Offset(20, 30));
    await extra.up();
    await tester.pump();
    await tester.tap(find.byTooltip('元に戻す'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('(1画)'), findsOneWidget);
    // The best candidate is applied straight from the chip.
    expect(find.text('「アイデア」に変換'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('accept-handwriting')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    final rewritten = latest!.pages.single.objects.singleWhere(
      (o) => o.kind == ObjectKind.text,
    );
    expect(rewritten.text, 'アイデア');
    expect(rewritten.sourceIds, hasLength(1));
    expect(
      latest!.pages.single.objects.where(
        (o) => o.kind == ObjectKind.stroke && o.layerId != hidden.id,
      ),
      hasLength(2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Pen stroke suggests a clean shape without selecting it', (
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
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    final gesture = await tester.startGesture(
      origin + const Offset(300, 200),
      kind: PointerDeviceKind.mouse,
    );
    for (final step in const [
      Offset(20, 0),
      Offset(0, 12),
      Offset(-20, 0),
      Offset(0, -12),
    ]) {
      for (var i = 0; i < 10; i++) {
        await gesture.moveBy(step);
      }
    }
    await gesture.up();
    await tester.pump();
    expect(find.text('四角形に整形'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('accept-shape')));
    await tester.pumpAndSettle();
    final page = latest!.pages.single;
    final shape = page.objects.singleWhere((o) => o.kind == ObjectKind.shape);
    expect(shape.shape, ShapeKind.rectangle);
    expect(shape.sourceIds, hasLength(1));
    expect(
      page.objects.singleWhere((o) => o.kind == ObjectKind.stroke).layerId,
      BoardController.handwritingLayerId,
    );
    expect(find.byKey(const ValueKey('restore-handwriting')), findsNothing);
    expect(find.byKey(const ValueKey('accept-shape')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('A rectangle drawn in three strokes (口) is suggested', (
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
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    Future<void> draw(Offset start, List<Offset> steps) async {
      final gesture = await tester.startGesture(
        origin + start,
        kind: PointerDeviceKind.mouse,
      );
      for (final step in steps) {
        for (var i = 0; i < 10; i++) {
          await gesture.moveBy(step / 10);
        }
      }
      await gesture.up();
      await tester.pump();
    }

    await draw(const Offset(300, 196), const [Offset(1, 128)]);
    await draw(const Offset(296, 200), const [
      Offset(206, -2),
      Offset(-2, 124),
    ]);
    expect(find.text('四角形に整形'), findsNothing);
    await draw(const Offset(298, 320), const [Offset(214, 2)]);
    expect(find.text('四角形に整形'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('accept-shape')));
    await tester.pumpAndSettle();
    final shape = latest!.pages.single.objects.singleWhere(
      (o) => o.kind == ObjectKind.shape,
    );
    expect(shape.shape, ShapeKind.rectangle);
    expect(shape.sourceIds, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('The second candidate can be applied straight from the chip', (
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
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(
      find.byKey(const ValueKey('canvas-input')),
    );
    Future<void> draw(Offset start, List<Offset> steps) async {
      final gesture = await tester.startGesture(
        origin + start,
        kind: PointerDeviceKind.mouse,
      );
      for (final step in steps) {
        for (var i = 0; i < 10; i++) {
          await gesture.moveBy(step / 10);
        }
      }
      await gesture.up();
      await tester.pump();
    }

    // A diamond drawn as two facing 「く」.
    await draw(const Offset(400, 196), const [
      Offset(-100, 104),
      Offset(102, 100),
    ]);
    await draw(const Offset(400, 200), const [
      Offset(102, 100),
      Offset(-100, 102),
    ]);
    expect(find.text('ひし形に整形'), findsOneWidget);
    expect(find.text('平行四辺形に整形'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('accept-shape-alt')));
    await tester.pumpAndSettle();
    final shape = latest!.pages.single.objects.singleWhere(
      (o) => o.kind == ObjectKind.shape,
    );
    expect(shape.shape, ShapeKind.parallelogram);
    expect(shape.sourceIds, hasLength(2));
    expect(find.byKey(const ValueKey('accept-shape-alt')), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('Voice memo is recorded, transcribed and linked to the audio', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recorder = _FakeRecorder();
    final transcriber = _FakeTranscriber();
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
          voiceRecorder: recorder,
          transcriber: () async => transcriber,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tool-record')));
    await tester.pump();
    expect(recorder.started, isTrue);
    expect(find.byKey(const ValueKey('recording-time')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('recording-transcribe')));
    await tester.pumpAndSettle();
    // Nothing is sent before the user confirms.
    expect(transcriber.calls, 0);
    expect(find.textContaining('送信先: Fake AI'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('transcription-send')));
    await tester.pumpAndSettle();
    expect(transcriber.calls, 1);
    await tester.enterText(
      find.byKey(const ValueKey('transcript-text')),
      'edited memo',
    );
    await tester.tap(find.byKey(const ValueKey('transcription-apply')));
    await tester.pumpAndSettle();
    final objects = latest!.pages.single.objects;
    final audio = objects.singleWhere((o) => o.kind == ObjectKind.audio);
    expect(base64Decode(audio.data!), [1, 2, 3]);
    final text = objects.singleWhere((o) => o.kind == ObjectKind.text);
    expect(text.text, 'edited memo');
    expect(text.sourceIds, [audio.id]);
    expect(transcriber.closed, isTrue);
    expect(find.byKey(const ValueKey('recording-time')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Voice AI command is reviewed before anything is sent to AI', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recorder = _FakeRecorder();
    final transcriber = _FakeTranscriber();
    final secrets = MemorySecretStore()
      ..values['ai.gemini.apiKey'] = 'test-key';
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
          secrets: secrets,
          voiceRecorder: recorder,
          transcriber: () async => transcriber,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('ai-voice')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-voice')));
    await tester.pump();
    expect(recorder.started, isTrue);
    expect(find.byKey(const ValueKey('ai-banner-voice-stop')), findsOneWidget);
    // A memo can't start while the command is being recorded.
    await tester.tap(find.byKey(const ValueKey('tool-record')));
    await tester.pump();
    expect(find.byKey(const ValueKey('recording-time')), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('ai-voice-stop')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ai-voice-stop')));
    await tester.pumpAndSettle();
    expect(find.text('音声コマンド（認識内容の確認）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('transcription-send')));
    await tester.pumpAndSettle();
    expect(find.text('この内容でAIに依頼'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('transcription-apply')));
    await tester.pumpAndSettle();
    expect(transcriber.closed, isTrue);
    // The recognised command goes through the usual send confirmation.
    expect(find.text('依頼: memo text'), findsOneWidget);
    expect(find.textContaining('表示中の範囲へのAIコマンド'), findsOneWidget);
    await tester.tap(find.text('キャンセル'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('ai-prompt')))
          .controller!
          .text,
      'memo text',
    );
    expect(find.byKey(const ValueKey('ai-banner-voice-stop')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Back waits for a recording save already in progress', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recorder = _FakeRecorder()..stopped = Completer<Uint8List>();
    BoardDocument? latest;
    var hasMemoAtBack = false;
    await tester.pumpWidget(
      MaterialApp(
        home: CanvasPage(
          document: BoardDocument.empty(),
          onChanged: (doc) => latest = doc,
          onBack: () async => hasMemoAtBack =
              latest?.pages.single.objects.any(
                (o) => o.kind == ObjectKind.audio,
              ) ??
              false,
          onSave: () async => true,
          onError: (e) => fail('$e'),
          saveLabel: '保存済み',
          saveFailed: false,
          secrets: MemorySecretStore(),
          voiceRecorder: recorder,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tool-record')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('recording-save')));
    await tester.pump();
    await tester.tap(find.byTooltip('ボード一覧へ'));
    await tester.pump();
    expect(hasMemoAtBack, isFalse);
    recorder.stopped!.complete(Uint8List.fromList([7]));
    await tester.pumpAndSettle();
    expect(hasMemoAtBack, isTrue);
  });

  testWidgets('Denied microphone offers a text memo and records nothing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recorder = _FakeRecorder(permitted: false);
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
          voiceRecorder: recorder,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tool-record')));
    await tester.pumpAndSettle();
    expect(recorder.started, isFalse);
    await tester.tap(find.byKey(const ValueKey('text-memo-instead')));
    await tester.pumpAndSettle();
    expect(find.text('テキストを追加'), findsOneWidget);
  });
}

class _FakeRecorder implements VoiceRecorder {
  _FakeRecorder({this.permitted = true});
  final bool permitted;
  bool started = false;
  Completer<Uint8List>? stopped;
  @override
  Future<bool> hasPermission() async => permitted;
  @override
  Future<void> start() async => started = true;
  @override
  Future<Uint8List> stop() async =>
      stopped?.future ?? Uint8List.fromList([1, 2, 3]);
  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}

class _FakeTranscriber implements AudioTranscriber {
  int calls = 0;
  bool closed = false;
  @override
  String get displayName => 'Fake AI';
  @override
  Future<String> transcribe(
    Uint8List audio, {
    required String mimeType,
    required AICancellation cancellation,
  }) async {
    calls++;
    return 'memo text';
  }

  @override
  void close() => closed = true;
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

  @override
  Future<void> delete(String id) async => _documents.remove(id);
}

class _PendingRecognizer implements HandwritingRecognizer {
  final done = Completer<List<String>>();
  @override
  bool get isSupported => true;
  @override
  Future<List<String>> recognize(List<BoardObject> strokes) => done.future;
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
