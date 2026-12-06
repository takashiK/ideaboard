import 'dart:math' as math;
import 'dart:ui';

import 'document.dart';

/// A tool-palette entry: a shape kind plus default arrowheads.
class ShapePreset {
  const ShapePreset(
    this.id,
    this.label,
    this.shape, {
    this.startHead = ArrowHead.none,
    this.endHead = ArrowHead.none,
    this.square = false,
  });
  final String id;
  final String label;
  final ShapeKind shape;
  final ArrowHead startHead;
  final ArrowHead endHead;

  /// Forces equal width and height (circle, square).
  final bool square;

  bool get isLine => isLineKind(shape);
}

const linePresets = [
  ShapePreset('line', '直線', ShapeKind.line),
  ShapePreset('arrow', '矢印', ShapeKind.line, endHead: ArrowHead.triangle),
  ShapePreset(
    'double-arrow',
    '両矢印',
    ShapeKind.line,
    startHead: ArrowHead.triangle,
    endHead: ArrowHead.triangle,
  ),
  ShapePreset('curve', '曲線', ShapeKind.curve),
  ShapePreset(
    'curve-arrow',
    '曲線矢印',
    ShapeKind.curve,
    endHead: ArrowHead.triangle,
  ),
  ShapePreset('elbow', 'カギ線', ShapeKind.elbow),
  ShapePreset(
    'elbow-arrow',
    'カギ線矢印',
    ShapeKind.elbow,
    endHead: ArrowHead.triangle,
  ),
];

const basicPresets = [
  ShapePreset('rectangle', '四角形', ShapeKind.rectangle),
  ShapePreset('rounded', '角丸四角形', ShapeKind.roundedRectangle),
  ShapePreset('square', '正方形', ShapeKind.rectangle, square: true),
  ShapePreset('ellipse', '楕円', ShapeKind.ellipse),
  ShapePreset('circle', '円', ShapeKind.ellipse, square: true),
  ShapePreset('triangle', '二等辺三角形', ShapeKind.triangle),
  ShapePreset('right-triangle', '直角三角形', ShapeKind.rightTriangle),
  ShapePreset('diamond', 'ひし形', ShapeKind.diamond),
  ShapePreset('parallelogram', '平行四辺形', ShapeKind.parallelogram),
  ShapePreset('trapezoid', '台形', ShapeKind.trapezoid),
  ShapePreset('pentagon', '五角形', ShapeKind.pentagon),
  ShapePreset('hexagon', '六角形', ShapeKind.hexagon),
  ShapePreset('octagon', '八角形', ShapeKind.octagon),
  ShapePreset('star', '星', ShapeKind.star),
  ShapePreset('plus', '十字', ShapeKind.plus),
  ShapePreset('cloud', '雲', ShapeKind.cloud),
  ShapePreset('callout', '吹き出し', ShapeKind.callout),
];

const flowchartPresets = [
  ShapePreset('process', '処理', ShapeKind.rectangle),
  ShapePreset('decision', '判断', ShapeKind.diamond),
  ShapePreset('terminator', '端子', ShapeKind.terminator),
  ShapePreset('data', 'データ', ShapeKind.parallelogram),
  ShapePreset('predefined', '定義済み処理', ShapeKind.predefinedProcess),
  ShapePreset('document', '書類', ShapeKind.document),
  ShapePreset('manual-input', '手操作入力', ShapeKind.manualInput),
  ShapePreset('database', '磁気ディスク', ShapeKind.cylinder),
];

const shapePresetGroups = {
  '線': linePresets,
  '基本図形': basicPresets,
  'フローチャート': flowchartPresets,
};

ShapePreset presetById(String id) => shapePresetGroups.values
    .expand((g) => g)
    .firstWhere((p) => p.id == id, orElse: () => basicPresets.first);

/// Current drawing style of the tool bar.
class DrawStyle {
  const DrawStyle({
    this.color = 0xff27334d,
    this.fill,
    this.width = 3,
    this.dash = LineDash.solid,
    this.fontSize = 20,
  });
  final int color;
  final int? fill;
  final double width;
  final LineDash dash;
  final double fontSize;

  DrawStyle copyWith({
    int? color,
    Object? fill = _keepFill,
    double? width,
    LineDash? dash,
    double? fontSize,
  }) => DrawStyle(
    color: color ?? this.color,
    fill: identical(fill, _keepFill) ? this.fill : fill as int?,
    width: width ?? this.width,
    dash: dash ?? this.dash,
    fontSize: fontSize ?? this.fontSize,
  );
}

