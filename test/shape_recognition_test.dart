import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/shape_geometry.dart';
import 'package:ideaboard/shape_recognition.dart';

final _random = math.Random(7);

BoardObject _stroke(List<Offset> world, {double jitter = 1.5}) =>
    strokeFromWorld(
      BoardObject(
        id: '',
        kind: ObjectKind.stroke,
        bounds: Rect.zero,
        color: 0xff112233,
        width: 4,
      ),
      [
        for (final p in world)
          InkPoint(
            p +
                Offset(
                  (_random.nextDouble() - 0.5) * jitter,
                  (_random.nextDouble() - 0.5) * jitter,
                ),
          ),
      ],
      newId(),
    );

List<Offset> _polyline(List<Offset> corners, {int steps = 20}) => [
  for (var i = 0; i < corners.length - 1; i++)
    for (var s = 0; s < steps; s++)
      Offset.lerp(corners[i], corners[i + 1], s / steps)!,
  corners.last,
];

List<Offset> _ellipse(Rect box, {double sweep = 2 * math.pi}) => [
  for (var i = 0; i <= 60; i++)
    Offset(
      box.center.dx + box.width / 2 * math.cos(sweep * i / 60),
      box.center.dy + box.height / 2 * math.sin(sweep * i / 60),
    ),
];

