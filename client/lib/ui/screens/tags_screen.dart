import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../db/dao.dart';
import '../../state/providers.dart';

/// Tag CRUD (design §6): re-seal on rename, index order.
/// v2.0.4: тап по тегу выводит отфильтрованный список заметок (через
/// onUseTag — оболочка ставит фильтр и переключает rail на «Заметки»);
/// удаление — явная кнопка в строке (и в долгом тапе, как раньше).
class TagsScreen extends ConsumerStatefulWidget {
  const TagsScreen({super.key, this.onUseTag});

  final void Function(String tagName)? onUseTag;

  @override
  ConsumerState<TagsScreen> createState() => _TagsScreenState();
}

class _TagsScreenState extends ConsumerState<TagsScreen> {
  Future<void> _create() async {
    final name = await _prompt(context, 'Новый тег');
    if (name != null && name.trim().isNotEmpty) {
      await ref.read(tagsProvider.notifier).create(name.trim());
    }
  }

  Future<void> _rename(String id, String old) async {
    final name = await _prompt(context, 'Переименовать', initial: old);
    if (name != null && name.trim().isNotEmpty) {
      await ref.read(tagsProvider.notifier).rename(id, name.trim());
    }
  }

  /// v2.0.4: подтверждённое удаление (кнопка в строке и долгий тап).
  Future<void> confirmDelete(NoteRow t) async {
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('tag-delete-confirm'),
        title: const Text('Удалить тег?'),
        content: Text('Тег «${t.title}» будет удален. Заметки останутся.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Отмена')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Удалить')),
        ],
      ),
    );
    if (ok == true) await ref.read(tagsProvider.notifier).remove(t.id);
  }

  /// MAJOR (UX-7): long-press no longer deletes silently — menu + confirm.
  Future<void> _menu(NoteRow t) async {
    final action = await showMenu<String>(
      context: context,
      position: const RelativeRect.fromLTRB(16, 0, 0, 0),
      items: [
        PopupMenuItem(
            value: 'rename',
            key: const Key('tag-menu-rename'),
            child: const Text('Переименовать')),
        PopupMenuItem(
            value: 'delete',
            key: const Key('tag-menu-delete'),
            child: Text('Удалить',
                style: TextStyle(color: Theme.of(context).colorScheme.error))),
      ],
    );
    if (action == 'rename') {
      await _rename(t.id, t.title);
    } else if (action == 'delete') {
      await confirmDelete(t);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tags = ref.watch(tagsProvider);
    // v2.0.3: виртуальные теги рождаются из мет заметок — пересобрать
    // список при любом изменении списка заметок (поставил/снял тег, синк)
    ref.listen(notesProvider, (_, __) {
      ref.read(tagsProvider.notifier).refresh();
    });
    return Scaffold(
      appBar: AppBar(
        title: const Text('Теги'),
        actions: [
          IconButton(
              key: const Key('tag-add'),
              tooltip: 'Создать тег',
              icon: const Icon(Icons.add),
              onPressed: _create),
        ],
      ),
      body: ListView(
        key: const Key('tags-list'),
        children: [
          for (final t in tags)
            ListTile(
              key: Key('tag-${t.id}'),
              leading: const Icon(Icons.label_outline),
              title: Text(t.title),
              // v2.0.4: тап по тегу — список заметок с этим тегом
              onTap: widget.onUseTag == null
                  ? null
                  : () => widget.onUseTag!(t.title),
              // v2.0.3: тег найден в метах заметок, но не в справочнике
              subtitle: t.meta['virtual'] == true
                  ? const Text('из заметок',
                      key: Key('tag-virtual-mark'),
                      style: TextStyle(fontSize: 11))
                  : null,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    key: Key('tag-delete-btn-${t.id}'),
                    tooltip: 'Удалить',
                    icon: Icon(Icons.delete_outline,
                        color: Theme.of(context).colorScheme.error),
                    onPressed: () => confirmDelete(t),
                  ),
                  IconButton(
                    tooltip: 'Переименовать',
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () => _rename(t.id, t.title),
                  ),
                ],
              ),
              onLongPress: () => _menu(t),
            ),
        ],
      ),
    );
  }
}

Future<String?> _prompt(BuildContext context, String title,
    {String initial = ''}) {
  final ctl = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        key: const Key('prompt-field'),
        controller: ctl,
        autofocus: true,
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена')),
        FilledButton(
            onPressed: () => Navigator.pop(context, ctl.text),
            child: const Text('ОК')),
      ],
    ),
  );
}