const _keepFill = Object();

bool isLineKind(ShapeKind shape) =>
    shape == ShapeKind.line ||
    shape == ShapeKind.arrow ||
    shape == ShapeKind.curve ||
    shape == ShapeKind.elbow;

bool isLineObject(BoardObject object) =>
    object.kind == ObjectKind.connector ||
    (object.kind == ObjectKind.shape && isLineKind(object.shape));

bool isClosedShape(BoardObject object) =>
    object.kind == ObjectKind.shape && !isLineKind(object.shape);

/// World-space control points of a line: start, [curve handle], end.
List<Offset> lineControlPoints(BoardObject object) {
  final b = object.bounds;
  if (object.points.length < 2) return [b.topLeft, b.bottomRight];
  return [for (final p in object.points) b.topLeft + p.position];
}

/// Default on-curve handle for a new curve between [start] and [end].
Offset defaultCurveHandle(Offset start, Offset end) {
  final delta = end - start;
  return (start + end) / 2 + Offset(delta.dy, -delta.dx) * 0.25;
}

/// The polyline that is actually drawn for a line object.
List<Offset> linePolyline(BoardObject object) {
  final c = lineControlPoints(object);
  final start = c.first;
  final end = c.last;
  switch (object.shape) {
    case ShapeKind.curve:
      // The stored handle lies on the curve (t = 0.5); derive the control.
      final handle = c.length >= 3 ? c[1] : defaultCurveHandle(start, end);
      final control = handle * 2 - (start + end) / 2;
      return [
        for (var i = 0; i <= 32; i++) _quadratic(start, control, end, i / 32),
      ];
    case ShapeKind.elbow:
      return elbowRoute(start, end);
    default:
      return [start, end];
  }
}

Offset _quadratic(Offset a, Offset c, Offset b, double t) =>
    a * ((1 - t) * (1 - t)) + c * (2 * (1 - t) * t) + b * (t * t);

List<Offset> elbowRoute(Offset start, Offset end) {
  final delta = end - start;
  if (delta.dx == 0 || delta.dy == 0) return [start, end];
  if (delta.dx.abs() >= delta.dy.abs()) {
    final x = (start.dx + end.dx) / 2;
    return [start, Offset(x, start.dy), Offset(x, end.dy), end];
  }
  final y = (start.dy + end.dy) / 2;
  return [start, Offset(start.dx, y), Offset(end.dx, y), end];
}

Rect pointsBounds(Iterable<Offset> points) {
  var left = double.infinity;
  var top = double.infinity;
  var right = double.negativeInfinity;
  var bottom = double.negativeInfinity;
  for (final p in points) {
    left = math.min(left, p.dx);
    top = math.min(top, p.dy);
    right = math.max(right, p.dx);
    bottom = math.max(bottom, p.dy);
  }
  return Rect.fromLTRB(left, top, right, bottom);
}

/// Rebuilds a line object from world-space control points.
BoardObject withLinePoints(BoardObject object, List<Offset> world) {
  final probe = object.copyWith(
    bounds: Rect.zero,
    points: [for (final p in world) InkPoint(p)],
  );
  final bounds = pointsBounds([...world, ...linePolyline(probe)]);
  return object.copyWith(
    bounds: bounds,
    points: [for (final p in world) InkPoint(p - bounds.topLeft)],
  );
}

/// Outline of a closed shape [object] laid out in [box] (default: its
/// bounds). Unlike [shapePath], honours free triangle vertices.
Path? objectShapePath(BoardObject object, [Rect? box]) {
  final vertices = freeVertices(object, box);
  if (vertices != null) return Path()..addPolygon(vertices, true);
  return shapePath(object.shape, box ?? object.bounds);
}

