import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../db/dao.dart';
import '../../state/providers.dart';
import '../../strings.dart';

/// Folder CRUD + counters (design §6).
class FoldersScreen extends ConsumerStatefulWidget {
  const FoldersScreen({super.key});

  @override
  ConsumerState<FoldersScreen> createState() => _FoldersScreenState();
}

class _FoldersScreenState extends ConsumerState<FoldersScreen> {
  Future<void> _create() async {
    final name = await _prompt(context, 'Новая папка');
    if (name != null && name.trim().isNotEmpty) {
      await ref.read(foldersProvider.notifier).create(name.trim());
    }
  }

  int _noteCount(String folderId) => ref
      .watch(notesProvider)
      .notes
      .where((n) => !n.deleted && n.folderId == folderId)
      .length;

  /// MAJOR (UX-7): long-press no longer deletes silently — menu + confirm.
  Future<void> _menu(NoteRow f) async {
    final action = await showMenu<String>(
      context: context,
      position: const RelativeRect.fromLTRB(16, 0, 0, 0),
      items: [
        PopupMenuItem(
            value: 'rename',
            key: const Key('folder-menu-rename'),
            child: const Text('Переименовать')),
        PopupMenuItem(
            value: 'delete',
            key: const Key('folder-menu-delete'),
            child: Text('Удалить',
                style: TextStyle(color: Theme.of(context).colorScheme.error))),
      ],
    );
    if (action == 'rename') {
      final name = await _prompt(context, 'Переименовать', initial: f.title);
      if (name != null && name.trim().isNotEmpty) {
        await ref.read(foldersProvider.notifier).rename(f.id, name.trim());
      }
    } else if (action == 'delete') {
      if (!context.mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('folder-delete-confirm'),
          title: const Text('Удалить папку?'),
          content: Text('Папка «${f.title}» будет удалена. '
              'Заметки останутся без папки.'),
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
      if (ok == true) await ref.read(foldersProvider.notifier).remove(f.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final folders = ref.watch(foldersProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Папки'),
        actions: [
          IconButton(
              key: const Key('folder-add'),
              tooltip: 'Создать папку',
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: _create),
        ],
      ),
      body: ListView(
        key: const Key('folders-list'),
        children: [
          for (final f in folders)
            ListTile(
              key: Key('folder-${f.id}'),
              leading: const Icon(Icons.folder_outlined),
              title: Text(f.title),
              subtitle: Text('${_noteCount(f.id)} '
                  '${pluralRu(_noteCount(f.id), "заметка", "заметки", "заметок")}'),
              trailing: IconButton(
                tooltip: 'Переименовать',
                icon: const Icon(Icons.edit_outlined),
                onPressed: () async {
                  final name = await _prompt(context, 'Переименовать',
                      initial: f.title);
                  if (name != null && name.trim().isNotEmpty) {
                    await ref
                        .read(foldersProvider.notifier)
                        .rename(f.id, name.trim());
                  }
                },
              ),
              onLongPress: () => _menu(f),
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
          key: const Key('prompt-field'), controller: ctl, autofocus: true),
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
