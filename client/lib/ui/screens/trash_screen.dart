import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';


import '../../state/providers.dart';
import '../../strings.dart';
import 'notes_list.dart';
import '../snack.dart';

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
    _snackGuard?.cancel();
    // вернуть основной список, если экран закрывают не в мусорку (back);
    // ref в dispose у Riverpod 2.6 не дёргаем — нотификатор законсервирован
    _notesNotifier?.setTrashMode(false);
    super.dispose();
  }

  NotesNotifier? _notesNotifier;
  Timer? _snackGuard;

  /// v1.7.2: floating-снакбар над нижней навигацией не сворачивается по
  /// duration (таймер ScaffoldMessenger сбрасывается перестройками оверлея,
  /// тот же класс бага, что с undo-банером). Показ + явное гашение таймером.
  void _showTempSnackBar(BuildContext context, SnackBar bar) {
    final messenger = ScaffoldMessenger.of(context);
    _snackGuard?.cancel();
    messenger.clearSnackBars();
    messenger.showPnSnack(bar);
    final ms = bar.duration.inMilliseconds;
    if (ms > 0 && ms < 60000) {
      _snackGuard = Timer(Duration(milliseconds: ms + 100), () {
        try {
          messenger.hideCurrentSnackBar();
        } catch (_) {}
      });
    }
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
        // disk revision: удаление из корзины = tombstone в контейнере —
        // заметка исчезнет и на других устройствах после синхронизации
        // (tombstone живёт 90 дней).
        content: Text('Заметок в списке: ${trashed.length}. '
            'Они исчезнут с этого устройства, а после синхронизации — '
            'и на других устройствах.'),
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
    // v1.7: один транзакционный проход вместо N deleteItem (crash-mid-loop
    // оставлял полупустую корзину) + снимем handles сейчас: SnackBarAction
    // живёт 5 с и может быть нажат после disposal экрана (ref мёртв).
    final dao = ref.read(daoProvider);
    final notes = ref.read(notesProvider.notifier);
    final snapshot = trashed
        .map((n) => {
              'id': n.id,
              'kind': n.kind,
              'env': n.envelopeB64,
              'openMeta': n.openMeta,
              'version': n.version,
              'syncedVersion': n.syncedVersion,
              'updatedAt': n.updatedAt,
              'dirty': n.dirty,
              'text': n.text,
              'meta': n.meta,
            })
        .toList();
    await ref
        .read(orchestratorProvider)
        .purgeLocal(trashed.map((n) => n.id).toList());
    await notes.refresh();
    if (!context.mounted) return;
    _showTempSnackBar(context,
      SnackBar(
        key: const Key('trash-empty-snackbar'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5),
        content: Text('Список очищен (заметок: ${trashed.length})'),
        action: SnackBarAction(
          label: 'Отменить',
          onPressed: () async {
            for (final s in snapshot) {
              try {
                await dao.upsertDecrypted(
                    id: s['id'] as String,
                    kind: s['kind'] as String,
                    envelopeB64: s['env'] as String,
                    openMeta: s['openMeta'] as Map,
                    version: s['version'] as int,
                    syncedVersion: s['syncedVersion'] as int,
                    updatedAt: s['updatedAt'] as String,
                    dirty: s['dirty'] as bool,
                    text: s['text'] as String,
                    meta: s['meta'] as Map);
              } catch (_) {} // один сбой не бросает остальные reinsert
            }
            await notes.refresh();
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
      appBar: AppBar(
        title: const Text('Корзина'),
        actions: [
          if (trashed.isNotEmpty)
            IconButton(
              key: const Key('trash-empty'),
              tooltip: 'Очистить список',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: () => _emptyList(context, ref),
            ),
        ],
      ),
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
                        tooltip: 'Восстановить заметку',
                        icon: const Icon(Icons.restore),
                        onPressed: () => restoreNote(ref, n),
                      ),
                      IconButton(
                        // UI/UX Pro Max рой: действие обратимо (undo-снакбар
                        // 5с) — delete_forever кодировал необратимость
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'Убрать из списка',
                        onPressed: () async {
                          // v1.7: handles снимаем сейчас — SnackBarAction может
                          // дожить до disposal экрана, ref будет мёртв
                          final dao = ref.read(daoProvider);
                          final notes = ref.read(notesProvider.notifier);
                          await ref
                              .read(orchestratorProvider)
                              .purgeLocal([n.id]);
                          await notes.refresh();
                          if (!context.mounted) return;
                          _showTempSnackBar(context,
                            SnackBar(
                              key: const Key('trash-remove-snackbar'),
                              behavior: SnackBarBehavior.floating,
                              duration: const Duration(seconds: 5),
                              content: Text(
                                  '«${n.title.isEmpty ? kUntitled : n.title}» — убрано из списка'),
                              action: SnackBarAction(
                                label: 'Отменить',
                                onPressed: () async {
                                  await dao.upsertDecrypted(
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
                                  await notes.refresh();
                                },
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
      // UI/UX Pro Max рой: деструктивное «Очистить список» ушло из FAB-слота
      // (там главная конструктивная кнопка) в AppBar — подтверждение и undo
      // остались как были.
      floatingActionButton: null,
    );
  }
}
