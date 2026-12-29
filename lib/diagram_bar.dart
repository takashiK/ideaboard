import 'package:material_ui/material_ui.dart';

import 'diagram_session.dart';

/// Guidance and one-tap corrections for the diagram tool. Nothing here is
/// needed to keep drawing; it fixes what recognition got wrong.
class DiagramBar extends StatelessWidget {
  const DiagramBar({super.key, required this.session, required this.onEdit});
  final DiagramSession session;

  /// Edits the focused label with the keyboard.
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final focused = session.focused;
    final commands = session.commands;
    return Material(
      color: Colors.white,
      elevation: 3,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                session.recognizing ? '認識中…' : session.hint,
                key: const ValueKey('diagram-hint'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Color(0xff737d93)),
              ),
            ),
            if (focused != null || session.canTidy)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    for (final (i, text) in session.alternatives.indexed)
                      ActionChip(
                        key: ValueKey('diagram-alternative-$i'),
                        visualDensity: VisualDensity.compact,
                        tooltip: '認識結果を置き換える',
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 140),
                          child: Text(text, overflow: TextOverflow.ellipsis),
                        ),
                        onPressed: () => session.chooseReading(text),
                      ),
                    for (final command in commands)
                      ChoiceChip(
                        key: ValueKey('diagram-${command.label}'),
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        label: Text(command.label),
                        selected: command.selected,
                        onSelected: (_) => command.run(),
                      ),
                    if (focused != null) ...[
                      IconButton(
                        key: const ValueKey('diagram-edit'),
                        tooltip: 'キーボードで修正',
                        visualDensity: VisualDensity.compact,
                        onPressed: onEdit,
                        icon: const Icon(Icons.keyboard_outlined, size: 20),
                      ),
                      IconButton(
                        key: const ValueKey('diagram-delete'),
                        tooltip: '削除',
                        visualDensity: VisualDensity.compact,
                        onPressed: session.deleteFocus,
                        icon: const Icon(Icons.delete_outline, size: 20),
                      ),
                    ],
                    if (session.canTidy)
                      TextButton.icon(
                        key: const ValueKey('diagram-tidy'),
                        onPressed: session.tidy,
                        icon: const Icon(Icons.account_tree_outlined, size: 18),
                        label: const Text('整列'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
