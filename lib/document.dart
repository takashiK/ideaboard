import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

enum ObjectKind {
  stroke,
  text,
  shape,
  connector,
  image,
  group,
  audio,
  aiResult,
}

/// Shape kinds. Values are persisted by name, so new kinds are only appended.
/// `arrow` is kept for older documents (a straight line with an end arrow).
enum ShapeKind {
  rectangle,
  ellipse,
  triangle,
  diamond,
  line,
  arrow,
  roundedRectangle,
  rightTriangle,
  parallelogram,
  trapezoid,
  pentagon,
  hexagon,
  octagon,
  star,
  plus,
  cloud,
  callout,
  cylinder,
  document,
  terminator,
  predefinedProcess,
  manualInput,
  curve,
  elbow,
  person,
  queue,
}

enum LineDash { solid, dashed, dotted, dashDot, longDash }

enum ArrowHead { none, arrow, triangle, circle, diamond }

/// What an object means in a diagram. Lines with a role keep their geometry
/// derived from the objects they are glued to. Persisted by name (only when
/// set), so new roles are only appended.
enum DiagramRole {
  none,

  /// Mind map branch from parent to child.
  branch,

  /// Flowchart connection, routed around its two shapes.
  flow,

  /// Sequence diagram: header box, its vertical line, a message between two
  /// participants and a loop / opt / alt / par frame.
  participant,
  lifeline,
  message,
  fragment,

  /// Architecture / collaboration diagram: a connection or message between
  /// two components, and a frame around the components of one area.
  link,
  boundary,
}

const _keep = Object();

String newId() {
  final random = math.Random.secure();
  return '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
      '-${random.nextInt(0x7fffffff).toRadixString(36)}';
}

double _number(Object? value) {
  if (value is! num || !value.isFinite || value.abs() > 1e9) {
    throw const FormatException('Invalid or out-of-range coordinate');
  }
  return value.toDouble();
}

String _string(Object? value) {
  if (value is! String) throw const FormatException('Expected a string');
  return value;
}

Map<String, dynamic> _map(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Expected an object');
  }
  return value;
}

List<dynamic> _list(Object? value) {
  if (value is! List<dynamic>) throw const FormatException('Expected a list');
  return value;
}

T _enum<T extends Enum>(List<T> values, Object? name) {
  for (final value in values) {
    if (value.name == name) return value;
  }
  throw FormatException('Unknown value: $name');
}

bool _isColor(Object? value) =>
    value is int && value >= 0 && value <= 0xffffffff;

class InkPoint {
  const InkPoint(
    this.position, {
    this.pressure = 1,
    this.tilt = 0,
    this.timestamp = 0,
    this.device = 'mouse',
  });

  final Offset position;
  final double pressure;
  final double tilt;
  final int timestamp;
  final String device;

  Map<String, dynamic> toJson() => {
    'x': position.dx,
    'y': position.dy,
    'pressure': pressure,
    'tilt': tilt,
    'timestamp': timestamp,
    'device': device,
  };

  factory InkPoint.fromJson(Map<String, dynamic> json) {
    final pressure = _number(json['pressure']);
    if (pressure < 0 || pressure > 1 || json['timestamp'] is! int) {
      throw const FormatException('Invalid ink metadata');
    }
    return InkPoint(
      Offset(_number(json['x']), _number(json['y'])),
      pressure: pressure,
      tilt: _number(json['tilt']),
      timestamp: json['timestamp'] as int,
      device: _string(json['device']),
    );
  }
}

class BoardObject {
  BoardObject({
    required this.id,
    required this.kind,
    required this.bounds,
    this.layerId = 'ink',
    this.color = 0xff27334d,
    this.width = 3,
    this.text = '',
    this.shape = ShapeKind.rectangle,
    List<InkPoint> points = const [],
    this.data,
    List<String> sourceIds = const [],
    List<String> childIds = const [],
    this.fillColor,
    this.textColor = 0xff27334d,
    this.fontSize = 16,
    this.dash = LineDash.solid,
    this.startHead = ArrowHead.none,
    ArrowHead? endHead,
    this.startId,
    this.endId,
    this.role = DiagramRole.none,
  }) : points = List.unmodifiable(points),
       sourceIds = List.unmodifiable(sourceIds),
       childIds = List.unmodifiable(childIds),
       endHead = endHead ?? _defaultEndHead(kind, shape);

  static ArrowHead _defaultEndHead(ObjectKind kind, ShapeKind shape) =>
      kind == ObjectKind.connector || shape == ShapeKind.arrow
      ? ArrowHead.arrow
      : ArrowHead.none;

