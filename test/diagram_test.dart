import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/diagram.dart';
import 'package:ideaboard/diagram_session.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/handwriting.dart';
import 'package:ideaboard/shape_geometry.dart';

/// Answers with the queued labels in order.
class _Recognizer implements HandwritingRecognizer {
  final List<List<String>> answers = [];
  Completer<void>? gate;
  @override
  bool get isSupported => true;
  @override
  Future<List<String>> recognize(List<BoardObject> strokes) async {
    final answer = answers.removeAt(0);
    await gate?.future;
    return answer;
  }
}

class _Pen {
  _Pen(DiagramKind kind) {
    session = DiagramSession(
      board: board,
      recognizer: recognizer,
      scale: () => 1,
      color: () => 0xff27334d,
      onError: errors.add,
      askText: (_, _) async => typed,
    )..kind = kind;
    addTearDown(() {
      session.dispose();
      board.dispose();
    });
  }
  final board = BoardController(BoardDocument.empty());
  final recognizer = _Recognizer();
  final errors = <Object>[];
  late final DiagramSession session;
  String? typed;
  int _time = 0;

  void draw(List<Offset> points) {
    final dense = <InkPoint>[];
    _time += 300000;
    for (var i = 0; i < points.length; i++) {
      final from = points[math.max(0, i - 1)];
      final n = math.max(1, ((points[i] - from).distance / 5).ceil());
      for (var k = 1; k <= n; k++) {
        dense.add(
          InkPoint(
            Offset.lerp(from, points[i], k / n)!,
            timestamp: _time += 8000,
          ),
        );
      }
    }
    session.penDown();
    session.addStroke(
      strokeFromWorld(
        BoardObject(
          id: '',
          kind: ObjectKind.stroke,
          bounds: Rect.zero,
          layerId: board.activeLayerId!,
        ),
        dense,
        newId(),
      ),
    );
  }

  void tap(Offset at) => draw([at]);

  /// Two crossing letter-like strokes filling [area].
  void scrawl(Rect area) {
    draw([area.topLeft, area.bottomCenter, area.topRight]);
    draw([area.centerLeft, area.centerRight]);
  }

  Future<void> write(
    String text,
    Rect area, {
    List<String> other = const [],
  }) async {
    recognizer.answers.add([text, ...other]);
    scrawl(area);
    session.commitNow();
    await settle();
  }

  Future<void> settle() => session.settle();

  BoardObject named(String text) =>
      board.page.objects.singleWhere((o) => o.text == text);
  DiagramModel get model =>
      DiagramModel(board.page.objects.where(board.isEditable));
  Set<(String, String)> get links => {
    for (final e in [...model.edges, ...model.messages])
      (board.index[e.startId!]!.text, board.index[e.endId!]!.text),
  };
}

Rect at(double x, double y, [double w = 90, double h = 32]) =>
    Rect.fromLTWH(x, y, w, h);