/// World vertices of a free triangle or parallelogram, or null for the
/// standard templates. The vertices are stored in [BoardObject.points] and
/// are always mapped onto [box] by their own extent, so they follow resizing
/// exactly.
List<Offset>? freeVertices(BoardObject object, [Rect? box]) {
  final count = switch (object.shape) {
    ShapeKind.triangle => 3,
    ShapeKind.parallelogram => 4,
    _ => 0,
  };
  if (object.kind != ObjectKind.shape ||
      count == 0 ||
      object.points.length != count) {
    return null;
  }
  final b = box ?? object.bounds;
  final source = pointsBounds(object.points.map((p) => p.position));
  double along(double v, double start, double extent) =>
      extent <= 0 ? 0.5 : (v - start) / extent;
  return [
    for (final p in object.points)
      Offset(
        b.left + along(p.position.dx, source.left, source.width) * b.width,
        b.top + along(p.position.dy, source.top, source.height) * b.height,
      ),
  ];
}

/// Geometry of closed shapes. Returns null for lines.
Path? shapePath(ShapeKind shape, Rect b) {
  final l = b.left, t = b.top, r = b.right, btm = b.bottom;
  final w = b.width, h = b.height;
  Path poly(List<Offset> points) => Path()..addPolygon(points, true);
  switch (shape) {
    case ShapeKind.rectangle:
      return Path()..addRect(b);
    case ShapeKind.roundedRectangle:
      return Path()..addRRect(
        RRect.fromRectAndRadius(b, Radius.circular(math.min(w, h) * 0.16)),
      );
    case ShapeKind.ellipse:
      return Path()..addOval(b);
    case ShapeKind.triangle:
      return poly([Offset(b.center.dx, t), Offset(r, btm), Offset(l, btm)]);
    case ShapeKind.rightTriangle:
      return poly([Offset(l, t), Offset(r, btm), Offset(l, btm)]);
    case ShapeKind.diamond:
      return poly([
        Offset(b.center.dx, t),
        Offset(r, b.center.dy),
        Offset(b.center.dx, btm),
        Offset(l, b.center.dy),
      ]);
    case ShapeKind.parallelogram:
      final o = math.min(w * 0.25, h * 0.6);
      return poly([
        Offset(l + o, t),
        Offset(r, t),
        Offset(r - o, btm),
        Offset(l, btm),
      ]);
    case ShapeKind.trapezoid:
      final o = math.min(w * 0.25, h * 0.6);
      return poly([
        Offset(l + o, t),
        Offset(r - o, t),
        Offset(r, btm),
        Offset(l, btm),
      ]);
    case ShapeKind.pentagon:
      return poly(_regular(b, 5, -math.pi / 2));
    case ShapeKind.hexagon:
      final o = math.min(w * 0.25, h * 0.5);
      return poly([
        Offset(l + o, t),
        Offset(r - o, t),
        Offset(r, b.center.dy),
        Offset(r - o, btm),
        Offset(l + o, btm),
        Offset(l, b.center.dy),
      ]);
    case ShapeKind.octagon:
      final o = math.min(w, h) * 0.29;
      return poly([
        Offset(l + o, t),
        Offset(r - o, t),
        Offset(r, t + o),
        Offset(r, btm - o),
        Offset(r - o, btm),
        Offset(l + o, btm),
        Offset(l, btm - o),
        Offset(l, t + o),
      ]);
    case ShapeKind.star:
      final points = <Offset>[];
      for (var i = 0; i < 10; i++) {
        final angle = -math.pi / 2 + i * math.pi / 5;
        final radius = i.isEven ? 1.0 : 0.4;
        points.add(
          b.center +
              Offset(
                math.cos(angle) * radius * w / 2,
                (math.sin(angle) * radius + 0.1) * h / 2,
              ),
        );
      }
      return poly(points);
    case ShapeKind.plus:
      final o = math.min(w, h) * 0.3;
      return poly([
        Offset(l + o, t),
        Offset(r - o, t),
        Offset(r - o, t + o),
        Offset(r, t + o),
        Offset(r, btm - o),
        Offset(r - o, btm - o),
        Offset(r - o, btm),
        Offset(l + o, btm),
        Offset(l + o, btm - o),
        Offset(l, btm - o),
        Offset(l, t + o),
        Offset(l + o, t + o),
      ]);
    case ShapeKind.cloud:
      const bumps = 9;
      final inner = b.deflate(math.min(w, h) * 0.12);
      final path = Path();
      Offset at(double angle) =>
          inner.center +
          Offset(
            math.cos(angle) * inner.width / 2,
            math.sin(angle) * inner.height / 2,
          );
      for (var i = 0; i <= bumps; i++) {
        final angle = 2 * math.pi * i / bumps;
        final point = at(angle);
        if (i == 0) {
          path.moveTo(point.dx, point.dy);
          continue;
        }
        final mid = at(angle - math.pi / bumps);
        final control = inner.center + (mid - inner.center) * 1.55;
        path.quadraticBezierTo(control.dx, control.dy, point.dx, point.dy);
      }
      return path..close();
    case ShapeKind.callout:
      final bodyBottom = t + h * 0.78;
      return poly([
        Offset(l, t),
        Offset(r, t),
        Offset(r, bodyBottom),
        Offset(l + w * 0.42, bodyBottom),
        Offset(l + w * 0.18, btm),
        Offset(l + w * 0.24, bodyBottom),
        Offset(l, bodyBottom),
      ]);
    case ShapeKind.cylinder:
      final ry = math.min(h * 0.15, w * 0.25);
      return Path()
        ..moveTo(l, t + ry)
        ..lineTo(l, btm - ry)
        ..arcTo(
          Rect.fromLTWH(l, btm - 2 * ry, w, 2 * ry),
          math.pi,
          -math.pi,
          false,
        )
        ..lineTo(r, t + ry)
        ..arcTo(Rect.fromLTWH(l, t, w, 2 * ry), 0, -math.pi, false)
        ..close();
    case ShapeKind.document:
      final a = h * 0.1;
      return Path()
        ..moveTo(l, t)
        ..lineTo(r, t)
        ..lineTo(r, btm - a)
        ..cubicTo(l + w * 0.75, btm - a * 3, l + w * 0.4, btm + a, l, btm - a)
        ..close();
    case ShapeKind.terminator:
      return Path()..addRRect(
        RRect.fromRectAndRadius(b, Radius.circular(math.min(w, h) / 2)),
      );
    case ShapeKind.predefinedProcess:
      return Path()..addRect(b);
    case ShapeKind.manualInput:
      return poly([
        Offset(l, t + h * 0.2),
        Offset(r, t),
        Offset(r, btm),
        Offset(l, btm),
      ]);
    case ShapeKind.line:
    case ShapeKind.arrow:
    case ShapeKind.curve:
    case ShapeKind.elbow:
      return null;
  }
}

