import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:google_mlkit_digital_ink_recognition/google_mlkit_digital_ink_recognition.dart'
    as mlkit;
import 'package:material_ui/material_ui.dart';

import 'canvas_viewport.dart';
import 'document.dart';

/// Converts handwritten strokes into text candidates (best first).
abstract class HandwritingRecognizer {
  bool get isSupported;
  Future<List<String>> recognize(List<BoardObject> strokes);
}

HandwritingRecognizer createPlatformRecognizer() {
  if (Platform.isWindows) return WindowsHandwritingRecognizer();
  if (Platform.isAndroid || Platform.isIOS) return MlKitHandwritingRecognizer();
  return const UnsupportedHandwritingRecognizer();
}

class UnsupportedHandwritingRecognizer implements HandwritingRecognizer {
  const UnsupportedHandwritingRecognizer();
  @override
  bool get isSupported => false;
  @override
  Future<List<String>> recognize(List<BoardObject> strokes) async => const [];
}

/// Strokes in world coordinates, ordered by drawing time.
List<List<InkPoint>> worldStrokes(List<BoardObject> strokes) {
  final sorted = List.of(strokes)
    ..sort(
      (a, b) => a.points.first.timestamp.compareTo(b.points.first.timestamp),
    );
  return [
    for (final s in sorted)
      [
        for (final p in s.points)
          InkPoint(
            s.bounds.topLeft + p.position,
            pressure: p.pressure,
            timestamp: p.timestamp,
          ),
      ],
  ];
}

/// Windows Ink recognizer exposed by the runner (windows/runner).
class WindowsHandwritingRecognizer implements HandwritingRecognizer {
  static const _channel = MethodChannel('ideaboard/handwriting');

  @override
  bool get isSupported => true;

  @override
  Future<List<String>> recognize(List<BoardObject> strokes) async {
    final data = [
      for (final stroke in worldStrokes(strokes))
        Float64List.fromList([
          for (final p in stroke) ...[p.position.dx, p.position.dy, p.pressure],
        ]),
    ];
    final List<Object?>? result;
    try {
      result = await _channel.invokeMethod<List<Object?>>('recognize', {
        'strokes': data,
        'language': 'ja',
      });
    } on PlatformException catch (error) {
      throw StateError('手書き認識に失敗しました: ${error.message ?? error.code}');
    } on MissingPluginException {
      throw StateError('この環境では手書き認識を利用できません。');
    }
    final segments = [
      for (final segment in result ?? const [])
        [for (final c in segment as List<Object?>) c as String],
    ];
    return _rankOrCombine(segments);
  }
}

/// Word checker implemented by each platform runner
/// (windows/runner/word_checker.cpp, android WordChecker.kt, ios AppDelegate).
const _wordChannel = MethodChannel('ideaboard/handwriting');

Future<List<int>> _scoreWords(List<String> texts) async {
  final scores = await _wordChannel.invokeListMethod<int>('scoreWords', texts);
  if (scores == null || scores.length != texts.length) {
    throw PlatformException(code: 'bad_scores');
  }
  return scores;
}

/// [rankCandidates] when the platform can check words, otherwise the
/// recogniser's own order.
Future<List<String>> _rankOrCombine(List<List<String>> segments) async {
  try {
    return await rankCandidates(segments, _scoreWords);
  } on PlatformException {
    return combineSegments(segments);
  } on MissingPluginException {
    return combineSegments(segments);
  }
}

String _joinSegments(List<String> parts) {
  final ascii = RegExp(r'[A-Za-z0-9]');
  final buffer = StringBuffer();
  for (final part in parts) {
    final previous = buffer.isEmpty ? '' : buffer.toString()[buffer.length - 1];
    if (previous.isNotEmpty &&
        ascii.hasMatch(previous) &&
        part.isNotEmpty &&
        ascii.hasMatch(part[0])) {
      buffer.write(' ');
    }
    buffer.write(part);
  }
  return buffer.toString();
}

/// Joins per-segment candidates into up to [limit] whole-text candidates:
/// the best string plus variants that swap one segment's alternative.
List<String> combineSegments(List<List<String>> segments, {int limit = 5}) {
  final usable = [
    for (final s in segments)
      if (s.isNotEmpty) s,
  ];
  if (usable.isEmpty) return const [];
  final best = [for (final s in usable) s.first];
  final results = <String>{_joinSegments(best)};
  for (var rank = 1; results.length < limit; rank++) {
    var added = false;
    for (var i = 0; i < usable.length && results.length < limit; i++) {
      if (rank >= usable[i].length) continue;
      added = true;
      results.add(_joinSegments([...best]..[i] = usable[i][rank]));
    }
    if (!added) break;
  }
  return results.toList();
}

