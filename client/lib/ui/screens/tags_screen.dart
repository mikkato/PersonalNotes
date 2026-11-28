import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Tag CRUD (design §6): re-seal on rename, index order.
class TagsScreen extends ConsumerStatefulWidget {
  const TagsScreen({super.key});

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

  @override
  Widget build(BuildContext context) {
    final tags = ref.watch(tagsProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Теги'),
        actions: [
          IconButton(
              key: const Key('tag-add'),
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
              trailing: IconButton(
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => _rename(t.id, t.title),
              ),
              onLongPress: () async {
                await ref.read(tagsProvider.notifier).remove(t.id);
              },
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