/// Extra inner lines drawn on top of the outline (no fill).
Path? shapeDetailPath(ShapeKind shape, Rect b) {
  switch (shape) {
    case ShapeKind.cylinder:
      final ry = math.min(b.height * 0.15, b.width * 0.25);
      return Path()..addArc(
        Rect.fromLTWH(b.left, b.top, b.width, 2 * ry),
        math.pi,
        -math.pi,
      );
    case ShapeKind.predefinedProcess:
      final inset = math.min(b.width * 0.1, 16.0);
      return Path()
        ..moveTo(b.left + inset, b.top)
        ..lineTo(b.left + inset, b.bottom)
        ..moveTo(b.right - inset, b.top)
        ..lineTo(b.right - inset, b.bottom);
    default:
      return null;
  }
}

List<Offset> _regular(Rect b, int sides, double rotation) {
  final raw = [
    for (var i = 0; i < sides; i++)
      Offset(
        math.cos(rotation + 2 * math.pi * i / sides),
        math.sin(rotation + 2 * math.pi * i / sides),
      ),
  ];
  final unit = pointsBounds(raw);
  return [
    for (final p in raw)
      Offset(
        b.left + (p.dx - unit.left) / unit.width * b.width,
        b.top + (p.dy - unit.top) / unit.height * b.height,
      ),
  ];
}

/// Area used to lay out a shape label.
Rect labelRect(BoardObject object) {
  final b = object.bounds;
  switch (object.shape) {
    case ShapeKind.callout:
      return Rect.fromLTRB(
        b.left,
        b.top,
        b.right,
        b.top + b.height * 0.78,
      ).deflate(6);
    case ShapeKind.cylinder:
      final ry = math.min(b.height * 0.15, b.width * 0.25);
      return Rect.fromLTRB(
        b.left,
        b.top + 2 * ry,
        b.right,
        b.bottom,
      ).deflate(6);
    case ShapeKind.triangle:
      final vertices = freeVertices(object);
      if (vertices != null) {
        final centroid = (vertices[0] + vertices[1] + vertices[2]) / 3;
        return Rect.fromCenter(
          center: centroid,
          width: b.width * 0.5,
          height: b.height * 0.35,
        ).intersect(b);
      }
      return Rect.fromLTRB(
        b.left + b.width * 0.2,
        b.top + b.height * 0.4,
        b.right - b.width * 0.2,
        b.bottom,
      ).deflate(4);
    case ShapeKind.diamond:
      return b.deflate(math.min(b.width, b.height) * 0.22);
    default:
      return b.deflate(8);
  }
}

