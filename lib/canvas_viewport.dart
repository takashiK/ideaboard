import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'ai_preview.dart';
import 'board_controller.dart';
import 'diagram.dart';
import 'document.dart';
import 'shape_geometry.dart';

enum BoardTool { select, pen, handwriting, diagram, eraser, text, shape, pan }

/// Partial erasing splits strokes; object erasing removes whole objects.
enum EraserMode { partial, object }

const gridSize = 24.0;

class ViewTransform {
  Offset translation = const Offset(80, 80);
  double scale = 1;
  Offset toWorld(Offset screen) => (screen - translation) / scale;
  Offset toScreen(Offset world) => world * scale + translation;
  void zoomAt(Offset screen, double factor) {
    final anchor = toWorld(screen);
    scale = (scale * factor).clamp(0.05, 8.0);
    translation = screen - anchor * scale;
  }

  Rect visibleRect(Size size) => Rect.fromPoints(
    toWorld(Offset.zero),
    toWorld(size.bottomRight(Offset.zero)),
  );
}

class CanvasViewport extends StatefulWidget {
  const CanvasViewport({
    super.key,
    required this.controller,
    required this.tool,
    required this.preset,
    required this.style,
    required this.fingerDrawing,
    required this.transform,
    required this.onTransform,
    required this.onEditText,
    required this.onError,
    this.eraserMode = EraserMode.partial,
    this.snap = false,
    this.onStroke,
    this.onPenStroke,
    this.onSecondaryTap,
    this.enabled = true,
    this.aiPreview,
    this.diagram,
    this.onDiagramStroke,
    this.onDiagramPen,
  });
  final bool enabled;

  /// Pending ink and hints of the diagram tool.
  final DiagramOverlay? diagram;

  /// Receives strokes of the diagram tool, which are not put on the board.
  final ValueChanged<BoardObject>? onDiagramStroke;

  /// The diagram pen touched the canvas (true) or its stroke was cancelled.
  final ValueChanged<bool>? onDiagramPen;

  /// An AI proposal shown in place of the page; editing is disabled.
  final AIPreviewOverlay? aiPreview;
  final BoardController controller;
  final BoardTool tool;
  final ShapePreset preset;
  final DrawStyle style;
  final EraserMode eraserMode;
  final bool snap;
  final bool fingerDrawing;
  final ViewTransform transform;
  final VoidCallback onTransform;

  /// Called for new text (object null) and for editing text / shape labels.
  final void Function(Offset, BoardObject?) onEditText;
  final void Function(Object) onError;

  /// Notified of every stroke drawn with the handwriting tool.
  final ValueChanged<BoardObject>? onStroke;

  /// Notified of every stroke drawn with the pen tool (shape suggestions).
  final ValueChanged<BoardObject>? onPenStroke;

  /// A tap with the pen's barrel button or the right mouse button. Such
  /// gestures never draw or select.
  final VoidCallback? onSecondaryTap;

  @override
  State<CanvasViewport> createState() => _CanvasViewportState();
}

enum _Drag { none, move, resize, lineHandle }

class _CanvasViewportState extends State<CanvasViewport> {
  final FocusNode _focus = FocusNode();
  final Map<int, Offset> _touches = {};
  final DecodedImageCache _images = DecodedImageCache();
  Set<String> _visibleImageIds = {};
  final Set<String> _loading = {};
  final Set<String> _failed = {};
  final List<InkPoint> _ink = [];
  final Set<String> _erased = {};
  final Map<String, List<BoardObject>> _pieces = {};
  Set<String> _referenced = {};
  Offset? _eraserLast;
  int? _pointer;
  Offset? _start;
  Offset? _end;
  bool _panning = false;
  bool _secondary = false;
  Offset? _secondaryStart;
  bool _space = false;
  bool _marquee = false;
  _Drag _drag = _Drag.none;
  int _handle = -1;
  BoardObject? _dragObject;
  List<BoardObject> _preview = const [];
  BoardObject? _draft;
  BoardObject? _attachTarget;
  Set<String> _baseSelection = {};
  Duration? _lastTap;
  Offset? _lastTapPosition;
  BoardTool? _gestureTool;

  BoardController get board => widget.controller;
  ViewTransform get view => widget.transform;

  @override
  void initState() {
    super.initState();
    board.addListener(_changed);
  }

  @override
  void didUpdateWidget(CanvasViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != board) {
      oldWidget.controller.removeListener(_changed);
      board.addListener(_changed);
    }
    if (oldWidget.tool != widget.tool ||
        !widget.enabled ||
        (oldWidget.aiPreview == null && widget.aiPreview != null)) {
      _cancel();
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    board.removeListener(_changed);
    _focus.dispose();
    _images.dispose();
    super.dispose();
  }

  void _cancel() {
    if (_gestureTool == BoardTool.diagram && _ink.isNotEmpty) {
      widget.onDiagramPen?.call(false);
    }
    _pointer = null;
    _start = null;
    _end = null;
    _ink.clear();
    _erased.clear();
    _pieces.clear();
    _eraserLast = null;
    _panning = false;
    _secondary = false;
    _secondaryStart = null;
    _marquee = false;
    _drag = _Drag.none;
    _handle = -1;
    _dragObject = null;
    _preview = const [];
    _draft = null;
    _attachTarget = null;
    _gestureTool = null;
  }

  InkPoint _point(PointerEvent event) => InkPoint(
    view.toWorld(event.localPosition),
    pressure: event.pressureMax > event.pressureMin
        ? ((event.pressure - event.pressureMin) /
                  (event.pressureMax - event.pressureMin))
              .clamp(0.0, 1.0)
        : 1,
    tilt: event.tilt,
    timestamp: event.timeStamp.inMicroseconds,
    device: event.kind.name,
  );

  bool get _shift => HardwareKeyboard.instance.isShiftPressed;
  double get _eraserRadius => 10 / view.scale;

