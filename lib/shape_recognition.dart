import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'document.dart';
import 'shape_geometry.dart';

/// A clean shape proposed for a group of freehand strokes.
class ShapeCandidate {
  const ShapeCandidate(this.label, this.object, this.score);
  final String label;

  /// The replacement object (new id, not yet added to the board).
  final BoardObject object;

  /// Normalised fit error; lower is better.
  final double score;
}

class ShapeRecognition {
  const ShapeRecognition(this.candidates, {required this.confident});
  static const none = ShapeRecognition([], confident: false);

  /// Best first.
  final List<ShapeCandidate> candidates;

  /// True when the best candidate is clear enough to suggest unprompted.
  final bool confident;

  ShapeCandidate? get best => candidates.isEmpty ? null : candidates.first;
}

const _samples = 96;
const _fitSamples = 48;
// Segments of curved outlines while fitting.
const _fitPolygon = 24;
const _acceptScore = 0.075;
const _confidentScore = 0.026;
const _minCoverage = 0.92;

/// The left side of a 「口」 tilted at least this much (degrees) from
/// vertical makes a parallelogram instead of a rectangle.
const _parallelogramSlant = 25.0;

/// Below this slant (degrees) a parallelogram is not even offered.
const _minSlant = 10.0;

const _quadKinds = {
  ShapeKind.rectangle,
  ShapeKind.roundedRectangle,
  ShapeKind.diamond,
  ShapeKind.parallelogram,
};
const _triangleKinds = {ShapeKind.triangle, ShapeKind.rightTriangle};

typedef _Triangle = ({
  String label,
  ShapeKind kind,
  List<Offset> corners,
  bool standard,
});
const _straightness = 0.07;

