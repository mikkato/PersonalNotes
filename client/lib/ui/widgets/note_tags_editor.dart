import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../snack.dart';

/// v1.9.25: добавление/редактирование тегов заметки прямо в редакторе.
/// Чипы текущих тегов (X — снять), «+ тег» — выбор из существующих или
/// создание нового (созданный здесь тег появляется и на экране «Теги»).
class NoteTagsEditor extends ConsumerWidget {
  const NoteTagsEditor({
    super.key,
    required this.noteId,
    required this.tags,
    required this.onChanged,
    this.enabled = true,
  });

  final String noteId;
  final List<String> tags;
  final void Function(List<String> tags) onChanged;
  final bool enabled;

  Future<void> _pick(BuildContext context, WidgetRef ref) async {
    final all = ref.read(tagsProvider);
    final byName = {for (final t in all) t.title: t};
    final result = await showModalBottomSheet<_TagPickResult>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _TagPickerSheet(
        allNames: byName.keys.toList()..sort(),
        picked: tags.toSet(),
      ),
    );
    if (result == null || !context.mounted) return;
    var names = result.picked.toList();
    // новый тег из поля ввода: создать в справочнике (если ещё нет),
    // затем назначить заметке
    final nn = result.newName?.trim() ?? '';
    if (nn.isNotEmpty && !byName.containsKey(nn)) {
      try {
        await ref.read(tagsProvider.notifier).create(nn);
      } catch (e) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context)
            .showPnSnack(SnackBar(content: Text('Тег не создан: $e')));
        return;
      }
    }
    if (nn.isNotEmpty && !names.contains(nn)) names.add(nn);
    onChanged(names);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Wrap(
        key: const Key('note-tags-editor'),
        spacing: 6,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Icon(Icons.label_outline, size: 16, color: cs.outline),
          for (final t in tags)
            InputChip(
              key: Key('note-tag-$t'),
              label: Text(t, style: const TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onDeleted: enabled ? () => onChanged(tags.where((x) => x != t).toList()) : null,
            ),
          if (enabled)
            ActionChip(
              key: const Key('note-tag-add'),
              avatar: const Icon(Icons.add, size: 14),
              label: Text(tags.isEmpty ? 'Добавить тег' : 'Тег',
                  style: const TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onPressed: () => _pick(context, ref),
            ),
        ],
      ),
    );
  }
}

class _TagPickResult {
  final Set<String> picked;
  final String? newName;
  const _TagPickResult(this.picked, this.newName);
}

class _TagPickerSheet extends StatefulWidget {
  final List<String> allNames;
  final Set<String> picked;
  const _TagPickerSheet({required this.allNames, required this.picked});

  @override
  State<_TagPickerSheet> createState() => _TagPickerSheetState();
}

class _TagPickerSheetState extends State<_TagPickerSheet> {
  late Set<String> picked = {...widget.picked};
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final q = _ctl.text.trim().toLowerCase();
    final shown = widget.allNames
        .where((n) => q.isEmpty || n.toLowerCase().contains(q))
        .toList();
    final exact = widget.allNames.any((n) => n.toLowerCase() == q);
    return SafeArea(
      // клавиатура: поле ввода не должно уезжать под неё
      child: SingleChildScrollView(
          padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom + 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: TextField(
                  key: const Key('tag-pick-field'),
                  controller: _ctl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Выбери или создай тег',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              if (shown.isEmpty && q.isEmpty && widget.allNames.isEmpty)
                const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('Тегов пока нет — создай первый ниже')),
              for (final n in shown)
                CheckboxListTile(
                  key: Key('tag-pick-$n'),
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(n),
                  value: picked.contains(n),
                  onChanged: (v) => setState(
                      () => v == true ? picked.add(n) : picked.remove(n)),
                ),
              if (q.isNotEmpty && !exact)
                ListTile(
                  key: const Key('tag-pick-create'),
                  leading: const Icon(Icons.add),
                  title: Text('Создать «${_ctl.text.trim()}»'),
                  onTap: () => Navigator.pop(
                      context, _TagPickResult(picked, _ctl.text.trim())),
                ),
              TextButton(
                key: const Key('tag-pick-apply'),
                onPressed: () {
                  // «Применить» с незакрытым вводом: текст поля должен
                  // работать, как будто нажали строку выбора/создания —
                  // иначе «ввёл тег → Применить» терял его (баг 2.0.1)
                  final t = _ctl.text.trim();
                  if (t.isNotEmpty) {
                    final hit = widget.allNames
                        .where((n) => n.toLowerCase() == t.toLowerCase())
                        .toList();
                    if (hit.isNotEmpty) {
                      setState(() => picked.add(hit.first));
                    } else {
                      Navigator.pop(context, _TagPickResult(picked, t));
                      return;
                    }
                  }
                  Navigator.pop(context, _TagPickResult(picked, null));
                },
                child: const Text('Применить'),
              ),
            ],
          ),
        ),
    );
  }
}