  Offset _snap(Offset point) => widget.snap
      ? Offset(
          (point.dx / gridSize).round() * gridSize,
          (point.dy / gridSize).round() * gridSize,
        )
      : point;

  /// The single selected object that shows handles, if any.
  BoardObject? get _handleObject {
    if (board.selection.length != 1) return null;
    return board.index[board.selection.first];
  }

  static List<Offset> handlesOf(BoardObject object) {
    if (isLineObject(object)) {
      final points = lineControlPoints(object);
      if (object.shape != ShapeKind.curve) return [points.first, points.last];
      return [
        points.first,
        points.length >= 3
            ? points[1]
            : defaultCurveHandle(points.first, points.last),
        points.last,
      ];
    }
    final b = object.bounds;
    return [
      b.topLeft,
      b.topCenter,
      b.topRight,
      b.centerRight,
      b.bottomRight,
      b.bottomCenter,
      b.bottomLeft,
      b.centerLeft,
    ];
  }

  int _hitHandle(Offset world) {
    final object = _handleObject;
    if (object == null) return -1;
    final handles = handlesOf(object);
    final radius = 9 / view.scale;
    for (var i = handles.length - 1; i >= 0; i--) {
      if ((handles[i] - world).distance <= radius) return i;
    }
    return -1;
  }

  /// Object a line end can be glued to at [point].
  BoardObject? _attachAt(Offset point, String? exclude) {
    final candidates = board.index.queryObjects(
      Rect.fromCircle(center: point, radius: 8 / view.scale),
    );
    for (final object in candidates.reversed) {
      if (object.id == exclude ||
          !board.isVisible(object) ||
          isLineObject(object) ||
          object.kind == ObjectKind.stroke) {
        continue;
      }
      if (hitTestObject(object, point, 4 / view.scale)) return object;
    }
    return null;
  }

  Offset _constrainLine(Offset start, Offset end) {
    final delta = end - start;
    final angle =
        (math.atan2(delta.dy, delta.dx) / (math.pi / 4)).round() *
        (math.pi / 4);
    return start + Offset(math.cos(angle), math.sin(angle)) * delta.distance;
  }

  Offset _constrainSquare(Offset start, Offset end) {
    final delta = end - start;
    final size = math.max(delta.dx.abs(), delta.dy.abs());
    return start +
        Offset(delta.dx < 0 ? -size : size, delta.dy < 0 ? -size : size);
  }

  BoardObject _buildShape(Offset rawStart, Offset rawEnd, {bool tap = false}) {
    final preset = widget.preset;
    final style = widget.style;
    final start = _snap(rawStart);
    var end = _snap(rawEnd);
    if (tap) {
      end =
          start +
          (preset.isLine
              ? const Offset(160, 0)
              : preset.square
              ? const Offset(100, 100)
              : const Offset(160, 100));
    }
    final layer = board.activeLayerId ?? 'ink';
    if (preset.isLine) {
      if (_shift) end = _constrainLine(start, end);
      var line = withLinePoints(
        BoardObject(
          id: newId(),
          kind: ObjectKind.shape,
          bounds: Rect.zero,
          shape: preset.shape,
          layerId: layer,
          color: style.color,
          width: style.width,
          dash: style.dash,
          startHead: preset.startHead,
          endHead: preset.endHead,
        ),
        [
          start,
          if (preset.shape == ShapeKind.curve) defaultCurveHandle(start, end),
          end,
        ],
      );
      final startTarget = _attachAt(rawStart, null);
      final endTarget = _attachAt(rawEnd, null);
      _attachTarget = endTarget;
      if (startTarget != null || endTarget != null) {
        line = resolveConnector(
          line.copyWith(
            startId: startTarget?.id,
            endId: endTarget != null && endTarget.id != startTarget?.id
                ? endTarget.id
                : null,
          ),
          (id) => board.index[id],
        );
      }
      return line;
    }
    if (preset.square || _shift) end = _constrainSquare(start, end);
    return BoardObject(
      id: newId(),
      kind: ObjectKind.shape,
      bounds: Rect.fromPoints(start, end),
      shape: preset.shape,
      layerId: layer,
      color: style.color,
      width: style.width,
      dash: style.dash,
      fillColor: style.fill,
      fontSize: 16,
    );
  }

