import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'board_controller.dart';
import 'diagram.dart';
import 'document.dart';
import 'handwriting.dart';
import 'shape_geometry.dart';
import 'shape_recognition.dart';

/// Handwriting that belongs together and becomes one label.
class _Batch {
  _Batch(this.pageId);
  final String pageId;
  final List<BoardObject> strokes = [];

  /// Node a line was drawn from to this writing, with the tip of that line.
  (String, Offset)? branch;

  /// Outline drawn around the writing.
  ShapeKind? shape;

  /// What the writing is, decided when it was finished so that whatever is
  /// drawn during recognition cannot redirect it.
  InkTarget? target;
  int intent = 0;
  bool dropped = false;
  late final Future<(List<String>, Object?)> recognition;

  Rect get bounds =>
      strokes.map((s) => s.bounds).reduce((a, b) => a.expandToInclude(b));
}

/// A one-tap action for the focused element.
typedef DiagramCommand = ({String label, bool selected, VoidCallback run});

/// Turns a flow of pen strokes into a diagram without switching tools.
///
/// Writing makes elements (what kind follows from where it is), a line from
/// an element connects, an outline shapes, a scribble deletes and a tap
/// focuses. Writing is converted by itself after a short pause.
class DiagramSession extends ChangeNotifier {
  DiagramSession({
    required this.board,
    required this.recognizer,
    required this.scale,
    required this.color,
    required this.onError,
    required this.askText,
    this.pause = const Duration(milliseconds: 900),
  }) : _pageId = board.page.id {
    board.addListener(_boardChanged);
  }

  final BoardController board;
  final HandwritingRecognizer recognizer;

  /// Current zoom factor and pen colour.
  final double Function() scale;
  final int Function() color;
  final void Function(Object) onError;

  /// Asks for the text when recognition fails; null keeps the plain ink.
  final Future<String?> Function(
    List<BoardObject> strokes,
    Future<List<String>> candidates,
  )
  askText;
  final Duration pause;

  DiagramKind _kind = DiagramKind.mindMap;
  DiagramKind get kind => _kind;
  set kind(DiagramKind value) {
    if (value == _kind) return;
    commitNow();
    _kind = value;
    _setFocus(null);
  }

  String _pageId;
  String? _focus;
  bool _armed = false;
  (String, Offset)? _branch;
  _Batch? _open;
  final List<_Batch> _closing = [];
  Future<void> _tail = Future.value();
  Timer? _timer;
  bool _penDown = false;
  bool _disposed = false;

  /// Counts deliberate actions; finished recognition only moves the focus
  /// when none happened in the meantime.
  int _intent = 0;

  /// Other readings of recently recognised labels.
  final Map<String, List<String>> _readings = {};

  /// The line just drawn, whose arrowhead may still follow.
  ({String id, Offset start, Offset end, int time, bool headed})? _lastLine;

  double get _px => 1 / scale();

  int _modelRevision = -1;
  DiagramModel? _model;
  DiagramModel get model {
    if (_model == null || _modelRevision != board.document.revision) {
      _model = DiagramModel(board.page.objects.where(board.isEditable));
      _modelRevision = board.document.revision;
    }
    return _model!;
  }

  BoardObject? get focused {
    final o = _focus == null ? null : board.index[_focus!];
    return o != null && board.isEditable(o) ? o : null;
  }