  final String id;
  final ObjectKind kind;
  final Rect bounds;
  final String layerId;
  final int color;
  final double width;
  final String text;
  final ShapeKind shape;
  final List<InkPoint> points;
  // Binary media is embedded so documents remain portable across devices.
  final String? data;
  final List<String> sourceIds;
  final List<String> childIds;

  /// Fill colour (ARGB) of closed shapes and text boxes; null means no fill.
  final int? fillColor;

  /// Label colour and size of shapes. Text objects use [color] / [width].
  final int textColor;
  final double fontSize;
  final LineDash dash;
  final ArrowHead startHead;
  final ArrowHead endHead;

  /// Objects the start / end of a line is glued to (connectors).
  final String? startId;
  final String? endId;
  final DiagramRole role;

  BoardObject copyWith({
    Rect? bounds,
    String? text,
    int? color,
    double? width,
    String? layerId,
    ShapeKind? shape,
    List<InkPoint>? points,
    List<String>? sourceIds,
    List<String>? childIds,
    Object? fillColor = _keep,
    int? textColor,
    double? fontSize,
    LineDash? dash,
    ArrowHead? startHead,
    ArrowHead? endHead,
    Object? startId = _keep,
    Object? endId = _keep,
  }) => BoardObject(
    id: id,
    kind: kind,
    bounds: bounds ?? this.bounds,
    layerId: layerId ?? this.layerId,
    color: color ?? this.color,
    width: width ?? this.width,
    text: text ?? this.text,
    shape: shape ?? this.shape,
    points: points ?? this.points,
    data: data,
    sourceIds: sourceIds ?? this.sourceIds,
    childIds: childIds ?? this.childIds,
    fillColor: identical(fillColor, _keep) ? this.fillColor : fillColor as int?,
    textColor: textColor ?? this.textColor,
    fontSize: fontSize ?? this.fontSize,
    dash: dash ?? this.dash,
    startHead: startHead ?? this.startHead,
    endHead: endHead ?? this.endHead,
    startId: identical(startId, _keep) ? this.startId : startId as String?,
    endId: identical(endId, _keep) ? this.endId : endId as String?,
    role: role,
  );

  /// Copy with a new identity (used by duplicate / paste / split).
  BoardObject withId(String newId, {String? startId, String? endId}) =>
      BoardObject(
        id: newId,
        kind: kind,
        bounds: bounds,
        layerId: layerId,
        color: color,
        width: width,
        text: text,
        shape: shape,
        points: points,
        data: data,
        sourceIds: sourceIds,
        childIds: childIds,
        fillColor: fillColor,
        textColor: textColor,
        fontSize: fontSize,
        dash: dash,
        startHead: startHead,
        endHead: endHead,
        startId: startId,
        endId: endId,
        role: role,
      );