/// Like [combineSegments], but checks the readings against a dictionary.
/// [score] rates texts (lower = more word-like). The recogniser's own best
/// reading stays first so that words missing from the dictionary are never
/// "corrected" away. Next comes that reading with every segment swapped for
/// its most word-like alternative (when that differs), then the remaining
/// variants, most word-like first.
Future<List<String>> rankCandidates(
  List<List<String>> segments,
  Future<List<int>> Function(List<String> texts) score, {
  int limit = 5,
}) async {
  final usable = [
    for (final s in segments)
      if (s.isNotEmpty) s,
  ];
  if (usable.isEmpty) return const [];
  final best = [for (final s in usable) s.first];
  final first = _joinSegments(best);
  // variants[i][rank] is the best reading with segment i read as rank.
  final variants = [
    for (var i = 0; i < usable.length; i++)
      [
        for (final reading in usable[i])
          _joinSegments([...best]..[i] = reading),
      ],
  ];
  final order = <String>[first];
  for (var rank = 1; ; rank++) {
    var added = false;
    for (final v in variants) {
      if (rank >= v.length) continue;
      added = true;
      if (!order.contains(v[rank])) order.add(v[rank]);
    }
    if (!added) break;
  }
  final scores = await score(order);
  final scoreOf = {for (var i = 0; i < order.length; i++) order[i]: scores[i]};

  final checked = List.of(best);
  for (var i = 0; i < usable.length; i++) {
    var lowest = scoreOf[first]!;
    for (var rank = 1; rank < usable[i].length; rank++) {
      final s = scoreOf[variants[i][rank]]!;
      if (s < lowest) {
        lowest = s;
        checked[i] = usable[i][rank];
      }
    }
  }
  final rest = [for (var i = 1; i < order.length; i++) (i, order[i])]
    ..sort((a, b) {
      final byScore = scoreOf[a.$2]!.compareTo(scoreOf[b.$2]!);
      return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
    });
  return {
    first,
    _joinSegments(checked),
    for (final (_, text) in rest) text,
  }.take(limit).toList();
}

/// Google ML Kit digital ink (Android / iOS). The Japanese model (~20 MB) is
/// downloaded on first use.
class MlKitHandwritingRecognizer implements HandwritingRecognizer {
  static const _language = 'ja';

  @override
  bool get isSupported => true;

  @override
  Future<List<String>> recognize(List<BoardObject> strokes) async {
    final models = mlkit.DigitalInkRecognizerModelManager();
    try {
      if (!await models.isModelDownloaded(_language) &&
          !await models.downloadModel(_language, isWifiRequired: false)) {
        throw StateError('手書き認識モデルをダウンロードできませんでした。');
      }
      final ink = mlkit.Ink()
        ..strokes = [
          for (final stroke in worldStrokes(strokes))
            mlkit.Stroke()
              ..points = [
                for (final p in stroke)
                  mlkit.StrokePoint(
                    x: p.position.dx,
                    y: p.position.dy,
                    t: p.timestamp ~/ 1000,
                  ),
              ],
        ];
      final recognizer = mlkit.DigitalInkRecognizer(languageCode: _language);
      final List<String> readings;
      try {
        final candidates = await recognizer.recognize(ink);
        readings = [
          for (final c in candidates)
            if (c.text.isNotEmpty) c.text,
        ];
      } finally {
        await recognizer.close();
      }
      // ML Kit reads the whole ink at once: one segment of alternatives.
      return await _rankOrCombine([readings]);
    } on PlatformException catch (error) {
      throw StateError('手書き認識に失敗しました: ${error.message ?? error.code}');
    }
  }
}

const _minRecognizedFontSize = 12.0;

/// Font size at which [text] roughly covers the handwriting [bounds]: sized by
/// the height of one handwritten line, then shrunk so the widest line is not
/// much wider than the handwriting.
double fitFontSize(String text, Rect bounds) {
  final lines = math.max(1, '\n'.allMatches(text).length + 1);
  var size = (bounds.height / lines * 0.7)
      .clamp(_minRecognizedFontSize, 96)
      .roundToDouble();
  final width = _singleLineSize(text, size).width;
  // Handwriting is rarely spaced evenly, so allow a little overflow.
  final limit = bounds.width * 1.1;
  if (width > limit && width > 0) {
    size = math.max(
      _minRecognizedFontSize,
      (size * limit / width).floorToDouble(),
    );
  }
  return size;
}

