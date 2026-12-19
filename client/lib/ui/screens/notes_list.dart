import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:intl/intl.dart';
import 'package:pncore/pncore.dart' as core;

import '../../db/dao.dart';
import '../../llm/llm_health.dart';
import '../../state/providers.dart';
import '../../strings.dart';
import '../../sync/orchestrator.dart';
import '../lock_button.dart';
import '../../util/note_format.dart';
import '../user_error.dart';
import '../widgets/disk_settings.dart';
import '../widgets/rekey.dart';
import '../widgets/tag_chips.dart';
import 'ai_duplicates_screen.dart';
import '../snack.dart';

/// Brief dp/sp table (FROZEN): row 68dp min / gutter 16 / sticky header 32 /
/// title 15sp w600 / preview 13sp / meta 12sp.
const double kRowMinHeight = 68;
const double kGutter = 16;
const double kSectionHeaderHeight = 32;

class NotesListScreen extends ConsumerStatefulWidget {
  final String? selectedId;
  final void Function(String id) onSelect;
  /// v1.4: open straight in edit mode (pencil in the row). Falls back to
  /// onSelect when null (e.g. wide panes where editing is inline anyway).
  final void Function(String id)? onEdit;
  const NotesListScreen(
      {super.key, this.selectedId, required this.onSelect, this.onEdit});

  @override
  ConsumerState<NotesListScreen> createState() => _NotesListScreenState();
}

class _NotesListScreenState extends ConsumerState<NotesListScreen> {
  final _searchCtl = TextEditingController();
  Timer? _undoGuard; // страховка исчезновения undo-банера (2 с)
  Timer? _searchDebounce; // I7: FTS не на каждое нажатие клавиши
  int _undoGen = 0;
  bool _refreshing = false;

  @override
  void dispose() {
    _undoGuard?.cancel();
    _searchDebounce?.cancel();
    _searchCtl.dispose();
    super.dispose();
  }

