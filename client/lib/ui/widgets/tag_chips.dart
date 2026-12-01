import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../util/note_format.dart';

/// Small chip row for tags in the list (design checklist 25).
class TagChips extends StatelessWidget {
  final List<String> tags;
  const TagChips({super.key, required this.tags});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 4,
      runSpacing: 2,
      children: [
        for (final t in tags)
          // UI/UX Pro Max рой: 12sp минимум; padding вне painted-части —
          // хит-зона шире, визуальная плотность та же
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Chip(
              label: Text(t, style: const TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
      ],
    );
  }
}

/// Renders an FTS5 snippet with <b>…</b> markers as bold spans.
class HtmlSnippet extends StatelessWidget {
  final String text;
  const HtmlSnippet({super.key, required this.text});

  static final _re = RegExp(r'<b>(.*?)</b>', dotAll: true);

  @override
  Widget build(BuildContext context) {
    // v1.7.7: markdown-разметку в фрагменте срезаем, но <b>-метки подсветки
    // поиска сохраняем (чистим отдельно обычный текст и содержимое жирного).
    final spans = <TextSpan>[];
    var last = 0;
    for (final m in _re.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: plainPreview(text.substring(last, m.start))));
      }
      spans.add(TextSpan(
          text: plainPreview(m.group(1) ?? ''),
          style: const TextStyle(fontWeight: FontWeight.bold)));
      last = m.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: plainPreview(text.substring(last))));
    }
    return RichText(
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
          style: DefaultTextStyle.of(context).style, children: spans),
    );
  }
}

/// Conflict banner for merged notes with markers (design §6 textConflict).
class ConflictBanner extends StatelessWidget {
  final bool hasConflict;
  const ConflictBanner({super.key, this.hasConflict = true});

  @override
  Widget build(BuildContext context) {
    if (!hasConflict) return const SizedBox.shrink();
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(Icons.warning_amber,
                color: Theme.of(context).colorScheme.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text('Обнаружен конфликт — markers <<<<<<< в тексте',
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer)),
            ),
          ],
        ),
      ),
    );
  }
}

/// Simple folder tree for the folder picker (design checklist 25).
class FolderTree extends StatelessWidget {
  final List<({String id, String name})> folders;
  final String? selectedId;
  final ValueChanged<String?> onSelect;
  const FolderTree(
      {super.key,
      required this.folders,
      required this.onSelect,
      this.selectedId});

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        ListTile(
            leading: const Icon(Icons.home_outlined),
            title: const Text('Корень'),
            selected: selectedId == null,
            onTap: () => onSelect(null)),
        for (final f in folders)
          ListTile(
            key: Key('folder-tree-${f.id}'),
            leading: const Icon(Icons.folder_outlined),
            title: Text(f.name),
            selected: selectedId == f.id,
            onTap: () => onSelect(f.id),
          ),
      ],
    );
  }
}

// touch the gesture import to avoid unused warnings in strict lint setups
// ignore: unused_element
TapGestureRecognizer? _noop() => null;