/// Recognises lines, arrows and basic closed shapes drawn with [strokes]
/// (stroke objects, 1–4). Purely geometric and on-device.
///
/// [attachAt] returns the object a line end at a world point may be glued
/// to, and [lookup] resolves ids for connector routing.
ShapeRecognition recognizeShape(
  List<BoardObject> strokes, {
  BoardObject? Function(Offset point)? attachAt,
  BoardObject? Function(String id)? lookup,
}) {
  if (strokes.isEmpty ||
      strokes.length > 4 ||
      strokes.any((s) => s.kind != ObjectKind.stroke || s.points.isEmpty)) {
    return ShapeRecognition.none;
  }
  final paths = [
    for (final s in strokes)
      [for (final p in s.points) s.bounds.topLeft + p.position],
  ];
  final all = paths.expand((p) => p).toList();
  final bounds = pointsBounds(all);
  final diagonal = math.sqrt(
    bounds.width * bounds.width + bounds.height * bounds.height,
  );
  if (diagonal < 12) return ShapeRecognition.none;
  final ink = _resample(paths, _samples);
  final template = strokes.first;

  final line = _recognizeLine(ink, template, attachAt, lookup);
  if (line != null) return ShapeRecognition([line], confident: true);

  // A single open stroke (e.g. a "C" or a scribble) is not a closed shape.
  if (strokes.length == 1) {
    final gap = (paths.first.first - paths.first.last).distance;
    if (gap > diagonal * 0.3) return ShapeRecognition.none;
  }
  if (bounds.shortestSide < diagonal * 0.12) return ShapeRecognition.none;

  final inkLines = _Ink(_resamplePaths(paths, _samples));
  final fitInk = _Ink.field(
    _resamplePaths(paths, _fitSamples),
    Rect.fromCenter(
      center: bounds.center,
      width: bounds.longestSide * 1.5,
      height: bounds.longestSide * 1.5,
    ),
  );
  BoardObject shapeObject(ShapeKind kind, Rect box, [List<Offset>? corners]) =>
      BoardObject(
        id: newId(),
        kind: ObjectKind.shape,
        bounds: box,
        shape: kind,
        layerId: template.layerId,
        color: template.color,
        width: template.width,
        points: [
          if (corners != null)
            for (final v in corners) InkPoint(v - box.topLeft),
        ],
      );
  ShapeCandidate make(String label, ShapeKind kind, Rect box) => ShapeCandidate(
    label,
    shapeObject(kind, box),
    _fitScore(inkLines, _boxPolygon(kind, box, _samples), diagonal),
  );

  // Every template is fitted to the ink itself (not just its bounds), so
  // corner overshoots and slightly slanted sides do not spoil the match.
  Rect boxOf(List<double> v) => Rect.fromLTRB(
    math.min(v[0], v[2]),
    math.min(v[1], v[3]),
    math.max(v[0], v[2]),
    math.max(v[1], v[3]),
  );
  Rect fitBox(ShapeKind kind) => boxOf(
    _refine(
      [bounds.left, bounds.top, bounds.right, bounds.bottom],
      (v) => _boxPolygon(kind, boxOf(v), _fitPolygon),
      fitInk,
      diagonal,
    ),
  );

  final fits = <ShapeCandidate>[];
  final rectBox = fitBox(ShapeKind.rectangle);
  final rectangle = make('四角形', ShapeKind.rectangle, rectBox);
  final square = _nearSquare(rectBox)
      ? make('正方形', ShapeKind.rectangle, _square(rectBox))
      : null;
  fits.add(
    square != null && square.score <= rectangle.score * 1.3 + 0.002
        ? square
        : rectangle,
  );
  final rounded = make('角丸四角形', ShapeKind.roundedRectangle, rectBox);
  fits.add(rounded);
  fits.add(make('ひし形', ShapeKind.diamond, fitBox(ShapeKind.diamond)));

  final ellipseBox = fitBox(ShapeKind.ellipse);
  final c0 = ellipseBox.center;
  final circleFit = _refine(
    [c0.dx, c0.dy, (ellipseBox.width + ellipseBox.height) / 4],
    (v) => _boxPolygon(
      ShapeKind.ellipse,
      Rect.fromCircle(center: Offset(v[0], v[1]), radius: v[2].abs()),
      _fitPolygon,
    ),
    fitInk,
    diagonal,
  );
  final circle = make(
    '円',
    ShapeKind.ellipse,
    Rect.fromCircle(
      center: Offset(circleFit[0], circleFit[1]),
      radius: circleFit[2].abs(),
    ),
  );
  final ellipse = make('楕円', ShapeKind.ellipse, ellipseBox);
  // A free ellipse always fits at least as well as a circle; take the circle
  // when the ink is round enough. The other one is offered next to it.
  final isCircle =
      _nearSquare(ellipseBox) &&
      circle.score <= ellipse.score + 0.015 &&
      (circle.score <= _confidentScore || ellipse.score > _confidentScore);
  final round = isCircle ? circle : ellipse;
  final roundAlternative = isCircle ? ellipse : circle;
  fits.add(round);

  ShapeCandidate? triangleAlternative;
  final triangle = _fitTriangle(fitInk, diagonal);
  if (triangle != null) {
    final tidy = _tidyTriangle(triangle);
    if (tidy != null) {
      ShapeCandidate candidateOf(_Triangle t) => ShapeCandidate(
        t.label,
        shapeObject(
          t.kind,
          pointsBounds(t.corners),
          t.standard ? null : t.corners,
        ),
        _fitScore(inkLines, t.corners, diagonal),
      );
      fits.add(candidateOf(tidy));
      // The next guess is whichever of the isosceles and the right triangle
      // is closer to the ink.
      final others = [
        for (final t in [_isosceles(triangle), _rightTriangle(triangle)])
          if (t != null && t.label != tidy.label) candidateOf(t),
      ]..sort((a, b) => a.score.compareTo(b.score));
      if (others.isNotEmpty) triangleAlternative = others.first;
    }
  }

  // Slanted quadrilaterals: the first stroke of 「口」 (the left side) tilted
  // 25° or more from vertical makes a parallelogram, otherwise a rectangle.
  final quad = _fitQuad(fitInk, diagonal);
  final slanted = quad == null ? null : _parallelogram(quad, diagonal);
  ShapeCandidate? parallelogram;
  ShapeCandidate? straightened;
  if (slanted != null) {
    final score = _fitScore(inkLines, slanted.corners, diagonal);
    if (slanted.slant >= _minSlant) {
      parallelogram = ShapeCandidate(
        '平行四辺形',
        shapeObject(
          ShapeKind.parallelogram,
          pointsBounds(slanted.corners),
          slanted.corners,
        ),
        score,
      );
    }
    // The rectangle that was meant, judged by how well the slanted outline
    // fits the ink.
    var box = Rect.fromCenter(
      center: slanted.corners.reduce((a, b) => a + b) / 4,
      width: slanted.base.distance,
      height: slanted.side.distance,
    );
    final isSquare = _nearSquare(box);
    if (isSquare) box = _square(box);
    straightened = ShapeCandidate(
      isSquare ? '正方形' : '四角形',
      shapeObject(ShapeKind.rectangle, box),
      score,
    );
    if (slanted.slant >= _parallelogramSlant) {
      fits.add(parallelogram!);
    } else if (score < fits.first.score) {
      fits[0] = straightened;
    }
  }

  final candidates = [
    for (final c in fits)
      if (c.score <= _acceptScore) c,
  ]..sort((a, b) => a.score.compareTo(b.score));
  if (candidates.isEmpty) return ShapeRecognition.none;
  bool isQuad(ShapeKind k) => _quadKinds.contains(k);
  // Two facing 「く」 (< >) or ∧ ∨ strokes are drawn as a diamond.
  final vees = strokes.length == 2 && _facingVees(paths);
  final diamondFit = candidates
      .where((c) => c.object.shape == ShapeKind.diamond)
      .firstOrNull;
  if (vees && diamondFit != null && isQuad(candidates.first.object.shape)) {
    candidates
      ..remove(diamondFit)
      ..insert(0, diamondFit);
    if (parallelogram != null && !candidates.contains(parallelogram)) {
      candidates.insert(1, parallelogram);
    }
  }
  if (parallelogram != null &&
      candidates.contains(parallelogram) &&
      isQuad(candidates.first.object.shape)) {
    // Two facing 「く」 strokes (or one loop) shaped like a diamond stay a
    // diamond; the 「口」 stroke order always means a parallelogram, with
    // the diamond or the straightened rectangle as the next guess.
    final diamond = candidates
        .where((c) => c.object.shape == ShapeKind.diamond)
        .firstOrNull;
    final preferDiamond =
        (vees && identical(candidates.first, diamond)) ||
        (strokes.length < 3 &&
            diamond != null &&
            diamond.score <= parallelogram.score * 1.5 + 0.004);
    final rhombic =
        diamond != null && diamond.score <= parallelogram.score * 1.6 + 0.005;
    final order = preferDiamond
        ? [diamond!, parallelogram]
        : [parallelogram, rhombic ? diamond : straightened!];
    candidates.removeWhere(
      (c) => order.contains(c) || c.object.shape == ShapeKind.rectangle,
    );
    candidates.insertAll(0, order);
  } else if (parallelogram != null &&
      identical(candidates.first, straightened)) {
    candidates.insert(1, parallelogram);
  }
  // Rounded corners are a stylistic variant; prefer the plain rectangle
  // unless the corners are clearly rounded.
  final plain = candidates.indexWhere(
    (c) => c.object.shape == ShapeKind.rectangle,
  );
  if (candidates.first.object.shape == ShapeKind.roundedRectangle &&
      plain > 0 &&
      candidates[plain].score <= candidates.first.score * 1.1) {
    candidates.insert(0, candidates.removeAt(plain));
  }
  if (identical(candidates.first, round)) {
    candidates.insert(1, roundAlternative);
  }
  if (triangleAlternative != null &&
      _triangleKinds.contains(candidates.first.object.shape)) {
    candidates
      ..remove(triangleAlternative)
      ..insert(1, triangleAlternative);
  }
  final best = candidates.first;
  bool variants(ShapeKind a, ShapeKind b) =>
      a == b ||
      (isQuad(a) && isQuad(b)) ||
      (_triangleKinds.contains(a) && _triangleKinds.contains(b));
  // The family (e.g. circle/ellipse) is what has to stand out.
  final familyScore = candidates
      .where((c) => variants(best.object.shape, c.object.shape))
      .map((c) => c.score)
      .reduce(math.min);
  final competing = candidates
      .skip(1)
      .any(
        (c) =>
            !variants(best.object.shape, c.object.shape) &&
            c.score < familyScore * 1.6,
      );
  final outline = identical(best, straightened)
      ? slanted!.corners
      : freeVertices(best.object) ??
            _boxPolygon(best.object.shape, best.object.bounds, _samples);
  final closed = _coverage(outline, inkLines, diagonal * 0.06) >= _minCoverage;
  return ShapeRecognition(
    candidates,
    confident: best.score <= _confidentScore && closed && !competing,
  );
}

