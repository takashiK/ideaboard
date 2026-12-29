import 'dart:math' as math;

import 'package:flutter/painting.dart';

import 'document.dart';
import 'shape_geometry.dart';

/// Structure, inference and layout behind the diagram tool. Everything here
/// is pure: it reads the objects of a page and returns a [DiagramEdit].
///
/// The diagram itself is not stored separately. Shapes are the nodes and
/// glued lines the edges, so diagrams made by hand or by AI work as well.
enum DiagramKind {
  mindMap('マインドマップ'),
  flowchart('フロー'),
  sequence('シーケンス'),
  architecture('構成図');

  const DiagramKind(this.label);
  final String label;
}

/// Side of the parent a new node is on.
enum DiagramSide { left, right, down }

enum InkAction { setText, addLabel, node, participant, message }

/// What handwriting at some place means.
class InkTarget {
  const InkTarget(
    this.action, {
    this.id,
    this.toId,
    this.side,
    this.anchor,
    this.splitEdge,
  });
  final InkAction action;

  /// The object that gets the text (or another line of it), the parent of a new node, or the sender
  /// of a new message.
  final String? id;
  final String? toId;
  final DiagramSide? side;

  /// Where the edge of a new node facing its parent goes (its centre when
  /// there is no [side]).
  final Offset? anchor;

  /// Edge a new node is inserted into.
  final String? splitEdge;
}

/// A dashed place on the canvas inviting to write the next element.
class DiagramSlot {
  const DiagramSlot(this.rect, this.label, this.target);
  final Rect rect;
  final String label;
  final InkTarget target;
}

/// Hints the canvas paints on top of the board while the tool is active.
class DiagramOverlay {
  const DiagramOverlay({
    this.ink = const [],
    this.slots = const [],
    this.links = const [],
    this.focus,
    this.target,
    this.row,
  });

  /// Handwriting that has not become an element yet.
  final List<BoardObject> ink;
  final List<DiagramSlot> slots;

  /// Connections that will be made for the pending ink.
  final List<(Offset, Offset)> links;
  final Rect? focus;
  final Rect? target;

  /// Next free message row of a sequence diagram.
  final (Offset, Offset)? row;
}

/// Changes to a page, applied as one undo step.
class DiagramEdit {
  const DiagramEdit({
    this.added = const [],
    this.replaced = const {},
    this.removed = const {},
    this.behind = const {},
    this.inked = const {},
    this.focus,
  });
  final List<BoardObject> added;
  final Map<String, BoardObject> replaced;
  final Set<String> removed;

  /// Added objects that go below everything else.
  final Set<String> behind;

  /// Objects made from the handwriting.
  final Set<String> inked;
  final String? focus;
  bool get isEmpty => added.isEmpty && replaced.isEmpty && removed.isEmpty;
}

const mindMapPalette = [
  0xff6366f1,
  0xff0ea5e9,
  0xff10b981,
  0xfff59e0b,
  0xffef4444,
  0xffa855f7,
  0xff14b8a6,
  0xffec4899,
];

const fragmentOperators = ['loop', 'opt', 'alt', 'par'];
const _baseFont = 18.0;

double fontOf(BoardObject o) =>
    o.kind == ObjectKind.text ? o.width : o.fontSize;

double messageRow(BoardObject message) => lineControlPoints(message).first.dy;

bool isReturnMessage(BoardObject message) => message.dash != LineDash.solid;

Size measureLabel(String text, double fontSize, {double maxWidth = 240}) {
  final painter = TextPainter(
    text: TextSpan(
      text: text.isEmpty ? ' ' : text,
      style: TextStyle(fontSize: fontSize),
    ),
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: maxWidth);
  final size = Size(painter.width.ceilToDouble(), painter.height);
  painter.dispose();
  return size;
}

/// Size of a [shape] that comfortably holds [text].
Size nodeSize(ShapeKind shape, String text, double fontSize) {
  final u = fontSize / _baseFont;
  final t = measureLabel(text, fontSize, maxWidth: 220 * u);
  final size = switch (shape) {
    ShapeKind.roundedRectangle => Size(t.width + 28 * u, t.height + 16 * u),
    ShapeKind.diamond => Size(t.width * 1.6 + 56 * u, t.height * 1.6 + 44 * u),
    ShapeKind.ellipse => Size(
      t.width * 1.42 + 24 * u,
      t.height * 1.42 + 20 * u,
    ),
    ShapeKind.terminator => Size(
      t.width + t.height + 28 * u,
      t.height + 22 * u,
    ),
    ShapeKind.parallelogram => Size(
      t.width + (t.height + 24 * u) * 1.2 + 16 * u,
      t.height + 24 * u,
    ),
    ShapeKind.cylinder => Size(t.width + 36 * u, t.height * 1.6 + 36 * u),
    ShapeKind.rectangle => Size(t.width + 32 * u, t.height + 24 * u),
    ShapeKind.person => Size(t.width + 36 * u, (t.height + 14 * u) / 0.58),
    ShapeKind.cloud => Size(
      t.width * 1.3 + 40 * u,
      math.max(t.height * 2 + 24 * u, (t.width * 1.3 + 40 * u) * 0.5),
    ),
    ShapeKind.queue => Size(t.width + 60 * u, t.height + 24 * u),
    _ => Size(t.width * 1.6 + 32 * u, t.height * 2 + 24 * u),
  };
  final min = shape == ShapeKind.roundedRectangle ? 56 * u : 104 * u;
  // Labels are laid out 8 world units inside the outline at any font size.
  return Size(math.max(min, size.width) + 2, size.height);
}

/// Shape a flowchart step gets from its wording.
ShapeKind flowShapeFor(String text) {
  final t = text.trim();
  if (RegExp(r'([?？]|(する|した|ある|いる|ない|です|ます|できる|済み|どう|否)か)$').hasMatch(t)) {
    return ShapeKind.diamond;
  }
  if (RegExp(
    r'^(開始|スタート|はじめ|始め|終了|終わり|おわり|エンド|start|end|begin|stop|finish)$',
    caseSensitive: false,
  ).hasMatch(t)) {
    return ShapeKind.terminator;
  }
  if (RegExp(r'(入力|出力)$').hasMatch(t)) return ShapeKind.parallelogram;
  if (RegExp(r'(DB|データベース)$', caseSensitive: false).hasMatch(t)) {
    return ShapeKind.cylinder;
  }
  return ShapeKind.rectangle;
}

/// Shape a component of an architecture diagram gets from its name.
ShapeKind componentShapeFor(String text) {
  bool ends(String words) =>
      RegExp('($words)\$', caseSensitive: false).hasMatch(text.trim());
  if (ends(
    'ユーザー?|利用者|顧客|お客様|管理者|担当者|オペレーター?|'
    r'\b(users?|admin|actor|customer)',
  )) {
    return ShapeKind.person;
  }
  if (ends(
    'DB|データベース|ストレージ|キャッシュ|バケット|S3|Redis|MySQL|'
    'Postgres(ql)?|Oracle|BigQuery|RDS|database|storage|cache|bucket',
  )) {
    return ShapeKind.cylinder;
  }
  if (ends('キュー|トピック|queue|topic|SQS|Kafka|RabbitMQ')) {
    return ShapeKind.queue;
  }
  if (RegExp(
    r'^(外部|(インターネット|クラウド|internet|cloud|web|CDN)$)',
    caseSensitive: false,
  ).hasMatch(text.trim())) {
    return ShapeKind.cloud;
  }
  return ShapeKind.rectangle;
}

/// Sequence number written in front of a message ("2: login").
final _numbered = RegExp(r'^(\d{1,2})\s*[:：.．]\s*(?=\D)');

int? messageNumber(String line) =>
    int.tryParse(_numbered.firstMatch(line)?.group(1) ?? '');
String messageBody(String line) => line.replaceFirst(_numbered, '');

/// Title of a frame for the handwritten condition [text].
String fragmentTitle(String text, String current) {
  final t = text.trim();
  final written = RegExp(
    r'^(loop|opt|alt|par)\b\s*',
    caseSensitive: false,
  ).firstMatch(t);
  final condition = written == null ? t : t.substring(written.end).trim();
  final operator = written != null
      ? written.group(1)!.toLowerCase()
      : RegExp(r'繰り?返|ごと|毎|\d+回|まで|ループ').hasMatch(t)
      ? 'loop'
      : RegExp(r'もし|場合|なら|とき|時$|[?？]$').hasMatch(t)
      ? 'opt'
      : fragmentOperator(current);
  return condition.isEmpty ? operator : '$operator [$condition]';
}

String fragmentOperator(String title) => fragmentOperators.firstWhere(
  (o) => title.startsWith(o),
  orElse: () => fragmentOperators.first,
);