/// Size of [text] laid out without wrapping (only explicit line breaks).
Size _singleLineSize(String text, double fontSize) {
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(fontSize: fontSize),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  final size = painter.size;
  painter.dispose();
  return size;
}

/// Shows the original ink, recognition candidates and an editable field.
/// Returns the confirmed text, or null when cancelled.
Future<String?> showHandwritingDialog(
  BuildContext context, {
  required List<BoardObject> strokes,
  required Future<List<String>> candidates,
}) => showDialog<String>(
  context: context,
  builder: (context) =>
      _HandwritingDialog(strokes: strokes, candidates: candidates),
);

class _HandwritingDialog extends StatefulWidget {
  const _HandwritingDialog({required this.strokes, required this.candidates});
  final List<BoardObject> strokes;
  final Future<List<String>> candidates;

  @override
  State<_HandwritingDialog> createState() => _HandwritingDialogState();
}

class _HandwritingDialogState extends State<_HandwritingDialog> {
  final _text = TextEditingController();
  List<String> _candidates = const [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    widget.candidates.then(
      (result) {
        if (!mounted) return;
        setState(() {
          _candidates = result;
          _loading = false;
          if (_text.text.isEmpty && result.isNotEmpty) {
            _text.text = result.first;
          }
          if (result.isEmpty) _error = '候補が見つかりませんでした。文字を入力してください。';
        });
      },
      onError: (Object error) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = error is StateError ? error.message : '$error';
        });
      },
    );
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('手書きを文字に変換'),
    content: SizedBox(
      width: 380,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 110,
            decoration: BoxDecoration(
              color: const Color(0xfff8f9fc),
              border: Border.all(color: const Color(0xffd9deeb)),
              borderRadius: BorderRadius.circular(8),
            ),
            child: CustomPaint(painter: _InkPreview(widget.strokes)),
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Row(
              children: [
                SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('認識中…'),
              ],
            ),
          if (_error != null)
            Text(
              _error!,
              style: const TextStyle(fontSize: 12, color: Color(0xffe11d48)),
            ),
          if (_candidates.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final candidate in _candidates)
                  ChoiceChip(
                    label: Text(candidate),
                    selected: _text.text == candidate,
                    onSelected: (_) => setState(() => _text.text = candidate),
                  ),
              ],
            ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('handwriting-text'),
            controller: _text,
            autofocus: true,
            decoration: const InputDecoration(labelText: '変換後の文字（修正できます）'),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('キャンセル'),
      ),
      FilledButton(
        key: const ValueKey('handwriting-apply'),
        onPressed: _text.text.trim().isEmpty
            ? null
            : () => Navigator.pop(context, _text.text.trim()),
        child: const Text('変換'),
      ),
    ],
  );
}

class _InkPreview extends CustomPainter {
  _InkPreview(this.strokes);
  final List<BoardObject> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    if (strokes.isEmpty) return;
    final bounds = strokes
        .map((s) => s.bounds.inflate(s.width))
        .reduce((a, b) => a.expandToInclude(b));
    final scale = math.min(
      1.0,
      math.min(
        (size.width - 16) / math.max(1, bounds.width),
        (size.height - 16) / math.max(1, bounds.height),
      ),
    );
    canvas.translate(
      size.width / 2 - bounds.center.dx * scale,
      size.height / 2 - bounds.center.dy * scale,
    );
    canvas.scale(scale);
    for (final stroke in strokes) {
      BoardPainter.paintObject(canvas, stroke, null);
    }
  }

  @override
  bool shouldRepaint(_InkPreview oldDelegate) => oldDelegate.strokes != strokes;
}

/// Text box placed where the handwriting was.
BoardObject recognizedText(
  List<BoardObject> strokes,
  String text,
  String layerId,
) {
  final bounds = strokes
      .map((s) => s.bounds)
      .reduce((a, b) => a.expandToInclude(b));
  final fontSize = fitFontSize(text, bounds);
  // Never wrap: the box is as wide as the text, with slack so that rounding
  // during painting cannot push the last glyph onto a new line.
  final size = _singleLineSize(text, fontSize);
  return BoardObject(
    id: newId(),
    kind: ObjectKind.text,
    bounds: Rect.fromLTWH(
      bounds.left,
      bounds.top,
      math.max(40, size.width.ceilToDouble() + 8),
      size.height.ceilToDouble() + 8,
    ),
    text: text,
    width: fontSize,
    color: strokes.first.color,
    layerId: layerId,
  );
}