  bool get recognizing => _closing.isNotEmpty;
  bool get pending => _open != null || _closing.isNotEmpty;

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    board.removeListener(_boardChanged);
    super.dispose();
  }

  void _boardChanged() {
    if (_pageId != board.page.id) {
      _pageId = board.page.id;
      _model = null;
      // Writing stays on the page it was written on.
      final open = _open;
      _open = null;
      _timer?.cancel();
      _focus = null;
      _branch = null;
      _lastLine = null;
      if (open != null) board.addStrokes(open.pageId, open.strokes);
    }
    // Layer visibility and locks change without a new page.
    _model = null;
    notifyListeners();
  }

  void _setFocus(String? id, {bool armed = false}) {
    _focus = id;
    _armed = armed;
    _branch = null;
    notifyListeners();
  }

  // --- Pen input -----------------------------------------------------------

  void penDown() {
    _penDown = true;
    _timer?.cancel();
  }

  /// The stroke was cancelled (e.g. by a pinch).
  void penCancel() {
    _penDown = false;
    _restartTimer();
  }

  void _restartTimer() {
    _timer?.cancel();
    if (_open != null && !_penDown) _timer = Timer(pause, commitNow);
  }

  void addStroke(BoardObject stroke) {
    _penDown = false;
    try {
      _interpret(stroke);
    } on StateError catch (error) {
      onError(error);
    } on FormatException catch (error) {
      onError(error);
    }
    _restartTimer();
    notifyListeners();
  }

  void _interpret(BoardObject stroke) {
    final points = [
      for (final p in stroke.points) stroke.bounds.topLeft + p.position,
    ];
    final bounds = stroke.bounds;
    final time = stroke.points.last.timestamp;
    final open = _open;
    final near = open != null && _continues(open.bounds, bounds);
    if (bounds.longestSide < 6 * _px && !near) {
      _tap(points.first);
      return;
    }
    if (_isScribble(points) && _erase(bounds)) return;
    if (open == null && _arrowhead(stroke)) return;
    if (_kind == DiagramKind.sequence) {
      if (_messageLine(points, time, near: near)) return;
    } else if (!near || _startsAtOtherNode(points.first, open)) {
      if (_line(points, time)) return;
    }
    if (_outline(stroke)) return;
    if (open != null && !near) commitNow();
    (_open ??= _Batch(_pageId)).strokes.add(stroke);
    _lastLine = null;
  }

  /// Whether a stroke at [next] continues the writing at [ink] rather than
  /// starting another label.
  bool _continues(Rect ink, Rect next) {
    final dx = math.max(ink.left - next.right, next.left - ink.right);
    final dy = math.max(ink.top - next.bottom, next.top - ink.bottom);
    final height = math.max(ink.height, next.height);
    final line = ink.height < 24 * _px
        ? 40 * _px
        : math.max(16 * _px, height * 0.35);
    return dx <= math.max(64 * _px, height * 1.2) && dy <= line;
  }

  bool _startsAtOtherNode(Offset start, _Batch open) {
    final node = model.boxAt(start, 6 * _px);
    return node != null && !node.bounds.contains(open.bounds.center);
  }

  void _tap(Offset point) {
    final item = model.itemAt(point, 10 * _px);
    final open = _open;
    if (open != null) {
      // Tapping a node while its child is being written picks the parent.
      if (item != null &&
          _kind != DiagramKind.sequence &&
          model.nodes.containsKey(item.id)) {
        open.branch = (item.id, open.bounds.center);
      } else {
        commitNow();
      }
      return;
    }
    _intent++;
    _setFocus(item?.id, armed: item != null);
  }

  /// A dense zigzag: at least five reversals along one axis.
  bool _isScribble(List<Offset> points) {
    final b = pointsBounds(points);
    int turns(double Function(Offset) along, double extent) {
      if (extent < 20 * _px) return 0;
      final least = extent * 0.4;
      var low = along(points.first), high = low;
      var direction = 0, count = 0;
      for (final p in points) {
        final v = along(p);
        low = math.min(low, v);
        high = math.max(high, v);
        if (direction >= 0 && high - v > least) {
          if (direction > 0) count++;
          direction = -1;
          low = high = v;
        } else if (direction <= 0 && v - low > least) {
          if (direction < 0) count++;
          direction = 1;
          low = high = v;
        }
      }
      return count;
    }

    return math.max(
          turns((p) => p.dx, b.width),
          turns((p) => p.dy, b.height),
        ) >=
        5;
  }

  bool _erase(Rect scribble) {
    double share(Rect r) {
      final i = r.intersect(scribble);
      return i.width <= 0 || i.height <= 0
          ? 0
          : i.width * i.height / math.max(1e-6, r.width * r.height);
    }

    final open = _open;
    if (open != null && share(open.bounds) >= 0.5) {
      _open = null;
      return true;
    }
    final m = model;
    final core = Rect.fromCenter(
      center: scribble.center,
      width: scribble.width * 0.6,
      height: scribble.height * 0.6,
    );
    if (_kind == DiagramKind.architecture) {
      // Labels are beside their line and go without it.
      for (final link in m.connections) {
        final label = DiagramModel.labelRect(link);
        if (label != null &&
            share(label) >= 0.6 &&
            core.contains(label.center)) {
          _edit((d) => d.clearLabel(link.id));
          return true;
        }
      }
    }
    final boxes = [
      for (final o in [...m.nodes.values, ...m.participants])
        if (share(o.bounds) >= 0.45) o,
    ]..sort((a, b) => share(b.bounds).compareTo(share(a.bounds)));
    final target =
        boxes.firstOrNull ??
        [
          ...m.messages,
          ...m.connections,
          ...m.fragments,
          ...m.boundaries,
        ].where((o) => objectTouchesRect(o, core)).firstOrNull;
    if (target == null) return false;
    _edit((d) => d.delete(target.id));
    return true;
  }

  /// Swallows the arrowhead added to the line just drawn. At the start of a
  /// line it means the arrow points the other way.
  bool _arrowhead(BoardObject stroke) {
    final line = _lastLine;
    if (line == null) return false;
    final age = stroke.points.first.timestamp - line.time;
    if (age < 0 || age > 1500000 || stroke.bounds.longestSide > 44 * _px) {
      _lastLine = null;
      return false;
    }
    // Writing may start right at the tip of a line into the open.
    final slack = (_branch == null ? 10 : 3) * _px;
    bool at(Offset tip) => stroke.bounds.inflate(slack).contains(tip);
    if (_kind == DiagramKind.mindMap) return false;
    if (at(line.end)) {
      _lastLine = (
        id: line.id,
        start: line.start,
        end: line.end,
        time: line.time,
        headed: true,
      );
      return true;
    }
    if (!at(line.start) || _branch != null) return false;
    if (_kind == DiagramKind.architecture && line.headed) {
      // Heads at both ends.
      _lastLine = null;
      if (board.index[line.id]?.startHead == ArrowHead.none) {
        _edit((d) => d.toggleTwoWay(line.id));
      }
      return true;
    }
    _lastLine = (
      id: line.id,
      start: line.end,
      end: line.start,
      time: line.time,
      headed: true,
    );
    if (board.index[line.id] != null) _edit((d) => d.reverse(line.id));
    return true;
  }

  /// The point farthest from the start (the tip, even when an arrowhead was
  /// drawn in one go) and the length of the path.
  static (Offset, double) _reach(List<Offset> points) {
    final start = points.first;
    var tip = start;
    var length = 0.0;
    for (var i = 1; i < points.length; i++) {
      length += (points[i] - points[i - 1]).distance;
      if ((points[i] - start).distance > (tip - start).distance) {
        tip = points[i];
      }
    }
    return (tip, length);
  }

  /// Lines that connect: from an element to another one, to pending writing
  /// or into the open (where the next element will be written).
  bool _line(List<Offset> points, int time) {
    final start = points.first;
    final (tip, length) = _reach(points);
    final m = model;
    // Areas of an architecture diagram connect at their borders.
    BoardObject? at(Offset p, double tolerance) =>
        m.nodes[m.boxAt(p, tolerance)?.id] ??
        (_kind == DiagramKind.architecture ? m.boundaryAt(p, tolerance) : null);
    final from = at(start, 8 * _px);
    if (from == null || length < 32 * _px) return false;
    bool encloses(BoardObject area, BoardObject o) =>
        area.role == DiagramRole.boundary &&
        area.bounds.contains(o.bounds.center);
    BoardObject? hit(Offset p) {
      final o = at(p, 10 * _px);
      return o == null ||
              o.id == from.id ||
              encloses(o, from) ||
              encloses(from, o)
          ? null
          : o;
    }

    final to = hit(points.last) ?? hit(tip);
    if (to == null && from.role == DiagramRole.boundary) return false;
    if (to != null) {
      // The far side of the drawn line tells which way a loop goes round.
      final chord = points.last - start;
      var via = tip;
      var away = 0.0;
      for (final p in points) {
        final r = p - start;
        final d = (r.dx * chord.dy - r.dy * chord.dx).abs();
        if (d > away) (away, via) = (d, p);
      }
      _edit((d) => d.link(from.id, to.id, via: via));
      _rememberLine(start, points.last, time);
      return true;
    }
    if (from.bounds.inflate(16 * _px).contains(tip)) return false;
    final open = _open;
    if (open != null &&
        (open.bounds.inflate(16 * _px).contains(points.last) ||
            open.bounds.inflate(16 * _px).contains(tip))) {
      open.branch = (from.id, tip);
      return true;
    }
    if ((tip - start).distance < length * 0.6) return false;
    commitNow();
    _intent++;
    _setFocus(from.id);
    _branch = (from.id, tip);
    _rememberLine(start, tip, time);
    return true;
  }

  void _rememberLine(Offset start, Offset end, int time) => _lastLine = (
    id: _focus ?? '',
    start: start,
    end: end,
    time: time,
    headed: false,
  );

  /// A line between two lifelines is a message, a loop at one lifeline a
  /// message to itself. The label may be written before or after the line.
  bool _messageLine(List<Offset> points, int time, {required bool near}) {
    final (tip, length) = _reach(points);
    final m = model;
    final people = m.participants;
    final start = points.first;
    if (people.isEmpty || start.dy <= m.headerBottom) return false;
    double x(BoardObject p) => p.bounds.center.dx;
    BoardObject nearest(Offset p) => people.reduce(
      (a, b) => (x(a) - p.dx).abs() <= (x(b) - p.dx).abs() ? a : b,
    );
    final from = nearest(start), to = nearest(tip);
    final run = tip - start;
    if (from.id != to.id) {
      final flat =
          run.dy.abs() <= run.dx.abs() * 0.5 && run.distance >= length * 0.6;
      final spans =
          run.dx.abs() >= math.max(48 * _px, (x(from) - x(to)).abs() * 0.6);
      if (!flat || !spans) return false;
      final open = _open;
      final underlines =
          near &&
          start.dy > open!.bounds.center.dy &&
          run.dx.abs() >= open.bounds.width * 0.8;
      // Otherwise it is a long stroke within the writing.
      if (near && !underlines) return false;
      if (!near) commitNow();
      _edit((d) => d.addMessage(from.id, to.id, (start.dy + tip.dy) / 2));
      if (underlines) {
        open.target = InkTarget(InkAction.setText, id: _focus);
      }
      _rememberLine(start, tip, time);
      return true;
    }
    final reach = 18 * _px;
    if (_open != null ||
        (start.dx - x(from)).abs() > reach ||
        (points.last.dx - x(from)).abs() > reach ||
        points.last.dy - start.dy < 8 * _px ||
        pointsBounds(points).right - x(from) < 28 * _px) {
      return false;
    }
    _edit((d) => d.addMessage(from.id, from.id, start.dy));
    _rememberLine(start, points.last, time);
    return true;
  }

  /// The closed shape drawn with [strokes], if it is clearly one and too big
  /// for a letter.
  (ShapeKind, Rect)? _closedShape(List<BoardObject> strokes) {
    if (strokes.length > 4) return null;
    final size = strokes
        .map((s) => s.bounds)
        .reduce((a, b) => a.expandToInclude(b));
    if (size.longestSide < 72 * _px || size.shortestSide < 36 * _px) {
      return null;
    }
    final result = recognizeShape(strokes);
    final best = result.best;
    if (!result.confident || best == null || !isClosedShape(best.object)) {
      return null;
    }
    final shape = switch (best.object.shape) {
      ShapeKind.ellipse when _kind == DiagramKind.flowchart =>
        ShapeKind.terminator,
      final other => other,
    };
    return (shape, best.object.bounds);
  }

  bool _outline(BoardObject stroke) {
    final open = _open;
    final found = _closedShape([stroke]);
    if (found == null) return false;
    final (shape, box) = found;
    if (open != null) {
      if (!box.inflate(8 * _px).contains(open.bounds.center) ||
          open.bounds.width > box.width * 1.2) {
        if (_continues(open.bounds, box)) return false;
        commitNow();
      } else if (_isBoundary(shape, box, writing: true)) {
        commitNow();
      } else {
        if (_kind != DiagramKind.sequence) open.shape = shape;
        return true;
      }
    }
    _applyOutline(shape, box);
    return true;
  }

  /// Whether a drawn rectangle marks an area rather than one component: it
  /// goes around several, around one that already is a rectangle or leaves
  /// plenty of space.
  bool _isBoundary(ShapeKind shape, Rect box, {bool writing = false}) {
    if (_kind != DiagramKind.architecture ||
        shape != ShapeKind.rectangle && shape != ShapeKind.roundedRectangle) {
      return false;
    }
    final inside = model.contentsOf(box);
    if (inside.isEmpty) {
      return _branch == null &&
          box.width >= 240 * _px &&
          box.height >= 150 * _px;
    }
    final only = inside.first;
    return writing ||
        inside.length > 1 ||
        !isClosedShape(only) ||
        only.shape == ShapeKind.rectangle ||
        only.shape == ShapeKind.roundedRectangle ||
        box.width * box.height > only.bounds.width * only.bounds.height * 4;
  }

  void _applyOutline(ShapeKind shape, Rect box) {
    final m = model;
    if (_isBoundary(shape, box)) {
      _edit((d) => d.addBoundary(box));
      return;
    }
    if (_kind == DiagramKind.sequence) {
      final around = m.messages.any(
        (o) =>
            messageRow(o) >= box.top &&
            messageRow(o) <= box.bottom &&
            o.bounds.right >= box.left &&
            o.bounds.left <= box.right,
      );
      if (around) {
        _edit((d) => d.addFragment(box));
      } else {
        _edit(
          (d) => d.addShape(
            InkTarget(InkAction.participant, anchor: box.centerLeft),
            shape,
            box,
          ),
        );
      }
      return;
    }
    final around = [
      for (final n in m.nodes.values)
        if (box.contains(n.bounds.center) &&
            n.bounds.width <= box.width * 1.3 &&
            n.bounds.width * n.bounds.height >= box.width * box.height * 0.1)
          n,
    ]..sort((a, b) => b.bounds.width.compareTo(a.bounds.width));
    if (around.isNotEmpty) {
      _edit((d) {
        d.setShape(around.first.id, shape);
        d.focus = around.first.id;
      });
      return;
    }
    final target = _targetFor(box, branch: _branch, armed: _armed);
    _edit((d) => d.addShape(target, shape, box));
  }

  // --- Recognition ---------------------------------------------------------

  InkTarget _targetFor(
    Rect ink, {
    (String, Offset)? branch,
    bool armed = false,
  }) => inferTarget(
    _kind,
    model,
    ink,
    focus: focused?.id,
    armed: armed,
    branch: branch,
    slots: slots,
    px: _px,
  );

  List<DiagramSlot> get slots => diagramSlots(_kind, model, focused?.id, _px);

  /// Converts the pending writing without waiting for the pause.
  void commitNow() {
    _timer?.cancel();
    final batch = _open;
    if (batch == null) return;
    // A box drawn with several strokes looks like writing until it is done.
    if (batch.shape == null && batch.strokes.length > 1) {
      final found = _closedShape(batch.strokes);
      if (found != null) {
        _open = null;
        try {
          _applyOutline(found.$1, found.$2);
        } on StateError catch (error) {
          onError(error);
        }
        notifyListeners();
        return;
      }
    }
    _open = null;
    batch.branch ??= _branch;
    final target =
        batch.target ??
        _targetFor(batch.bounds, branch: batch.branch, armed: _armed);
    // Writing next to an element that is still being recognised is placed
    // once that element exists.
    if (_closing.isEmpty ||
        _armed ||
        batch.branch != null ||
        target.action == InkAction.setText ||
        target.action == InkAction.addLabel) {
      batch.target = target;
    }
    batch.intent = _intent;
    _armed = false;
    _branch = null;
    _closing.add(batch);
    batch.recognition = _recognize(batch.strokes);
    _tail = _tail.then((_) => _finish(batch));
    notifyListeners();
  }

  Future<(List<String>, Object?)> _recognize(List<BoardObject> strokes) async {
    if (!recognizer.isSupported) {
      return (
        const <String>[],
        StateError('この端末では手書き認識に対応していません。文字を入力してください。'),
      );
    }
    try {
      final result = await recognizer.recognize(strokes);
      return (
        [
          for (final t in result)
            if (t.trim().isNotEmpty) t.trim(),
        ],
        null,
      );
    } catch (error) {
      return (const <String>[], error);
    }
  }

  Future<void> _finish(_Batch batch) async {
    var (texts, error) = await batch.recognition;
    if (_disposed || batch.dropped) return;
    if (texts.isEmpty && batch.pageId == board.page.id) {
      final typed = await askText(
        batch.strokes,
        (error == null
              ? Future.value(const <String>[])
              : Future<List<String>>.error(error))
          ..ignore(),
      );
      if (_disposed || batch.dropped) return;
      if (typed != null) texts = [typed];
    }
    _closing.remove(batch);
    try {
      if (texts.isEmpty || batch.pageId != board.page.id) {
        board.addStrokes(batch.pageId, batch.strokes);
      } else {
        final ink = batch.bounds;
        var target = batch.target;
        if (target == null ||
            [
              target.id,
              target.toId,
            ].any((id) => id != null && board.index[id] == null)) {
          target = _targetFor(ink, branch: batch.branch);
        }
        final (focus, armed, branch) = (_focus, _armed, _branch);
        final moved = _intent != batch.intent;
        _edit(
          (d) => d.addText(target!, texts.first, ink, shape: batch.shape),
          ink: batch.strokes,
        );
        if (_focus != null && texts.length > 1) {
          _readings[_focus!] = texts.take(4).toList();
        }
        if (moved) {
          _focus = focus;
          _armed = armed;
          _branch = branch;
        }
      }
    } catch (error) {
      onError(error);
      // Never lose what was written.
      if (board.index[batch.strokes.first.id] == null) {
        board.addStrokes(batch.pageId, batch.strokes);
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// Waits until everything written is on the board, as plain ink if
  /// recognition takes too long.
  Future<void> settle({Duration limit = const Duration(seconds: 3)}) async {
    commitNow();
    if (_closing.isEmpty) return;
    await _tail.timeout(limit, onTimeout: () {});
    if (_disposed) return;
    for (final batch in _closing.toList()) {
      batch.dropped = true;
      _closing.remove(batch);
      board.addStrokes(batch.pageId, batch.strokes);
    }
  }

  // --- Editing -------------------------------------------------------------

  void _edit(
    void Function(DiagramDraft draft) change, {
    List<BoardObject> ink = const [],
  }) {
    final layer = board.activeLayerId;
    if (layer == null) throw StateError('表示中の編集可能なレイヤーがありません。');
    final draft = DiagramDraft(
      board.page.objects.where(board.isEditable),
      kind: _kind,
      layerId: layer,
      color: color(),
      px: _px,
    )..focus = _focus;
    change(draft);
    if (ink.isEmpty) _intent++;
    final edit = draft.finish();
    board.applyDiagram(edit, ink: ink);
    _setFocus(edit.focus);
  }

  void _command(void Function(DiagramDraft draft) change) {
    try {
      _edit(change);
    } on StateError catch (error) {
      onError(error);
    } on FormatException catch (error) {
      onError(error);
    }
  }

  void setFocusText(String text) {
    final id = focused?.id;
    if (id == null || text.trim().isEmpty) return;
    _command((d) => d.setText(id, text.trim()));
  }

  /// Replaces the last recognised text by another reading of it.
  void chooseReading(String text) {
    if (focused case final o?) _command((d) => d.reread(o.id, text));
  }

  bool get canTidy => switch (_kind) {
    DiagramKind.sequence => model.messages.isNotEmpty,
    DiagramKind.architecture =>
      model.connections.isNotEmpty || model.boundaries.isNotEmpty,
    _ => model.edges.isNotEmpty,
  };

  void tidy() => _command((d) => d.tidy());
  void deleteFocus() {
    if (focused case final o?) _command((d) => d.delete(o.id));
  }

  /// Other readings of the focused label.
  List<String> get alternatives {
    final o = focused;
    if (o == null) return const [];
    final readings = _readings[o.id] ?? const [];
    final last = messageBody(o.text.split('\n').last);
    final current = o.role == DiagramRole.fragment
        ? readings.where((r) => o.text.contains(r)).firstOrNull
        : _kind == DiagramKind.architecture && isLineObject(o)
        ? readings.where((r) => messageBody(r) == last).firstOrNull
        : o.text;
    return readings.contains(current)
        ? [
            for (final r in readings)
              if (r != current) r,
          ]
        : const [];
  }

  List<DiagramCommand> get commands {
    final o = focused;
    if (o == null) return const [];
    DiagramCommand command(
      String label,
      void Function(DiagramDraft) change, {
      bool selected = false,
    }) => (label: label, selected: selected, run: () => _command(change));
    if (o.role == DiagramRole.message) {
      return [
        if (o.startId != o.endId) command('向きを反転', (d) => d.reverse(o.id)),
        command(
          '返信',
          (d) => d.toggleReturn(o.id),
          selected: isReturnMessage(o),
        ),
      ];
    }
    if (o.role == DiagramRole.fragment) {
      return [
        for (final operator in fragmentOperators)
          command(
            operator,
            (d) => d.setOperator(o.id, operator),
            selected: fragmentOperator(o.text) == operator,
          ),
      ];
    }
    if (_kind == DiagramKind.architecture) {
      final links = model.connections;
      if (links.any((e) => e.id == o.id)) {
        final paired = links.any(
          (e) => e.startId == o.endId && e.endId == o.startId,
        );
        final number = messageNumber(o.text.split('\n').last);
        return [
          if (!paired) ...[
            command('向きを反転', (d) => d.reverse(o.id)),
            command(
              '双方向',
              (d) => d.toggleTwoWay(o.id),
              selected: o.startHead != ArrowHead.none,
            ),
          ],
          command(
            '破線',
            (d) => d.toggleDashed(o.id),
            selected: o.dash != LineDash.solid,
          ),
          if (o.text.isNotEmpty)
            command(
              '番号',
              (d) => d.toggleNumber(o.id),
              selected: number != null,
            ),
          if (number != null && number > 1)
            command('順番を前へ', (d) => d.moveEarlier(o.id)),
        ];
      }
      if (o.role != DiagramRole.none || !isClosedShape(o)) return const [];
      return [
        for (final (shape, label) in const [
          (ShapeKind.rectangle, 'サービス'),
          (ShapeKind.cylinder, 'DB'),
          (ShapeKind.person, '人'),
          (ShapeKind.queue, 'キュー'),
          (ShapeKind.cloud, '外部'),
        ])
          command(
            label,
            (d) => d.setShape(o.id, shape),
            selected: o.shape == shape,
          ),
      ];
    }
    if (_kind != DiagramKind.flowchart) return const [];
    if (model.edges.any((e) => e.id == o.id)) {
      return [
        for (final label in ['Yes', 'No'])
          command(
            label,
            (d) => d.setText(o.id, o.text == label ? '' : label),
            selected: o.text == label,
          ),
        command('向きを反転', (d) => d.reverse(o.id)),
      ];
    }
    if (o.role != DiagramRole.none || !isClosedShape(o)) return const [];
    return [
      for (final (shape, label) in const [
        (ShapeKind.rectangle, '処理'),
        (ShapeKind.diamond, '判断'),
        (ShapeKind.terminator, '端子'),
        (ShapeKind.parallelogram, 'データ'),
      ])
        command(
          label,
          (d) => d.setShape(o.id, shape),
          selected: o.shape == shape,
        ),
    ];
  }

  /// What can be done next, in one line.
  String get hint {
    final m = model;
    final o = focused;
    switch (_kind) {
      case DiagramKind.mindMap:
        if (m.nodes.isEmpty) return '中心のテーマを書いてください';
        return '枝は横に、並列は下に書く • 線でつなぐ • 塗りつぶして削除';
      case DiagramKind.flowchart:
        if (m.nodes.isEmpty) return '最初の処理を書いてください（「開始」など）';
        return '下に次の処理を書く • 「？」で終わると判断 • 線でつなぐ';
      case DiagramKind.sequence:
        if (m.participants.isEmpty) return '参加者の名前を横に並べて書いてください';
        if (m.participants.length == 1) return '右に次の参加者を書いてください';
        if (o?.role == DiagramRole.message && o!.text.isEmpty) {
          return 'メッセージの内容を書いてください';
        }
        if (o?.role == DiagramRole.fragment) {
          return '枠の中に条件を書いてください';
        }
        return '縦線の間に文字を書くか、線を引く • 四角で囲むと loop / opt';
      case DiagramKind.architecture:
        if (m.nodes.isEmpty && m.boundaries.isEmpty) {
          return '構成要素の名前を好きな場所に書いてください';
        }
        if (o?.role == DiagramRole.boundary && o!.text.isEmpty) {
          return '枠の左上に領域名を書いてください';
        }
        if (o != null && isLineObject(o)) {
          return '線のそばに内容を書く • 逆向きの線も引ける • 「番号」で順序を付ける';
        }
        return '好きな場所に書く • 線でつなぐ • 四角で囲むと領域';
    }
  }

  DiagramOverlay get overlay {
    final m = model;
    final o = focused;
    final ink = [
      for (final batch in _closing)
        if (batch.pageId == _pageId) ...batch.strokes,
      ...?_open?.strokes,
    ];
    final links = <(Offset, Offset)>[];
    Rect? target;
    if (_open case final open?) {
      final box = open.bounds;
      final to =
          open.target ??
          _targetFor(box, branch: open.branch ?? _branch, armed: _armed);
      switch (to.action) {
        case InkAction.setText || InkAction.addLabel:
          target = board.index[to.id!]?.bounds;
        case InkAction.node:
          final parent = m.nodes[to.id];
          if (parent != null) {
            links.add((
              attachPoint(parent, box.center),
              switch (to.side) {
                DiagramSide.right => box.centerLeft,
                DiagramSide.left => box.centerRight,
                DiagramSide.down => box.topCenter,
                null => Offset(
                  parent.bounds.center.dx.clamp(box.left, box.right),
                  parent.bounds.center.dy.clamp(box.top, box.bottom),
                ),
              },
            ));
          }
        case InkAction.message:
          final a = m.participant(to.id)!, b = m.participant(to.toId)!;
          links.add((
            Offset(a.bounds.center.dx, box.bottom + 6 * _px),
            Offset(b.bounds.center.dx, box.bottom + 6 * _px),
          ));
        case InkAction.participant:
          break;
      }
    } else if (_branch case final branch?) {
      final parent = m.nodes[branch.$1];
      if (parent != null) {
        links.add((attachPoint(parent, branch.$2), branch.$2));
      }
    }
    (Offset, Offset)? row;
    if (_kind == DiagramKind.sequence &&
        m.participants.length > 1 &&
        ink.isEmpty) {
      final u = fontOf(m.participants.first) / 18;
      final y =
          (m.messages.isEmpty
              ? m.headerBottom
              : m.messages.last.bounds.bottom) +
          52 * u;
      row = (
        Offset(m.participants.first.bounds.center.dx, y),
        Offset(m.participants.last.bounds.center.dx, y),
      );
    }
    return DiagramOverlay(
      ink: ink,
      slots: _open == null && _branch == null ? slots : const [],
      links: links,
      focus: o?.bounds,
      target: target,
      row: row,
    );
  }
}