  void _trashWithUndo(NoteRow n) async {
    HapticFeedback.mediumImpact(); // brief §4.3: dismiss-to-trash
    await moveToTrash(ref, n);
    if (!mounted) return;
    final bar = SnackBar(
      // v1.6.1: по ТЗ банер живёт 2 с и гаснет сам (плавающий снакбар над
      // bottomNavigationBar на устройстве не сворачивается по duration —
      // поэтому гарантируем исчезновение явным таймером-страховкой).
      key: const Key('trash-undo-snackbar'),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 2),
      content: Text(
          '«${n.title.isEmpty ? 'Без названия' : n.title}» — в корзине'),
      action: SnackBarAction(
        label: 'Отменить',
        onPressed: () => restoreNote(ref, n),
      ),
    );
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars(); // старый банер не должен переживать новый
    messenger.showPnSnack(bar);
    // Страховка: ровно через 2 с (плюс анимация) гасим банер явно, если с тех
    // пор новых банеров не показывали. Работает даже когда таймер самого
    // ScaffoldMessenger сбрасывается перестройками оверлея.
    _undoGuard?.cancel();
    final gen = ++_undoGen;
    _undoGuard = Timer(const Duration(seconds: 2), () {
      if (gen != _undoGen) return;
      try {
        messenger.hideCurrentSnackBar();
      } catch (_) {}
    });
  }

  Future<void> _togglePin(NoteRow n) async {
    HapticFeedback.selectionClick(); // brief §4.3: pin toggle
    await togglePin(ref, n);
  }

  /// v1.6.1: pull-to-refresh = полный цикл синхронизации с Диском (pull→push)
  /// + перечиток локальной БД. syncNow() ждёт окончания цикла (мьютекс),
  /// поэтому индикатор скрывается только по-настоящему после синхронизации.
  Future<void> _syncAndRefresh() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      await ref.read(orchestratorProvider).syncNow();
      if (mounted) await ref.read(notesProvider.notifier).refresh();
    } finally {
      _refreshing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // anti-jank (brief §6.5): per-slice .select() so sync/tag churn doesn't
    // rebuild rows that did not change.
    final loading = ref.watch(notesProvider.select((s) => s.loading));
    final all = ref.watch(notesProvider.select((s) => s.notes));
    final snippets = ref.watch(notesProvider.select((s) => s.snippets));
    final notifier = ref.read(notesProvider.notifier);
    final tags = ref.watch(tagsProvider);
    final previewLines =
        ref.watch(settingsProvider.select((s) => s.previewLines));

    final pinned = all.where((n) => n.pinned).toList();
    final rest = all.where((n) => !n.pinned).toList();

    // GAP-3: «офлайн · N не синхр.» badge — lightweight strip under the
    // header when the last sync attempt hit the network wall (phase
    // 'offline' from SyncOrchestrator, dirtyCount computed from the dao).
    final sync =
        ref.watch(syncStatusProvider).valueOrNull ?? const SyncStatus();
    final offlineBanner = sync.phase == 'offline'
        ? OfflineBadge(key: const Key('offline-badge'), dirty: sync.dirtyCount)
        : null;

    // S5 (ревизия): 401/403 Диска или отсутствующий токен — прямо в списке
    // даём entry point «Настроить токен», не гоняя юзера через Настройки.
    final cs = Theme.of(context).colorScheme;
    final needsToken =
        sync.error == 'unauthorized' || sync.error == 'disk_not_configured';
    final diskBanner = needsToken || sync.error == 'foreign_container'
        ? Material(
            key: const Key('disk-banner'),
            color: cs.errorContainer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              // Кнопка ПОД текстом: в Row она съедала ширину, и на узких
              // экранах текст столбиком раздувал баннер до 1000+ px.
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.cloud_off,
                          size: 18, color: cs.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          userError(sync.error!),
                          style: TextStyle(
                              fontSize: 13, color: cs.onErrorContainer),
                        ),
                      ),
                    ],
                  ),
                  if (needsToken)
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: const Key('disk-banner-fix'),
                        onPressed: () => showDiskSettingsDialog(context, ref),
                        child: const Text('Настроить токен'),
                      ),
                    ),
                ],
              ),
            ),
          )
        : null;

    // S4 (ревизия): resurrection-конфликт (правка поверх чужого удаления)
    // ядром разрешён в пользу правки, но юзер обязан это увидеть.
    final conflictBanner = sync.conflictedCount > 0 && !needsToken
        ? Material(
            key: const Key('conflict-banner'),
            color: cs.tertiaryContainer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Icon(Icons.merge_type,
                      size: 18, color: cs.onTertiaryContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Разрешено конфликтов слияния: ${sync.conflictedCount} — '
                      'ваши правки сохранены, проверьте эти заметки',
                      style: TextStyle(
                          fontSize: 13, color: cs.onTertiaryContainer),
                    ),
                  ),
                ],
              ),
            ),
          )
        : null;

    // MAJOR (UX-4): empty state — first-run vs filtered-no-results variants
    final filtering = notifier.query.isNotEmpty ||
        notifier.tagFilter.isNotEmpty ||
        notifier.folderFilter != null;

    Widget row(NoteRow n) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            NoteRowTile(
              key: ValueKey('tile-${n.id}'),
              note: n,
              snippet: snippets[n.id],
              selected: widget.selectedId == n.id,
              previewLines: previewLines,
              onTap: () => widget.onSelect(n.id),
              onEdit: widget.onEdit == null ? null : () => widget.onEdit!(n.id),
              onPin: () => _togglePin(n),
              onTrash: () => _trashWithUndo(n),
            ),
            // v1.9.20: тонкая контрастная линия между заметками (цвет
            // разделителя темы — адаптируется к светлой/тёмной теме)
            const Divider(height: 1, thickness: 1),
          ],
        );

    return Scaffold(
      appBar: AppBar(
        title: SizedBox(
          height: 44,
          child: TextField(
            key: const Key('search-field'),
            controller: _searchCtl,
            textInputAction: TextInputAction.search,
            keyboardType: TextInputType.text,
            // UI/UX Pro Max рой: 300мс дебаунс + кнопка очистки
            onChanged: (q) {
              _searchDebounce?.cancel();
              setState(() {}); // refresh clear-button visibility
              _searchDebounce =
                  Timer(const Duration(milliseconds: 300), () {
                if (mounted) notifier.setQuery(q);
              });
            },
            decoration: InputDecoration(
              hintText: 'Поиск…',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchCtl.text.isEmpty
                  ? null
                  : IconButton(
                      key: const Key('search-clear'),
                      tooltip: 'Очистить',
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () {
                        _searchDebounce?.cancel();
                        _searchCtl.clear();
                        setState(() {});
                        notifier.setQuery('');
                      },
                    ),
              isDense: true,
            ),
          ),
        ),
        actions: [
          const LockButton(),
          PopupMenuButton<SortMode>(
            key: const Key('sort-menu'),
            icon: const Icon(Icons.sort),
            tooltip: 'Сортировка',
            onSelected: notifier.setSort,
            itemBuilder: (_) => const [
              PopupMenuItem(value: SortMode.modifiedDesc, child: Text('Измен.: ↓')),
              PopupMenuItem(value: SortMode.modifiedAsc, child: Text('Измен.: ↑')),
              PopupMenuItem(value: SortMode.createdDesc, child: Text('Созд.: ↓')),
              PopupMenuItem(value: SortMode.createdAsc, child: Text('Созд.: ↑')),
              PopupMenuItem(value: SortMode.alphaAsc, child: Text('А→Я')),
              PopupMenuItem(value: SortMode.alphaDesc, child: Text('Я→А')),
            ],
          ),
          // v2.0.6 (UI/UX-рой): раньше папка-фильтр и тег-фильтр шли
          // иконками folder_outlined/label_outline — теми же, что пункты
          // rail «Папки»/«Теги» (управление экранами). Юзер не мог
          // отличить «отфильтровать список» от «открыть экран». Теперь
          // оба фильтра — одно меню «Фильтры» (filter_alt): минус одна
          // иконка в тесной средней колонке (wide midW≈300), плюс
          // различимая семантика. I6 сохранён: активный фильтр —
          // первичный цвет + список активных в tooltip.
          PopupMenuButton<String>(
            key: const Key('filters-menu'),
            icon: Icon(Icons.filter_alt_outlined,
                color: notifier.folderFilter != null ||
                        notifier.tagFilter.isNotEmpty
                    ? Theme.of(context).colorScheme.primary
                    : null),
            tooltip: () {
              final parts = <String>[
                if (notifier.folderFilter != null)
                  notifier.folderFilter!.isEmpty
                      ? 'папка: без папки'
                      : 'папка: ${ref.watch(foldersProvider).where((f) => f.id == notifier.folderFilter).firstOrNull?.title ?? '?'}',
                if (notifier.tagFilter.isNotEmpty)
                  'теги: ${notifier.tagFilter.length} '
                      '${pluralRu(notifier.tagFilter.length, "тег", "тега", "тегов")}',
              ];
              return parts.isEmpty
                  ? 'Фильтры'
                  : 'Фильтры: ${parts.join(' · ')}';
            }(),
            onSelected: (v) async {
              if (v == '__tags__') {
                final picked = await showModalBottomSheet<Set<String>>(
                  context: context,
                  showDragHandle: true, // brief §2.4 M3 sheet
                  useSafeArea: true,
                  isScrollControlled: true,
                  builder: (_) => _TagFilterSheet(
                      tags: tags.map((t) => t.title).toList(),
                      initial: notifier.tagFilter),
                );
                if (picked != null) notifier.setTagFilter(picked);
                return;
              }
              if (v == '__clear_filters__') {
                _searchCtl.clear();
                notifier.setQuery('');
                notifier.setTagFilter({});
                notifier.setFolderFilter(null);
                return;
              }
              notifier.setFolderFilter(
                  v == '__all__' ? null : (v.isEmpty ? '' : v));
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                  enabled: false,
                  child: Text('Папка',
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.primary))),
              const PopupMenuItem(value: '__all__', child: Text('Все папки')),
              const PopupMenuItem(value: '', child: Text('Без папки')),
              for (final f in ref.watch(foldersProvider))
                PopupMenuItem(
                    value: f.id,
                    child: Text(notifier.folderFilter == f.id
                        ? '✓ ${f.title}'
                        : f.title)),
              const PopupMenuDivider(),
              PopupMenuItem(
                  value: '__tags__',
                  child: Text(notifier.tagFilter.isEmpty
                      ? 'Теги…'
                      : '✓ Теги (${notifier.tagFilter.length})…')),
              if (notifier.folderFilter != null ||
                  notifier.tagFilter.isNotEmpty) ...[
                const PopupMenuDivider(),
                const PopupMenuItem(
                    value: '__clear_filters__', child: Text('Сбросить фильтры')),
              ],
            ],
          ),
          // v1.9.12: умные дубликаты содержимого (ИИ-подтверждение + слияние)
          IconButton(
            key: const Key('aidup-open'),
            tooltip: 'Поиск дубликатов (ИИ)',
            icon: Icon(Icons.copy_all_outlined,
                color: ref.watch(llmHealthProvider).usable
                    ? Theme.of(context).colorScheme.primary
                    : null),
            onPressed: () {
              ref.read(llmHealthProvider.notifier).check();
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const AiDuplicatesScreen()));
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // v1.7.8: «не читается текущим ключом» → кнопка «Расшифровать»
          // (исчезает сама, когда нечитаемых строк не остаётся)
          const UndecryptableBanner(),
          if (offlineBanner != null) offlineBanner,
          if (diskBanner != null) diskBanner,
          if (conflictBanner != null) conflictBanner,
          Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : all.isEmpty
              ? (filtering
                  ? EmptyStateWidget(
                      keyValue: const Key('notes-empty'),
                      icon: Icons.search_off,
                      title: 'Ничего не найдено',
                      subtitle: 'Измените поиск или фильтры',
                      actionLabel: 'Сбросить фильтры',
                      onAction: () {
                        _searchCtl.clear();
                        notifier.setQuery('');
                        notifier.setTagFilter({});
                        notifier.setFolderFilter(null);
                      },
                    )
                  : EmptyStateWidget(
                      keyValue: const Key('notes-empty'),
                      icon: Icons.note_add_outlined,
                      title: 'Заметок пока нет',
                      subtitle: 'Создайте первую заметку кнопкой внизу справа'))
              // SlidableAutoCloseBehavior: one open swipe at a time (FROZEN §2.2)
              // v1.6.1: «потянуть вниз» = синхронизация с Диском + локальной БД
              : SlidableAutoCloseBehavior(
              child: RefreshIndicator(
                key: const Key('notes-refresh'),
                onRefresh: _syncAndRefresh,
                child: CustomScrollView(
                key: const Key('notes-list'),
                // pull-to-refresh должен работать и на коротком списке
                physics: const AlwaysScrollableScrollPhysics(),
                // brief §5.3: scroll position survives process death
                restorationId: 'noteList',
                slivers: [
                  if (pinned.isNotEmpty) ...[
                    const SliverPersistentHeader(
                      pinned: true,
                      delegate: _SectionHeaderDelegate('Закреплённые'),
                    ),
                    SliverList(
                      key: const PageStorageKey<String>('list-pinned'),
                      delegate: SliverChildBuilderDelegate(
                        (context, i) => row(pinned[i]),
                        childCount: pinned.length,
                      ),
                    ),
                  ],
                  SliverList(
                    key: const PageStorageKey<String>('list-rest'),
                    delegate: SliverChildBuilderDelegate(
                      (context, i) => row(rest[i]),
                      childCount: rest.length,
                    ),
                  ),
                ],
              ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// GAP-3: «офлайн · N не синхр.» — thin status strip in the existing
/// section-header language (12sp w600 onSurfaceVariant on surfaceContainerLow)
/// shown while SyncOrchestrator reports phase 'offline'.
class OfflineBadge extends StatelessWidget {
  final int dirty;
  const OfflineBadge({super.key, required this.dirty});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHighest,
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: kGutter, vertical: 6),
        child: Row(
          children: [
            Icon(Icons.cloud_off, size: 14, color: cs.onSurfaceVariant),
            const SizedBox(width: 6),
            Text(
              dirty > 0 ? 'офлайн · $dirty не синхр.' : 'офлайн',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Sticky 32dp section header (brief §2.1: «Закреплённые»).
class _SectionHeaderDelegate extends SliverPersistentHeaderDelegate {
  final String title;
  const _SectionHeaderDelegate(this.title);

  @override
  double get minExtent => kSectionHeaderHeight;
  @override
  double get maxExtent => kSectionHeaderHeight;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      // opaque so rows scroll under it; elevation 0 (brief §6.7 no shadows)
      color: cs.surfaceContainerLow,
      elevation: 0,
      child: Container(
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: kGutter),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(_SectionHeaderDelegate oldDelegate) =>
      oldDelegate.title != title;
}

/// Row: flutter_slidable (swipe-left=trash+undo, swipe-right=pin bounce),
/// 68dp minHeight, 16dp gutter, long-press menu duplicates swipe actions
/// (WCAG — swipe never the only path, brief §2.2).
class NoteRowTile extends StatelessWidget {
  final NoteRow note;
  final String? snippet;
  final bool selected;
  final int previewLines;
  final VoidCallback onTap;
  final VoidCallback? onEdit;
  final VoidCallback onPin;
  final VoidCallback onTrash;
  const NoteRowTile({
    super.key,
    required this.note,
    required this.snippet,
    required this.selected,
    required this.previewLines,
    required this.onTap,
    this.onEdit,
    required this.onPin,
    required this.onTrash,
  });

  static final _dateFmt = DateFormat('dd.MM.yyyy');

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // v1.7: нечитаемая заметка видна как таковая, а не как «пустая»
    if (note.undecryptable) {
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kRowMinHeight),
        child: Padding(
          key: Key('note-undecryptable-${note.id}'),
          padding: const EdgeInsets.symmetric(horizontal: kGutter, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.lock_outline, size: 18, color: cs.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Не читается текущим ключом — изменения заблокированы',
                  style: TextStyle(
                      fontSize: 13,
                      fontStyle: FontStyle.italic,
                      color: cs.error),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Slidable(
      key: ValueKey('swidable-${note.id}'),
      groupTag: 'notes',
      // swipe RIGHT (startToEnd): pin — secondaryContainer, bounce, no dismiss
      startActionPane: ActionPane(
        motion: const DrawerMotion(),
        extentRatio: 0.25,
        children: [
          SlidableAction(
            key: const Key('swipe-pin'),
            onPressed: (_) => onPin(),
            backgroundColor: cs.secondaryContainer,
            foregroundColor: cs.onSecondaryContainer,
            icon: note.pinned ? Icons.push_pin : Icons.push_pin_outlined,
            label: note.pinned ? 'Открепить' : 'Закрепить',
          ),
        ],
      ),
      // swipe LEFT (endToStart): trash — errorContainer + undo snackbar
      endActionPane: ActionPane(
        motion: const DrawerMotion(),
        extentRatio: 0.25,
        children: [
          SlidableAction(
            key: const Key('swipe-trash'),
            onPressed: (_) => onTrash(),
            backgroundColor: cs.errorContainer,
            foregroundColor: cs.onErrorContainer,
            icon: Icons.delete_outline,
            label: 'Корзина',
          ),
        ],
      ),
      child: ConstrainedBox(
        // minHeight, not fixed height — survives 200% textScaler (brief §2.1)
        constraints: const BoxConstraints(minHeight: kRowMinHeight),
        child: InkWell(
          key: Key('note-${note.id}'),
          onTap: onTap,
          // long-press = accessible equivalent of the swipes (brief §2.2)
          onLongPress: () {
            HapticFeedback.mediumImpact();
            showMenu<void>(
              context: context,
              position: const RelativeRect.fromLTRB(kGutter, 0, 0, 0),
              items: [
                PopupMenuItem(
                  key: const Key('menu-pin'),
                  onTap: onPin,
                  child: Text(note.pinned ? 'Открепить' : 'Закрепить'),
                ),
                PopupMenuItem(
                  key: const Key('menu-trash'),
                  onTap: onTrash,
                  child: const Text('В корзину'),
                ),
              ],
            );
          },
          child: ColoredBox(
            // translucent fill via color — never Opacity (brief §6.1 saveLayer)
            color: selected
                ? cs.primaryContainer.withValues(alpha: 0.35)
                : Colors.transparent,
            child: Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: kGutter, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        if (note.pinned) ...[
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Icon(Icons.push_pin,
                                size: 14, color: cs.onSurfaceVariant),
                          ),
                          const WidgetSpan(child: SizedBox(width: 4)),
                        ],
                        TextSpan(
                          // v1.7.7: у markdown-заметок заголовок строки —
                          // первая строка текста; без «#»/ссылок на входе
                          text: note.title.isEmpty
                              ? 'Без названия'
                              : plainPreview(note.title).trim(),
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            fontStyle: note.title.isEmpty
                                ? FontStyle.italic
                                : FontStyle.normal,
                            color: note.title.isEmpty
                                ? cs.onSurfaceVariant
                                : cs.onSurface,
                          ),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (snippet != null)
                    HtmlSnippet(text: snippet!)
                  else if (previewLines > 0 && note.text.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        previewOf(note.text, previewLines),
                        maxLines: previewLines,
                        overflow: TextOverflow.ellipsis,
                        style:
                            TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
                    ),
                  // meta line: дата + теги (12sp)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Row(
                      children: [
                        Text(_metaDate(note.updatedAt),
                            style: TextStyle(
                                fontSize: 12, color: cs.onSurfaceVariant)),
                        if (note.tags.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(child: TagChips(tags: note.tags)),
                        ],
                        if (note.dirty) ...[
                          const SizedBox(width: 4),
                          Tooltip(
                            message: 'не синхронизировано',
                            child: Icon(Icons.sync,
                                size: 14, color: cs.onSurfaceVariant),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                    ),
                  ),
                  // v1.4: карандаш (правка) и корзина прямо в строке —
                  // свайп остаётся, но больше не единственный путь
                  if (onEdit != null)
                    IconButton(
                      key: Key('row-edit-${note.id}'),
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      tooltip: 'Редактировать',
                      onPressed: onEdit,
                    ),
                  IconButton(
                    key: Key('row-trash-${note.id}'),
                    icon: const Icon(Icons.delete_outline, size: 20),
                    tooltip: 'В корзину',
                    onPressed: onTrash,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static String _metaDate(String iso) {
    final d = DateTime.tryParse(iso);
    return d == null ? '' : _dateFmt.format(d.toLocal());
  }
}

/// MAJOR (UX-4): shared empty-state block — icon + headline + hint +
/// optional action (e.g. «Сбросить фильтры»).
class EmptyStateWidget extends StatelessWidget {
  final Key keyValue;
  final IconData icon;
  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;
  const EmptyStateWidget({
    super.key,
    required this.keyValue,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: cs.onSurfaceVariant),
            const SizedBox(height: 16),
            Text(title,
                key: keyValue,
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
            if (actionLabel != null) ...[
              const SizedBox(height: 16),
              FilledButton.tonal(
                  key: const Key('empty-reset-filters'),
                  onPressed: onAction,
                  child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

String previewOf(String text, int lines) {
  // v1.7.7: у markdown-заметок предпросмотр без служебной разметки
  // («## План» → «План») — формат определяется по содержанию текста.
  final clean = looksLikeMarkdown(text) ? plainPreview(text) : text;
  final ls = clean.split('\n').where((l) => l.trim().isNotEmpty).take(lines);
  return ls.join(' · ');
}

class _TagFilterSheet extends ConsumerStatefulWidget {
  final List<String> tags;
  final Set<String> initial;
  const _TagFilterSheet({required this.tags, required this.initial});

  @override
  ConsumerState<_TagFilterSheet> createState() => _TagFilterSheetState();
}

class _TagFilterSheetState extends ConsumerState<_TagFilterSheet> {
  late Set<String> picked = {...widget.initial};

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
              padding: EdgeInsets.all(12), child: Text('Фильтр по тегам')),
          Wrap(
            children: [
              for (final t in widget.tags)
                FilterChip(
                  label: Text(t),
                  selected: picked.contains(t),
                  onSelected: (v) => setState(
                      () => v ? picked.add(t) : picked.remove(t)),
                ),
            ],
          ),
          TextButton(
              onPressed: () => Navigator.pop(context, picked),
              child: const Text('Применить')),
        ],
      ),
    );
  }
}

/// Create an empty note (used by shell FAB + tests).
Future<String> createEmptyNote(WidgetRef ref) async {
  final id = core.ulid();
  final dao = ref.read(daoProvider);
  final mk = ref.read(mkSessionProvider).mk!;
  final meta = <String, dynamic>{
    'title': '',
    'tags': <String>[],
    'pinned': false,
    'folderId': null,
    'markdown': true,
    'deleted': false,
    'trashedAt': null,
  };
  final env = core.sealNote(id, mk, '', meta);
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {},
      version: 0,
      syncedVersion: 0,
      updatedAt: core.nowIso(),
      dirty: true,
      text: '',
      meta: meta);
  ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
  return id;
}

Future<void> togglePin(WidgetRef ref, NoteRow n) async {
  if (n.undecryptable) return; // v1.7: перезапечат недопустим
  final mk = ref.read(mkSessionProvider).mk;
  if (mk == null) return;
  final meta = Map.of(n.meta);
  meta['pinned'] = !(n.pinned);
  final env = core.sealNote(n.id, mk, n.text, meta);
  await ref.read(daoProvider).upsertDecrypted(
      id: n.id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {...n.openMeta, 'pinned': meta['pinned']},
      version: n.version + 1,
      syncedVersion: n.syncedVersion,
      updatedAt: core.nowIso(),
      dirty: true,
      text: n.text,
      meta: meta);
  await ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
}

Future<void> moveToTrash(WidgetRef ref, NoteRow n) async {
  if (n.undecryptable) return; // v1.7
  final mk = ref.read(mkSessionProvider).mk;
  if (mk == null) return;
  final meta = Map.of(n.meta);
  meta['deleted'] = true;
  meta['trashedAt'] = core.nowIso();
  final env = core.sealNote(n.id, mk, n.text, meta);
  await ref.read(daoProvider).upsertDecrypted(
      id: n.id,
      kind: 'note',
      envelopeB64: env,
      // v1.9.4: зеркало флага в openMeta — видно без MK, спасает
      // undecryptable-строку от показа в основном списке («Без имени»)
      openMeta: {...n.openMeta, 'deleted': true},
      version: n.version + 1,
      syncedVersion: n.syncedVersion,
      updatedAt: core.nowIso(),
      dirty: true,
      text: n.text,
      meta: meta);
  await ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
}

Future<void> restoreNote(WidgetRef ref, NoteRow n) async {
  if (n.undecryptable) return; // v1.7
  final mk = ref.read(mkSessionProvider).mk;
  if (mk == null) return;
  final meta = Map.of(n.meta);
  meta['deleted'] = false;
  meta['trashedAt'] = null;
  final env = core.sealNote(n.id, mk, n.text, meta);
  await ref.read(daoProvider).upsertDecrypted(
      id: n.id,
      kind: 'note',
      envelopeB64: env,
      // v1.9.4: снимаем и зеркало в openMeta (иначе restore не виден
      // undecryptable-строке)
      openMeta: {...n.openMeta}..remove('deleted'),
      version: n.version + 1,
      syncedVersion: n.syncedVersion,
      updatedAt: core.nowIso(),
      dirty: true,
      text: n.text,
      meta: meta);
  await ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
}