  void _down(PointerDownEvent event) {
    if (!widget.enabled) return;
    _focus.requestFocus();
    if (event.kind == PointerDeviceKind.touch) {
      _touches[event.pointer] = event.localPosition;
      if (_touches.length > 1) {
        setState(_cancel);
        return;
      }
    }
    if (_pointer != null) return;
    _pointer = event.pointer;
    // While an AI proposal is previewed the board is read-only; any drag
    // pans so the user can inspect the result.
    if (widget.aiPreview != null) {
      _gestureTool = widget.tool;
      _panning = true;
      return;
    }
    // kSecondaryButton is both the right mouse button and the stylus barrel
    // button (kPrimaryStylusButton).
    if (event.kind != PointerDeviceKind.touch &&
        event.buttons & kSecondaryButton != 0) {
      _secondary = true;
      _secondaryStart = event.localPosition;
      return;
    }
    _gestureTool = widget.tool;
    _start = view.toWorld(event.localPosition);
    _end = _start;
    _panning =
        _space ||
        widget.tool == BoardTool.pan ||
        event.buttons == kMiddleMouseButton ||
        (event.kind == PointerDeviceKind.touch && !widget.fingerDrawing);
    if (_panning) return;
    final inverted = event.kind == PointerDeviceKind.invertedStylus;
    final tool = inverted ? BoardTool.eraser : widget.tool;
    _gestureTool = tool;
    switch (tool) {
      case BoardTool.pen:
      case BoardTool.handwriting:
        _ink.add(_point(event));
      case BoardTool.diagram:
        _ink.add(_point(event));
        widget.onDiagramPen?.call(true);
      case BoardTool.eraser:
        // On a diagram the pen's eraser end removes whole elements.
        if (widget.tool != BoardTool.diagram &&
            (inverted || widget.eraserMode == EraserMode.partial)) {
          _referenced = {
            for (final o in board.page.objects) ...[
              ...o.sourceIds,
              ...o.childIds,
            ],
          };
          _eraserLast = _start;
          _eraseSegment(_start!, _start!);
        } else {
          final hit = board.hitTest(_start!, _eraserRadius);
          if (hit != null) _erased.add(hit.id);
        }
      case BoardTool.select:
        _baseSelection = Set.of(board.selection);
        final handle = _hitHandle(_start!);
        if (handle >= 0) {
          _dragObject = _handleObject;
          _handle = handle;
          _drag = isLineObject(_dragObject!) ? _Drag.lineHandle : _Drag.resize;
          break;
        }
        final hit = board.hitTest(_start!, 6 / view.scale);
        if (hit == null) {
          _marquee = true;
          if (!_shift) board.select({});
        } else {
          _drag = _Drag.move;
          if (_shift) {
            final ids = Set<String>.of(board.selection);
            if (!ids.add(hit.id)) ids.remove(hit.id);
            board.select(ids);
          } else if (!board.selection.contains(hit.id)) {
            board.select({hit.id});
          }
          if (!_shift &&
              _lastTap != null &&
              event.timeStamp - _lastTap! < const Duration(milliseconds: 350) &&
              _lastTapPosition != null &&
              (event.localPosition - _lastTapPosition!).distance < 6 &&
              (hit.kind == ObjectKind.text || hit.kind == ObjectKind.shape)) {
            _cancel();
            widget.onEditText(
              hit.kind == ObjectKind.text
                  ? hit.bounds.topLeft
                  : hit.bounds.center,
              hit,
            );
          }
          _lastTap = event.timeStamp;
          _lastTapPosition = event.localPosition;
        }
      case BoardTool.shape:
        _draft = _buildShape(_start!, _start!);
      case BoardTool.text:
      case BoardTool.pan:
        break;
    }
    setState(() {});
  }

  void _eraseSegment(Offset a, Offset b) {
    final radius = _eraserRadius;
    for (final entry in _pieces.entries.toList()) {
      var changed = false;
      final next = <BoardObject>[];
      for (final piece in entry.value) {
        final result = eraseStroke(piece, a, b, radius);
        if (result == null) {
          next.add(piece);
        } else {
          next.addAll(result);
          changed = true;
        }
      }
      if (changed) _pieces[entry.key] = next;
    }
    final area = Rect.fromPoints(a, b).inflate(radius + 100);
    for (final object in board.index.queryObjects(area)) {
      if (_pieces.containsKey(object.id) ||
          object.kind != ObjectKind.stroke ||
          _referenced.contains(object.id) ||
          !board.isEditable(object)) {
        continue;
      }
      final result = eraseStroke(object, a, b, radius);
      if (result != null) _pieces[object.id] = result;
    }
  }

  void _move(PointerMoveEvent event) {
    if (_touches.containsKey(event.pointer)) {
      if (_touches.length >= 2) {
        final before = _touches.values.take(2).toList();
        _touches[event.pointer] = event.localPosition;
        final after = _touches.values.take(2).toList();
        final oldCenter = (before[0] + before[1]) / 2;
        final newCenter = (after[0] + after[1]) / 2;
        final oldDistance = (before[0] - before[1]).distance;
        final distance = (after[0] - after[1]).distance;
        if (oldDistance > 1) view.zoomAt(oldCenter, distance / oldDistance);
        view.translation += newCenter - oldCenter;
        setState(() {});
        widget.onTransform();
        return;
      }
      _touches[event.pointer] = event.localPosition;
    }
    if (event.pointer != _pointer) return;
    if (_secondary) return;
    if (_panning) {
      view.translation += event.localDelta;
      setState(() {});
      widget.onTransform();
      return;
    }
    _end = view.toWorld(event.localPosition);
    switch (_gestureTool) {
      case BoardTool.pen:
      case BoardTool.handwriting:
      case BoardTool.diagram:
        _ink.add(_point(event));
      case BoardTool.eraser:
        if (_eraserLast != null) {
          _eraseSegment(_eraserLast!, _end!);
          _eraserLast = _end;
        } else {
          final hit = board.hitTest(_end!, _eraserRadius);
          if (hit != null) _erased.add(hit.id);
        }
      case BoardTool.select:
        _updateDragPreview();
      case BoardTool.shape:
        _draft = _buildShape(_start!, _end!);
      default:
        break;
    }
    setState(() {});
  }

  Offset get _moveDelta {
    final delta = _end! - _start!;
    if (!widget.snap || board.selection.isEmpty) return delta;
    final origin = board.selected
        .map((o) => o.bounds)
        .reduce((a, b) => a.expandToInclude(b))
        .topLeft;
    return _snap(origin + delta) - origin;
  }

  void _updateDragPreview() {
    switch (_drag) {
      case _Drag.none:
        break;
      case _Drag.move:
        final delta = _moveDelta;
        _preview = delta == Offset.zero
            ? const []
            : board.withConnectors(board.movedSelection(delta));
      case _Drag.resize:
        _preview = board.withConnectors([
          resizeObject(_dragObject!, _resizedRect()),
        ]);
      case _Drag.lineHandle:
        _preview = board.withConnectors([_draggedLine()]);
    }
  }