/// Nodes and connections found among the objects of a page.
class DiagramModel {
  DiagramModel(Iterable<BoardObject> objects) {
    final lines = <BoardObject>[];
    for (final o in objects) {
      switch (o.role) {
        case DiagramRole.participant:
          participants.add(o);
        case DiagramRole.lifeline:
          lifelines.add(o);
        case DiagramRole.message:
          messages.add(o);
        case DiagramRole.fragment:
          fragments.add(o);
        case DiagramRole.boundary:
          boundaries.add(o);
        case DiagramRole.none ||
            DiagramRole.branch ||
            DiagramRole.flow ||
            DiagramRole.link:
          if (isLineObject(o)) {
            if (o.startId != null && o.endId != null) lines.add(o);
          } else if (isClosedShape(o) || o.kind == ObjectKind.text) {
            nodes[o.id] = o;
          }
      }
    }
    for (final line in lines) {
      if (nodes[line.startId] == null || nodes[line.endId] == null) {
        if (component(line.startId) != null && component(line.endId) != null) {
          _frameEdges.add(line);
        }
        continue;
      }
      edges.add(line);
      (_outgoing[line.startId!] ??= []).add(line);
      (_incoming[line.endId!] ??= []).add(line);
    }
    participants.sort(
      (a, b) => a.bounds.center.dx.compareTo(b.bounds.center.dx),
    );
    messages.sort((a, b) => messageRow(a).compareTo(messageRow(b)));
  }

  final Map<String, BoardObject> nodes = {};
  final List<BoardObject> edges = [];
  final List<BoardObject> participants = [];
  final List<BoardObject> lifelines = [];
  final List<BoardObject> messages = [];
  final List<BoardObject> fragments = [];
  final List<BoardObject> boundaries = [];
  final List<BoardObject> _frameEdges = [];

  /// Edges including those that end at a boundary.
  List<BoardObject> get connections => [...edges, ..._frameEdges];

  /// The node or boundary [id].
  BoardObject? component(String? id) =>
      nodes[id] ?? boundaries.where((b) => b.id == id).firstOrNull;

  /// Smallest boundary whose border is at [point].
  BoardObject? boundaryAt(Offset point, double tolerance) {
    BoardObject? best;
    for (final o in boundaries) {
      if (o.bounds.inflate(tolerance).contains(point) &&
          !o.bounds.deflate(tolerance).contains(point) &&
          (best == null || _area(o.bounds) < _area(best.bounds))) {
        best = o;
      }
    }
    return best;
  }

  /// Nodes and smaller boundaries whose middle is inside [frame].
  List<BoardObject> contentsOf(Rect frame) => [
    for (final o in [...nodes.values, ...boundaries])
      if (frame.contains(o.bounds.center) && _area(o.bounds) < _area(frame)) o,
  ];
  final Map<String, List<BoardObject>> _outgoing = {};
  final Map<String, List<BoardObject>> _incoming = {};

  List<BoardObject> outgoing(String id) => _outgoing[id] ?? const [];
  List<BoardObject> incoming(String id) => _incoming[id] ?? const [];

  BoardObject? parentOf(String id) => nodes[incoming(id).firstOrNull?.startId];
  List<BoardObject> childrenOf(String id) => [
    for (final e in outgoing(id)) nodes[e.endId]!,
  ];

  BoardObject? participant(String? id) =>
      participants.where((p) => p.id == id).firstOrNull;

  /// Bottom edge of the header boxes.
  double get headerBottom =>
      participants.map((p) => p.bounds.bottom).reduce(math.max);

  /// Which side of its parent [id] is on; null for a root.
  DiagramSide? sideOf(String id) {
    final parent = parentOf(id);
    if (parent == null) return null;
    return nodes[id]!.bounds.center.dx >= parent.bounds.center.dx
        ? DiagramSide.right
        : DiagramSide.left;
  }

  /// [id] and everything below it.
  Set<String> subtree(String id) {
    final result = {id};
    final queue = [id];
    while (queue.isNotEmpty) {
      for (final e in outgoing(queue.removeLast())) {
        if (result.add(e.endId!)) queue.add(e.endId!);
      }
    }
    return result;
  }

  /// Smallest node or header at [point].
  BoardObject? boxAt(Offset point, double tolerance) {
    BoardObject? best;
    for (final o in [...nodes.values, ...participants]) {
      if (o.bounds.inflate(tolerance).contains(point) &&
          (best == null || _area(o.bounds) < _area(best.bounds))) {
        best = o;
      }
    }
    return best;
  }

  /// Box or connection at [point].
  BoardObject? itemAt(Offset point, double tolerance) {
    final box = boxAt(point, tolerance / 2);
    if (box != null) return box;
    for (final line in [...messages, ...connections]) {
      if (labelRect(line)?.inflate(tolerance / 2).contains(point) ?? false) {
        return line;
      }
    }
    for (final o in [
      ...messages,
      ...connections,
      ...fragments,
      ...boundaries,
    ]) {
      if (hitTestObject(o, point, tolerance)) return o;
    }
    return null;
  }

  static Rect? labelRect(BoardObject line) => line.text.isEmpty
      ? null
      : lineLabelRect(
          line,
          linePolyline(line),
          measureLabel(line.text, line.fontSize),
        );

  /// Whether a message [from] → [to] at [row] answers an earlier call.
  bool isAnswer(String from, String to, double row) {
    final open = <(String, String)>[];
    for (final m in messages) {
      if (messageRow(m) >= row) break;
      if (m.startId == null || m.endId == null || m.startId == m.endId) {
        continue;
      }
      if (isReturnMessage(m)) {
        final call = open.lastIndexOf((m.endId!, m.startId!));
        if (call >= 0) open.removeAt(call);
      } else {
        open.add((m.startId!, m.endId!));
      }
    }
    return open.contains((to, from));
  }
}

double _area(Rect r) => r.width * r.height;

double _overlap(Rect a, Rect b) {
  final i = a.intersect(b);
  return i.width <= 0 || i.height <= 0 ? 0 : _area(i);
}

/// Font of a new element: that of its neighbour, or else readable at the
/// current zoom ([px] world units per pixel).
double diagramFont(DiagramModel model, double px, {BoardObject? near}) {
  final like =
      near ??
      model.participants.firstOrNull ??
      model.nodes.values
          .where((n) => model.outgoing(n.id).isNotEmpty)
          .lastOrNull;
  return like == null
      ? (_baseFont * px).clamp(6.0, 96.0).roundToDouble()
      : fontOf(like);
}