  BoardObject translated(Offset delta) => copyWith(bounds: bounds.shift(delta));

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'layer': layerId,
    'x': bounds.left,
    'y': bounds.top,
    'w': bounds.width,
    'h': bounds.height,
    'color': color,
    'width': width,
    'text': text,
    'shape': shape.name,
    'points': points.map((p) => p.toJson()).toList(),
    'data': data,
    'sources': sourceIds,
    'children': childIds,
    'fill': fillColor,
    'textColor': textColor,
    'fontSize': fontSize,
    'dash': dash.name,
    'startHead': startHead.name,
    'endHead': endHead.name,
    'startId': startId,
    'endId': endId,
    if (role != DiagramRole.none) 'role': role.name,
  };

  /// [validateData] can be disabled when the media payload is known to be
  /// already validated (e.g. unchanged data of a moved image).
  factory BoardObject.fromJson(
    Map<String, dynamic> json, {
    bool validateData = true,
  }) {
    final w = _number(json['w']);
    final h = _number(json['h']);
    final width = _number(json['width']);
    final color = json['color'];
    if (w < 0 || h < 0 || width <= 0 || width > 100 || !_isColor(color)) {
      throw const FormatException('Invalid object dimensions or style');
    }
    // Style fields were added later; absent keys fall back to defaults.
    final fill = json['fill'];
    final textColor = json['textColor'] ?? 0xff27334d;
    final fontSize = json.containsKey('fontSize')
        ? _number(json['fontSize'])
        : 16.0;
    if ((fill != null && !_isColor(fill)) ||
        !_isColor(textColor) ||
        fontSize < 1 ||
        fontSize > 400) {
      throw const FormatException('Invalid fill, text colour or font size');
    }
    String? optionalId(Object? value) => value == null ? null : _string(value);
    final kind = _enum(ObjectKind.values, json['kind']);
    final shape = _enum(ShapeKind.values, json['shape']);
    final object = BoardObject(
      id: _string(json['id']),
      kind: kind,
      bounds: Rect.fromLTWH(_number(json['x']), _number(json['y']), w, h),
      layerId: _string(json['layer']),
      color: color as int,
      width: width,
      text: _string(json['text']),
      shape: shape,
      points: _list(json['points'])
          .map((p) => InkPoint.fromJson(_map(p)))
          .toList(),
      data: json['data'] == null ? null : _string(json['data']),
      sourceIds: _list(json['sources']).map(_string).toList(),
      childIds: _list(json['children']).map(_string).toList(),
      fillColor: fill as int?,
      textColor: textColor as int,
      fontSize: fontSize,
      dash: json.containsKey('dash')
          ? _enum(LineDash.values, json['dash'])
          : LineDash.solid,
      startHead: json.containsKey('startHead')
          ? _enum(ArrowHead.values, json['startHead'])
          : ArrowHead.none,
      endHead: json.containsKey('endHead')
          ? _enum(ArrowHead.values, json['endHead'])
          : null,
      startId: optionalId(json['startId']),
      endId: optionalId(json['endId']),
      role: json['role'] == null
          ? DiagramRole.none
          : _enum(DiagramRole.values, json['role']),
    );
    if (object.id.isEmpty ||
        (object.kind == ObjectKind.stroke && object.points.isEmpty)) {
      throw const FormatException('Object has no ID or stroke points');
    }
    if (validateData && object.data != null) base64Decode(object.data!);
    if ((object.kind == ObjectKind.image || object.kind == ObjectKind.audio) &&
        (object.data == null || object.data!.isEmpty)) {
      throw const FormatException('Media object has no data');
    }
    return object;
  }
}

class BoardLayer {
  const BoardLayer(
    this.id,
    this.name, {
    this.visible = true,
    this.locked = false,
  });
  final String id;
  final String name;
  final bool visible;
  final bool locked;

  BoardLayer copyWith({bool? visible, bool? locked}) => BoardLayer(
    id,
    name,
    visible: visible ?? this.visible,
    locked: locked ?? this.locked,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'visible': visible,
    'locked': locked,
  };
  factory BoardLayer.fromJson(Map<String, dynamic> json) {
    if (json['visible'] is! bool || json['locked'] is! bool) {
      throw const FormatException('Invalid layer flags');
    }
    return BoardLayer(
      _string(json['id']),
      _string(json['name']),
      visible: json['visible'] as bool,
      locked: json['locked'] as bool,
    );
  }
}

class BoardPage {
  BoardPage({
    required this.id,
    required this.name,
    List<BoardObject> objects = const [],
    List<BoardLayer> layers = const [BoardLayer('ink', 'メインレイヤー')],
  }) : objects = List.unmodifiable(objects),
       layers = List.unmodifiable(layers);
  final String id;
  final String name;
  final List<BoardObject> objects;
  final List<BoardLayer> layers;

  BoardPage copyWith({
    String? name,
    List<BoardObject>? objects,
    List<BoardLayer>? layers,
  }) => BoardPage(
    id: id,
    name: name ?? this.name,
    objects: objects ?? this.objects,
    layers: layers ?? this.layers,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'objects': objects.map((o) => o.toJson()).toList(),
    'layers': layers.map((l) => l.toJson()).toList(),
  };

  factory BoardPage.fromJson(Map<String, dynamic> json) => BoardPage(
    id: _string(json['id']),
    name: _string(json['name']),
    objects: _list(json['objects'])
        .map((o) => BoardObject.fromJson(_map(o)))
        .toList(),
    layers: _list(json['layers'])
        .map((l) => BoardLayer.fromJson(_map(l)))
        .toList(),
  );
}

class BoardDocument {
  BoardDocument({
    required this.id,
    required this.name,
    required List<BoardPage> pages,
    required this.updatedAt,
    this.revision = 0,
  }) : assert(pages.isNotEmpty),
       pages = List.unmodifiable(pages);
  final String id;
  final String name;
  final List<BoardPage> pages;
  final DateTime updatedAt;
  final int revision;

  factory BoardDocument.empty({String name = '無題のボード'}) => BoardDocument(
    id: newId(),
    name: name,
    pages: [BoardPage(id: newId(), name: 'ページ 1')],
    updatedAt: DateTime.now(),
  );