List<double> dashPattern(LineDash dash, double width) {
  final w = math.max(width, 1.0);
  return switch (dash) {
    LineDash.solid => const [],
    LineDash.dashed => [math.max(6, 4 * w), math.max(4, 3 * w)],
    LineDash.dotted => [0.01, math.max(4, 2.2 * w)],
    LineDash.dashDot => [
      math.max(8, 5 * w),
      math.max(4, 2.2 * w),
      0.01,
      math.max(4, 2.2 * w),
    ],
    LineDash.longDash => [math.max(12, 8 * w), math.max(5, 3 * w)],
  };
}

Path dashPath(Path source, LineDash dash, double width) {
  final pattern = dashPattern(dash, width);
  if (pattern.isEmpty) return source;
  final result = Path();
  for (final metric in source.computeMetrics()) {
    var distance = 0.0;
    var index = 0;
    while (distance < metric.length) {
      final length = pattern[index % pattern.length];
      if (index.isEven) {
        result.addPath(
          metric.extractPath(distance, distance + length),
          Offset.zero,
        );
      }
      distance += length;
      index++;
    }
  }
  return result;
}

double arrowHeadSize(double width) => math.max(9, width * 3.2);

/// How far the line must stop short of the tip so it does not poke through.
double arrowHeadInset(ArrowHead head, double width) {
  final size = arrowHeadSize(width);
  return switch (head) {
    ArrowHead.none || ArrowHead.arrow => 0,
    ArrowHead.triangle => size * 0.85,
    ArrowHead.circle => size * 0.7,
    ArrowHead.diamond => size * 1.2,
  };
}

/// Paints an arrowhead whose tip is [tip] and which points away from [from].
void paintArrowHead(
  Canvas canvas,
  ArrowHead head,
  Offset tip,
  Offset from,
  double width,
  Color color,
) {
  if (head == ArrowHead.none || (tip - from).distance == 0) return;
  final size = arrowHeadSize(width);
  final direction = (tip - from) / (tip - from).distance;
  final normal = Offset(-direction.dy, direction.dx);
  final fill = Paint()..color = color;
  final stroke = Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  switch (head) {
    case ArrowHead.none:
      break;
    case ArrowHead.arrow:
      final back = tip - direction * size;
      canvas.drawPath(
        Path()
          ..moveTo(
            (back + normal * size * 0.5).dx,
            (back + normal * size * 0.5).dy,
          )
          ..lineTo(tip.dx, tip.dy)
          ..lineTo(
            (back - normal * size * 0.5).dx,
            (back - normal * size * 0.5).dy,
          ),
        stroke,
      );
    case ArrowHead.triangle:
      final back = tip - direction * size;
      canvas.drawPath(
        Path()..addPolygon([
          tip,
          back + normal * size * 0.45,
          back - normal * size * 0.45,
        ], true),
        fill,
      );
    case ArrowHead.circle:
      canvas.drawCircle(tip - direction * size * 0.35, size * 0.35, fill);
    case ArrowHead.diamond:
      final mid = tip - direction * size * 0.6;
      canvas.drawPath(
        Path()..addPolygon([
          tip,
          mid + normal * size * 0.35,
          tip - direction * size * 1.2,
          mid - normal * size * 0.35,
        ], true),
        fill,
      );
  }
}

double distanceToSegment(Offset point, Offset start, Offset end) {
  final delta = end - start;
  final length = delta.distanceSquared;
  if (length == 0) return (point - start).distance;
  final t =
      (((point - start).dx * delta.dx + (point - start).dy * delta.dy) / length)
          .clamp(0.0, 1.0);
  return (point - (start + delta * t)).distance;
}

double distanceToPolyline(Offset point, List<Offset> polyline) {
  if (polyline.length == 1) return (point - polyline.first).distance;
  var best = double.infinity;
  for (var i = 1; i < polyline.length; i++) {
    best = math.min(
      best,
      distanceToSegment(point, polyline[i - 1], polyline[i]),
    );
  }
  return best;
}