/// Where the next elements would naturally be written around [focus].
List<DiagramSlot> diagramSlots(
  DiagramKind kind,
  DiagramModel model,
  String? focus,
  double px,
) {
  final slots = <DiagramSlot>[];
  final size = Size(168, 56) * px;
  if (kind == DiagramKind.sequence) {
    if (model.participants.isEmpty) return slots;
    final last = model.participants.last.bounds;
    final u = fontOf(model.participants.last) / _baseFont;
    slots.add(
      DiagramSlot(
        Rect.fromLTWH(
          last.right + 48 * u,
          last.center.dy - size.height / 2,
          size.width,
          size.height,
        ),
        '参加者',
        InkTarget(
          InkAction.participant,
          anchor: Offset(last.right + 48 * u, last.center.dy),
        ),
      ),
    );
    return slots;
  }
  if (kind == DiagramKind.architecture) {
    final area = model.boundaries.where((b) => b.id == focus).firstOrNull;
    if (area != null && area.text.isEmpty) {
      slots.add(
        DiagramSlot(
          Rect.fromLTWH(
            area.bounds.left,
            area.bounds.top - 48 * px,
            size.width,
            44 * px,
          ),
          '領域名',
          InkTarget(InkAction.setText, id: area.id),
        ),
      );
    }
    final link = model.connections.where((e) => e.id == focus).firstOrNull;
    if (link != null && link.text.isEmpty) {
      slots.add(
        DiagramSlot(
          lineLabelRect(link, linePolyline(link), Size(120, 40) * px),
          '内容',
          InkTarget(InkAction.addLabel, id: link.id),
        ),
      );
    }
    return slots;
  }
  final node = model.nodes[focus];
  if (node == null) return slots;
  final b = node.bounds;
  final u = fontOf(node) / _baseFont;
  Rect free(Rect r) {
    for (var i = 0; i < 20; i++) {
      final hit = [
        for (final n in model.nodes.values)
          if (!_contains(n.bounds, r)) n.bounds,
        for (final s in slots) s.rect,
      ].where((o) => o.overlaps(r)).firstOrNull;
      if (hit == null) break;
      r = r.translate(0, hit.bottom + 12 * u - r.top);
    }
    return r;
  }

  void add(
    double edge,
    double top,
    DiagramSide side,
    String label,
    String parent, {
    double? row,
  }) {
    final rect = free(
      Rect.fromLTWH(
        switch (side) {
          DiagramSide.right => edge,
          DiagramSide.left => edge - size.width,
          DiagramSide.down => edge - size.width / 2,
        },
        top,
        size.width,
        size.height,
      ),
    );
    final moved = rect.top - top;
    slots.add(
      DiagramSlot(
        rect,
        label,
        InkTarget(
          InkAction.node,
          id: parent,
          side: side,
          anchor: Offset(
            edge,
            side == DiagramSide.down
                ? rect.top
                : moved == 0 && row != null
                ? row
                : rect.top +
                      nodeSize(ShapeKind.roundedRectangle, '', 18 * u).height /
                          2,
          ),
        ),
      ),
    );
  }

  if (kind == DiagramKind.mindMap) {
    final ownSide = model.sideOf(node.id);
    void below(BoardObject parent, DiagramSide side, String label) {
      final right = side == DiagramSide.right;
      final siblings = [
        for (final c in model.childrenOf(parent.id))
          if (model.sideOf(c.id) == side) c.bounds,
      ];
      if (siblings.isEmpty) {
        final p = parent.bounds;
        add(
          right ? p.right + 56 * u : p.left - 56 * u,
          p.center.dy - size.height / 2,
          side,
          label,
          parent.id,
          row: p.center.dy,
        );
        return;
      }
      add(
        right
            ? siblings.map((s) => s.left).reduce(math.min)
            : siblings.map((s) => s.right).reduce(math.max),
        siblings.map((s) => s.bottom).reduce(math.max) + 14 * u,
        side,
        label,
        parent.id,
      );
    }

    for (final side in [
      if (ownSide != DiagramSide.left) DiagramSide.right,
      if (ownSide != DiagramSide.right) DiagramSide.left,
    ]) {
      below(node, side, '枝');
    }
    if (ownSide != null) {
      below(model.parentOf(node.id)!, ownSide, '並列');
    }
    return slots;
  }

  final next = model.childrenOf(node.id);
  if (node.shape == ShapeKind.diamond) {
    if (next.length > 1) return slots;
    final down = next.any((n) => n.bounds.top >= b.bottom);
    if (!down) {
      add(
        b.center.dx,
        b.bottom + 48 * u,
        DiagramSide.down,
        decisionLabel(model, node.id, DiagramSide.down),
        node.id,
      );
    }
    if (next.length == (down ? 1 : 0)) {
      add(
        b.right + 64 * u,
        b.center.dy - size.height / 2,
        DiagramSide.right,
        decisionLabel(model, node.id, DiagramSide.right),
        node.id,
        row: b.center.dy,
      );
    }
  } else if (next.isEmpty) {
    add(b.center.dx, b.bottom + 40 * u, DiagramSide.down, '次の処理', node.id);
  }
  return slots;
}

bool _contains(Rect outer, Rect inner) =>
    outer.contains(inner.topLeft) && outer.contains(inner.bottomRight);

/// Yes below, No sideways, unless that answer is already taken.
String decisionLabel(DiagramModel model, String id, DiagramSide? side) {
  final used = {for (final e in model.outgoing(id)) e.text};
  final order = side == DiagramSide.down || side == null
      ? const ['Yes', 'No']
      : const ['No', 'Yes'];
  return order.where((l) => !used.contains(l)).firstOrNull ?? '';
}

/// Decides what handwriting covering [ink] is, from where it was written.
/// An explicitly drawn [branch] or tapped ([armed]) object wins over slots,
/// and slots win over proximity.
InkTarget inferTarget(
  DiagramKind kind,
  DiagramModel model,
  Rect ink, {
  String? focus,
  bool armed = false,
  (String, Offset)? branch,
  List<DiagramSlot> slots = const [],
  double px = 1,
}) {
  final center = ink.center;
  final box = model.boxAt(center, 0);
  if (box != null) {
    // Large shapes around the writing are containers, not labels to change.
    final fills = box.text.isEmpty
        ? _area(box.bounds) <= math.max(_area(ink), 1600 * px * px) * 40
        : _overlap(box.bounds, ink) >= _area(box.bounds) * 0.35;
    if (fills) return InkTarget(InkAction.setText, id: box.id);
  }
  if (kind == DiagramKind.sequence) {
    return _sequenceTarget(model, ink, focus: focus, armed: armed);
  }
  if (kind == DiagramKind.architecture) {
    return _componentTarget(
      model,
      ink,
      focus: focus,
      armed: armed,
      from: branch?.$1,
      slots: slots,
      px: px,
    );
  }

  InkTarget childOf(BoardObject parent, {DiagramSide? side, String? split}) {
    final p = parent.bounds;
    side ??= kind == DiagramKind.mindMap
        ? model.sideOf(parent.id) ??
              (center.dx >= p.center.dx ? DiagramSide.right : DiagramSide.left)
        : ink.left >= p.right && center.dy < p.bottom + p.height / 2
        ? DiagramSide.right
        : ink.right <= p.left && center.dy < p.bottom + p.height / 2
        ? DiagramSide.left
        : DiagramSide.down;
    // A drawn branch may point against the usual direction.
    if (kind == DiagramKind.mindMap) {
      if (ink.left >= p.right) side = DiagramSide.right;
      if (ink.right <= p.left) side = DiagramSide.left;
    }
    return InkTarget(
      InkAction.node,
      id: parent.id,
      side: side,
      splitEdge: split,
      anchor: switch (side) {
        DiagramSide.right => Offset(ink.left, center.dy),
        DiagramSide.left => Offset(ink.right, center.dy),
        DiagramSide.down => Offset(center.dx, ink.top),
      },
    );
  }

  final from = model.nodes[branch?.$1];
  if (from != null) return childOf(from);
  if (armed && focus != null) {
    if (model.edges.any((e) => e.id == focus)) {
      return InkTarget(InkAction.setText, id: focus);
    }
    final node = model.nodes[focus];
    if (node != null) return childOf(node);
  }
  if (kind == DiagramKind.flowchart) {
    for (final edge in model.edges) {
      if (!objectTouchesRect(edge, ink)) continue;
      final parent = model.nodes[edge.startId]!;
      return parent.shape == ShapeKind.diamond
          ? InkTarget(InkAction.setText, id: edge.id)
          : childOf(parent, side: DiagramSide.down, split: edge.id);
    }
  }
  for (final slot in slots) {
    if (slot.rect.contains(center)) return slot.target;
  }

  BoardObject? parent;
  DiagramSide? side;
  var best = double.infinity;
  var distance = double.infinity;
  for (final node in model.nodes.values) {
    final n = node.bounds;
    if (n.contains(center)) continue;
    // Being level with a node says more than being close to it, so [off]
    // counts double. The focus only decides between similar places.
    void offer(double along, double off, BoardObject to, DiagramSide at) {
      if (along < -10 * px) return;
      final gap = math.max(0.0, along);
      // Side by side in one row is the clearest sign of all.
      final level =
          at != DiagramSide.down && to == node && off <= ink.height / 3;
      final cost =
          (gap * (level ? 0.6 : 1) + 2 * off) * (node.id == focus ? 0.8 : 1);
      if (cost >= best) return;
      best = cost;
      distance = gap + off;
      parent = to;
      side = at;
    }

    final dy = (center.dy - n.center.dy).abs();
    final toRight = ink.left - n.right, toLeft = n.left - ink.right;
    if (kind == DiagramKind.mindMap) {
      final own = model.sideOf(node.id);
      if (own != DiagramSide.left) offer(toRight, dy, node, DiagramSide.right);
      if (own != DiagramSide.right) offer(toLeft, dy, node, DiagramSide.left);
      if (own != null) {
        // Written in line with a sibling, above or below it.
        final align = own == DiagramSide.right
            ? (ink.left - n.left).abs()
            : (ink.right - n.right).abs();
        offer(
          math.max(ink.top - n.bottom, n.top - ink.bottom),
          align / 2,
          model.parentOf(node.id)!,
          own,
        );
      }
      continue;
    }
    final decision = node.shape == ShapeKind.diamond;
    final full = model.outgoing(node.id).length >= (decision ? 2 : 1);
    final taken = full ? 120 * px : 0.0;
    final detour = taken + (decision ? 0 : 60 * px);
    // Added only to real gaps, so overlaps stay excluded.
    double via(double gap, double extra) => gap < -10 * px ? gap : gap + extra;
    offer(
      via(ink.top - n.bottom, taken),
      (center.dx - n.center.dx).abs(),
      node,
      DiagramSide.down,
    );
    offer(via(toRight, detour), dy, node, DiagramSide.right);
    offer(via(toLeft, detour), dy, node, DiagramSide.left);
  }
  final found = parent;
  final reach = found == null
      ? 0.0
      : math.max(220 * px, 260 * fontOf(found) / _baseFont);
  if (found != null && distance <= reach) return childOf(found, side: side);
  return InkTarget(InkAction.node, anchor: center);
}

