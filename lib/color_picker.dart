import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Result of [showColorPicker]. [color] is null when "none" was chosen.
class ColorChoice {
  const ColorChoice(this.color);
  final int? color;
}

const swatchColors = [
  0xff27334d,
  0xff000000,
  0xff737d93,
  0xffffffff,
  0xffe11d48,
  0xfff97316,
  0xffeab308,
  0xff22c55e,
  0xff14b8a6,
  0xff3b82f6,
  0xff6366f1,
  0xffa855f7,
  0xffec4899,
  0xfffee2e2,
  0xfffef3c7,
  0xffdcfce7,
  0xffdbeafe,
  0xffede9fe,
];

final List<int> _recent = [];

/// RGB / HSV / alpha colour dialog. Returns null when cancelled.
Future<ColorChoice?> showColorPicker(
  BuildContext context, {
  required int? initial,
  String title = '色',
  bool allowNone = false,
}) => showDialog<ColorChoice>(
  context: context,
  builder: (context) =>
      ColorPickerDialog(initial: initial, title: title, allowNone: allowNone),
);

class ColorPickerDialog extends StatefulWidget {
  const ColorPickerDialog({
    super.key,
    required this.initial,
    required this.title,
    this.allowNone = false,
  });
  final int? initial;
  final String title;
  final bool allowNone;

  @override
  State<ColorPickerDialog> createState() => _ColorPickerDialogState();
}

class _ColorPickerDialogState extends State<ColorPickerDialog> {
  late HSVColor _hsv = HSVColor.fromColor(Color(widget.initial ?? 0xff27334d));
  bool _rgbMode = true;
  late final TextEditingController _hex = TextEditingController(
    text: hexOf(_argb),
  );

  int get _argb => _hsv.toColor().toARGB32();

  static String hexOf(int argb) =>
      '#${argb.toRadixString(16).padLeft(8, '0').toUpperCase()}';

  /// Parses `#RRGGBB` or `#AARRGGBB`.
  static int? parseHex(String text) {
    final value = text.trim().replaceFirst('#', '');
    if (!RegExp(r'^([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').hasMatch(value)) {
      return null;
    }
    final parsed = int.parse(value, radix: 16);
    return value.length == 6 ? 0xff000000 | parsed : parsed;
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor hsv, {bool updateHex = true}) {
    setState(() => _hsv = hsv);
    if (updateHex) _hex.text = hexOf(_argb);
  }

  void _setArgb(int argb) => _set(HSVColor.fromColor(Color(argb)));

  Widget _slider(
    String label,
    double value,
    double max,
    ValueChanged<double> onChanged, {
    List<Color>? gradient,
  }) => Row(
    children: [
      SizedBox(width: 28, child: Text(label)),
      Expanded(
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (gradient != null)
              Container(
                height: 6,
                margin: const EdgeInsets.symmetric(horizontal: 24),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(3),
                  gradient: LinearGradient(colors: gradient),
                ),
              ),
            Slider(
              key: ValueKey('color-$label'),
              value: value.clamp(0, max),
              max: max,
              onChanged: onChanged,
            ),
          ],
        ),
      ),
      SizedBox(
        width: 40,
        child: Text(
          value.round().toString(),
          textAlign: TextAlign.right,
          style: const TextStyle(fontSize: 12),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final color = _hsv.toColor();
    final argb = _argb;
    final r = (argb >> 16) & 0xff;
    final g = (argb >> 8) & 0xff;
    final b = argb & 0xff;
    final a = (argb >> 24) & 0xff;
    int withChannel(int shift, double v) =>
        (argb & ~(0xff << shift)) | (v.round() << shift);
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: color,
                      border: Border.all(color: const Color(0xffd9deeb)),
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('color-hex'),
                      controller: _hex,
                      decoration: const InputDecoration(
                        labelText: 'HEX (#AARRGGBB)',
                        isDense: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(
                          RegExp(r'[#0-9a-fA-F]'),
                        ),
                      ],
                      onChanged: (text) {
                        final parsed = parseHex(text);
                        if (parsed != null) {
                          _set(
                            HSVColor.fromColor(Color(parsed)),
                            updateHex: false,
                          );
                        }
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('RGB')),
                  ButtonSegment(value: false, label: Text('HSV')),
                ],
                selected: {_rgbMode},
                onSelectionChanged: (value) =>
                    setState(() => _rgbMode = value.first),
              ),
              const SizedBox(height: 8),
              if (_rgbMode) ...[
                _slider(
                  'R',
                  r.toDouble(),
                  255,
                  (v) => _setArgb(withChannel(16, v)),
                ),
                _slider(
                  'G',
                  g.toDouble(),
                  255,
                  (v) => _setArgb(withChannel(8, v)),
                ),
                _slider(
                  'B',
                  b.toDouble(),
                  255,
                  (v) => _setArgb(withChannel(0, v)),
                ),
              ] else ...[
                _slider(
                  'H',
                  _hsv.hue,
                  360,
                  (v) => _set(_hsv.withHue(v.clamp(0, 359.99))),
                  gradient: [
                    for (var h = 0; h <= 360; h += 60)
                      HSVColor.fromAHSV(1, h % 360, 1, 1).toColor(),
                  ],
                ),
                _slider(
                  'S',
                  _hsv.saturation * 100,
                  100,
                  (v) => _set(_hsv.withSaturation(v / 100)),
                ),
                _slider(
                  'V',
                  _hsv.value * 100,
                  100,
                  (v) => _set(_hsv.withValue(v / 100)),
                ),
              ],
              _slider(
                'A',
                a / 255 * 100,
                100,
                (v) => _set(_hsv.withAlpha(v / 100)),
                gradient: [color.withAlpha(0), color.withAlpha(255)],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final swatch in {..._recent, ...swatchColors})
                    InkWell(
                      key: ValueKey('swatch-$swatch'),
                      onTap: () => _setArgb(swatch),
                      child: Container(
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          color: Color(swatch),
                          shape: BoxShape.circle,
                          border: Border.all(color: const Color(0xffd9deeb)),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('キャンセル'),
        ),
        if (widget.allowNone)
          TextButton(
            onPressed: () => Navigator.pop(context, const ColorChoice(null)),
            child: const Text('なし'),
          ),
        FilledButton(
          key: const ValueKey('color-ok'),
          onPressed: () {
            _recent
              ..remove(argb)
              ..insert(0, argb);
            if (_recent.length > 6) _recent.removeLast();
            Navigator.pop(context, ColorChoice(argb));
          },
          child: const Text('OK'),
        ),
      ],
    );
  }
}