  BoardDocument copyWith({
    String? name,
    List<BoardPage>? pages,
    int? revision,
  }) => BoardDocument(
    id: id,
    name: name ?? this.name,
    pages: List.unmodifiable(pages ?? this.pages),
    updatedAt: DateTime.now(),
    revision: revision ?? this.revision,
  );

  String encode() => jsonEncode({
    'format': 'ideaboard',
    'version': 1,
    'id': id,
    'name': name,
    'revision': revision,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'pages': pages.map((p) => p.toJson()).toList(),
  });

  factory BoardDocument.decode(String source) {
    final json = _map(jsonDecode(source));
    if (json['format'] != 'ideaboard' || json['version'] != 1) {
      throw const FormatException('Unsupported IdeaBoard format/version');
    }
    final pages = _list(json['pages'])
        .map((p) => BoardPage.fromJson(_map(p)))
        .toList();
    final id = _string(json['id']);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id) ||
        pages.isEmpty ||
        json['revision'] is! int ||
        (json['revision'] as int) < 0) {
      throw const FormatException('Invalid document ID, pages or revision');
    }
    void unique(Iterable<String> ids) {
      final list = ids.toList();
      if (list.any((id) => id.isEmpty) || list.toSet().length != list.length) {
        throw const FormatException('Empty or duplicate IDs');
      }
    }

    unique(pages.map((p) => p.id));
    unique(pages.expand((p) => p.objects.map((o) => o.id)));
    for (final page in pages) {
      unique(page.layers.map((l) => l.id));
      if (page.layers.isEmpty) {
        throw const FormatException('Page has no layers');
      }
      final layerIds = page.layers.map((l) => l.id).toSet();
      final objectIds = page.objects.map((o) => o.id).toSet();
      for (final object in page.objects) {
        if (!layerIds.contains(object.layerId) ||
            !object.sourceIds.every(objectIds.contains) ||
            !object.childIds.every(objectIds.contains) ||
            object.childIds.contains(object.id)) {
          throw const FormatException('Invalid object references');
        }
        for (final target in [object.startId, object.endId]) {
          if (target != null &&
              (target == object.id || !objectIds.contains(target))) {
            throw const FormatException('Invalid connector attachment');
          }
        }
      }
    }
    return BoardDocument(
      id: id,
      name: _string(json['name']),
      pages: List.unmodifiable(pages),
      revision: json['revision'] as int,
      updatedAt: DateTime.parse(_string(json['updatedAt'])),
    );
  }
}

class SpatialIndex {
  static const double cellSize = 512;
  final Map<(int, int), Set<String>> _cells = {};
  final Map<String, BoardObject> _objects = {};
  final Set<String> _large = {};
  final Map<String, int> _order = {};

  void rebuild(Iterable<BoardObject> objects) {
    _cells.clear();
    _objects.clear();
    _large.clear();
    _order.clear();
    for (final object in objects) {
      _order[object.id] = _order.length;
      _objects[object.id] = object;
      final bounds = object.bounds.inflate(object.width + 8);
      final left = (bounds.left / cellSize).floor();
      final right = (bounds.right / cellSize).floor();
      final top = (bounds.top / cellSize).floor();
      final bottom = (bounds.bottom / cellSize).floor();
      if ((right - left + 1) * (bottom - top + 1) > 256) {
        _large.add(object.id);
        continue;
      }
      for (var x = left; x <= right; x++) {
        for (var y = top; y <= bottom; y++) {
          (_cells[(x, y)] ??= {}).add(object.id);
        }
      }
    }
  }

  Set<String> query(Rect area) {
    final result = <String>{..._large};
    final left = (area.left / cellSize).floor();
    final right = (area.right / cellSize).floor();
    final top = (area.top / cellSize).floor();
    final bottom = (area.bottom / cellSize).floor();
    if ((right - left + 1) * (bottom - top + 1) > 4096) {
      result.addAll(_objects.keys);
    } else {
      for (var x = left; x <= right; x++) {
        for (var y = top; y <= bottom; y++) {
          result.addAll(_cells[(x, y)] ?? const {});
        }
      }
    }
    result.removeWhere(
      (id) =>
          !_objects[id]!.bounds.inflate(_objects[id]!.width + 8).overlaps(area),
    );
    return result;
  }

  BoardObject? operator [](String id) => _objects[id];

  List<BoardObject> queryObjects(Rect area) {
    final ids = query(area).toList()
      ..sort((a, b) => _order[a]!.compareTo(_order[b]!));
    return ids.map((id) => _objects[id]!).toList();
  }
}