/// Whether two strokes are vees (「く」/∧) facing each other across a
/// horizontal or vertical diagonal, with each corner near the middle of it:
/// how a diamond is drawn. Two "L" strokes of a rectangle do not qualify
/// (their shared diagonal is slanted or their corners are off-centre).
bool _facingVees(List<List<Offset>> paths) {
  final a = paths[0], b = paths[1];
  if (a.length < 3 || b.length < 3) return false;
  final reach = math.max(pointsBounds([...a, ...b]).longestSide * 0.25, 1e-6);
  final Offset start, end;
  if ((a.first - b.first).distance < reach &&
      (a.last - b.last).distance < reach) {
    start = (a.first + b.first) / 2;
    end = (a.last + b.last) / 2;
  } else if ((a.first - b.last).distance < reach &&
      (a.last - b.first).distance < reach) {
    start = (a.first + b.last) / 2;
    end = (a.last + b.first) / 2;
  } else {
    return false;
  }
  final chord = end - start;
  final length = chord.distance;
  if (length < 1e-6) return false;
  final angle = math.atan2(chord.dy.abs(), chord.dx.abs()) * 180 / math.pi;
  if (angle > 25 && angle < 65) return false;
  final direction = chord / length;
  double? side(List<Offset> path) {
    // The corner is the point farthest from the chord.
    var index = 0;
    var offset = 0.0;
    for (var i = 0; i < path.length; i++) {
      final p = path[i] - start;
      final d = p.dx * direction.dy - p.dy * direction.dx;
      if (d.abs() > offset.abs()) {
        offset = d;
        index = i;
      }
    }
    if (offset.abs() < length * 0.2) return null;
    final corner = path[index];
    final along =
        ((corner - start).dx * direction.dx +
            (corner - start).dy * direction.dy) /
        length;
    if (along < 0.25 || along > 0.75) return null;
    // Both arms are roughly straight.
    for (final (from, to, arm) in [
      (path.first, corner, path.sublist(0, index + 1)),
      (corner, path.last, path.sublist(index)),
    ]) {
      final span = to - from;
      final armLength = span.distance;
      if (armLength < 1e-6) return null;
      for (final p in arm) {
        final d = ((p - from).dx * span.dy - (p - from).dy * span.dx).abs();
        if (d / armLength > armLength * 0.2) return null;
      }
    }
    return offset;
  }

  final sa = side(a), sb = side(b);
  return sa != null && sb != null && sa.sign != sb.sign;
}