bool _segmentsIntersect(Offset a, Offset b, Offset c, Offset d) {
  double cross(Offset o, Offset p, Offset q) =>
      (p.dx - o.dx) * (q.dy - o.dy) - (p.dy - o.dy) * (q.dx - o.dx);
  final d1 = cross(c, d, a), d2 = cross(c, d, b);
  final d3 = cross(a, b, c), d4 = cross(a, b, d);
  return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) &&
      ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0));
}

double segmentDistance(Offset a, Offset b, Offset c, Offset d) {
  if (_segmentsIntersect(a, b, c, d)) return 0;
  return [
    distanceToSegment(a, c, d),
    distanceToSegment(b, c, d),
    distanceToSegment(c, a, b),
    distanceToSegment(d, a, b),
  ].reduce(math.min);
}

bool hitTestObject(BoardObject object, Offset point, double tolerance) {
  final reach = tolerance + object.width;
  if (!object.bounds
      .inflate(reach + arrowHeadSize(object.width))
      .contains(point)) {
    return false;
  }
  final b = object.bounds;
  // Ink is hit within the tolerance of its visible edge (half the width).
  final edge = tolerance + object.width / 2;
  if (object.kind == ObjectKind.stroke) {
    return distanceToPolyline(point, [
          for (final p in object.points) b.topLeft + p.position,
        ]) <=
        edge;
  }
  if (isLineObject(object)) {
    final polyline = linePolyline(object);
    if (distanceToPolyline(point, polyline) <= edge) return true;
    // Arrowheads are wider than the shaft.
    final size = arrowHeadSize(object.width);
    for (final (head, tip, from) in [
      (
        object.startHead,
        polyline.first,
        polyline.length > 1 ? polyline[1] : polyline.first,
      ),
      (
        object.endHead,
        polyline.last,
        polyline.length > 1 ? polyline[polyline.length - 2] : polyline.last,
      ),
    ]) {
      final length = (tip - from).distance;
      if (head == ArrowHead.none || length == 0) continue;
      final back = tip - (tip - from) / length * size * 1.2;
      if (distanceToSegment(point, tip, back) <= size * 0.5 + tolerance) {
        return true;
      }
    }
    return false;
  }
  if (object.kind == ObjectKind.shape) {
    final path = objectShapePath(object, b.inflate(reach / 2));
    return path == null || path.contains(point);
  }
  return b.inflate(tolerance).contains(point);
}

/// Whether segment [a]–[b] has any part inside [rect] (Liang–Barsky).
bool segmentTouchesRect(Offset a, Offset b, Rect rect) {
  final d = b - a;
  var t0 = 0.0, t1 = 1.0;
  for (final (p, q) in [
    (-d.dx, a.dx - rect.left),
    (d.dx, rect.right - a.dx),
    (-d.dy, a.dy - rect.top),
    (d.dy, rect.bottom - a.dy),
  ]) {
    if (p == 0) {
      if (q < 0) return false;
    } else {
      final t = q / p;
      if (p < 0) {
        if (t > t1) return false;
        if (t > t0) t0 = t;
      } else {
        if (t < t0) return false;
        if (t < t1) t1 = t;
      }
    }
  }
  return true;
}

bool _polylineTouchesRect(List<Offset> points, Rect rect) {
  if (points.length == 1) return segmentTouchesRect(points[0], points[0], rect);
  for (var i = 1; i < points.length; i++) {
    if (segmentTouchesRect(points[i - 1], points[i], rect)) return true;
  }
  return false;
}