void main() {
  test('straight stroke becomes a line', () {
    final result = recognizeShape([
      _stroke(_polyline([const Offset(0, 0), const Offset(200, 40)])),
    ]);
    expect(result.confident, isTrue);
    final line = result.best!.object;
    expect(line.shape, ShapeKind.line);
    expect(line.endHead, ArrowHead.none);
    expect(line.color, 0xff112233);
    final ends = lineControlPoints(line);
    expect((ends.first - const Offset(0, 0)).distance, lessThan(4));
    expect((ends.last - const Offset(200, 40)).distance, lessThan(4));
  });

  test('shaft with a head becomes an arrow pointing at the head', () {
    final shaft = _stroke(
      _polyline([const Offset(200, 0), const Offset(0, 0)]),
    );
    final head = _stroke(
      _polyline([
        const Offset(25, -20),
        const Offset(0, 0),
        const Offset(25, 20),
      ]),
    );
    final result = recognizeShape([shaft, head]);
    final arrow = result.best!.object;
    expect(result.best!.label, '矢印');
    expect(arrow.endHead, ArrowHead.triangle);
    expect(arrow.startHead, ArrowHead.none);
    final ends = lineControlPoints(arrow);
    expect(ends.last.dx, lessThan(ends.first.dx));
  });

  test('arrow end glues to a shape it touches', () {
    final box = BoardObject(
      id: 'box',
      kind: ObjectKind.shape,
      bounds: const Rect.fromLTWH(300, -50, 100, 100),
    );
    final result = recognizeShape(
      [
        _stroke(_polyline([const Offset(0, 0), const Offset(305, 0)])),
      ],
      attachAt: (p) => box.bounds.inflate(8).contains(p) ? box : null,
      lookup: (id) => id == box.id ? box : null,
    );
    final line = result.best!.object;
    expect(line.endId, 'box');
    expect(line.startId, isNull);
    expect((lineControlPoints(line).last.dx - 300).abs(), lessThan(1));
  });

  test('closed loops become an ellipse, circle, rectangle or triangle', () {
    ShapeRecognition run(List<Offset> points) =>
        recognizeShape([_stroke(points, jitter: 3)]);

    final ellipse = run(_ellipse(const Rect.fromLTWH(0, 0, 240, 120)));
    expect(ellipse.confident, isTrue);
    expect(ellipse.best!.object.shape, ShapeKind.ellipse);
    expect(ellipse.best!.label, '楕円');

    final circle = run(_ellipse(const Rect.fromLTWH(0, 0, 150, 140)));
    expect(circle.best!.label, '円');
    final bounds = circle.best!.object.bounds;
    expect(bounds.width, closeTo(bounds.height, 1e-6));

    final rect = run(
      _polyline(const [
        Offset(0, 0),
        Offset(220, 0),
        Offset(220, 120),
        Offset(0, 120),
        Offset(0, 0),
      ]),
    );
    expect(rect.confident, isTrue);
    expect(rect.best!.object.shape, ShapeKind.rectangle);

    final triangle = run(
      _polyline(const [
        Offset(100, 0),
        Offset(200, 160),
        Offset(0, 160),
        Offset(100, 0),
      ]),
    );
    expect(triangle.best!.object.shape, ShapeKind.triangle);

    final diamond = run(
      _polyline(const [
        Offset(100, 0),
        Offset(200, 80),
        Offset(100, 160),
        Offset(0, 80),
        Offset(100, 0),
      ]),
    );
    expect(diamond.best!.object.shape, ShapeKind.diamond);
  });

  test('an ellipse always offers the circle as second candidate', () {
    final result = recognizeShape([
      _stroke(_ellipse(const Rect.fromLTWH(0, 0, 240, 150)), jitter: 3),
    ]);
    expect(result.confident, isTrue);
    expect(result.candidates.map((c) => c.label).take(2), ['楕円', '円']);
    final circle = result.candidates[1].object.bounds;
    expect(circle.width, closeTo(circle.height, 1e-6));
  });

  test('sloppy rectangles with overshooting corners are recognised', () {
    // Slightly slanted sides whose ends run past the corners.
    final single = recognizeShape([
      _stroke(
        _polyline(const [
          Offset(-6, 4),
          Offset(214, -6),
          Offset(204, 126),
          Offset(-4, 118),
          Offset(4, -14),
        ]),
        jitter: 4,
      ),
    ]);
    expect(single.confident, isTrue);
    expect(single.best!.object.shape, ShapeKind.rectangle);

    // 「口」の書き順: left side, top + right side, bottom.
    final kou = recognizeShape([
      _stroke(_polyline(const [Offset(0, -8), Offset(3, 132)]), jitter: 4),
      _stroke(
        _polyline(const [Offset(-4, 2), Offset(206, -3), Offset(200, 128)]),
        jitter: 4,
      ),
      _stroke(_polyline(const [Offset(-2, 121), Offset(214, 124)]), jitter: 4),
    ]);
    expect(kou.confident, isTrue);
    expect(kou.best!.object.shape, ShapeKind.rectangle);
    final box = kou.best!.object.bounds;
    expect(box.left, closeTo(0, 8));
    expect(box.right, closeTo(203, 8));
    expect(box.bottom, closeTo(123, 8));

    // Until the bottom is drawn it is not a confident rectangle yet.
    final open = recognizeShape([
      _stroke(_polyline(const [Offset(0, -8), Offset(3, 132)]), jitter: 4),
      _stroke(
        _polyline(const [Offset(-4, 2), Offset(206, -3), Offset(200, 128)]),
        jitter: 4,
      ),
    ]);
    expect(open.confident, isFalse);
  });

  test('「口」 makes a parallelogram from 25° of slant; 「く」×2 a diamond', () {
    ShapeRecognition kouOf(List<Offset> c) => recognizeShape([
      _stroke(_polyline([c[0], c[3]]), jitter: 3),
      _stroke(_polyline([c[0], c[1], c[2]]), jitter: 3),
      _stroke(_polyline([c[3], c[2]]), jitter: 3),
    ]);
    // Top-left, top-right, bottom-right, bottom-left with the left side
    // tilted [degrees] from vertical.
    List<Offset> slanted(double degrees) {
      final o = 140 * math.tan(degrees * math.pi / 180);
      return [
        Offset(o, 0),
        Offset(220 + o, 0),
        const Offset(220, 140),
        const Offset(0, 140),
      ];
    }

    final slight = kouOf(slanted(15));
    expect(slight.confident, isTrue);
    expect(slight.best!.object.shape, ShapeKind.rectangle);
    expect(slight.candidates[1].object.shape, ShapeKind.parallelogram);

    final steep = kouOf(slanted(35));
    expect(steep.confident, isTrue);
    expect(steep.best!.label, '平行四辺形');
    expect(steep.candidates[1].object.shape, ShapeKind.rectangle);
    final corners = freeVertices(steep.best!.object)!;
    expect(corners.map((c) => c.dy.round()).toSet(), hasLength(2));
    expect(
      corners.map((c) => (c - const Offset(98, 0)).distance).reduce(math.min),
      lessThan(10),
    );

    // A diamond drawn in 「口」 order is a (rhombic) parallelogram too.
    const top = Offset(100, 0), right = Offset(200, 80);
    const bottom = Offset(100, 160), left = Offset(0, 80);
    final rhombus = kouOf(const [top, right, bottom, left]);
    expect(rhombus.best!.object.shape, ShapeKind.parallelogram);
    expect(rhombus.candidates[1].object.shape, ShapeKind.diamond);

    // Two facing 「く」: top→left→bottom, top→right→bottom.
    final ku = recognizeShape([
      _stroke(_polyline(const [top, left, bottom]), jitter: 4),
      _stroke(_polyline(const [top, right, bottom]), jitter: 4),
    ]);
    expect(ku.confident, isTrue);
    expect(ku.best!.object.shape, ShapeKind.diamond);
    expect(ku.candidates[1].object.shape, ShapeKind.parallelogram);

    // 「く」 turned 90°: ∧ on top, ∨ below (either direction / order).
    for (final strokes in [
      [
        [left, top, right],
        [left, bottom, right],
      ],
      [
        [right, bottom, left],
        [left, top, right],
      ],
    ]) {
      final turned = recognizeShape([
        for (final s in strokes) _stroke(_polyline(s), jitter: 4),
      ]);
      expect(turned.confident, isTrue);
      expect(turned.best!.object.shape, ShapeKind.diamond);
      expect(turned.candidates[1].object.shape, ShapeKind.parallelogram);
    }
  });

  test('a triangle offers the nearer of isosceles and right triangle', () {
    ShapeRecognition run(List<Offset> c) => recognizeShape([
      _stroke(_polyline([...c, c.first]), jitter: 3),
    ]);
    final isosceles = run(const [
      Offset(100, 0),
      Offset(200, 160),
      Offset(0, 160),
    ]);
    expect(isosceles.best!.label, '二等辺三角形');
    expect(isosceles.candidates[1].label, '直角三角形');

    final right = run(const [Offset(0, 0), Offset(200, 160), Offset(0, 160)]);
    expect(right.best!.label, '直角三角形');
    expect(right.candidates[1].label, '二等辺三角形');

    // Nearly right-angled at the bottom left.
    final scalene = run(const [
      Offset(20, 0),
      Offset(220, 150),
      Offset(0, 160),
    ]);
    expect(scalene.best!.label, '三角形');
    expect(scalene.candidates[1].label, '直角三角形');
  });

  test('an arrow stopping short of a shape glues its tip to the outline', () {
    final box = BoardObject(
      id: 'box',
      kind: ObjectKind.shape,
      bounds: const Rect.fromLTWH(300, -50, 100, 100),
      width: 4,
    );
    final result = recognizeShape(
      [
        _stroke(_polyline([const Offset(0, 0), const Offset(270, 0)])),
        _stroke(
          _polyline(const [Offset(245, -18), Offset(270, 0), Offset(245, 18)]),
        ),
      ],
      attachAt: (p) => box.bounds.inflate(4).contains(p) ? box : null,
      lookup: (id) => id == box.id ? box : null,
    );
    final arrow = result.best!.object;
    expect(result.best!.label, '矢印');
    expect(arrow.endId, 'box');
    // The tip touches the outer edge of the 4 px outline.
    expect(lineControlPoints(arrow).last.dx, closeTo(298, 0.5));
  });

  test('triangles in any orientation keep their corners', () {
    ShapeRecognition run(List<Offset> corners, {int strokes = 1}) {
      final closed = [...corners, corners.first];
      if (strokes == 1) return recognizeShape([_stroke(_polyline(closed))]);
      return recognizeShape([
        for (var i = 0; i < 3; i++)
          _stroke(_polyline([closed[i], closed[i + 1]])),
      ]);
    }

    void expectCorners(ShapeCandidate candidate, List<Offset> expected) {
      final actual = freeVertices(candidate.object)!;
      for (final e in expected) {
        expect(
          actual.map((a) => (a - e).distance).reduce(math.min),
          lessThan(8),
          reason: '$e not in $actual',
        );
      }
    }

    const scalene = [Offset(40, 0), Offset(220, 150), Offset(0, 120)];
    final free = run(scalene);
    expect(free.confident, isTrue);
    expect(free.best!.label, '三角形');
    expectCorners(free.best!, scalene);

    const down = [Offset(0, 0), Offset(200, 0), Offset(98, 160)];
    final inverted = run(down, strokes: 3);
    expect(inverted.confident, isTrue);
    expect(inverted.best!.label, '二等辺三角形');
    expectCorners(inverted.best!, const [
      Offset(0, 0),
      Offset(200, 0),
      Offset(100, 160),
    ]);

    const topRight = [Offset(0, 0), Offset(180, 0), Offset(180, 140)];
    final right = run(topRight);
    expect(right.best!.label, '直角三角形');
    expectCorners(right.best!, topRight);

    final upright = run(const [
      Offset(103, 0),
      Offset(200, 160),
      Offset(0, 157),
    ], strokes: 3);
    expect(upright.best!.object.shape, ShapeKind.triangle);
    expect(upright.best!.object.points, isEmpty);
  });

  test('free triangle vertices follow resizing', () {
    final triangle = BoardObject(
      id: 't',
      kind: ObjectKind.shape,
      bounds: const Rect.fromLTWH(10, 10, 100, 50),
      shape: ShapeKind.triangle,
      points: const [
        InkPoint(Offset(0, 0)),
        InkPoint(Offset(100, 20)),
        InkPoint(Offset(30, 50)),
      ],
    );
    final resized = resizeObject(triangle, const Rect.fromLTWH(0, 0, 200, 200));
    expect(freeVertices(resized), const [
      Offset(0, 0),
      Offset(200, 80),
      Offset(60, 200),
    ]);
    expect(hitTestObject(resized, const Offset(190, 20), 2), isFalse);
    expect(hitTestObject(resized, const Offset(80, 100), 2), isTrue);
  });

  test('rectangle drawn with two strokes is recognised', () {
    final result = recognizeShape([
      _stroke(
        _polyline(const [Offset(0, 0), Offset(200, 0), Offset(200, 100)]),
      ),
      _stroke(
        _polyline(const [Offset(200, 100), Offset(0, 100), Offset(0, 0)]),
      ),
    ]);
    expect(result.best!.object.shape, ShapeKind.rectangle);
  });

  test('open curves, hooks and scribbles are not recognised', () {
    final arc = recognizeShape([
      _stroke(_ellipse(const Rect.fromLTWH(0, 0, 200, 200), sweep: math.pi)),
    ]);
    expect(arc.candidates, isEmpty);

    final hook = recognizeShape([
      _stroke(_polyline(const [Offset(0, 0), Offset(200, 0), Offset(170, 30)])),
    ]);
    expect(hook.candidates, isEmpty);

    final zigzag = recognizeShape([
      _stroke(
        _polyline(const [
          Offset(0, 0),
          Offset(40, 80),
          Offset(80, 0),
          Offset(120, 80),
          Offset(160, 0),
        ]),
      ),
    ]);
    expect(zigzag.confident, isFalse);

    final pentagon = recognizeShape([
      _stroke(
        _polyline(const [
          Offset(100, 0),
          Offset(200, 70),
          Offset(160, 180),
          Offset(40, 180),
          Offset(0, 70),
          Offset(100, 0),
        ]),
      ),
    ]);
    expect(pentagon.confident, isFalse);

    expect(
      recognizeShape([
        _stroke([const Offset(0, 0), const Offset(4, 3)]),
      ]).candidates,
      isEmpty,
    );
  });
}