bool _nearSquare(Rect box) {
  final aspect = box.width / math.max(box.height, 1e-6);
  return aspect > 0.82 && aspect < 1.22;
}

Rect _square(Rect box) {
  final side = (box.width + box.height) / 2;
  return Rect.fromCenter(center: box.center, width: side, height: side);
}

/// Closed polygon approximating [kind] in [box].
List<Offset> _boxPolygon(ShapeKind kind, Rect box, int count) {
  switch (kind) {
    case ShapeKind.rectangle:
      return [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft];
    case ShapeKind.diamond:
      return [box.topCenter, box.centerRight, box.bottomCenter, box.centerLeft];
    case ShapeKind.ellipse:
      return [
        for (var i = 0; i < count; i++)
          Offset(
            box.center.dx + box.width / 2 * math.cos(2 * math.pi * i / count),
            box.center.dy + box.height / 2 * math.sin(2 * math.pi * i / count),
          ),
      ];
    default:
      return _outline(shapePath(kind, box)!, count);
  }
}

/// Points spaced evenly along the closed polygon through [corners].
List<Offset> _polygonOutline(List<Offset> corners, int count) {
  var perimeter = 0.0;
  for (var i = 0; i < corners.length; i++) {
    perimeter += (corners[(i + 1) % corners.length] - corners[i]).distance;
  }
  if (perimeter == 0) return [corners.first];
  final result = <Offset>[];
  for (var i = 0; i < corners.length; i++) {
    final a = corners[i], b = corners[(i + 1) % corners.length];
    final n = math.max(1, (count * (b - a).distance / perimeter).round());
    for (var s = 0; s < n; s++) {
      result.add(Offset.lerp(a, b, s / n)!);
    }
  }
  return result;
}

/// Resampled ink, kept per stroke so distances can be measured to the
/// actual pen path instead of to sample points.
class _Ink {
  _Ink(this.lines) : points = [for (final l in lines) ...l];

  /// Also precomputes a distance field over [area] so that fitting, which
  /// asks for thousands of distances, interpolates instead of searching.
  _Ink.field(this.lines, Rect area) : points = [for (final l in lines) ...l] {
    _area = area;
    _cell = area.longestSide / (_fieldSize - 1);
    _field = Float64List(_fieldSize * _fieldSize);
    for (var y = 0; y < _fieldSize; y++) {
      for (var x = 0; x < _fieldSize; x++) {
        _field![y * _fieldSize + x] = _exact(
          area.topLeft + Offset(x * _cell, y * _cell),
        );
      }
    }
  }

  static const _fieldSize = 48;
  final List<List<Offset>> lines;
  final List<Offset> points;
  Rect? _area;
  double _cell = 0;
  Float64List? _field;

  double distance(Offset p) {
    final field = _field;
    if (field == null) return _exact(p);
    final gx = (p.dx - _area!.left) / _cell;
    final gy = (p.dy - _area!.top) / _cell;
    if (gx < 0 || gy < 0 || gx >= _fieldSize - 1 || gy >= _fieldSize - 1) {
      return _exact(p);
    }
    final x = gx.floor(), y = gy.floor();
    final fx = gx - x, fy = gy - y;
    final i = y * _fieldSize + x;
    final top = field[i] + (field[i + 1] - field[i]) * fx;
    final bottom =
        field[i + _fieldSize] +
        (field[i + _fieldSize + 1] - field[i + _fieldSize]) * fx;
    return top + (bottom - top) * fy;
  }