/// Whether the drawn geometry of [object] touches [rect] (marquee
/// selection). Strokes, lines and shape outlines are tested by their actual
/// segments, so the empty corners of a diagonal's bounding box do not count.
bool objectTouchesRect(BoardObject object, Rect rect) {
  final b = object.bounds;
  final pad = object.width / 2;
  final head = isLineObject(object) ? arrowHeadSize(object.width) * 0.6 : 0.0;
  if (!b.inflate(pad + head + 1).overlaps(rect)) return false;
  if (rect.inflate(pad + head + 1).contains(b.topLeft) &&
      rect.inflate(pad + head + 1).contains(b.bottomRight)) {
    return true;
  }
  final area = rect.inflate(pad);
  if (object.kind == ObjectKind.stroke && object.points.isNotEmpty) {
    return _polylineTouchesRect([
      for (final p in object.points) b.topLeft + p.position,
    ], area);
  }
  if (isLineObject(object)) {
    final polyline = linePolyline(object);
    if (_polylineTouchesRect(polyline, area)) return true;
    if (object.startHead == ArrowHead.none &&
        object.endHead == ArrowHead.none) {
      return false;
    }
    final size = arrowHeadSize(object.width);
    return (object.startHead != ArrowHead.none &&
            rect.inflate(size * 0.6).contains(polyline.first)) ||
        (object.endHead != ArrowHead.none &&
            rect.inflate(size * 0.6).contains(polyline.last));
  }
  if (object.kind == ObjectKind.shape) {
    final path = objectShapePath(object);
    if (path == null) return true;
    // A marquee inside the shape selects it, like a click does.
    if (path.contains(rect.center)) return true;
    for (final metric in path.computeMetrics()) {
      final step = math.max(1.0, metric.length / 400);
      final outline = <Offset>[
        for (var d = 0.0; d < metric.length; d += step)
          ?metric.getTangentForOffset(d)?.position,
        ?metric.getTangentForOffset(metric.length)?.position,
      ];
      if (outline.isNotEmpty && _polylineTouchesRect(outline, area)) {
        return true;
      }
    }
    return false;
  }
  return true;
}

/// Point on the outline of [target] in the direction of [toward]
/// (connector glue). Elbow lines glue to side midpoints instead. [gap] moves
/// the point outward, e.g. so an arrow tip touches the outline's outer edge.
Offset attachPoint(
  BoardObject target,
  Offset toward, {
  bool elbow = false,
  double gap = 0,
}) {
  final b = target.bounds;
  final center = b.center;
  final delta = toward - center;
  if (elbow) {
    if (delta.dx.abs() * b.height >= delta.dy.abs() * b.width) {
      return delta.dx >= 0
          ? b.centerRight + Offset(gap, 0)
          : b.centerLeft - Offset(gap, 0);
    }
    return delta.dy >= 0
        ? b.bottomCenter + Offset(0, gap)
        : b.topCenter - Offset(0, gap);
  }
  if (delta.distance < 1e-6) return center;
  final path = target.kind == ObjectKind.shape
      ? objectShapePath(target) ?? (Path()..addRect(b))
      : (Path()..addRect(b));
  final direction = delta / delta.distance;
  var inside = 0.0;
  var outside = b.longestSide * 2 + 1;
  if (!path.contains(center)) return center;
  for (var i = 0; i < 24; i++) {
    final mid = (inside + outside) / 2;
    if (path.contains(center + direction * mid)) {
      inside = mid;
    } else {
      outside = mid;
    }
  }
  return center + direction * (outside + gap);
}

/// How far an end with [head] stays outside [target] so that the head
/// touches the outline instead of covering it.
double _headGap(BoardObject line, BoardObject target, ArrowHead head) {
  if (head == ArrowHead.none || target.kind != ObjectKind.shape) return 0;
  return target.width / 2 + (head == ArrowHead.arrow ? line.width / 2 : 0);
}

/// Recomputes the glued ends of [line] against [lookup]. Ends whose target no
/// longer exists are detached in place.
BoardObject resolveConnector(
  BoardObject line,
  BoardObject? Function(String id) lookup,
) {
  if (line.startId == null && line.endId == null) return line;
  final startTarget = line.startId == null ? null : lookup(line.startId!);
  final endTarget = line.endId == null ? null : lookup(line.endId!);
  var result = line.copyWith(startId: startTarget?.id, endId: endTarget?.id);
  final points = lineControlPoints(line);
  var start = points.first;
  var end = points.last;
  final elbow = line.shape == ShapeKind.elbow;
  final hasHandle = line.shape == ShapeKind.curve && points.length >= 3;
  final startRef = endTarget?.bounds.center ?? (hasHandle ? points[1] : end);
  if (startTarget != null) {
    start = attachPoint(
      startTarget,
      startRef,
      elbow: elbow,
      gap: _headGap(line, startTarget, line.startHead),
    );
  }
  final endRef = startTarget?.bounds.center ?? (hasHandle ? points[1] : start);
  if (endTarget != null) {
    end = attachPoint(
      endTarget,
      endRef,
      elbow: elbow,
      gap: _headGap(line, endTarget, line.endHead),
    );
  }
  if (start == points.first && end == points.last) return result;
  final next = <Offset>[start];
  if (hasHandle) {
    final shift = ((start - points.first) + (end - points.last)) / 2;
    next.add(points[1] + shift);
  }
  next.add(end);
  result = withLinePoints(result, next);
  return result;
}

