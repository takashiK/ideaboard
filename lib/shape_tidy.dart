import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'canvas_viewport.dart';
import 'document.dart';
import 'shape_recognition.dart';

/// Compares the freehand [strokes] with the recognised candidates. Returns
/// the chosen candidate, or null to keep the original ink.
Future<ShapeCandidate?> showShapeTidyDialog(
  BuildContext context, {
  required List<BoardObject> strokes,
  required ShapeRecognition recognition,
}) => showDialog<ShapeCandidate>(
  context: context,
  builder: (context) =>
      _ShapeTidyDialog(strokes: strokes, recognition: recognition),
);

class _ShapeTidyDialog extends StatefulWidget {
  const _ShapeTidyDialog({required this.strokes, required this.recognition});
  final List<BoardObject> strokes;
  final ShapeRecognition recognition;

  @override
  State<_ShapeTidyDialog> createState() => _ShapeTidyDialogState();
}

class _ShapeTidyDialogState extends State<_ShapeTidyDialog> {
  late ShapeCandidate _choice = widget.recognition.candidates.first;

  @override
  Widget build(BuildContext context) {
    final candidates = widget.recognition.candidates;
    Widget pane(String title, List<BoardObject> objects) => Expanded(
      child: Column(
        children: [
          Text(title, style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 4),
          Container(
            height: 150,
            decoration: BoxDecoration(
              border: Border.all(color: const Color(0xffdde1ea)),
              borderRadius: BorderRadius.circular(8),
            ),
            child: CustomPaint(painter: _ObjectsPreview(objects)),
          ),
        ],
      ),
    );
    return AlertDialog(
      title: const Text('図形に整形'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                pane('元の線', widget.strokes),
                const SizedBox(width: 12),
                pane('整形後', [_choice.object]),
              ],
            ),
            const SizedBox(height: 12),
            const Text('候補', style: TextStyle(fontSize: 12)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in candidates)
                  ChoiceChip(
                    key: ValueKey('shape-candidate-${c.label}'),
                    label: Text(c.label),
                    selected: identical(c, _choice),
                    onSelected: (_) => setState(() => _choice = c),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '置き換えても元の線は保持され、「手書きに戻す」で復元できます。',
              style: TextStyle(fontSize: 11, color: Color(0xff737d93)),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('元のまま'),
        ),
        FilledButton(
          key: const ValueKey('shape-replace'),
          onPressed: () => Navigator.pop(context, _choice),
          child: const Text('置き換え'),
        ),
      ],
    );
  }
}

class _ObjectsPreview extends CustomPainter {
  _ObjectsPreview(this.objects);
  final List<BoardObject> objects;

  @override
  void paint(Canvas canvas, Size size) {
    if (objects.isEmpty) return;
    final bounds = objects
        .map((o) => o.bounds)
        .reduce((a, b) => a.expandToInclude(b))
        .inflate(8);
    final scale = math.min(
      1.0,
      math.min(
        (size.width - 16) / math.max(1, bounds.width),
        (size.height - 16) / math.max(1, bounds.height),
      ),
    );
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    canvas.translate(-bounds.center.dx, -bounds.center.dy);
    for (final o in objects) {
      BoardPainter.paintObject(canvas, o, null);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ObjectsPreview oldDelegate) =>
      oldDelegate.objects != objects;
}