/// Components may be written anywhere: being near another one means nothing,
/// only a line or a tap connects. Writing beside a line labels it.
InkTarget _componentTarget(
  DiagramModel model,
  Rect ink, {
  required double px,
  required List<DiagramSlot> slots,
  String? focus,
  bool armed = false,
  String? from,
}) {
  final center = ink.center;
  InkTarget node([String? parent]) =>
      InkTarget(InkAction.node, id: parent, anchor: center);
  if (model.nodes.containsKey(from)) return node(from);
  final links = model.connections;
  if (armed && focus != null) {
    if (model.nodes.containsKey(focus)) return node(focus);
    if (model.component(focus) != null || links.any((e) => e.id == focus)) {
      return InkTarget(InkAction.setText, id: focus);
    }
  }
  for (final slot in slots) {
    if (slot.rect.contains(center)) return slot.target;
  }
  for (final area in model.boundaries) {
    final b = area.bounds;
    final title = area.text.isEmpty
        ? Rect.fromLTRB(b.left, b.top - 48 * px, b.right, b.top + 44 * px)
        : fragmentTitleRect(area);
    if (title.contains(center)) {
      return InkTarget(InkAction.setText, id: area.id);
    }
  }
  for (final link in links) {
    if (DiagramModel.labelRect(link)?.inflate(4 * px).contains(center) ??
        false) {
      return InkTarget(InkAction.setText, id: link.id);
    }
  }
  BoardObject? beside;
  var best = double.infinity;
  for (final link in links) {
    // The line just drawn is waiting for its label.
    final waiting = link.id == focus && link.text.isEmpty;
    if (!objectTouchesRect(link, ink.inflate((waiting ? 40 : 12) * px))) {
      continue;
    }
    final d = waiting ? -1.0 : distanceToPolyline(center, linePolyline(link));
    if (d < best) (best, beside) = (d, link);
  }
  return beside == null ? node() : InkTarget(InkAction.addLabel, id: beside.id);
}

InkTarget _sequenceTarget(
  DiagramModel model,
  Rect ink, {
  String? focus,
  bool armed = false,
}) {
  final people = model.participants;
  final center = ink.center;
  if (people.isEmpty || center.dy <= model.headerBottom) {
    return InkTarget(InkAction.participant, anchor: ink.centerLeft);
  }
  for (final fragment in model.fragments) {
    if (fragment.id == focus &&
        (armed || fragmentOperators.contains(fragment.text)) &&
        fragment.bounds.contains(center)) {
      return InkTarget(InkAction.setText, id: fragment.id);
    }
  }
  final focused = model.messages.where((m) => m.id == focus).firstOrNull;
  if (focused != null && (armed || focused.text.isEmpty)) {
    return InkTarget(InkAction.setText, id: focused.id);
  }
  for (final m in model.messages) {
    final label = DiagramModel.labelRect(m);
    if (label != null) {
      if (label.inflate(4).contains(center)) {
        return InkTarget(InkAction.setText, id: m.id);
      }
      continue;
    }
    final u = m.fontSize / _baseFont;
    if ((center.dy - (messageRow(m) - 14 * u)).abs() <= 26 * u &&
        ink.right > m.bounds.left &&
        ink.left < m.bounds.right) {
      return InkTarget(InkAction.setText, id: m.id);
    }
  }
  // Plain writing between two lifelines is a message between them.
  if (people.length == 1) {
    return InkTarget(
      InkAction.message,
      id: people.single.id,
      toId: people.single.id,
      anchor: ink.bottomCenter,
    );
  }
  var at = people.lastIndexWhere((p) => p.bounds.center.dx <= center.dx);
  at = at.clamp(0, people.length - 2);
  final left = people[at].id, right = people[at + 1].id;
  final answer = model.isAnswer(right, left, ink.bottom);
  return InkTarget(
    InkAction.message,
    id: answer ? right : left,
    toId: answer ? left : right,
    anchor: ink.bottomCenter,
  );
}

/// Collects changes to the editable objects of a page.
class DiagramDraft {
  DiagramDraft(
    Iterable<BoardObject> objects, {
    required this.kind,
    required this.layerId,
    this.color = 0xff27334d,
    this.px = 1,
  }) : _original = {for (final o in objects) o.id: o} {
    _objects.addAll(_original);
  }

  final DiagramKind kind;
  final String layerId;
  final int color;

  /// World units per screen pixel.
  final double px;
  final Map<String, BoardObject> _original;
  final Map<String, BoardObject> _objects = {};
  final Set<String> _behind = {};
  final Set<String> _inked = {};
  String? focus;
  DiagramModel? _model;

  DiagramModel get model => _model ??= DiagramModel(_objects.values);

  void _put(BoardObject o) {
    _objects[o.id] = o;
    _model = null;
  }

  void _remove(String id) {
    _objects.remove(id);
    _model = null;
  }

  DiagramEdit finish() {
    if (kind == DiagramKind.sequence) _layoutSequence();
    if (kind == DiagramKind.architecture) {
      _pairLinks();
      _fitBoundaries();
    }
    return DiagramEdit(
      added: [
        for (final o in _objects.values)
          if (!_original.containsKey(o.id)) o,
      ],
      replaced: {
        for (final o in _objects.values)
          if (_original[o.id] case final old? when !identical(old, o)) o.id: o,
      },
      removed: {
        for (final id in _original.keys)
          if (!_objects.containsKey(id)) id,
      },
      behind: _behind,
      inked: _inked,
      focus: focus,
    );
  }

  /// Turns recognised [text] written at [ink] into what [target] says.
  void addText(InkTarget target, String text, Rect ink, {ShapeKind? shape}) {
    switch (target.action) {
      case InkAction.setText || InkAction.addLabel when _isLink(target.id!):
        _label(target.id!, text, add: target.action == InkAction.addLabel);
        _inked.add(target.id!);
        focus = target.id;
      case InkAction.setText || InkAction.addLabel:
        setText(target.id!, text);
        _inked.add(target.id!);
        if (shape != null) setShape(target.id!, shape);
        focus = target.id;
      case InkAction.node:
        _addNode(target, text, ink, shape: shape);
      case InkAction.participant:
        _addParticipant(target.anchor ?? ink.centerLeft, text);
      case InkAction.message:
        addMessage(target.id!, target.toId!, target.anchor!.dy, text: text);
        _inked.add(focus!);
    }
  }

  /// Adds the shape drawn at [box], to be labelled afterwards.
  void addShape(InkTarget target, ShapeKind shape, Rect box) {
    switch (target.action) {
      case InkAction.setText:
        setShape(target.id!, shape);
        focus = target.id;
      case InkAction.participant:
        _addParticipant(box.centerLeft, '', width: box.width);
      case InkAction.node:
        _addNode(target, '', box, shape: shape, size: box.size);
      case InkAction.message || InkAction.addLabel:
        break;
    }
    _inked.clear();
  }

  void setText(String id, String text) {
    final o = _objects[id];
    if (o == null) return;
    if (o.role == DiagramRole.fragment) {
      _put(o.copyWith(text: fragmentTitle(text, o.text)));
      return;
    }
    if (isLineObject(o) || o.role == DiagramRole.boundary) {
      _put(o.copyWith(text: text));
      return;
    }
    if (o.kind == ObjectKind.text) {
      final size = measureLabel(text, o.width, maxWidth: 320);
      _put(
        o.copyWith(
          text: text,
          bounds: o.bounds.topLeft & Size(size.width + 8, size.height + 8),
        ),
      );
      return;
    }
    // Generated boxes fit their text; boxes drawn larger only grow.
    final needed = nodeSize(o.shape, text, o.fontSize);
    final fitted = nodeSize(o.shape, o.text, o.fontSize);
    final auto = o.text.isNotEmpty && (o.bounds.width - fitted.width).abs() < 1;
    final size = auto
        ? needed
        : Size(
            math.max(o.bounds.width, needed.width),
            math.max(o.bounds.height, needed.height),
          );
    _put(o.copyWith(text: text, bounds: _resized(o, size)));
  }

  /// Keeps the side facing the parent (mind map) or the top (flowchart) in
  /// place so that connected neighbours stay aligned.
  Rect _resized(BoardObject o, Size size) {
    final b = o.bounds;
    if (o.role == DiagramRole.none && kind == DiagramKind.mindMap) {
      final side = model.sideOf(o.id);
      if (side != null) {
        return Rect.fromLTWH(
          side == DiagramSide.right ? b.left : b.right - size.width,
          b.center.dy - size.height / 2,
          size.width,
          size.height,
        );
      }
    }
    if (kind == DiagramKind.flowchart && model.incoming(o.id).isNotEmpty) {
      return Rect.fromLTWH(
        b.center.dx - size.width / 2,
        b.top,
        size.width,
        size.height,
      );
    }
    return Rect.fromCenter(
      center: b.center,
      width: size.width,
      height: size.height,
    );
  }