void main() {
  test('Mind map: position decides between branch and sibling', () async {
    final pen = _Pen(DiagramKind.mindMap);
    await pen.write('旅行', at(0, 0));
    await pen.write('食事', at(170, 0));
    await pen.write('宿', at(170, 52));
    // Beside the last item: one level deeper, without choosing anything.
    await pen.write('温泉', at(300, 50));
    await pen.write('準備', at(-190, 0));
    expect(pen.links, {('旅行', '食事'), ('旅行', '宿'), ('宿', '温泉'), ('旅行', '準備')});
    expect(pen.named('食事').bounds.left, pen.named('宿').bounds.left);
    expect(pen.named('温泉').color, pen.named('宿').color);
    expect(pen.errors, isEmpty);
    // One element, its branch and its ink are one undo step.
    pen.board.undo();
    expect(pen.board.page.objects.any((o) => o.text == '準備'), isFalse);
    expect(pen.links, hasLength(3));
  });

  test(
    'Mind map: being level with a node beats the last one written',
    () async {
      final pen = _Pen(DiagramKind.mindMap);
      await pen.write('旅行計画', at(0, 0));
      await pen.write('食事', at(190, -60));
      await pen.write('宿', at(190, 0));
      await pen.write('交通手段', at(190, 60));
      await pen.write('温泉', at(300, 0));
      // A visible slot keeps its promise, so look without any slots.
      pen.tap(const Offset(600, -200));
      expect(pen.session.slots, isEmpty);
      await pen.write('電車', at(330, 50));
      expect(pen.links, containsAll([('宿', '温泉'), ('交通手段', '電車')]));
    },
  );

  test('Mind map: every suggested slot leads to what it says', () async {
    final pen = _Pen(DiagramKind.mindMap);
    await pen.write('A', at(0, 0));
    await pen.write('B', pen.session.slots.first.rect.deflate(10));
    final sibling = pen.session.slots.singleWhere((s) => s.label == '並列');
    await pen.write('C', sibling.rect.deflate(10));
    final branch = pen.session.slots.singleWhere((s) => s.label == '枝');
    await pen.write('D', branch.rect.deflate(10));
    expect(pen.links, {('A', 'B'), ('A', 'C'), ('C', 'D')});
    final boxes = pen.model.nodes.values.map((n) => n.bounds).toList();
    for (var i = 0; i < boxes.length; i++) {
      for (var j = i + 1; j < boxes.length; j++) {
        expect(boxes[i].overlaps(boxes[j]), isFalse);
      }
    }
  });

  test(
    'Mind map: a line reparents, a tap picks the parent, a scribble deletes',
    () async {
      final pen = _Pen(DiagramKind.mindMap);
      await pen.write('A', at(0, 0));
      await pen.write('B', at(150, -60));
      await pen.write('C', at(150, 60));
      pen.draw([pen.named('B').bounds.center, pen.named('C').bounds.center]);
      expect(pen.links, {('A', 'B'), ('B', 'C')});
      // Far away from B, but B was tapped first.
      pen.tap(pen.named('B').bounds.center);
      await pen.write('D', at(600, 300));
      expect(pen.links, contains(('B', 'D')));
      final b = pen.named('B').bounds;
      pen.draw([
        for (var i = 0; i < 8; i++)
          Offset(i.isEven ? b.left : b.right, b.top + b.height * i / 7),
      ]);
      expect(pen.model.nodes.values.map((n) => n.text), ['A']);
      expect(pen.model.edges, isEmpty);
      expect(pen.errors, isEmpty);
    },
  );

  test('Flowchart: wording gives the shape, place gives Yes / No', () async {
    final pen = _Pen(DiagramKind.flowchart);
    await pen.write('開始', at(0, 0));
    await pen.write('在庫あり？', at(-10, 80, 120));
    await pen.write('出荷', at(0, 240));
    final stock = pen.named('在庫あり？');
    pen.tap(stock.bounds.center);
    await pen.write(
      '発注',
      at(stock.bounds.right + 60, stock.bounds.center.dy - 16),
    );
    expect(pen.named('開始').shape, ShapeKind.terminator);
    expect(stock.shape, ShapeKind.diamond);
    expect(pen.links, {('開始', '在庫あり？'), ('在庫あり？', '出荷'), ('在庫あり？', '発注')});
    String label(String to) =>
        pen.model.edges.singleWhere((e) => e.endId == pen.named(to).id).text;
    expect(label('出荷'), 'Yes');
    expect(label('発注'), 'No');
    // A loop drawn back up is routed around the shapes.
    pen.draw([
      pen.named('発注').bounds.topCenter + const Offset(0, 4),
      Offset(pen.named('発注').bounds.center.dx, 20),
      pen.named('開始').bounds.centerRight - const Offset(4, 0),
    ]);
    expect(pen.links, contains(('発注', '開始')));
    final loop = pen.model.edges.singleWhere(
      (e) => e.endId == pen.named('開始').id,
    );
    final route = linePolyline(loop);
    expect(route, hasLength(3));
    expect(route[1].dy, closeTo(pen.named('開始').bounds.center.dy, 0.1));
  });

  test('Flowchart: writing on a line inserts a step and makes room', () async {
    final pen = _Pen(DiagramKind.flowchart);
    await pen.write('受付', at(0, 0));
    await pen.write('発送', at(0, 80));
    final before = pen.named('発送').bounds.top;
    final a = pen.named('受付').bounds;
    await pen.write('検品', at(a.center.dx - 45, a.bottom + 6, 90, 24));
    expect(pen.links, {('受付', '検品'), ('検品', '発送')});
    expect(pen.named('発送').bounds.top, greaterThan(before));
    expect(pen.named('検品').bounds.overlaps(pen.named('発送').bounds), isFalse);
    // Scribbling it out closes the gap in the chain.
    pen.tap(pen.named('検品').bounds.center);
    pen.session.deleteFocus();
    expect(pen.links, {('受付', '発送')});
  });

  test(
    'Flowchart: outlines make empty steps and reshape written ones',
    () async {
      final pen = _Pen(DiagramKind.flowchart);
      await pen.write('確認', at(0, 0));
      final c = pen.named('確認').bounds.center;
      pen.draw([
        c - const Offset(0, 60),
        c + const Offset(100, 0),
        c + const Offset(0, 60),
        c - const Offset(100, 0),
        c - const Offset(0, 60),
      ]);
      expect(pen.named('確認').shape, ShapeKind.diamond);
      const box = Rect.fromLTWH(-30, 170, 160, 70);
      pen.draw([
        box.topLeft,
        box.topRight,
        box.bottomRight,
        box.bottomLeft,
        box.topLeft,
      ]);
      final empty = pen.session.focused!;
      expect(empty.shape, ShapeKind.rectangle);
      expect(empty.text, '');
      await pen.write('完了処理', at(0, 190));
      expect(pen.board.index[empty.id]!.text, '完了処理');
      expect(pen.links, {('確認', '完了処理')});
    },
  );

  test('Sequence: lines and plain writing both make messages', () async {
    final pen = _Pen(DiagramKind.sequence);
    await pen.write('利用者', at(0, 0));
    await pen.write('アプリ', at(200, 0));
    await pen.write('サーバ', at(400, 0));
    expect(pen.model.participants.map((p) => p.text), ['利用者', 'アプリ', 'サーバ']);
    double x(int i) => pen.model.participants[i].bounds.center.dx;
    // Line first, label second.
    pen.draw([Offset(x(0) + 6, 110), Offset(x(1) - 10, 114)]);
    await pen.write('ログイン', at(x(0) + 40, 76, 80, 24));
    // Label first, line under it.
    pen.recognizer.answers.add(['認証']);
    pen.scrawl(at(x(1) + 40, 150, 80, 24));
    pen.draw([Offset(x(1) + 4, 186), Offset(x(2) - 6, 184)]);
    pen.session.commitNow();
    await pen.settle();
    // Label only: answers the open call.
    await pen.write('トークン', at(x(1) + 40, 220, 80, 24));
    await pen.write('完了', at(x(0) + 40, 280, 80, 24));
    final m = pen.model.messages;
    expect(m.map((o) => o.text), ['ログイン', '認証', 'トークン', '完了']);
    expect(m.map(isReturnMessage), [false, false, true, true]);
    expect(pen.links, {
      ('利用者', 'アプリ'),
      ('アプリ', 'サーバ'),
      ('サーバ', 'アプリ'),
      ('アプリ', '利用者'),
    });
    expect(pen.errors, isEmpty);
  });

  test(
    'Sequence: rows make room; frames, self calls and arrowheads work',
    () async {
      final pen = _Pen(DiagramKind.sequence);
      await pen.write('A', at(0, 0));
      await pen.write('B', at(200, 0));
      double x(int i) => pen.model.participants[i].bounds.center.dx;
      void arrow(double y) => pen.draw([Offset(x(0), y), Offset(x(1), y)]);
      arrow(120);
      pen.session.setFocusText('first');
      arrow(180);
      pen.session.setFocusText('last');
      final last = pen.session.focused!.id;
      arrow(170);
      pen.session.setFocusText('between');
      expect(pen.model.messages.map((m) => m.text), [
        'first',
        'between',
        'last',
      ]);
      final rows = pen.model.messages.map(messageRow).toList();
      expect(rows[2] - rows[1], greaterThan(30));
      // An arrowhead at the start turns the arrow round.
      arrow(400);
      final turned = pen.session.focused!.id;
      pen.draw([
        Offset(x(0) + 14, 392),
        Offset(x(0), 400),
        Offset(x(0) + 14, 408),
      ]);
      expect(pen.board.index[turned]!.startId, pen.model.participants[1].id);
      expect(pen.model.messages, hasLength(4));
      // A loop at a lifeline is a message to itself.
      pen.draw([
        Offset(x(1), 470),
        Offset(x(1) + 50, 472),
        Offset(x(1) + 50, 495),
        Offset(x(1), 498),
      ]);
      expect(pen.session.focused!.startId, pen.session.focused!.endId);
      // A frame around two rows, then its condition.
      final frame = Rect.fromLTRB(
        x(0) - 40,
        rows[1] - 26,
        x(1) + 40,
        rows[2] + 14,
      );
      pen.draw([
        frame.topLeft,
        frame.topRight,
        frame.bottomRight,
        frame.bottomLeft,
        frame.topLeft,
      ]);
      expect(pen.model.fragments, hasLength(1));
      await pen.write('3回まで', at(x(0) + 20, frame.top + 8, 80, 20));
      final fragment = pen.model.fragments.single;
      expect(fragment.text, 'loop [3回まで]');
      expect(
        fragment.bounds.contains(pen.board.index[last]!.bounds.center),
        isTrue,
      );
      expect(
        messageRow(pen.model.messages.first),
        lessThan(fragment.bounds.top),
      );
      // Moving a header takes its lifeline and messages along.
      pen.board.select({pen.model.participants[1].id});
      pen.board.moveSelection(const Offset(80, 0));
      expect(pen.board.index[last]!.bounds.right, closeTo(x(1), 0.1));
      expect(
        pen.model.lifelines.map((l) => l.bounds.center.dx),
        contains(closeTo(x(1), 0.1)),
      );
      // Dragging a message only changes its row.
      pen.board.select({last});
      pen.board.moveSelection(const Offset(30, 20));
      expect(pen.board.index[last]!.bounds.right, closeTo(x(1), 0.1));
      expect(pen.board.index[last]!.endId, isNotNull);
      // Deleting a participant leaves no loose lines.
      pen.board.select({pen.model.participants[1].id});
      pen.board.deleteSelection();
      expect(pen.model.messages, isEmpty);
      expect(pen.model.lifelines, hasLength(1));
      expect(
        BoardDocument.decode(pen.board.document.encode()).encode(),
        pen.board.document.encode(),
      );
    },
  );

  test('Drawing on while a label is recognised does not misplace it', () async {
    final pen = _Pen(DiagramKind.sequence);
    await pen.write('A', at(0, 0));
    await pen.write('B', at(200, 0));
    double x(int i) => pen.model.participants[i].bounds.center.dx;
    pen.draw([Offset(x(0), 120), Offset(x(1), 120)]);
    final first = pen.session.focused!.id;
    pen.recognizer
      ..gate = Completer()
      ..answers.add(['one']);
    pen.scrawl(at(x(0) + 40, 84, 80, 24));
    pen.session.commitNow();
    pen.draw([Offset(x(0), 200), Offset(x(1), 200)]);
    final second = pen.session.focused!.id;
    pen.recognizer.gate!.complete();
    await pen.settle();
    expect(pen.board.index[first]!.text, 'one');
    expect(pen.board.index[second]!.text, '');
    expect(pen.session.focused!.id, second);
  });

  test(
    'Writing is never lost: page switch, failed or slow recognition',
    () async {
      final pen = _Pen(DiagramKind.mindMap);
      final first = pen.board.page.id;
      pen.scrawl(at(0, 0));
      pen.board.addPage();
      final old = pen.board.document.pages.firstWhere((p) => p.id == first);
      expect(old.objects.map((o) => o.kind), [
        ObjectKind.stroke,
        ObjectKind.stroke,
      ]);
      expect(pen.board.page.objects, isEmpty);
      pen.recognizer.answers.add([]);
      pen.scrawl(at(0, 0));
      await pen.settle();
      expect(pen.board.page.objects, hasLength(2));
      pen.recognizer
        ..gate = Completer()
        ..answers.add(['late']);
      pen.scrawl(at(300, 0));
      await pen.session.settle(limit: const Duration(milliseconds: 10));
      pen.recognizer.gate!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        pen.board.page.objects.where((o) => o.kind == ObjectKind.stroke),
        hasLength(4),
      );
      expect(pen.board.page.objects.any((o) => o.text == 'late'), isFalse);
    },
  );

  test('Alternatives replace the label; ink is kept and restorable', () async {
    final pen = _Pen(DiagramKind.mindMap);
    await pen.write('大', at(0, 0), other: ['犬', '太']);
    expect(pen.session.alternatives, ['犬', '太']);
    pen.session.setFocusText('犬');
    expect(pen.model.nodes.values.single.text, '犬');
    expect(pen.session.alternatives, ['大', '太']);
    pen.board.restoreHandwriting(pen.model.nodes.keys.single);
    expect(pen.board.page.objects.map((o) => o.kind), [
      ObjectKind.stroke,
      ObjectKind.stroke,
    ]);
  });

  test('Tidying aligns trees and flows without overlaps', () async {
    final map = _Pen(DiagramKind.mindMap);
    await map.write('root', at(0, 0));
    for (final (i, y) in [-90.0, 7.0, 88.0].indexed) {
      map.tap(map.named('root').bounds.center);
      await map.write('n$i', at(170 + i * 30, y));
    }
    map.session.tidy();
    final n = [for (var i = 0; i < 3; i++) map.named('n$i').bounds];
    expect(n.map((r) => r.left).toSet(), hasLength(1));
    expect(n[1].top - n[0].bottom, closeTo(n[2].top - n[1].bottom, 0.1));
    expect(n[1].center.dy, closeTo(map.named('root').bounds.center.dy, 0.1));

    final flow = _Pen(DiagramKind.flowchart);
    await flow.write('a', at(0, 0));
    await flow.write('b？', at(20, 90));
    await flow.write('c', at(40, 240));
    flow.draw([flow.named('c').bounds.center, flow.named('a').bounds.center]);
    flow.session.tidy();
    final centers = ['a', 'b？', 'c'].map((t) => flow.named(t).bounds.center);
    expect(centers.map((c) => c.dx.round()).toSet(), hasLength(1));
    expect(flow.links, hasLength(3));
    expect(flow.errors, isEmpty);
  });

  void frame(_Pen pen, Rect r) =>
      pen.draw([r.topLeft, r.topRight, r.bottomRight, r.bottomLeft, r.topLeft]);
  void line(_Pen pen, String from, String to) =>
      pen.draw([pen.named(from).bounds.center, pen.named(to).bounds.center]);

  test('Architecture: only lines connect; names give the shapes', () async {
    final pen = _Pen(DiagramKind.architecture);
    await pen.write('利用者', at(0, 0));
    await pen.write('Webアプリ', at(200, 8));
    await pen.write('注文DB', at(420, 0));
    await pen.write('通知キュー', at(200, 160));
    await pen.write('外部決済', at(420, 160));
    expect(pen.links, isEmpty);
    expect(
      ['利用者', 'Webアプリ', '注文DB', '通知キュー', '外部決済'].map((t) => pen.named(t).shape),
      [
        ShapeKind.person,
        ShapeKind.rectangle,
        ShapeKind.cylinder,
        ShapeKind.queue,
        ShapeKind.cloud,
      ],
    );
    expect(
      pen.named('Webアプリ').bounds.center.dy,
      closeTo(pen.named('利用者').bounds.center.dy, 0.1),
    );
    line(pen, '利用者', 'Webアプリ');
    final link = pen.session.focused!;
    await pen.write('HTTPS', pen.session.slots.single.rect.deflate(6));
    expect(pen.board.index[link.id]!.text, 'HTTPS');
    // A line into the open connects what is written at its end, even upwards.
    final web = pen.named('Webアプリ').bounds;
    pen.draw([web.topCenter + const Offset(0, 4), Offset(web.center.dx, -120)]);
    await pen.write('認証', at(web.center.dx - 45, -170));
    expect(pen.links, {('利用者', 'Webアプリ'), ('Webアプリ', '認証')});
    expect(pen.named('認証').bounds.bottom, lessThan(web.top));
    // So does tapping first.
    pen.tap(pen.named('Webアプリ').bounds.center);
    await pen.write('ログ', at(640, 300));
    expect(pen.links, contains(('Webアプリ', 'ログ')));
    expect(pen.errors, isEmpty);
  });

  test('Architecture: heads at both ends make one two-way link', () async {
    final pen = _Pen(DiagramKind.architecture);
    await pen.write('A', at(0, 0));
    await pen.write('B', at(300, 0));
    final a = pen.named('A').bounds.centerRight - const Offset(3, 0);
    final b = pen.named('B').bounds.centerLeft + const Offset(3, 0);
    pen.draw([a, b]);
    final id = pen.session.focused!.id;
    pen.draw([b - const Offset(14, 9), b, b - const Offset(14, -9)]);
    pen.draw([a + const Offset(14, -9), a, a + const Offset(14, 9)]);
    expect(pen.board.index[id]!.startHead, ArrowHead.triangle);
    expect(pen.board.index[id]!.endHead, ArrowHead.triangle);
    // The way back is already there.
    line(pen, 'B', 'A');
    expect(pen.model.edges.single.id, id);
  });

  test(
    'Collaboration: messages both ways stay apart and are numbered',
    () async {
      final pen = _Pen(DiagramKind.architecture);
      await pen.write('画面', at(0, 0));
      await pen.write('注文', at(320, 0));
      await pen.write('在庫', at(320, 260));
      void number() =>
          pen.session.commands.singleWhere((c) => c.label == '番号').run();
      Future<void> message(String from, String to, String text) async {
        line(pen, from, to);
        await pen.write(text, pen.session.slots.single.rect.deflate(6));
      }

      await message('画面', '注文', '注文する');
      number();
      await message('注文', '在庫', '引き当て');
      await message('在庫', '注文', '結果');
      await message('注文', '画面', '完了');
      List<String> texts() => [for (final e in pen.model.edges) e.text]..sort();
      expect(texts(), ['1: 注文する', '2: 引き当て', '3: 結果', '4: 完了']);
      // Pairs bow apart wherever their ends are.
      for (final place in [
        const Offset(320, 260),
        const Offset(320, -200),
        const Offset(80, 200),
        const Offset(620, 8),
      ]) {
        pen.board.select({pen.named('在庫').id});
        pen.board.moveSelection(place - pen.named('在庫').bounds.topLeft);
        final pair = [pen.named('2: 引き当て'), pen.named('3: 結果')];
        final labels = pair.map((e) => DiagramModel.labelRect(e)!).toList();
        expect(labels[0].overlaps(labels[1]), isFalse);
        for (final e in pair) {
          for (final l in labels) {
            expect(objectTouchesRect(e, l), isFalse);
          }
        }
      }
      // Another message on the same line; the first reading was wrong.
      line(pen, '画面', '注文');
      expect(pen.model.edges, hasLength(4));
      final first = pen.named('1: 注文する');
      final mid = linePolyline(first)[16];
      await pen.write(
        '取り消す',
        Rect.fromCenter(center: mid, width: 50, height: 14),
        other: ['取り戻す'],
      );
      expect(pen.board.index[first.id]!.text, '1: 注文する\n5: 取り消す');
      pen.session.chooseReading(pen.session.alternatives.single);
      expect(pen.board.index[first.id]!.text, '1: 注文する\n5: 取り戻す');
      pen.session.commands.singleWhere((c) => c.label == '順番を前へ').run();
      expect(pen.board.index[first.id]!.text, '1: 注文する\n4: 取り戻す');
      expect(texts(), contains('5: 完了'));
      // Removing a message closes the gap and straightens its partner.
      pen.tap(DiagramModel.labelRect(pen.named('2: 引き当て'))!.center);
      pen.session.deleteFocus();
      expect(texts(), ['1: 注文する\n3: 取り戻す', '2: 結果', '4: 完了']);
      expect(pen.named('2: 結果').shape, ShapeKind.line);
      expect(pen.errors, isEmpty);
    },
  );

  test('Architecture: a rectangle around components is an area', () async {
    final pen = _Pen(DiagramKind.architecture);
    await pen.write('API', at(0, 0));
    await pen.write('注文DB', at(0, 130));
    await pen.write('利用者', at(-300, 0));
    line(pen, 'API', '注文DB');
    final r = pen
        .named('API')
        .bounds
        .expandToInclude(pen.named('注文DB').bounds)
        .inflate(16);
    frame(pen, r);
    await pen.write('クラウド環境', at(r.left + 4, r.top - 34, 90, 24));
    BoardObject area() => pen.named('クラウド環境');
    expect(area().role, DiagramRole.boundary);
    // It grows with what is written at its edge.
    await pen.write('通知サービス', at(r.right - 60, 60, 50, 24));
    Rect inner(String t) => pen.named(t).bounds;
    for (final t in ['API', '注文DB', '通知サービス']) {
      expect(area().bounds.expandToInclude(inner(t)), area().bounds);
    }
    expect(area().bounds.contains(inner('利用者').center), isFalse);
    // A line to its border connects to the area itself.
    pen.draw([
      inner('利用者').center,
      Offset(area().bounds.left + 2, area().bounds.center.dy),
    ]);
    final link = pen.session.focused!;
    expect(link.endId, area().id);
    // The area moves as a whole; undo restores it in one step.
    final gap = inner('API').topLeft - area().bounds.topLeft;
    final tip = lineControlPoints(link).last;
    pen.board.select({area().id});
    pen.board.moveSelection(const Offset(0, 200));
    final moved = inner('API').topLeft - area().bounds.topLeft;
    expect((moved - gap).distance, lessThan(0.01));
    expect(lineControlPoints(pen.board.index[link.id]!).last, isNot(tip));
    expect(pen.links, contains(('API', '注文DB')));
    pen.board.undo();
    expect(lineControlPoints(pen.board.index[link.id]!).last, tip);
    // A second one around it nests.
    frame(pen, area().bounds.inflate(40));
    await pen.write(
      '本番',
      at(area().bounds.left - 36, area().bounds.top - 80, 60, 24),
    );
    expect(pen.named('本番').role, DiagramRole.boundary);
    expect(
      pen.model.contentsOf(pen.named('本番').bounds).map((o) => o.text),
      contains('クラウド環境'),
    );
    // Deleting the area keeps its contents.
    pen.tap(area().bounds.bottomCenter);
    pen.session.deleteFocus();
    expect(pen.model.boundaries.map((b) => b.text), ['本番']);
    expect(pen.links, contains(('API', '注文DB')));
    expect(pen.board.index[link.id], isNull);
    expect(pen.errors, isEmpty);
    expect(
      BoardDocument.decode(pen.board.document.encode()).encode(),
      pen.board.document.encode(),
    );
  });

  test('Architecture: tidying makes room for labels and keeps areas', () async {
    final pen = _Pen(DiagramKind.architecture);
    await pen.write('利用者', at(-180, 10));
    await pen.write('Web', at(0, 0));
    await pen.write('API', at(130, 30));
    await pen.write('注文DB', at(150, 120));
    line(pen, 'Web', 'API');
    pen.session.setFocusText('REST / JSON over HTTPS');
    line(pen, 'API', '注文DB');
    pen.session.setFocusText('SQL');
    frame(
      pen,
      pen
          .named('Web')
          .bounds
          .expandToInclude(pen.named('API').bounds)
          .expandToInclude(pen.named('注文DB').bounds)
          .inflate(12),
    );
    pen.session.setFocusText('社内');
    pen.session.tidy();
    final web = pen.named('Web').bounds, api = pen.named('API').bounds;
    final db = pen.named('注文DB').bounds;
    expect(web.center.dy, closeTo(api.center.dy, 0.1));
    expect(db.center.dx, closeTo(api.center.dx, 0.1));
    final label = DiagramModel.labelRect(pen.named('REST / JSON over HTTPS'))!;
    expect(label.overlaps(web), isFalse);
    expect(label.overlaps(api), isFalse);
    final area = pen.named('社内').bounds;
    expect(pen.model.contentsOf(area).map((o) => o.text).toSet(), {
      'Web',
      'API',
      '注文DB',
    });
    expect(area.overlaps(pen.named('利用者').bounds), isFalse);
    // Tidying twice changes nothing.
    final once = pen.board.page.objects.map((o) => o.bounds).toList();
    pen.session.tidy();
    expect(pen.board.page.objects.map((o) => o.bounds).toList(), once);
  });
}