  double _exact(Offset p) {
    var best = double.infinity;
    for (final line in lines) {
      if (line.length == 1) best = math.min(best, (p - line.first).distance);
      for (var i = 1; i < line.length; i++) {
        best = math.min(best, distanceToSegment(p, line[i - 1], line[i]));
      }
    }
    return best;
  }
}

double _toPolygon(Offset p, List<Offset> polygon) {
  var best = double.infinity;
  for (var i = 0; i < polygon.length; i++) {
    best = math.min(
      best,
      distanceToSegment(p, polygon[i], polygon[(i + 1) % polygon.length]),
    );
  }
  return best;
}

/// Nudges [params] (coordinate descent) to minimise [_fitScore].
List<double> _refine(
  List<double> params,
  List<Offset> Function(List<double>) polygon,
  _Ink ink,
  double diagonal,
) {
  var best = params;
  var bestScore = _fitScore(ink, polygon(best), diagonal);
  var step = diagonal * 0.04;
  for (var round = 0; round < 60 && step > diagonal * 0.003; round++) {
    var improved = false;
    for (var i = 0; i < best.length && !improved; i++) {
      for (final direction in const [-1.0, 1.0]) {
        final trial = [...best];
        trial[i] += direction * step;
        final score = _fitScore(ink, polygon(trial), diagonal);
        if (score < bestScore) {
          best = trial;
          bestScore = score;
          improved = true;
          break;
        }
      }
    }
    if (!improved) step /= 2;
  }
  return best;
}

/// Symmetric mean distance between [ink] and the closed [polygon],
/// relative to [diagonal]. The worst tenth of the ink (overshoots, tails)
/// is ignored; every part of the outline must be backed by ink.
double _fitScore(_Ink ink, List<Offset> polygon, double diagonal) {
  final near = [for (final p in ink.points) _toPolygon(p, polygon)]..sort();
  final keep = math.max(1, (near.length * 0.9).ceil());
  var inkSum = 0.0;
  for (var i = 0; i < keep; i++) {
    inkSum += near[i];
  }
  final outline = _polygonOutline(polygon, ink.points.length);
  var coverSum = 0.0;
  for (final q in outline) {
    coverSum += ink.distance(q);
  }
  return (inkSum / keep + coverSum / outline.length) / 2 / diagonal;
}

/// Share of the [polygon] outline that has ink within [reach]
/// (1 = fully closed).
double _coverage(List<Offset> polygon, _Ink ink, double reach) {
  final outline = _polygonOutline(polygon, _samples);
  var covered = 0;
  for (final q in outline) {
    if (ink.distance(q) <= reach) covered++;
  }
  return covered / outline.length;
}

/// Any triangle: the largest one on the convex hull of the ink, refined.
List<Offset>? _fitTriangle(_Ink ink, double diagonal) {
  final hull = _convexHull(ink.points);
  if (hull.length < 3) return null;
  var area = 0.0;
  List<Offset>? start;
  for (var i = 0; i < hull.length; i++) {
    for (var j = i + 1; j < hull.length; j++) {
      for (var k = j + 1; k < hull.length; k++) {
        final a = _area(hull[i], hull[j], hull[k]);
        if (a > area) {
          area = a;
          start = [hull[i], hull[j], hull[k]];
        }
      }
    }
  }
  if (start == null) return null;
  List<Offset> corners(List<double> v) => [
    Offset(v[0], v[1]),
    Offset(v[2], v[3]),
    Offset(v[4], v[5]),
  ];
  return corners(
    _refine(
      [
        for (final p in start) ...[p.dx, p.dy],
      ],
      corners,
      ink,
      diagonal,
    ),
  );
}

/// Any convex quadrilateral: the largest one on the convex hull, refined.
List<Offset>? _fitQuad(_Ink ink, double diagonal) {
  final hull = _convexHull(ink.points);
  final n = hull.length;
  if (n < 4) return null;
  var area = 0.0;
  List<Offset>? start;
  // For every diagonal (i, j), take the farthest hull point on each side.
  for (var i = 0; i < n; i++) {
    for (var j = i + 2; j < n; j++) {
      if (i == 0 && j == n - 1) continue;
      var left = 0.0, right = 0.0;
      Offset? k, l;
      for (var m = i + 1; m < j; m++) {
        final a = _area(hull[i], hull[m], hull[j]);
        if (a > left) (left, k) = (a, hull[m]);
      }
      for (var m = (j + 1) % n; m != i; m = (m + 1) % n) {
        final a = _area(hull[i], hull[m], hull[j]);
        if (a > right) (right, l) = (a, hull[m]);
      }
      if (k != null && l != null && left + right > area) {
        area = left + right;
        start = [hull[i], k, hull[j], l];
      }
    }
  }
  if (start == null) return null;
  List<Offset> corners(List<double> v) => [
    for (var i = 0; i < 4; i++) Offset(v[i * 2], v[i * 2 + 1]),
  ];
  return corners(
    _refine(
      [
        for (final p in start) ...[p.dx, p.dy],
      ],
      corners,
      ink,
      diagonal,
    ),
  );
}

