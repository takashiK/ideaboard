import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'board_controller.dart';
import 'document.dart';

enum BoardTool { select, pen, eraser, text, shape, pan }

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
    required this.shape,
    required this.color,
    required this.penWidth,
    required this.fingerDrawing,
    required this.transform,
    required this.onTransform,
    required this.onEditText,
    required this.onError,
    this.enabled = true,
  });
  final bool enabled;
  final BoardController controller;
  final BoardTool tool;
  final ShapeKind shape;
  final int color;
  final double penWidth;
  final bool fingerDrawing;
  final ViewTransform transform;
  final VoidCallback onTransform;
  final void Function(Offset, BoardObject?) onEditText;
  final void Function(Object) onError;

  @override
  State<CanvasViewport> createState() => _CanvasViewportState();
}

class _CanvasViewportState extends State<CanvasViewport> {
  final FocusNode _focus = FocusNode();
  final Map<int, Offset> _touches = {};
  final DecodedImageCache _images = DecodedImageCache();
  Set<String> _visibleImageIds = {};
  final Set<String> _loading = {};
  final Set<String> _failed = {};
  final List<InkPoint> _ink = [];
  final Set<String> _erased = {};
  int? _pointer;
  Offset? _start;
  Offset? _end;
  Offset _moveDelta = Offset.zero;
  bool _panning = false;
  bool _space = false;
  bool _marquee = false;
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
    if (oldWidget.tool != widget.tool || !widget.enabled) _cancel();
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
    _pointer = null;
    _start = null;
    _end = null;
    _ink.clear();
    _erased.clear();
    _moveDelta = Offset.zero;
    _panning = false;
    _marquee = false;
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
    _gestureTool = widget.tool;
    _start = view.toWorld(event.localPosition);
    _end = _start;
    _panning =
        _space ||
        widget.tool == BoardTool.pan ||
        event.buttons == kMiddleMouseButton ||
        (event.kind == PointerDeviceKind.touch && !widget.fingerDrawing);
    if (_panning) return;
    final tool = event.kind == PointerDeviceKind.invertedStylus
        ? BoardTool.eraser
        : widget.tool;
    _gestureTool = tool;
    switch (tool) {
      case BoardTool.pen:
        _ink.add(_point(event));
      case BoardTool.eraser:
        final hit = board.hitTest(_start!, 12 / view.scale);
        if (hit != null) _erased.add(hit.id);
      case BoardTool.select:
        final hit = board.hitTest(_start!, 6 / view.scale);
        _baseSelection = Set.of(board.selection);
        if (hit == null) {
          _marquee = true;
          if (!_shift) board.select({});
        } else {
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
              hit.kind == ObjectKind.text) {
            _cancel();
            widget.onEditText(hit.bounds.topLeft, hit);
          }
          _lastTap = event.timeStamp;
          _lastTapPosition = event.localPosition;
        }
      case BoardTool.text:
      case BoardTool.shape:
      case BoardTool.pan:
        break;
    }
    setState(() {});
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
    if (_panning) {
      view.translation += event.localDelta;
      setState(() {});
      widget.onTransform();
      return;
    }
    _end = view.toWorld(event.localPosition);
    switch (_gestureTool) {
      case BoardTool.pen:
        _ink.add(_point(event));
      case BoardTool.eraser:
        final hit = board.hitTest(_end!, 12 / view.scale);
        if (hit != null) _erased.add(hit.id);
      case BoardTool.select:
        if (!_marquee) _moveDelta = _end! - _start!;
      default:
        break;
    }
    setState(() {});
  }

  void _up(PointerUpEvent event) {
    _touches.remove(event.pointer);
    if (event.pointer != _pointer) return;
    if (!_panning && _start != null) {
      try {
        switch (_gestureTool) {
          case BoardTool.pen:
            final layer = board.activeLayerId;
            if (layer == null) throw StateError('表示中の編集可能なレイヤーがありません。');
            final points = [..._ink, _point(event)];
            final bounds = _inkBounds(points);
            board.addObjects([
              BoardObject(
                id: newId(),
                kind: ObjectKind.stroke,
                bounds: bounds,
                layerId: layer,
                color: widget.color,
                width: widget.penWidth,
                points: points
                    .map(
                      (p) => InkPoint(
                        p.position - bounds.topLeft,
                        pressure: p.pressure,
                        tilt: p.tilt,
                        timestamp: p.timestamp,
                        device: p.device,
                      ),
                    )
                    .toList(),
              ),
            ]);
          case BoardTool.shape:
            final layer = board.activeLayerId;
            if (layer == null) throw StateError('表示中の編集可能なレイヤーがありません。');
            var end = view.toWorld(event.localPosition);
            if ((end - _start!).distance < 3 / view.scale) {
              end = _start! + const Offset(160, 100);
            }
            final bounds = Rect.fromPoints(_start!, end);
            board.addObjects([
              BoardObject(
                id: newId(),
                kind: ObjectKind.shape,
                bounds: bounds,
                shape: widget.shape,
                layerId: layer,
                color: widget.color,
                width: widget.penWidth,
                points: [
                  InkPoint(_start! - bounds.topLeft),
                  InkPoint(end - bounds.topLeft),
                ],
              ),
            ]);
          case BoardTool.text:
            widget.onEditText(_start!, null);
          case BoardTool.eraser:
            if (_erased.isNotEmpty) {
              board.select(_erased);
              board.deleteSelection();
            }
          case BoardTool.select:
            if (_marquee) {
              final rect = Rect.fromPoints(
                _start!,
                view.toWorld(event.localPosition),
              );
              final ids = board.index
                  .queryObjects(rect)
                  .where((o) => o.bounds.inflate(1).overlaps(rect))
                  .map((o) => o.id)
                  .toSet();
              board.select({if (_shift) ..._baseSelection, ...ids});
            } else if (_moveDelta.distance > 0) {
              board.replaceObjects(
                board.selected.map((o) => o.translated(_moveDelta)).toList(),
              );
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
    if (event.logicalKey == LogicalKeyboardKey.space) {
      _space = event is! KeyUpEvent;
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      setState(_cancel);
      board.select({});
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.delete ||
        event.logicalKey == LogicalKeyboardKey.backspace) {
      try {
        board.deleteSelection();
      } on StateError catch (error) {
        widget.onError(error);
      }
      return KeyEventResult.handled;
    }
    final ctrl =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyA) {
      board.select(board.page.objects.map((o) => o.id).toSet());
      return KeyEventResult.handled;
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyZ) {
      _cancel();
      if (_shift) {
        board.redo();
      } else {
        board.undo();
      }
      return KeyEventResult.handled;
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyY) {
      _cancel();
      board.redo();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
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

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      final objects = board.index
          .queryObjects(view.visibleRect(size).inflate(32 / view.scale))
          .where(board.isVisible)
          .toList();
      final visibleIds = objects.map((o) => o.id).toSet();
      objects.addAll(board.selected.where((o) => !visibleIds.contains(o.id)));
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
                    ink: List.of(_ink),
                    color: widget.color,
                    penWidth: widget.penWidth,
                    moveDelta: _moveDelta,
                    erased: _erased,
                    marquee: _marquee && _start != null && _end != null
                        ? Rect.fromPoints(_start!, _end!)
                        : null,
                    draft:
                        _gestureTool == BoardTool.shape &&
                            !_panning &&
                            _start != null &&
                            _end != null
                        ? BoardObject(
                            id: 'draft',
                            kind: ObjectKind.shape,
                            shape: widget.shape,
                            bounds: Rect.fromPoints(_start!, _end!),
                            color: widget.color,
                            width: widget.penWidth,
                            points: [
                              InkPoint(
                                _start! -
                                    Rect.fromPoints(_start!, _end!).topLeft,
                              ),
                              InkPoint(
                                _end! - Rect.fromPoints(_start!, _end!).topLeft,
                              ),
                            ],
                          )
                        : null,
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

Rect _inkBounds(List<InkPoint> points) {
  var left = points.first.position.dx;
  var right = left;
  var top = points.first.position.dy;
  var bottom = top;
  for (final point in points) {
    left = math.min(left, point.position.dx);
    right = math.max(right, point.position.dx);
    top = math.min(top, point.position.dy);
    bottom = math.max(bottom, point.position.dy);
  }
  return Rect.fromLTRB(left, top, right, bottom);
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
    this.moveDelta = Offset.zero,
    this.marquee,
    this.draft,
    this.erased = const {},
  });
  final List<BoardObject> objects;
  final ViewTransform view;
  final Set<String> selection;
  final Map<String, ui.Image> images;
  final List<InkPoint> ink;
  final int color;
  final double penWidth;
  final Offset moveDelta;
  final Rect? marquee;
  final BoardObject? draft;
  final Set<String> erased;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xfff8f9fc), BlendMode.src);
    canvas.save();
    canvas.translate(view.translation.dx, view.translation.dy);
    canvas.scale(view.scale);
    final visible = view.visibleRect(size);
    final step = (24 * math.pow(2, math.max(0, (1 / view.scale).log2().ceil())))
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
    for (final object in objects) {
      if (erased.contains(object.id)) continue;
      final translated = selection.contains(object.id)
          ? object.translated(moveDelta)
          : object;
      paintObject(canvas, translated, images[object.id]);
      if (selection.contains(object.id)) {
        canvas.drawRect(
          translated.bounds.inflate(5 / view.scale),
          Paint()
            ..color = const Color(0xff6366f1)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5 / view.scale,
        );
      }
    }
    if (ink.isNotEmpty) {
      paintInk(canvas, ink, Offset.zero, color, penWidth);
    }
    if (draft != null) paintObject(canvas, draft!, null);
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

  static void paintObject(Canvas canvas, BoardObject object, ui.Image? image) {
    final b = object.bounds;
    final paint = Paint()
      ..color = Color(object.color)
      ..style = PaintingStyle.stroke
      ..strokeWidth = object.width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    switch (object.kind) {
      case ObjectKind.stroke:
        paintInk(canvas, object.points, b.topLeft, object.color, object.width);
      case ObjectKind.text:
        final text = TextPainter(
          text: TextSpan(
            text: object.text,
            style: TextStyle(
              color: Color(object.color),
              fontSize: object.width,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: math.max(1, b.width));
        canvas.save();
        canvas.clipRect(b);
        text.paint(canvas, b.topLeft);
        canvas.restore();
      case ObjectKind.shape:
      case ObjectKind.connector:
        final shape = object.kind == ObjectKind.connector
            ? ShapeKind.arrow
            : object.shape;
        switch (shape) {
          case ShapeKind.rectangle:
            canvas.drawRRect(
              RRect.fromRectAndRadius(b, const Radius.circular(8)),
              paint,
            );
          case ShapeKind.ellipse:
            canvas.drawOval(b, paint);
          case ShapeKind.triangle:
            canvas.drawPath(
              Path()
                ..moveTo(b.center.dx, b.top)
                ..lineTo(b.right, b.bottom)
                ..lineTo(b.left, b.bottom)
                ..close(),
              paint,
            );
          case ShapeKind.diamond:
            canvas.drawPath(
              Path()
                ..moveTo(b.center.dx, b.top)
                ..lineTo(b.right, b.center.dy)
                ..lineTo(b.center.dx, b.bottom)
                ..lineTo(b.left, b.center.dy)
                ..close(),
              paint,
            );
          case ShapeKind.line:
          case ShapeKind.arrow:
            final start = object.points.isEmpty
                ? b.topLeft
                : b.topLeft + object.points.first.position;
            final end = object.points.isEmpty
                ? b.bottomRight
                : b.topLeft + object.points.last.position;
            canvas.drawLine(start, end, paint);
            if (shape == ShapeKind.arrow && (end - start).distance > 0) {
              final angle = math.atan2(end.dy - start.dy, end.dx - start.dx);
              final length = math.min(16.0, (end - start).distance / 3);
              for (final turn in [-0.5, 0.5]) {
                canvas.drawLine(
                  end,
                  end -
                      Offset(math.cos(angle + turn), math.sin(angle + turn)) *
                          length,
                  paint,
                );
              }
            }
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
      case ObjectKind.group:
      case ObjectKind.audio:
      case ObjectKind.aiResult:
        canvas.drawRect(b, paint);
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