/// Scales [object] from its current bounds into [target].
BoardObject resizeObject(BoardObject object, Rect target) {
  final b = object.bounds;
  final sx = b.width == 0 ? 1.0 : target.width / b.width;
  final sy = b.height == 0 ? 1.0 : target.height / b.height;
  if (object.points.isEmpty) return object.copyWith(bounds: target);
  return object.copyWith(
    bounds: target,
    points: [
      for (final p in object.points)
        InkPoint(
          Offset(p.position.dx * sx, p.position.dy * sy),
          pressure: p.pressure,
          tilt: p.tilt,
          timestamp: p.timestamp,
          device: p.device,
        ),
    ],
  );
}

InkPoint _lerpInk(InkPoint a, InkPoint b, double t, Offset position) =>
    InkPoint(
      position,
      pressure: a.pressure + (b.pressure - a.pressure) * t,
      tilt: a.tilt + (b.tilt - a.tilt) * t,
      timestamp: a.timestamp + ((b.timestamp - a.timestamp) * t).round(),
      device: a.device,
    );

/// Builds a stroke object from world-space points, keeping the style of
/// [template].
BoardObject strokeFromWorld(
  BoardObject template,
  List<InkPoint> world,
  String id,
) {
  final bounds = pointsBounds(world.map((p) => p.position));
  return BoardObject(
    id: id,
    kind: ObjectKind.stroke,
    bounds: bounds,
    layerId: template.layerId,
    color: template.color,
    width: template.width,
    // Pieces of a generated stroke stay linked to the ink it replaced.
    sourceIds: template.sourceIds,
    points: [
      for (final p in world)
        InkPoint(
          p.position - bounds.topLeft,
          pressure: p.pressure,
          tilt: p.tilt,
          timestamp: p.timestamp,
          device: p.device,
        ),
    ],
  );
}

/// Erases the part of [stroke] that lies within [radius] of the eraser
/// segment [a]-[b]. Returns null when the stroke is untouched; otherwise the
/// remaining pieces (possibly none) as new stroke objects.
List<BoardObject>? eraseStroke(
  BoardObject stroke,
  Offset a,
  Offset b,
  double radius,
) {
  if (stroke.kind != ObjectKind.stroke || stroke.points.isEmpty) return null;
  final reach = radius + stroke.width / 2;
  final capsule = Rect.fromPoints(a, b).inflate(reach);
  if (!stroke.bounds.overlaps(capsule) &&
      !capsule.contains(stroke.bounds.topLeft)) {
    return null;
  }
  final origin = stroke.bounds.topLeft;
  final world = [
    for (final p in stroke.points)
      InkPoint(
        origin + p.position,
        pressure: p.pressure,
        tilt: p.tilt,
        timestamp: p.timestamp,
        device: p.device,
      ),
  ];
  // Densify segments near the eraser so the cut is local and precise.
  final step = math.max(radius / 2, 0.5);
  final dense = <InkPoint>[world.first];
  for (var i = 1; i < world.length; i++) {
    final p0 = world[i - 1];
    final p1 = world[i];
    final length = (p1.position - p0.position).distance;
    if (length > step &&
        segmentDistance(p0.position, p1.position, a, b) <= reach) {
      final count = (length / step).ceil();
      for (var k = 1; k < count; k++) {
        final t = k / count;
        dense.add(
          _lerpInk(p0, p1, t, Offset.lerp(p0.position, p1.position, t)!),
        );
      }
    }
    dense.add(p1);
  }
  final keep = [
    for (final p in dense) distanceToSegment(p.position, a, b) > reach,
  ];
  if (keep.every((k) => k)) return null;
  final pieces = <BoardObject>[];
  var run = <InkPoint>[];
  void flush() {
    if (run.length >= 2) pieces.add(strokeFromWorld(stroke, run, newId()));
    run = [];
  }

  for (var i = 0; i < dense.length; i++) {
    if (keep[i]) {
      run.add(dense[i]);
    } else {
      flush();
    }
  }
  flush();
  return pieces;
}