  void setShape(String id, ShapeKind shape) {
    final o = _objects[id];
    if (o == null || !isClosedShape(o) || o.role != DiagramRole.none) return;
    final next = o.copyWith(shape: shape, points: const []);
    _put(
      o.text.isEmpty
          ? next
          : next.copyWith(
              bounds: _resized(o, nodeSize(shape, o.text, o.fontSize)),
            ),
    );
  }

  void _addNode(
    InkTarget target,
    String text,
    Rect ink, {
    ShapeKind? shape,
    Size? size,
  }) {
    final parent = model.nodes[target.id];
    final font = diagramFont(model, px, near: parent);
    final u = font / _baseFont;
    final mindMap = kind == DiagramKind.mindMap;
    final kindOf =
        shape ??
        switch (kind) {
          DiagramKind.mindMap => ShapeKind.roundedRectangle,
          DiagramKind.architecture => componentShapeFor(text),
          _ => flowShapeFor(text),
        };
    final box = size ?? nodeSize(kindOf, text, font);
    final anchor = target.anchor ?? ink.center;
    var rect = Rect.fromCenter(
      center: anchor,
      width: box.width,
      height: box.height,
    );
    final side = target.side;
    if (parent != null && side != null) {
      final p = parent.bounds;
      final siblings = [
        for (final c in model.childrenOf(parent.id))
          if (model.sideOf(c.id) == side) c.bounds,
      ];
      switch (side) {
        case DiagramSide.right:
          var left = math.max(anchor.dx, p.right + 40 * u);
          if (mindMap) {
            for (final s in siblings) {
              if ((s.left - left).abs() < 80 * u) left = s.left;
            }
          }
          rect = Rect.fromLTWH(left, rect.top, box.width, box.height);
        case DiagramSide.left:
          var right = math.min(anchor.dx, p.left - 40 * u);
          if (mindMap) {
            for (final s in siblings) {
              if ((s.right - right).abs() < 80 * u) right = s.right;
            }
          }
          rect = Rect.fromLTWH(
            right - box.width,
            rect.top,
            box.width,
            box.height,
          );
        case DiagramSide.down:
          final x = (anchor.dx - p.center.dx).abs() < 60 * u
              ? p.center.dx
              : anchor.dx;
          rect = Rect.fromLTWH(
            x - box.width / 2,
            math.max(anchor.dy, p.bottom + 32 * u),
            box.width,
            box.height,
          );
      }
      if (side != DiagramSide.down &&
          (rect.center.dy - p.center.dy).abs() < (mindMap ? 14 : 40) * u) {
        rect = rect.translate(0, p.center.dy - rect.center.dy);
      }
    }

    if (kind == DiagramKind.architecture) {
      // Line up with components in about the same row or column.
      double snap(double at, double Function(Offset) axis) {
        var delta = double.infinity;
        for (final n in model.nodes.values) {
          final d = axis(n.bounds.center) - at;
          if (d.abs() < delta.abs()) delta = d;
        }
        return delta.abs() <= 24 * u ? delta : 0;
      }

      rect = rect.translate(
        snap(rect.center.dx, (c) => c.dx),
        snap(rect.center.dy, (c) => c.dy),
      );
    }

    final split = _objects[target.splitEdge];
    if (split != null) {
      // Make room: everything after the new step moves down.
      final after = _objects[split.endId]!;
      final shift = rect.bottom + 36 * u - after.bounds.top;
      if (after.bounds.top >= parent!.bounds.bottom && shift > 0) {
        final fixed = after.bounds.top;
        for (final id in model.subtree(after.id)) {
          final o = _objects[id]!;
          if (id != parent.id && o.bounds.top >= fixed) {
            _put(o.translated(Offset(0, shift)));
          }
        }
      }
    }
    for (var i = 0; i < 20; i++) {
      final hit = model.nodes.values
          .where(
            (n) =>
                n.bounds.overlaps(rect.inflate(4 * u)) &&
                !_contains(n.bounds, rect),
          )
          .firstOrNull;
      if (hit == null) break;
      rect = side == DiagramSide.down
          ? rect.translate(hit.bounds.right + 32 * u - rect.left, 0)
          : rect.translate(0, hit.bounds.bottom + 12 * u - rect.top);
    }

    var stroke = color;
    if (mindMap && parent != null) {
      stroke = model.parentOf(parent.id) == null
          ? mindMapPalette[model.outgoing(parent.id).length %
                mindMapPalette.length]
          : parent.color;
    }
    final node = BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      shape: kindOf,
      bounds: rect,
      layerId: layerId,
      color: stroke,
      width: math.min(2 * u, 100),
      text: text,
      fontSize: font,
      fillColor: mindMap && parent == null ? 0xffe0e7ff : 0xffffffff,
    );
    _put(node);
    _inked.add(node.id);
    focus = node.id;
    if (parent == null) return;
    if (split != null) {
      _put(split.copyWith(endId: node.id));
      _inked.add(_connect(node, _objects[split.endId]!));
      return;
    }
    _inked.add(
      _connect(
        parent,
        node,
        label:
            kind == DiagramKind.flowchart && parent.shape == ShapeKind.diamond
            ? decisionLabel(model, parent.id, side)
            : '',
      ),
    );
  }

  /// Adds an edge and returns its id. [via] is a point the drawn line passed,
  /// which decides the side a line back up runs along.
  String _connect(
    BoardObject from,
    BoardObject to, {
    String label = '',
    Offset? via,
  }) {
    final mindMap = kind == DiagramKind.mindMap;
    final font = fontOf(from);
    final line = withLinePoints(
      BoardObject(
        id: newId(),
        kind: ObjectKind.shape,
        shape: kind == DiagramKind.architecture
            ? ShapeKind.line
            : ShapeKind.elbow,
        role: switch (kind) {
          DiagramKind.mindMap => DiagramRole.branch,
          DiagramKind.architecture => DiagramRole.link,
          _ => DiagramRole.flow,
        },
        bounds: Rect.zero,
        layerId: layerId,
        color: mindMap ? to.color : color,
        width: math.min(2 * font / _baseFont, 100),
        text: label,
        fontSize: math.max(1, (font * 0.85).roundToDouble()),
        endHead: mindMap ? ArrowHead.none : ArrowHead.triangle,
        startId: from.id,
        endId: to.id,
      ),
      [from.bounds.center, ?via, to.bounds.center],
    );
    _put(line);
    _behind.add(line.id);
    return line.id;
  }

  /// Connects two existing nodes. In a mind map this moves [toId] (with its
  /// own branches) under [fromId].
  void link(String fromId, String toId, {Offset? via}) {
    if (kind == DiagramKind.architecture) {
      _linkComponents(fromId, toId);
      return;
    }
    var from = model.nodes[fromId], to = model.nodes[toId];
    if (from == null || to == null || fromId == toId) return;
    if (kind == DiagramKind.mindMap) {
      if (model.subtree(to.id).contains(from.id)) (from, to) = (to, from);
      if (model.subtree(to.id).contains(from.id)) return;
      if (model.parentOf(to.id)?.id == from.id) {
        focus = to.id;
        return;
      }
      for (final e in model.incoming(to.id).toList()) {
        _remove(e.id);
      }
      final stroke = model.parentOf(from.id) == null
          ? mindMapPalette[model.outgoing(from.id).length %
                mindMapPalette.length]
          : from.color;
      for (final id in model.subtree(to.id)) {
        final o = _objects[id]!;
        _put(
          isClosedShape(o)
              ? o.copyWith(
                  color: stroke,
                  fillColor: id == to.id ? 0xffffffff : o.fillColor,
                )
              : o,
        );
        for (final e in model.outgoing(id).toList()) {
          _put(e.copyWith(color: stroke));
        }
      }
      _connect(from, _objects[to.id]!);
      focus = to.id;
      return;
    }
    final existing = model
        .outgoing(fromId)
        .where((e) => e.endId == toId)
        .firstOrNull;
    focus =
        existing?.id ??
        _connect(
          from,
          to,
          via: via,
          label: from.shape == ShapeKind.diamond
              ? decisionLabel(
                  model,
                  fromId,
                  to.bounds.top >= from.bounds.bottom
                      ? DiagramSide.down
                      : DiagramSide.right,
                )
              : '',
        );
  }

  void reverse(String id) {
    final o = _objects[id];
    if (o == null || !isLineObject(o) || o.startId == o.endId) return;
    final points = lineControlPoints(o).reversed.toList();
    _put(
      withLinePoints(
        o.withId(o.id, startId: o.endId, endId: o.startId),
        points,
      ),
    );
  }

  /// Deletes an element with what cannot exist without it: the branches
  /// below a mind map node, the lines of a shape, a participant's messages.
  void delete(String id) {
    final o = _objects[id];
    if (o == null) return;
    final numbers = _numbers;
    if (o.role == DiagramRole.participant) {
      for (final line in [...model.messages, ...model.lifelines]) {
        if (line.startId == id || line.endId == id) _remove(line.id);
      }
      _remove(id);
    } else if (model.nodes.containsKey(id)) {
      final m = model;
      final before = m.incoming(id), after = m.outgoing(id);
      final nodes = kind == DiagramKind.mindMap ? m.subtree(id) : {id};
      for (final e in m.connections) {
        if (nodes.contains(e.startId) || nodes.contains(e.endId)) _remove(e.id);
      }
      nodes.forEach(_remove);
      // A step taken out of a chain leaves the chain connected.
      if (kind == DiagramKind.flowchart &&
          before.length == 1 &&
          after.length == 1 &&
          before.single.startId != after.single.endId) {
        _put(before.single.copyWith(endId: after.single.endId));
      }
    } else {
      for (final e in model.connections) {
        if (e.startId == id || e.endId == id) _remove(e.id);
      }
      _remove(id);
    }
    if (kind == DiagramKind.architecture) _closeGaps(numbers);
    focus = null;
  }

  // --- Architecture / collaboration diagrams -------------------------------

  bool _isLink(String id) =>
      kind == DiagramKind.architecture &&
      model.connections.any((e) => e.id == id);

  void _linkComponents(String fromId, String toId) {
    final from = model.component(fromId), to = model.component(toId);
    if (from == null || to == null || fromId == toId) return;
    final existing = model.connections
        .where(
          (e) =>
              e.startId == fromId && e.endId == toId ||
              e.startId == toId &&
                  e.endId == fromId &&
                  e.startHead != ArrowHead.none,
        )
        .firstOrNull;
    focus = existing?.id ?? _connect(from, to);
  }

  /// Links in both directions between the same two components bow apart.
  void _pairLinks() {
    final links = [
      for (final e in model.connections)
        if (e.role == DiagramRole.link) e,
    ];
    final directions = {for (final e in links) (e.startId, e.endId)};
    for (final e in links) {
      final shape = directions.contains((e.endId, e.startId))
          ? ShapeKind.curve
          : ShapeKind.line;
      if (e.shape == shape) continue;
      final points = lineControlPoints(e);
      _put(
        withLinePoints(e.copyWith(shape: shape), [points.first, points.last]),
      );
    }
  }

  void toggleTwoWay(String id) {
    final o = _objects[id];
    if (o == null || !_isLink(id)) return;
    _put(
      o.copyWith(
        startHead: o.startHead == ArrowHead.none
            ? ArrowHead.triangle
            : ArrowHead.none,
      ),
    );
  }

  void toggleDashed(String id) {
    final o = _objects[id];
    if (o == null || !_isLink(id)) return;
    _put(
      o.copyWith(
        dash: o.dash == LineDash.solid ? LineDash.dashed : LineDash.solid,
      ),
    );
  }

  static List<String> _linesOf(BoardObject link) =>
      link.text.isEmpty ? const [] : link.text.split('\n');

  /// Sequence numbers of all messages.
  List<int> get _numbers => [
    for (final e in model.connections)
      for (final line in _linesOf(e)) ?messageNumber(line),
  ];

  void _renumber(int Function(int) change) {
    for (final e in model.connections) {
      final lines = [
        for (final line in _linesOf(e))
          if (messageNumber(line) case final n?)
            '${change(n)}: ${messageBody(line)}'
          else
            line,
      ];
      final text = lines.join('\n');
      if (text != e.text) _put(e.copyWith(text: text));
    }
  }

  /// Moves later messages up for those of [before] that are gone.
  void _closeGaps(List<int> before) {
    final left = _numbers.toSet();
    final gone = {
      for (final n in before)
        if (!left.contains(n)) n,
    };
    if (gone.isEmpty) return;
    _renumber((n) => n - gone.where((g) => g < n).length);
  }

  /// Writes a link's label, or [add]s another message to it. Once messages
  /// are numbered, new ones continue the count.
  void _label(String id, String text, {required bool add}) {
    final o = _objects[id]!;
    final numbers = _numbers;
    final lines = _linesOf(o);
    final number =
        messageNumber(text) ??
        (add ? null : lines.map(messageNumber).nonNulls.firstOrNull) ??
        (numbers.isEmpty ? null : numbers.reduce(math.max) + 1);
    final line = number == null ? text : '$number: ${messageBody(text)}';
    _put(o.copyWith(text: [if (add) ...lines, line].join('\n')));
    if (!add) _closeGaps(numbers);
  }

  /// Replaces what was recognised last on a link, keeping its number.
  void reread(String id, String text) {
    final o = _objects[id];
    if (o == null || !_isLink(id) || o.text.isEmpty) {
      setText(id, text);
      return;
    }
    final lines = [..._linesOf(o)];
    final number = messageNumber(lines.last);
    lines.last = number == null ? text : '$number: ${messageBody(text)}';
    _put(o.copyWith(text: lines.join('\n')));
  }

  void clearLabel(String id) {
    final o = _objects[id];
    if (o == null) return;
    final numbers = _numbers;
    _put(o.copyWith(text: ''));
    _closeGaps(numbers);
    focus = id;
  }

  /// Numbers the messages of a link, or takes their numbers away.
  void toggleNumber(String id) {
    final o = _objects[id];
    if (o == null || !_isLink(id) || o.text.isEmpty) return;
    final numbers = _numbers;
    final lines = _linesOf(o);
    if (lines.any((l) => messageNumber(l) != null)) {
      _put(o.copyWith(text: lines.map(messageBody).join('\n')));
      _closeGaps(numbers);
      return;
    }
    var next = numbers.isEmpty ? 1 : numbers.reduce(math.max) + 1;
    _put(o.copyWith(text: [for (final l in lines) '${next++}: $l'].join('\n')));
  }

  /// Swaps the last message of a link with the one before it.
  void moveEarlier(String id) {
    final o = _objects[id];
    if (o == null || !_isLink(id) || o.text.isEmpty) return;
    final number = messageNumber(_linesOf(o).last);
    if (number == null || number < 2) return;
    _renumber(
      (n) => n == number
          ? n - 1
          : n == number - 1
          ? n + 1
          : n,
    );
  }

  void addBoundary(Rect box) {
    final like = model
        .contentsOf(box)
        .where((o) => isClosedShape(o) && o.role == DiagramRole.none)
        .firstOrNull;
    final font = diagramFont(model, px, near: like);
    final area = BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      shape: ShapeKind.rectangle,
      role: DiagramRole.boundary,
      bounds: box,
      layerId: layerId,
      color: 0xff64748b,
      textColor: 0xff64748b,
      width: math.min(1.5 * font / _baseFont, 100),
      dash: LineDash.dashed,
      fontSize: math.max(1, (font * 0.8).roundToDouble()),
    );
    _put(area);
    _behind.add(area.id);
    focus = area.id;
  }

  /// Grows boundaries around what was added to or enlarged in them. With
  /// [members] those boundaries are fitted exactly instead.
  void _fitBoundaries({Map<String, List<String>>? members}) {
    final areas = [...model.boundaries]
      ..sort((a, b) => _area(a.bounds).compareTo(_area(b.bounds)));
    for (final area in areas) {
      if (members != null && !members.containsKey(area.id)) continue;
      final inside = [
        for (final id
            in members?[area.id] ??
                [for (final o in model.contentsOf(area.bounds)) o.id])
          _objects[id]!,
      ];
      final changed = [
        area,
        ...inside,
      ].any((o) => !identical(_original[o.id], o));
      if (!changed && members == null) continue;
      final f = area.fontSize;
      final title = measureLabel(area.text, f * 1.1).width + f * 2;
      var rect = area.bounds;
      if (inside.isNotEmpty) {
        final all = inside
            .map((o) => o.bounds)
            .reduce((a, b) => a.expandToInclude(b));
        final need = Rect.fromLTRB(
          all.left - f * 1.4,
          all.top - f * 2.4,
          all.right + f * 1.4,
          all.bottom + f * 1.4,
        );
        rect = members != null ? need : rect.expandToInclude(need);
      }
      if (area.text.isNotEmpty && rect.width < title) {
        rect = Rect.fromLTWH(rect.left, rect.top, title, rect.height);
      }
      if (rect != area.bounds) _put(area.copyWith(bounds: rect));
    }
  }

  /// Lines components up in rows and columns with room for the labels
  /// between them, keeping the arrangement.
  void _tidyArchitecture() {
    final m = model;
    final members = {
      for (final b in m.boundaries)
        b.id: [for (final o in m.contentsOf(b.bounds)) o.id],
    }..removeWhere((_, inside) => inside.isEmpty);
    final ids = {
      for (final e in m.connections) ...[e.startId!, e.endId!],
      for (final inside in members.values) ...inside,
    };
    final nodes = [
      for (final n in m.nodes.values)
        if (ids.contains(n.id)) n,
    ];
    if (nodes.isEmpty) return;
    final u = fontOf(nodes.first) / _baseFont;

    // Groups of about the same coordinate, in order, and where they are.
    (Map<String, int>, List<double>) groups(double Function(Offset) axis) {
      double at(BoardObject o) => axis(o.bounds.center);
      final sorted = [...nodes]..sort((a, b) => at(a).compareTo(at(b)));
      final index = <String, int>{};
      final sums = <double>[], counts = <int>[];
      var first = double.negativeInfinity;
      for (final n in sorted) {
        if (at(n) - first > 36 * u) {
          first = at(n);
          sums.add(0);
          counts.add(0);
        }
        index[n.id] = sums.length - 1;
        sums.last += at(n);
        counts.last++;
      }
      return (
        index,
        [for (var i = 0; i < sums.length; i++) sums[i] / counts[i]],
      );
    }

    final (column, x) = groups((c) => c.dx);
    final (row, y) = groups((c) => c.dy);
    // Borders that lie between two components.
    int borders(BoardObject a, BoardObject b) => members.values
        .where((inside) => inside.contains(a.id) != inside.contains(b.id))
        .length;
    Size label(BoardObject a, BoardObject b) {
      var size = Size.zero;
      for (final e in m.edges) {
        if (e.text.isEmpty ||
            !(e.startId == a.id && e.endId == b.id ||
                e.startId == b.id && e.endId == a.id)) {
          continue;
        }
        final s = measureLabel(e.text, e.fontSize);
        size = Size(math.max(size.width, s.width), size.height + s.height);
      }
      return size;
    }

    void spread(
      Map<String, int> group,
      List<double> at,
      double Function(BoardObject a, BoardObject b) distance,
    ) {
      for (var i = 1; i < at.length; i++) {
        for (final b in nodes.where((n) => group[n.id] == i)) {
          for (final a in nodes.where((n) => group[n.id]! < i)) {
            at[i] = math.max(at[i], at[group[a.id]!] + distance(a, b));
          }
        }
      }
    }

    spread(
      column,
      x,
      (a, b) => row[a.id] != row[b.id]
          ? 0
          : (a.bounds.width + b.bounds.width) / 2 +
                math.max(56 * u, label(a, b).width + 40 * u) +
                borders(a, b) * 28 * u,
    );
    spread(row, y, (a, b) {
      final apart = (x[column[a.id]!] - x[column[b.id]!]).abs();
      return apart > (a.bounds.width + b.bounds.width) / 2 + 12 * u
          ? 0
          : (a.bounds.height + b.bounds.height) / 2 +
                math.max(48 * u, label(a, b).height + 32 * u) +
                borders(a, b) * 44 * u;
    });
    for (final n in nodes) {
      _moveTo(
        n,
        Offset(x[column[n.id]!], y[row[n.id]!]) -
            Offset(n.bounds.width / 2, n.bounds.height / 2),
      );
    }
    _fitBoundaries(members: members);
  }

  // --- Sequence diagrams ---------------------------------------------------

  void _addParticipant(Offset leftCenter, String text, {double? width}) {
    final font = diagramFont(model, px);
    final u = font / _baseFont;
    final first = model.participants.firstOrNull?.bounds;
    final height =
        first?.height ?? nodeSize(ShapeKind.rectangle, '', font).height;
    final w = math.max(
      width ?? 0,
      nodeSize(ShapeKind.rectangle, text, font).width,
    );
    final box = BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      shape: ShapeKind.rectangle,
      role: DiagramRole.participant,
      bounds: Rect.fromLTWH(
        leftCenter.dx,
        first?.top ?? leftCenter.dy - height / 2,
        w,
        height,
      ),
      layerId: layerId,
      color: color,
      width: math.min(2 * u, 100),
      text: text,
      fontSize: font,
      fillColor: 0xffffffff,
    );
    final lifeline = withLinePoints(
      BoardObject(
        id: newId(),
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        role: DiagramRole.lifeline,
        bounds: Rect.zero,
        layerId: layerId,
        color: 0xff94a3b8,
        width: math.min(1.5 * u, 100),
        dash: LineDash.dashed,
        startId: box.id,
      ),
      [box.bounds.bottomCenter, box.bounds.bottomCenter + Offset(0, 160 * u)],
    );
    _put(box);
    _put(lifeline);
    _behind.add(lifeline.id);
    _inked.addAll([box.id, lifeline.id]);
    focus = box.id;
  }

  /// Adds a message in row [y]. It is a (dashed) return when it answers an
  /// open call.
  void addMessage(String fromId, String toId, double y, {String text = ''}) {
    final from = model.participant(fromId), to = model.participant(toId);
    if (from == null || to == null) return;
    final answer = model.isAnswer(fromId, toId, y);
    final font = from.fontSize;
    final message = withLinePoints(
      BoardObject(
        id: newId(),
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        role: DiagramRole.message,
        bounds: Rect.zero,
        layerId: layerId,
        color: color,
        width: math.min(2 * font / _baseFont, 100),
        text: text,
        fontSize: font,
        dash: answer ? LineDash.dashed : LineDash.solid,
        endHead: answer ? ArrowHead.arrow : ArrowHead.triangle,
        startId: fromId,
        endId: toId,
      ),
      [Offset(from.bounds.center.dx, y), Offset(to.bounds.center.dx, y)],
    );
    _put(message);
    focus = message.id;
  }

  void toggleReturn(String id) {
    final o = _objects[id];
    if (o == null || o.role != DiagramRole.message) return;
    final next = !isReturnMessage(o);
    _put(
      o.copyWith(
        dash: next ? LineDash.dashed : LineDash.solid,
        endHead: next ? ArrowHead.arrow : ArrowHead.triangle,
      ),
    );
  }

  void addFragment(Rect box) {
    final font = diagramFont(model, px);
    final fragment = BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      shape: ShapeKind.rectangle,
      role: DiagramRole.fragment,
      bounds: box,
      layerId: layerId,
      color: 0xff64748b,
      width: math.min(1.5 * font / _baseFont, 100),
      text: fragmentOperators.first,
      fontSize: math.max(1, (font * 0.8).roundToDouble()),
    );
    _put(fragment);
    _behind.add(fragment.id);
    focus = fragment.id;
  }

  void setOperator(String id, String operator) {
    final o = _objects[id];
    if (o == null || o.role != DiagramRole.fragment) return;
    final condition = o.text.indexOf('[');
    _put(
      o.copyWith(
        text: condition < 0
            ? operator
            : '$operator ${o.text.substring(condition)}',
      ),
    );
  }

  /// Gives every header, label and frame the room it needs. Things only move
  /// apart, so the diagram stays where it was drawn; [compact] also closes
  /// gaps.
  void _layoutSequence({bool compact = false}) {
    final m = model;
    final people = m.participants;
    if (people.isEmpty) return;
    final u = fontOf(people.first) / _baseFont;
    bool isSelf(BoardObject o) => o.startId == o.endId;
    double labelWidth(BoardObject o) =>
        o.text.isEmpty ? 0 : measureLabel(o.text, o.fontSize).width;
    final messages = [
      for (final o in m.messages)
        if (m.participant(o.startId) != null && m.participant(o.endId) != null)
          o,
    ];
    final rows = [for (final o in messages) messageRow(o)];
    // Frames hold the rows they were drawn around.
    final members = <String, (int, int)>{};
    for (final f in m.fragments) {
      final inside = [
        for (var i = 0; i < messages.length; i++)
          if (rows[i] >= f.bounds.top &&
              rows[i] <= f.bounds.bottom &&
              messages[i].bounds.right >= f.bounds.left &&
              messages[i].bounds.left <= f.bounds.right)
            i,
      ];
      if (inside.isNotEmpty) members[f.id] = (inside.first, inside.last);
    }

    final index = {for (var i = 0; i < people.length; i++) people[i].id: i};
    final x = <double>[];
    for (var i = 0; i < people.length; i++) {
      final half = people[i].bounds.width / 2;
      var at = compact && i > 0 ? 0.0 : people[i].bounds.center.dx;
      if (i > 0) {
        at = math.max(
          at,
          x[i - 1] + people[i - 1].bounds.width / 2 + half + 40 * u,
        );
      }
      for (final o in messages) {
        final a = index[o.startId]!, b = index[o.endId]!;
        if (isSelf(o)) {
          if (a == i - 1) at = math.max(at, x[a] + 56 * u + labelWidth(o));
        } else if (math.max(a, b) == i) {
          at = math.max(at, x[math.min(a, b)] + labelWidth(o) + 36 * u);
        }
      }
      x.add(at);
      final delta = at - people[i].bounds.center.dx;
      if (delta.abs() > 0.01) _put(people[i].translated(Offset(delta, 0)));
    }

    var bottom = m.headerBottom + 26 * u;
    for (var i = 0; i < messages.length; i++) {
      final o = messages[i];
      final label = isSelf(o)
          ? 6 * u
          : measureLabel(o.text, o.fontSize).height + 3;
      final opening = members.values.where((r) => r.$1 == i).length;
      final closing = members.values.where((r) => r.$2 == i - 1).length;
      final least = bottom + (14 + 26 * opening + 16 * closing) * u + label;
      final y = compact ? least : math.max(rows[i], least);
      if ((y - rows[i]).abs() > 0.01) {
        _put(o.translated(Offset(0, y - rows[i])));
      }
      rows[i] = y;
      bottom = y + (isSelf(o) ? 26 * u : 0);
    }

    // Inner frames first, so outer ones enclose them.
    final frames = m.fragments.where((f) => members.containsKey(f.id)).toList()
      ..sort((a, b) {
        final (a0, a1) = members[a.id]!;
        final (b0, b1) = members[b.id]!;
        final byRows = (a1 - a0).compareTo(b1 - b0);
        return byRows != 0
            ? byRows
            : _area(a.bounds).compareTo(_area(b.bounds));
      });
    final placed = <((int, int), Rect)>[];
    for (final f in frames) {
      final range = members[f.id]!;
      Rect? box;
      for (var i = range.$1; i <= range.$2; i++) {
        final o = messages[i];
        final a = x[index[o.startId]!], b = x[index[o.endId]!];
        final row = Rect.fromLTRB(
          math.min(a, b),
          rows[i] -
              (isSelf(o) ? 6 * u : measureLabel(o.text, o.fontSize).height + 3),
          math.max(a, b) + (isSelf(o) ? 44 * u + labelWidth(o) : 0),
          rows[i] + (isSelf(o) ? 26 * u : 0),
        );
        box = box?.expandToInclude(row) ?? row;
      }
      for (final (inner, rect) in placed) {
        if (inner.$1 >= range.$1 && inner.$2 <= range.$2) {
          box = box!.expandToInclude(rect.deflate(4 * u));
        }
      }
      final rect = Rect.fromLTRB(
        box!.left - 24 * u,
        box.top - 28 * u,
        box.right + 24 * u,
        box.bottom + 14 * u,
      );
      placed.add((range, rect));
      if (rect != f.bounds) _put(f.copyWith(bounds: rect));
      bottom = math.max(bottom, rect.bottom);
    }

    final end = math.max(bottom + 48 * u, m.headerBottom + 160 * u);
    for (final line in m.lifelines) {
      final points = lineControlPoints(line);
      if ((points.last.dy - end).abs() < 0.01) continue;
      _put(withLinePoints(line, [points.first, Offset(points.first.dx, end)]));
    }
  }

  // --- Tidying -------------------------------------------------------------

  /// Rearranges the whole diagram, keeping its roots in place.
  void tidy() {
    switch (kind) {
      case DiagramKind.mindMap:
        _tidyMindMap();
      case DiagramKind.flowchart:
        _tidyFlowchart();
      case DiagramKind.sequence:
        _layoutSequence(compact: true);
      case DiagramKind.architecture:
        _tidyArchitecture();
    }
  }

  void _moveTo(BoardObject o, Offset topLeft) {
    if ((o.bounds.topLeft - topLeft).distance < 0.01) return;
    _put(o.copyWith(bounds: topLeft & o.bounds.size));
  }

  void _tidyMindMap() {
    final m = model;
    final seen = <String>{};
    for (final root in m.nodes.values.toList()) {
      if (m.parentOf(root.id) != null || m.outgoing(root.id).isEmpty) continue;
      final u = fontOf(root) / _baseFont;
      final gap = 16 * u, reach = 56 * u;
      final sides = {for (final id in m.subtree(root.id)) id: m.sideOf(id)};
      List<BoardObject> kids(String id, DiagramSide side) => [
        for (final c in m.childrenOf(id))
          if (id != root.id || sides[c.id] == side) c,
      ]..sort((a, b) => a.bounds.center.dy.compareTo(b.bounds.center.dy));
      seen.add(root.id);
      for (final side in [DiagramSide.right, DiagramSide.left]) {
        // Tree first, so shared children are placed once.
        final tree = <String, List<BoardObject>>{};
        void walk(String id) {
          tree[id] = [
            for (final c in kids(id, side))
              if (seen.add(c.id)) c,
          ];
          for (final c in tree[id]!) {
            walk(c.id);
          }
        }

        walk(root.id);
        double height(BoardObject n) {
          final children = tree[n.id]!;
          final sum = children.fold<double>(
            gap * math.max(0, children.length - 1),
            (total, c) => total + height(c),
          );
          return math.max(sum, n.id == root.id ? 0 : n.bounds.height);
        }

        void place(BoardObject parent, Rect at) {
          final children = tree[parent.id]!;
          final total = children.fold<double>(
            gap * math.max(0, children.length - 1),
            (sum, c) => sum + height(c),
          );
          var top = at.center.dy - total / 2;
          for (final c in children) {
            final h = height(c);
            final box =
                Offset(
                  side == DiagramSide.right
                      ? at.right + reach
                      : at.left - reach - c.bounds.width,
                  top + (h - c.bounds.height) / 2,
                ) &
                c.bounds.size;
            _moveTo(c, box.topLeft);
            place(c, box);
            top += h + gap;
          }
        }

        place(root, root.bounds);
      }
    }
  }

  void _tidyFlowchart() {
    final m = model;
    final linked = [
      for (final n in m.nodes.values)
        if (m.outgoing(n.id).isNotEmpty || m.incoming(n.id).isNotEmpty) n,
    ]..sort((a, b) => a.bounds.top.compareTo(b.bounds.top));
    final done = <String>{};
    for (final start in [
      ...linked.where((n) => m.incoming(n.id).isEmpty),
      ...linked,
    ]) {
      if (done.contains(start.id)) continue;
      // Forward edges: (to, sideways). Lines back to a step being visited
      // are loops and do not affect the order.
      final forward = <String, List<(String, bool)>>{};
      final active = <String>{};
      final order = <String>[];
      void visit(String id) {
        done.add(id);
        active.add(id);
        final b = m.nodes[id]!.bounds;
        final next = m.childrenOf(id)
          ..sort((p, q) {
            double cost(Rect r) =>
                (r.center.dx - b.center.dx).abs() +
                (r.top >= b.bottom ? 0 : 1e6);
            return cost(p.bounds).compareTo(cost(q.bounds));
          });
        final edges = forward[id] = [];
        final decision = m.nodes[id]!.shape == ShapeKind.diamond;
        for (final n in next) {
          if (active.contains(n.id)) continue;
          edges.add((n.id, decision && edges.isNotEmpty));
          if (!done.contains(n.id)) visit(n.id);
        }
        active.remove(id);
        order.add(id);
      }

      visit(start.id);
      final row = {start.id: 0}, column = {start.id: 0};
      for (final id in order.reversed) {
        for (final (to, sideways) in forward[id]!) {
          if (!order.contains(to)) continue;
          row[to] = math.max(row[to] ?? 0, (row[id] ?? 0) + (sideways ? 0 : 1));
        }
      }
      final used = {(0, 0)};
      for (final id in order.reversed) {
        for (final (to, _) in forward[id]!) {
          if (column.containsKey(to) || !row.containsKey(to)) continue;
          var c = column[id] ?? 0;
          while (!used.add((row[to]!, c))) {
            c++;
          }
          column[to] = c;
        }
      }
      final u = fontOf(start) / _baseFont;
      final widths = <int, double>{}, heights = <int, double>{};
      for (final id in column.keys) {
        final s = m.nodes[id]!.bounds;
        final c = column[id]!, r = row[id]!;
        widths[c] = math.max(widths[c] ?? 0, s.width);
        heights[r] = math.max(heights[r] ?? 0, s.height);
      }
      double at(Map<int, double> sizes, int i, double gap) {
        var sum = 0.0;
        for (var k = 0; k < i; k++) {
          sum += (sizes[k] ?? 0) / 2 + gap + (sizes[k + 1] ?? 0) / 2;
        }
        return sum;
      }

      final origin = start.bounds.center;
      final first = origin.dy - start.bounds.height / 2 + heights[0]! / 2;
      for (final id in column.keys) {
        final n = m.nodes[id]!;
        final center = Offset(
          origin.dx + at(widths, column[id]!, 64 * u),
          first + at(heights, row[id]!, 56 * u),
        );
        _moveTo(n, center - Offset(n.bounds.width / 2, n.bounds.height / 2));
      }
    }
  }
}