/// Turns a fitted quadrilateral into a clean parallelogram, or null unless
/// its opposite sides are roughly parallel. `base` is the more horizontal
/// side (snapped when nearly level), `slant` the other side's angle from
/// vertical in degrees.
({List<Offset> corners, Offset base, Offset side, double slant})?
_parallelogram(List<Offset> quad, double diagonal) {
  final s = [for (var i = 0; i < 4; i++) quad[(i + 1) % 4] - quad[i]];
  double angle(Offset a, Offset b) =>
      math.acos(
        ((a.dx * b.dx + a.dy * b.dy) / math.max(a.distance * b.distance, 1e-9))
            .clamp(-1.0, 1.0),
      ) *
      180 /
      math.pi;
  if (angle(s[0], -s[2]) > 15 || angle(s[1], -s[3]) > 15) return null;
  final p = (s[0] - s[2]) / 2, q = (s[1] - s[3]) / 2;
  if (math.min(p.distance, q.distance) < diagonal * 0.15) return null;
  final between = angle(p, q);
  if (between < 35 || between > 145) return null;
  final pFlat = p.dy.abs() / p.distance <= q.dy.abs() / q.distance;
  var base = pFlat ? p : q;
  final side = pFlat ? q : p;
  if (base.dy.abs() / base.distance < math.sin(8 * math.pi / 180)) {
    base = Offset(base.dx >= 0 ? base.distance : -base.distance, 0);
  }
  final center = quad.reduce((a, b) => a + b) / 4;
  return (
    corners: [
      center - base / 2 - side / 2,
      center + base / 2 - side / 2,
      center + base / 2 + side / 2,
      center - base / 2 + side / 2,
    ],
    base: base,
    side: side,
    slant: math.atan2(side.dx.abs(), side.dy.abs()) * 180 / math.pi,
  );
}

/// The isosceles triangle closest to [raw]: the apex moves onto the
/// perpendicular bisector of its base, a nearly level base is levelled.
_Triangle? _isosceles(List<Offset> raw) {
  final tolerance = pointsBounds(raw).longestSide * 0.08;
  List<Offset>? best;
  var moved = double.infinity;
  for (var k = 0; k < 3; k++) {
    var a = raw[(k + 1) % 3], b = raw[(k + 2) % 3];
    var cost = 0.0;
    if ((a.dy - b.dy).abs() < tolerance) {
      final y = (a.dy + b.dy) / 2;
      cost += (a.dy - y).abs() * 2;
      a = Offset(a.dx, y);
      b = Offset(b.dx, y);
    } else if ((a.dx - b.dx).abs() < tolerance) {
      final x = (a.dx + b.dx) / 2;
      cost += (a.dx - x).abs() * 2;
      a = Offset(x, a.dy);
      b = Offset(x, b.dy);
    }
    final mid = (a + b) / 2;
    final along = b - a;
    if (along.distance == 0) continue;
    final normal = Offset(-along.dy, along.dx) / along.distance;
    final rel = raw[k] - mid;
    final apex = mid + normal * (rel.dx * normal.dx + rel.dy * normal.dy);
    cost += (apex - raw[k]).distance;
    if (cost < moved) {
      moved = cost;
      best = [apex, b, a];
    }
  }
  if (best == null) return null;
  final standard = best[1].dy == best[2].dy && best[0].dy < best[1].dy;
  return (
    label: '二等辺三角形',
    kind: ShapeKind.triangle,
    corners: best,
    standard: standard,
  );
}

/// The right triangle closest to [raw]: the corner nearest to a right angle
/// moves onto the circle over the opposite side (Thales), preferring legs
/// along the axes.
_Triangle? _rightTriangle(List<Offset> raw) {
  List<Offset>? best;
  var moved = double.infinity;
  var axisCorner = false;
  for (var k = 0; k < 3; k++) {
    final a = raw[(k + 1) % 3], b = raw[(k + 2) % 3];
    final mid = (a + b) / 2;
    final rel = raw[k] - mid;
    if (rel.distance == 0) continue;
    final options = [
      (mid + rel / rel.distance * ((b - a).distance / 2), 1.0, false),
      (Offset(a.dx, b.dy), 0.8, true),
      (Offset(b.dx, a.dy), 0.8, true),
    ];
    for (final (corner, weight, axis) in options) {
      final cost = (corner - raw[k]).distance * weight;
      if (cost < moved) {
        moved = cost;
        best = [corner, a, b];
        axisCorner = axis;
      }
    }
  }
  if (best == null || _area(best[0], best[1], best[2]) == 0) return null;
  final template = axisCorner && best[0] == pointsBounds(best).bottomLeft;
  return (
    label: '直角三角形',
    kind: template ? ShapeKind.rightTriangle : ShapeKind.triangle,
    corners: best,
    standard: template,
  );
}

