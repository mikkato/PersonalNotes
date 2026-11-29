import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../db/dao.dart';
import '../../state/providers.dart';
import '../../strings.dart';
import 'notes_list.dart';

/// Trash (design §6): trashed notes, restore (PUT deleted=false), empty =
/// hide-only locally (server purge API doesn't exist yet — M3).
/// v1.4.1: notesProvider по умолчанию отдаёт НЕ-корзину (showTrash=false),
/// поэтому страница сама включает режим корзины и снимает его при выходе —
/// иначе список удалённых был всегда пуст.
class TrashScreen extends ConsumerStatefulWidget {
  const TrashScreen({super.key});

  @override
  ConsumerState<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends ConsumerState<TrashScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(notesProvider.notifier).setTrashMode(true);
    });
  }

  @override
  void dispose() {
    // вернуть основной список, если экран закрывают не в мусорку (back);
    // ref в dispose у Riverpod 2.6 не дёргаем — нотификатор законсервирован
    _notesNotifier?.setTrashMode(false);
    super.dispose();
  }

  NotesNotifier? _notesNotifier;

  /// Re-insert a row removed by deleteItem (undo): NoteRow keeps the full
  /// envelope + bookkeeping, so upsertDecrypted restores it byte-exact.
  Future<void> _reinsert(WidgetRef ref, NoteRow n) async {
    await ref.read(daoProvider).upsertDecrypted(
        id: n.id,
        kind: n.kind,
        envelopeB64: n.envelopeB64,
        openMeta: n.openMeta,
        version: n.version,
        syncedVersion: n.syncedVersion,
        updatedAt: n.updatedAt,
        dirty: n.dirty,
        text: n.text,
        meta: n.meta);
    await ref.read(notesProvider.notifier).refresh();
  }

  /// MAJOR (UX-7): «Очистить список» is destructive — AlertDialog confirm
  /// first, then undo snackbar (same affordance as single-delete undo).
  Future<void> _emptyList(BuildContext context, WidgetRef ref) async {
    final trashed =
        ref.read(notesProvider).notes.where((n) => n.deleted).toList();
    if (trashed.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('trash-empty-confirm'),
        title: const Text('Очистить список?'),
        content: Text('Заметок в списке: ${trashed.length}. '
            'Они исчезнут из корзины (M3: purge на сервере).'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Отмена')),
          FilledButton(
              key: const Key('trash-empty-confirm-ok'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Очистить')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    // brief §4.3: destructive confirmed = heavyImpact
    HapticFeedback.heavyImpact();
    for (final n in trashed) {
      await ref.read(daoProvider).deleteItem(n.id);
    }
    await ref.read(notesProvider.notifier).refresh();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        key: const Key('trash-empty-snackbar'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5),
        content: Text('Список очищен (заметок: ${trashed.length})'),
        action: SnackBarAction(
          label: 'Отменить',
          onPressed: () async {
            for (final n in trashed) {
              await _reinsert(ref, n);
            }
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ref = this.ref;
    _notesNotifier = ref.read(notesProvider.notifier);
    final all = ref.watch(notesProvider);
    final trashed = all.notes.where((n) => n.deleted).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Корзина')),
      body: trashed.isEmpty
          ? const EmptyStateWidget(
              keyValue: Key('trash-empty-state'),
              icon: Icons.delete_outline,
              title: 'Корзина пуста',
              subtitle: 'Удалённые заметки появятся здесь',
            )
          : ListView.builder(
              key: const Key('trash-list'),
              restorationId: 'trashList', // brief §5.3 scroll restore
              itemCount: trashed.length,
              itemBuilder: (context, i) {
                final n = trashed[i];
                return ListTile(
                  key: Key('trash-${n.id}'),
                  title: Text(n.title.isEmpty ? kUntitled : n.title),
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
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              key: const Key('trash-remove-snackbar'),
                              behavior: SnackBarBehavior.floating,
                              duration: const Duration(seconds: 5),
                              content: Text(
                                  '«${n.title.isEmpty ? kUntitled : n.title}» — убрано из списка'),
                              action: SnackBarAction(
                                label: 'Отменить',
                                onPressed: () => _reinsert(ref, n),
                              ),
                            ),
                          );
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
              onPressed: () => _emptyList(context, ref),
              child: const Text('Очистить список')),
    );
  }
}