  Rect _resizedRect() {
    final b = _dragObject!.bounds;
    final p = _snap(_end!);
    var left = b.left, top = b.top, right = b.right, bottom = b.bottom;
    if (const [0, 6, 7].contains(_handle)) left = p.dx;
    if (const [2, 3, 4].contains(_handle)) right = p.dx;
    if (const [0, 1, 2].contains(_handle)) top = p.dy;
    if (const [4, 5, 6].contains(_handle)) bottom = p.dy;
    var rect = Rect.fromLTRB(
      math.min(left, right),
      math.min(top, bottom),
      math.max(left, right),
      math.max(top, bottom),
    );
    final keepAspect =
        (_shift || _dragObject!.kind == ObjectKind.image) &&
        _handle.isEven &&
        b.width > 0 &&
        b.height > 0;
    if (keepAspect) {
      final scale = math.max(rect.width / b.width, rect.height / b.height);
      final size = Size(b.width * scale, b.height * scale);
      final anchor = switch (_handle) {
        0 => b.bottomRight,
        2 => b.bottomLeft,
        4 => b.topLeft,
        _ => b.topRight,
      };
      final corner = Offset(
        anchor.dx + (p.dx < anchor.dx ? -size.width : size.width),
        anchor.dy + (p.dy < anchor.dy ? -size.height : size.height),
      );
      rect = Rect.fromPoints(anchor, corner);
    }
    return Rect.fromLTWH(
      rect.left,
      rect.top,
      math.max(rect.width, 2),
      math.max(rect.height, 2),
    );
  }

  BoardObject _draggedLine() {
    final line = _dragObject!;
    final handles = handlesOf(line);
    final last = handles.length - 1;
    final isEnd = _handle == 0 || _handle == last;
    var point = _snap(_end!);
    if (isEnd && _shift) point = _constrainLine(handles[last - _handle], point);
    handles[_handle] = point;
    var result = withLinePoints(line, handles);
    _attachTarget = null;
    if (isEnd) {
      final target = _attachAt(_end!, line.id);
      _attachTarget = target;
      final otherId = _handle == 0 ? line.endId : line.startId;
      final id = target != null && target.id != otherId ? target.id : null;
      result = _handle == 0
          ? result.copyWith(startId: id)
          : result.copyWith(endId: id);
    }
    return resolveConnector(result, (id) => board.index[id]);
  }

  void _up(PointerUpEvent event) {
    _touches.remove(event.pointer);
    if (event.pointer != _pointer) return;
    if (_secondary) {
      final tap = (event.localPosition - _secondaryStart!).distance < 16;
      setState(_cancel);
      if (tap) widget.onSecondaryTap?.call();
      return;
    }
    if (!_panning && _start != null) {
      _end = view.toWorld(event.localPosition);
      try {
        switch (_gestureTool) {
          case BoardTool.pen:
          case BoardTool.handwriting:
          case BoardTool.diagram:
            final layer = board.activeLayerId;
            if (layer == null) throw StateError('表示中の編集可能なレイヤーがありません。');
            final points = [..._ink, _point(event)];
            final stroke = strokeFromWorld(
              BoardObject(
                id: '',
                kind: ObjectKind.stroke,
                bounds: Rect.zero,
                layerId: layer,
                color: widget.style.color,
                width: widget.style.width,
              ),
              points,
              newId(),
            );
            if (_gestureTool == BoardTool.diagram) {
              _ink.clear();
              widget.onDiagramStroke?.call(stroke);
              break;
            }
            board.addObjects([stroke], select: false);
            if (_gestureTool == BoardTool.handwriting) {
              widget.onStroke?.call(stroke);
            } else {
              widget.onPenStroke?.call(stroke);
            }
          case BoardTool.shape:
            if (board.activeLayerId == null) {
              throw StateError('表示中の編集可能なレイヤーがありません。');
            }
            final tap = (_end! - _start!).distance < 3 / view.scale;
            board.addObjects([_buildShape(_start!, _end!, tap: tap)]);
          case BoardTool.text:
            widget.onEditText(_snap(_start!), null);
          case BoardTool.eraser:
            if (_eraserLast != null) {
              _eraseSegment(_eraserLast!, _end!);
              board.splitObjects(Map.of(_pieces));
            } else if (_erased.isNotEmpty) {
              board.select(_erased);
              board.deleteSelection();
            }
          case BoardTool.select:
            if (_marquee) {
              final rect = Rect.fromPoints(_start!, _end!);
              final ids = board.index
                  .queryObjects(rect)
                  .where((o) => objectTouchesRect(o, rect))
                  .map((o) => o.id)
                  .toSet();
              board.select({if (_shift) ..._baseSelection, ...ids});
            } else {
              _updateDragPreview();
              if (_drag == _Drag.move) {
                final delta = _moveDelta;
                if (delta != Offset.zero) board.moveSelection(delta);
              } else if (_preview.isNotEmpty &&
                  (_drag == _Drag.resize || _drag == _Drag.lineHandle)) {
                board.replaceObjects([_preview.first]);
              }
            }
          default:
            break;
        }
      } on StateError catch (error) {
        widget.onError(error);
      } on FormatException catch (error) {
        widget.onError(error);
      }
    }
    setState(_cancel);
  }