double _area(Offset a, Offset b, Offset c) =>
    ((b.dx - a.dx) * (c.dy - a.dy) - (b.dy - a.dy) * (c.dx - a.dx)).abs() / 2;

List<Offset> _convexHull(List<Offset> points) {
  final sorted = [
    ...points,
  ]..sort((a, b) => a.dx != b.dx ? a.dx.compareTo(b.dx) : a.dy.compareTo(b.dy));
  double cross(Offset o, Offset a, Offset b) =>
      (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);
  final lower = <Offset>[], upper = <Offset>[];
  for (final p in sorted) {
    while (lower.length >= 2 &&
        cross(lower[lower.length - 2], lower.last, p) <= 0) {
      lower.removeLast();
    }
    lower.add(p);
  }
  for (final p in sorted.reversed) {
    while (upper.length >= 2 &&
        cross(upper[upper.length - 2], upper.last, p) <= 0) {
      upper.removeLast();
    }
    upper.add(p);
  }
  return [
    ...lower.sublist(0, lower.length - 1),
    ...upper.sublist(0, upper.length - 1),
  ];
}

/// Snaps nearly horizontal/vertical sides and nearly symmetric apexes, and
/// names the result. `standard` means the plain template draws it exactly.
_Triangle? _tidyTriangle(List<Offset> raw) {
  final v = [...raw];
  final extent = pointsBounds(v).longestSide;
  final tolerance = extent * 0.08;
  for (var i = 0; i < 3; i++) {
    for (var j = i + 1; j < 3; j++) {
      if ((v[i].dy - v[j].dy).abs() < tolerance) {
        final y = (v[i].dy + v[j].dy) / 2;
        v[i] = Offset(v[i].dx, y);
        v[j] = Offset(v[j].dx, y);
      }
      if ((v[i].dx - v[j].dx).abs() < tolerance) {
        final x = (v[i].dx + v[j].dx) / 2;
        v[i] = Offset(x, v[i].dy);
        v[j] = Offset(x, v[j].dy);
      }
    }
  }
  final box = pointsBounds(v);
  if (_area(v[0], v[1], v[2]) < box.width * box.height * 0.2) return null;

  var isosceles = false;
  var standard = false;
  for (var k = 0; k < 3; k++) {
    final a = v[(k + 1) % 3], b = v[(k + 2) % 3];
    if (a.dy == b.dy && ((a.dx + b.dx) / 2 - v[k].dx).abs() < tolerance) {
      v[k] = Offset((a.dx + b.dx) / 2, v[k].dy);
      isosceles = true;
      standard = v[k].dy < a.dy;
    } else if (a.dx == b.dx &&
        ((a.dy + b.dy) / 2 - v[k].dy).abs() < tolerance) {
      v[k] = Offset(v[k].dx, (a.dy + b.dy) / 2);
      isosceles = true;
    }
  }
  if (isosceles) {
    return (
      label: '二等辺三角形',
      kind: ShapeKind.triangle,
      corners: v,
      standard: standard,
    );
  }
  for (var k = 0; k < 3; k++) {
    final a = v[(k + 1) % 3], b = v[(k + 2) % 3];
    final right =
        (a.dx == v[k].dx && b.dy == v[k].dy) ||
        (a.dy == v[k].dy && b.dx == v[k].dx);
    if (right) {
      // The template has its right angle at the bottom left.
      final template = v[k] == box.bottomLeft;
      return (
        label: '直角三角形',
        kind: template ? ShapeKind.rightTriangle : ShapeKind.triangle,
        corners: v,
        standard: template,
      );
    }
  }
  return (label: '三角形', kind: ShapeKind.triangle, corners: v, standard: false);
}

