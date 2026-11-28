import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import 'notes_list.dart';

/// Trash (design §6): trashed notes, restore (PUT deleted=false), empty =
/// hide-only locally (server purge API doesn't exist yet — M3).
class TrashScreen extends ConsumerWidget {
  const TrashScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = ref.watch(notesProvider);
    final trashed = all.notes.where((n) => n.deleted).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Корзина')),
      body: trashed.isEmpty
          ? const Center(child: Text('Пусто'))
          : ListView.builder(
              key: const Key('trash-list'),
              restorationId: 'trashList', // brief §5.3 scroll restore
              itemCount: trashed.length,
              itemBuilder: (context, i) {
                final n = trashed[i];
                return ListTile(
                  key: Key('trash-${n.id}'),
                  title: Text(n.title.isEmpty ? 'untitled' : n.title),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.restore),
                        onPressed: () => restoreNote(ref, n),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_forever_outlined),
                        tooltip: 'Убрать из списка (M3: purge на сервере)',
                        onPressed: () async {
                          await ref.read(daoProvider).deleteItem(n.id);
                          await ref.read(notesProvider.notifier).refresh();
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
      floatingActionButton: trashed.isEmpty
          ? null
          : TextButton(
            key: const Key('trash-empty'),
            onPressed: () async {
              // brief §4.3: destructive confirmed = heavyImpact
              HapticFeedback.heavyImpact();
              for (final n in trashed) {
                  await ref.read(daoProvider).deleteItem(n.id);
                }
                await ref.read(notesProvider.notifier).refresh();
              },
              child: const Text('Очистить список')),
    );
  }
}