  void _scroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
      final scroll = resolved as PointerScrollEvent;
      if (HardwareKeyboard.instance.isControlPressed) {
        view.zoomAt(
          scroll.localPosition,
          math.exp(-scroll.scrollDelta.dy * 0.002),
        );
      } else {
        view.translation -= scroll.scrollDelta;
      }
      setState(() {});
      widget.onTransform();
    });
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!widget.enabled) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.space) {
      _space = event is! KeyUpEvent;
      return KeyEventResult.handled;
    }
    if (widget.aiPreview != null) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.escape) {
      setState(_cancel);
      board.select({});
      return KeyEventResult.handled;
    }
    final ctrl =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    final step = _shift ? 10.0 : 1.0;
    final nudge = switch (key) {
      LogicalKeyboardKey.arrowLeft => Offset(-step, 0),
      LogicalKeyboardKey.arrowRight => Offset(step, 0),
      LogicalKeyboardKey.arrowUp => Offset(0, -step),
      LogicalKeyboardKey.arrowDown => Offset(0, step),
      _ => null,
    };
    try {
      if (nudge != null && board.selection.isNotEmpty) {
        board.moveSelection(nudge);
        return KeyEventResult.handled;
      }
      if (event is KeyRepeatEvent) return KeyEventResult.ignored;
      if (key == LogicalKeyboardKey.delete ||
          key == LogicalKeyboardKey.backspace) {
        board.deleteSelection();
        return KeyEventResult.handled;
      }
      if (!ctrl) return KeyEventResult.ignored;
      if (key == LogicalKeyboardKey.keyA) {
        board.select(board.page.objects.map((o) => o.id).toSet());
      } else if (key == LogicalKeyboardKey.keyZ) {
        _cancel();
        _shift ? board.redo() : board.undo();
      } else if (key == LogicalKeyboardKey.keyY) {
        _cancel();
        board.redo();
      } else if (key == LogicalKeyboardKey.keyC) {
        board.copySelection();
      } else if (key == LogicalKeyboardKey.keyX) {
        board.cutSelection();
      } else if (key == LogicalKeyboardKey.keyV) {
        board.paste();
      } else if (key == LogicalKeyboardKey.keyD) {
        board.duplicateSelection();
      } else if (key == LogicalKeyboardKey.bracketRight) {
        board.reorderSelection(_shift ? ZOrder.front : ZOrder.forward);
      } else if (key == LogicalKeyboardKey.bracketLeft) {
        board.reorderSelection(_shift ? ZOrder.back : ZOrder.backward);
      } else {
        return KeyEventResult.ignored;
      }
    } on StateError catch (error) {
      widget.onError(error);
    }
    return KeyEventResult.handled;
  }

  Future<void> _loadImage(BoardObject object, int maxDimension) async {
    _loading.add(object.id);
    try {
      final frame = await decodeBoardImage(
        base64Decode(object.data!),
        maxDimension: maxDimension,
      );
      if (!mounted || !_visibleImageIds.contains(object.id)) {
        frame.image.dispose();
        return;
      }
      setState(
        () => _images.put(
          object.id,
          frame.image,
          requestedDimension: maxDimension,
        ),
      );
    } on FormatException catch (error) {
      _failed.add(object.id);
      if (mounted) widget.onError(error);
    } finally {
      _loading.remove(object.id);
      if (mounted) setState(() {});
    }
  }

  /// Paints [preview] read-only: only panning and zooming are possible.
  Widget _previewBuild(Size size, AIPreviewOverlay preview) {
    final area = view.visibleRect(size).inflate(32 / view.scale);
    final visibleLayers = {
      for (final layer in preview.page.layers)
        if (layer.visible) layer.id,
    };
    bool shown(BoardObject o) =>
        visibleLayers.contains(o.layerId) && o.bounds.overlaps(area);
    return Focus(
      focusNode: _focus,
      onKeyEvent: _key,
      onFocusChange: (focused) {
        if (!focused) _space = false;
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: Listener(
          key: const ValueKey('canvas-input'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: _up,
          onPointerCancel: (event) {
            _touches.remove(event.pointer);
            if (event.pointer == _pointer) setState(_cancel);
          },
          onPointerSignal: _scroll,
          child: Semantics(
            label: 'AI操作案のプレビュー',
            child: ClipRect(
              child: CustomPaint(
                size: size,
                painter: BoardPainter(
                  objects: preview.page.objects.where(shown).toList(),
                  view: view,
                  selection: const {},
                  images: _images.images,
                  ink: const [],
                  color: widget.style.color,
                  penWidth: widget.style.width,
                  aiChanged: preview.changedIds,
                  aiRemoved: preview.removed.where(shown).toList(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Map<String, List<BoardObject>> get _replacements {
    final result = <String, List<BoardObject>>{
      for (final o in _preview) o.id: [o],
      ..._pieces,
      for (final id in _erased) id: const [],
    };
    return result;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      final aiPreview = widget.aiPreview;
      if (aiPreview != null) return _previewBuild(size, aiPreview);
      final objects = board.index
          .queryObjects(view.visibleRect(size).inflate(32 / view.scale))
          .where(board.isVisible)
          .toList();
      final visibleIds = objects.map((o) => o.id).toSet();
      objects.addAll(board.selected.where((o) => !visibleIds.contains(o.id)));
      for (final o in _preview) {
        if (!visibleIds.contains(o.id) && !board.selection.contains(o.id)) {
          final original = board.index[o.id];
          if (original != null && board.isVisible(original)) {
            objects.add(original);
          }
        }
      }
      final imageObjects = objects
          .where((o) => o.kind == ObjectKind.image)
          .toList();
      _visibleImageIds = imageObjects.map((o) => o.id).toSet();
      _images.retain(_visibleImageIds);
      final perImageLimit = math
          .sqrt(_images.maxBytes / (4 * math.max(1, imageObjects.length)))
          .floor()
          .clamp(1, 2048);
      var scheduled = 0;
      for (final object in imageObjects) {
        if (scheduled + _loading.length >= 2) break;
        final maxDimension = math.min(
          perImageLimit,
          math.max(1, (object.bounds.longestSide * view.scale * 2).ceil()),
        );
        if (_images.needsDecode(object.id, maxDimension) &&
            !_loading.contains(object.id) &&
            !_failed.contains(object.id)) {
          scheduled++;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                _loading.length < 2 &&
                _visibleImageIds.contains(object.id) &&
                !_loading.contains(object.id) &&
                _images.needsDecode(object.id, maxDimension)) {
              _loadImage(object, maxDimension);
            }
          });
        }
      }
      final replacements = _replacements;
      final handleObject = _handleObject;
      final handles = handleObject == null
          ? const <Offset>[]
          : handlesOf(
              replacements[handleObject.id]?.firstOrNull ?? handleObject,
            );
      final drawing =
          _gestureTool == BoardTool.pen ||
          _gestureTool == BoardTool.handwriting ||
          _gestureTool == BoardTool.diagram;
      return Focus(
        focusNode: _focus,
        onKeyEvent: _key,
        onFocusChange: (focused) {
          if (!focused) _space = false;
        },
        child: MouseRegion(
          cursor: widget.tool == BoardTool.pan
              ? SystemMouseCursors.grab
              : widget.tool == BoardTool.select
              ? SystemMouseCursors.basic
              : SystemMouseCursors.precise,
          child: Listener(
            key: const ValueKey('canvas-input'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: _down,
            onPointerMove: _move,
            onPointerUp: _up,
            onPointerCancel: (event) {
              _touches.remove(event.pointer);
              if (event.pointer == _pointer) setState(_cancel);
            },
            onPointerSignal: _scroll,
            child: Semantics(
              label: '無限キャンバス',
              child: ClipRect(
                child: CustomPaint(
                  size: size,
                  painter: BoardPainter(
                    objects: objects,
                    view: view,
                    selection: board.selection,
                    images: _images.images,
                    ink: drawing ? List.of(_ink) : const [],
                    color: widget.style.color,
                    penWidth: widget.style.width,
                    replacements: replacements,
                    handles: _drag == _Drag.move ? const [] : handles,
                    lineHandles:
                        handleObject != null && isLineObject(handleObject),
                    highlight: _attachTarget?.bounds,
                    eraser: _gestureTool == BoardTool.eraser && _end != null
                        ? _end
                        : null,
                    eraserRadius: _eraserRadius,
                    marquee: _marquee && _start != null && _end != null
                        ? Rect.fromPoints(_start!, _end!)
                        : null,
                    draft: _gestureTool == BoardTool.shape && !_panning
                        ? _draft
                        : null,
                    diagram: widget.diagram,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class BoardPainter extends CustomPainter {
  BoardPainter({
    required this.objects,
    required this.view,
    required this.selection,
    required this.images,
    required this.ink,
    required this.color,
    required this.penWidth,
    this.replacements = const {},
    this.handles = const [],
    this.lineHandles = false,
    this.highlight,
    this.eraser,
    this.eraserRadius = 10,
    this.marquee,
    this.draft,
    this.aiChanged = const {},
    this.aiRemoved = const [],
    this.diagram,
  });
  final List<BoardObject> objects;
  final ViewTransform view;
  final Set<String> selection;
  final Map<String, ui.Image> images;
  final List<InkPoint> ink;
  final int color;
  final double penWidth;

  /// Live previews: each object id is painted as the given list instead.
  final Map<String, List<BoardObject>> replacements;
  final List<Offset> handles;
  final bool lineHandles;
  final Rect? highlight;
  final Offset? eraser;
  final double eraserRadius;
  final Rect? marquee;
  final BoardObject? draft;
  final DiagramOverlay? diagram;

  /// AI preview: objects the proposal creates or changes are outlined, and
  /// the ones it deletes are drawn faded with a red outline.
  final Set<String> aiChanged;
  final List<BoardObject> aiRemoved;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xfff8f9fc), BlendMode.src);
    canvas.save();
    canvas.translate(view.translation.dx, view.translation.dy);
    canvas.scale(view.scale);
    final visible = view.visibleRect(size);
    final step =
        (gridSize * math.pow(2, math.max(0, (1 / view.scale).log2().ceil())))
            .toDouble();
    final gridPaint = Paint()..color = const Color(0xffd9deeb);
    for (
      double x = (visible.left / step).floor() * step;
      x < visible.right;
      x += step
    ) {
      for (
        double y = (visible.top / step).floor() * step;
        y < visible.bottom;
        y += step
      ) {
        canvas.drawCircle(Offset(x, y), 0.9 / view.scale, gridPaint);
      }
    }
    final selectionPaint = Paint()
      ..color = const Color(0xff6366f1)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 / view.scale;
    for (final object in objects) {
      final painted = replacements[object.id] ?? [object];
      for (final piece in painted) {
        paintObject(canvas, piece, images[object.id]);
        if (selection.contains(object.id) && !isLineObject(piece)) {
          canvas.drawRect(piece.bounds.inflate(4 / view.scale), selectionPaint);
        }
      }
    }
    if (diagram != null) _paintDiagramHints(canvas, diagram!);
    if (ink.isNotEmpty) {
      paintInk(canvas, ink, Offset.zero, color, penWidth);
    }
    if (aiRemoved.isNotEmpty) {
      for (final object in aiRemoved) {
        canvas.saveLayer(
          object.bounds.inflate(object.width + 8),
          Paint()..color = const Color(0x55000000),
        );
        paintObject(canvas, object, images[object.id]);
        canvas.restore();
        _dashedRect(
          canvas,
          object.bounds.inflate(4 / view.scale),
          const Color(0xffef4444),
        );
      }
    }
    for (final object in objects) {
      if (aiChanged.contains(object.id)) {
        _dashedRect(
          canvas,
          object.bounds.inflate(5 / view.scale),
          const Color(0xff6366f1),
        );
      }
    }
    if (draft != null) paintObject(canvas, draft!, null);
    if (highlight != null) {
      canvas.drawRect(
        highlight!.inflate(3 / view.scale),
        Paint()
          ..color = const Color(0xff22c55e)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2 / view.scale,
      );
    }
    final handleFill = Paint()..color = const Color(0xffffffff);
    for (var i = 0; i < handles.length; i++) {
      final curveHandle = lineHandles && handles.length == 3 && i == 1;
      final radius = 5 / view.scale;
      canvas.drawCircle(handles[i], radius, handleFill);
      canvas.drawCircle(
        handles[i],
        radius,
        Paint()
          ..color = curveHandle
              ? const Color(0xfff59e0b)
              : const Color(0xff6366f1)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5 / view.scale,
      );
    }
    if (eraser != null) {
      canvas.drawCircle(
        eraser!,
        eraserRadius,
        Paint()
          ..color = const Color(0xff94a3b8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1 / view.scale,
      );
    }
    if (marquee != null) {
      canvas.drawRect(marquee!, Paint()..color = const Color(0x186366f1));
      canvas.drawRect(
        marquee!,
        Paint()
          ..color = const Color(0xff6366f1)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1 / view.scale,
      );
    }
    canvas.restore();
  }

  void _paintDiagramHints(Canvas canvas, DiagramOverlay hints) {
    const accent = Color(0xff6366f1), faint = Color(0x806366f1);
    final px = 1 / view.scale;
    void line(Offset a, Offset b, Color color) => canvas.drawPath(
      dashPath(
        Path()
          ..moveTo(a.dx, a.dy)
          ..lineTo(b.dx, b.dy),
        LineDash.dashed,
        2 * px,
      ),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2 * px,
    );
    if (hints.row case (final a, final b)) line(a, b, faint);
    for (final slot in hints.slots) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(slot.rect, Radius.circular(8 * px)),
        Paint()..color = const Color(0x0d6366f1),
      );
      _dashedRect(canvas, slot.rect, faint);
      _paintText(
        canvas,
        slot.label,
        slot.rect.deflate(6 * px),
        faint.toARGB32(),
        12 * px,
      );
    }
    for (final (rect, color) in [
      (hints.focus, accent),
      (hints.target, const Color(0xff22c55e)),
    ]) {
      if (rect == null) continue;
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect.inflate(5 * px), Radius.circular(8 * px)),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2 * px,
      );
    }
    for (final (a, b) in hints.links) {
      line(a, b, accent);
      canvas.drawCircle(b, 4 * px, Paint()..color = accent);
    }
    for (final stroke in hints.ink) {
      paintObject(canvas, stroke, null);
    }
  }

  void _dashedRect(Canvas canvas, Rect rect, Color color) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 / view.scale;
    final dash = 6 / view.scale;
    final corners = [
      rect.topLeft,
      rect.topRight,
      rect.bottomRight,
      rect.bottomLeft,
      rect.topLeft,
    ];
    for (var i = 0; i < 4; i++) {
      final a = corners[i];
      final b = corners[i + 1];
      final length = (b - a).distance;
      if (length == 0) continue;
      final step = (b - a) / length;
      for (var d = 0.0; d < length; d += dash * 2) {
        canvas.drawLine(
          a + step * d,
          a + step * math.min(length, d + dash),
          paint,
        );
      }
    }
  }

  static void paintInk(
    Canvas canvas,
    List<InkPoint> points,
    Offset origin,
    int color,
    double width,
  ) {
    final paint = Paint()
      ..color = Color(color)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    if (points.length == 1) {
      canvas.drawCircle(
        origin + points.first.position,
        width / 2,
        Paint()..color = Color(color),
      );
    }
    for (var i = 1; i < points.length; i++) {
      paint.strokeWidth = width * (0.3 + 0.7 * points[i].pressure);
      canvas.drawLine(
        origin + points[i - 1].position,
        origin + points[i].position,
        paint,
      );
    }
  }

  static void _paintText(
    Canvas canvas,
    String text,
    Rect area,
    int color,
    double fontSize, {
    TextAlign align = TextAlign.left,
    bool center = false,
  }) {
    if (text.isEmpty || area.width <= 0) return;
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: Color(color), fontSize: fontSize),
      ),
      textAlign: align,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(1, area.width));
    final origin = center
        ? area.center - Offset(painter.width / 2, painter.height / 2)
        : area.topLeft;
    painter.paint(canvas, origin);
    painter.dispose();
  }

  static Paint _strokePaint(BoardObject object) => Paint()
    ..color = Color(object.color)
    ..style = PaintingStyle.stroke
    ..strokeWidth = object.width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  static void _paintLine(Canvas canvas, BoardObject object) {
    final polyline = linePolyline(object);
    if (polyline.length < 2) return;
    final trimmed = List.of(polyline);
    void trim(int at, int toward, ArrowHead head) {
      final inset = arrowHeadInset(head, object.width);
      final delta = trimmed[toward] - trimmed[at];
      if (inset <= 0 || delta.distance == 0) return;
      trimmed[at] += delta / delta.distance * math.min(inset, delta.distance);
    }

    trim(0, 1, object.startHead);
    trim(trimmed.length - 1, trimmed.length - 2, object.endHead);
    final path = Path()..addPolygon(trimmed, false);
    canvas.drawPath(
      dashPath(path, object.dash, object.width),
      _strokePaint(object),
    );
    final color = Color(object.color);
    paintArrowHead(
      canvas,
      object.startHead,
      polyline.first,
      polyline[1],
      object.width,
      color,
    );
    paintArrowHead(
      canvas,
      object.endHead,
      polyline.last,
      polyline[polyline.length - 2],
      object.width,
      color,
    );
    if (object.text.isNotEmpty) {
      final painter = TextPainter(
        text: TextSpan(
          text: object.text,
          style: TextStyle(
            color: Color(object.textColor),
            fontSize: object.fontSize,
          ),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: 240);
      final label = lineLabelRect(object, polyline, painter.size);
      canvas.drawRect(
        Rect.fromLTRB(
          label.left - 4,
          label.top - 2,
          label.right + 4,
          label.bottom + 2,
        ),
        Paint()..color = const Color(0xfff8f9fc),
      );
      painter.paint(canvas, label.topLeft);
      painter.dispose();
    }
  }

  /// The title of a frame in its top left corner; on a tab for the operator
  /// and condition of a sequence frame.
  static void _paintFrameTitle(Canvas canvas, BoardObject object) {
    if (object.text.isEmpty) return;
    final b = object.bounds;
    final pad = object.fontSize * 0.4;
    final painter = TextPainter(
      text: TextSpan(
        text: object.text,
        style: TextStyle(
          color: Color(object.textColor),
          fontSize: object.fontSize,
          fontWeight: FontWeight.w600,
        ),
      ),
      maxLines: 1,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(1, b.width - pad * 3));
    if (object.role == DiagramRole.boundary) {
      painter.paint(canvas, b.topLeft + Offset(pad, pad * 0.5));
      painter.dispose();
      return;
    }
    final right = b.left + painter.width + pad * 2;
    final bottom = b.top + painter.height + pad * 0.5;
    final tab = Path()
      ..moveTo(b.left, b.top)
      ..lineTo(right + pad, b.top)
      ..lineTo(right + pad, bottom - pad)
      ..lineTo(right, bottom)
      ..lineTo(b.left, bottom)
      ..close();
    canvas.drawPath(tab, Paint()..color = const Color(0xffe2e8f0));
    canvas.drawPath(tab, _strokePaint(object));
    painter.paint(canvas, b.topLeft + Offset(pad, pad * 0.25));
    painter.dispose();
  }

  static void paintObject(Canvas canvas, BoardObject object, ui.Image? image) {
    final b = object.bounds;
    switch (object.kind) {
      case ObjectKind.stroke:
        paintInk(canvas, object.points, b.topLeft, object.color, object.width);
      case ObjectKind.text:
        if (object.fillColor != null) {
          canvas.drawRect(b, Paint()..color = Color(object.fillColor!));
        }
        canvas.save();
        canvas.clipRect(b);
        _paintText(canvas, object.text, b, object.color, object.width);
        canvas.restore();
      case ObjectKind.shape:
      case ObjectKind.connector:
        if (isLineObject(object)) {
          _paintLine(canvas, object);
          return;
        }
        final path = objectShapePath(object);
        if (path == null) return;
        if (object.fillColor != null) {
          canvas.drawPath(path, Paint()..color = Color(object.fillColor!));
        }
        final stroke = _strokePaint(object);
        canvas.drawPath(dashPath(path, object.dash, object.width), stroke);
        final detail = shapeDetailPath(object.shape, b);
        if (detail != null) {
          canvas.drawPath(dashPath(detail, object.dash, object.width), stroke);
        }
        if (isDiagramFrame(object)) {
          _paintFrameTitle(canvas, object);
          return;
        }
        if (object.text.isNotEmpty) {
          canvas.save();
          canvas.clipRect(b);
          _paintText(
            canvas,
            object.text,
            labelRect(object),
            object.textColor,
            object.fontSize,
            align: TextAlign.center,
            center: true,
          );
          canvas.restore();
        }
      case ObjectKind.image:
        if (image != null) {
          canvas.drawImageRect(
            image,
            Rect.fromLTWH(
              0,
              0,
              image.width.toDouble(),
              image.height.toDouble(),
            ),
            b,
            Paint()..filterQuality = FilterQuality.medium,
          );
        } else {
          canvas.drawRect(b, Paint()..color = const Color(0xffe4e7f0));
        }
      case ObjectKind.audio:
        final card = RRect.fromRectAndRadius(b, const Radius.circular(12));
        canvas.drawRRect(
          card,
          Paint()..color = Color(object.fillColor ?? 0xffeef0ff),
        );
        canvas.drawRRect(card, _strokePaint(object));
        final radius = math.min(16.0, b.height / 2 - 6);
        if (radius > 4) {
          final c = Offset(b.left + 12 + radius, b.center.dy);
          canvas.drawCircle(c, radius, Paint()..color = Color(object.color));
          final s = radius * 0.45;
          canvas.drawPath(
            Path()..addPolygon([
              c + Offset(-s * 0.7, -s),
              c + Offset(s, 0),
              c + Offset(-s * 0.7, s),
            ], true),
            Paint()..color = const Color(0xffffffff),
          );
          canvas.save();
          canvas.clipRect(b);
          _paintText(
            canvas,
            object.text,
            Rect.fromLTRB(c.dx + radius + 8, b.top, b.right - 8, b.bottom),
            object.textColor,
            14,
            center: true,
          );
          canvas.restore();
        }
      case ObjectKind.group:
      case ObjectKind.aiResult:
        canvas.drawRect(b, _strokePaint(object));
    }
  }

  @override
  bool shouldRepaint(BoardPainter oldDelegate) => true;
}

extension on double {
  double log2() => math.log(this) / math.ln2;
}

Future<ui.FrameInfo> decodeBoardImage(
  Uint8List bytes, {
  int maxDimension = 2048,
}) async {
  // Flutter's codec reports unsupported/corrupt media as a plain Exception.
  // Keep that catch confined to the codec boundary and expose a format error.
  ui.Codec? codec;
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final scale = math.min(
      1.0,
      maxDimension / math.max(descriptor.width, descriptor.height),
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    return await codec.getNextFrame();
  } on Exception catch (error) {
    throw FormatException('画像をデコードできません: $error');
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

class DecodedImageCache {
  DecodedImageCache({this.maxBytes = 64 * 1024 * 1024});
  final int maxBytes;
  final Map<String, ui.Image> _images = {};
  final Map<String, int> _requestedDimensions = {};
  int get bytes => _images.values.fold(
    0,
    (total, image) => total + image.width * image.height * 4,
  );
  Map<String, ui.Image> get images => Map.unmodifiable(_images);

  bool needsDecode(String id, int dimension) =>
      !_images.containsKey(id) || dimension > _requestedDimensions[id]! * 1.25;

  void put(String id, ui.Image image, {int? requestedDimension}) {
    _images.remove(id)?.dispose();
    _images[id] = image;
    _requestedDimensions[id] =
        requestedDimension ?? math.max(image.width, image.height);
    while (bytes > maxBytes && _images.isNotEmpty) {
      final oldest = _images.keys.first;
      _images.remove(oldest)!.dispose();
      _requestedDimensions.remove(oldest);
    }
  }

  void retain(Set<String> ids) {
    for (final id in _images.keys.where((id) => !ids.contains(id)).toList()) {
      _images.remove(id)!.dispose();
      _requestedDimensions.remove(id);
    }
  }

  void dispose() {
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _requestedDimensions.clear();
  }
}