ShapeCandidate? _recognizeLine(
  List<Offset> ink,
  BoardObject template,
  BoardObject? Function(Offset)? attachAt,
  BoardObject? Function(String)? lookup,
) {
  // Farthest pair of points = the shaft.
  var a = ink.first, b = ink.last;
  var longest = -1.0;
  for (var i = 0; i < ink.length; i++) {
    for (var j = i + 1; j < ink.length; j++) {
      final d = (ink[i] - ink[j]).distanceSquared;
      if (d > longest) {
        longest = d;
        a = ink[i];
        b = ink[j];
      }
    }
  }
  final length = math.sqrt(longest);
  if (length < 12) return null;
  final axis = (b - a) / length;
  final normal = Offset(-axis.dy, axis.dx);
  final threshold = length * _straightness;
  // Barbs only need to stand out a little, but on both sides alike.
  final barb = length * 0.03;
  var startUp = 0.0, startDown = 0.0, endUp = 0.0, endDown = 0.0;
  for (final p in ink) {
    final rel = p - a;
    final t = (rel.dx * axis.dx + rel.dy * axis.dy) / length;
    final side = rel.dx * normal.dx + rel.dy * normal.dy;
    if (side.abs() > length * 0.35) return null;
    // Off-axis ink is only allowed as arrowheads near either end.
    if (t <= 0.3) {
      side > 0
          ? startUp = math.max(startUp, side)
          : startDown = math.max(startDown, -side);
    } else if (t >= 0.7) {
      side > 0
          ? endUp = math.max(endUp, side)
          : endDown = math.max(endDown, -side);
    } else if (side.abs() > threshold) {
      return null;
    }
  }
  bool head(double up, double down) =>
      math.min(up, down) >= barb &&
      math.min(up, down) >= math.max(up, down) * 0.35;
  final startHead = head(startUp, startDown);
  final endHead = head(endUp, endDown);
  // One-sided deviations (hooks, open curves) are not lines.
  if (!startHead && math.max(startUp, startDown) > threshold) return null;
  if (!endHead && math.max(endUp, endDown) > threshold) return null;

  // Point the arrow toward its head.
  var from = a, to = b;
  if (startHead && !endHead) {
    from = b;
    to = a;
  }
  final arrows = (startHead ? 1 : 0) + (endHead ? 1 : 0);
  var line = withLinePoints(
    BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      bounds: Rect.zero,
      shape: ShapeKind.line,
      layerId: template.layerId,
      color: template.color,
      width: template.width,
      startHead: arrows == 2 ? ArrowHead.triangle : ArrowHead.none,
      endHead: arrows > 0 ? ArrowHead.triangle : ArrowHead.none,
    ),
    [from, to],
  );
  if (attachAt != null && lookup != null) {
    // A tip that stops just short of a shape still points at it.
    BoardObject? reach(Offset end, Offset outward) {
      for (var i = 0; i <= 8; i++) {
        final target = attachAt(end + outward * (length * 0.2 * i / 8));
        if (target != null) return target;
      }
      return null;
    }

    final direction = (to - from) / (to - from).distance;
    final startTarget = reach(from, -direction);
    final endTarget = reach(to, direction);
    if (startTarget != null || endTarget != null) {
      line = resolveConnector(
        line.copyWith(
          startId: startTarget?.id,
          endId: endTarget != null && endTarget.id != startTarget?.id
              ? endTarget.id
              : null,
        ),
        lookup,
      );
    }
  }
  final label = switch (arrows) {
    0 => '直線',
    1 => '矢印',
    _ => '両矢印',
  };
  return ShapeCandidate(label, line, 0);
}

/// Evenly spaced points along all [paths] together.
List<Offset> _resample(List<List<Offset>> paths, int count) => [
  for (final line in _resamplePaths(paths, count)) ...line,
];

/// Like [_resample], but keeps the points of each path (including its
/// end) separate.
List<List<Offset>> _resamplePaths(List<List<Offset>> paths, int count) {
  var total = 0.0;
  for (final path in paths) {
    for (var i = 1; i < path.length; i++) {
      total += (path[i] - path[i - 1]).distance;
    }
  }
  if (total == 0) return [for (final p in paths) p];
  final step = total / (count - 1);
  final result = <List<Offset>>[];
  for (final path in paths) {
    final line = [path.first];
    result.add(line);
    var carried = 0.0;
    for (var i = 1; i < path.length; i++) {
      final p0 = path[i - 1], p1 = path[i];
      final segment = (p1 - p0).distance;
      var along = step - carried;
      while (along <= segment) {
        line.add(Offset.lerp(p0, p1, along / segment)!);
        along += step;
      }
      carried = segment - (along - step);
    }
    if (path.length > 1 && (path.last - line.last).distance > step * 0.25) {
      line.add(path.last);
    }
  }
  return result;
}

List<Offset> _outline(Path path, int count) {
  final metrics = path.computeMetrics().toList();
  final total = metrics.fold<double>(0, (sum, m) => sum + m.length);
  final result = <Offset>[];
  for (final metric in metrics) {
    final n = math.max(4, (count * metric.length / total).round());
    for (var i = 0; i < n; i++) {
      final tangent = metric.getTangentForOffset(metric.length * i / n);
      if (tangent != null) result.add(tangent.position);
    }
  }
  return result;
}
