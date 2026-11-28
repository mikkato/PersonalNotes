import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;

import '../../db/dao.dart';
import '../../state/providers.dart';
import '../widgets/tag_chips.dart';

class NotesListScreen extends ConsumerStatefulWidget {
  final String? selectedId;
  final void Function(String id) onSelect;
  const NotesListScreen({super.key, this.selectedId, required this.onSelect});

  @override
  ConsumerState<NotesListScreen> createState() => _NotesListScreenState();
}

class _NotesListScreenState extends ConsumerState<NotesListScreen> {
  final _searchCtl = TextEditingController();

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(notesProvider);
    final notifier = ref.read(notesProvider.notifier);
    final tags = ref.watch(tagsProvider);
    return Scaffold(
      appBar: AppBar(
        title: SizedBox(
          height: 44,
          child: TextField(
            key: const Key('search-field'),
            controller: _searchCtl,
            decoration: const InputDecoration(
              hintText: 'Поиск…',
              prefixIcon: Icon(Icons.search),
              isDense: true,
            ),
            onChanged: notifier.setQuery,
          ),
        ),
        actions: [
          PopupMenuButton<SortMode>(
            key: const Key('sort-menu'),
            icon: const Icon(Icons.sort),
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
          PopupMenuButton<String>(
            icon: const Icon(Icons.folder_outlined),
            onSelected: (v) => notifier.setFolderFilter(v == '__all__' ? null : (v.isEmpty ? '' : v)),
            itemBuilder: (_) => [
              const PopupMenuItem(value: '__all__', child: Text('Все папки')),
              const PopupMenuItem(value: '', child: Text('Без папки')),
              for (final f in ref.watch(foldersProvider))
                PopupMenuItem(value: f.id, child: Text(f.title)),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.label_outline),
            onPressed: () async {
              final picked = await showModalBottomSheet<Set<String>>(
                context: context,
                builder: (_) => _TagFilterSheet(
                    tags: tags.map((t) => t.title).toList(),
                    initial: notifier.tagFilter),
              );
              if (picked != null) notifier.setTagFilter(picked);
            },
          ),
        ],
      ),
      body: state.loading
          ? const Center(child: CircularProgressIndicator())
          : ListView.builder(
              key: const Key('notes-list'),
              itemCount: state.notes.length,
              itemBuilder: (context, i) {
                final n = state.notes[i];
                final snippet = state.snippets[n.id];
                return Dismissible(
                  key: ValueKey('swipe-${n.id}'),
                  direction: DismissDirection.horizontal,
                  background: Container(
                      color: Colors.amber.withValues(alpha: 0.3),
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: const Icon(Icons.push_pin)),
                  secondaryBackground: Container(
                      color: Colors.red.withValues(alpha: 0.3),
                      alignment: Alignment.centerRight,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: const Icon(Icons.delete_outline)),
                  confirmDismiss: (dir) async {
                    if (dir == DismissDirection.startToEnd) {
                      await togglePin(ref, n);
                    } else {
                      await moveToTrash(ref, n);
                    }
                    return false;
                  },
                  child: ListTile(
                    key: Key('note-${n.id}'),
                    selected: widget.selectedId == n.id,
                    title: Row(
                      children: [
                        if (n.pinned)
                          const Padding(
                              padding: EdgeInsets.only(right: 4),
                              child: Icon(Icons.push_pin, size: 14)),
                        Expanded(
                            child: Text(n.title.isEmpty ? 'untitled' : n.title,
                                maxLines: 1, overflow: TextOverflow.ellipsis)),
                      ],
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (snippet != null)
                          HtmlSnippet(text: snippet)
                        else
                          Text(previewOf(n.text,
                              ref.read(settingsProvider).previewLines),
                              maxLines: ref.read(settingsProvider).previewLines,
                              overflow: TextOverflow.ellipsis),
                        if (n.tags.isNotEmpty) TagChips(tags: n.tags),
                      ],
                    ),
                    trailing: n.dirty
                        ? const Icon(Icons.sync, size: 16)
                        : null,
                    onTap: () => widget.onSelect(n.id),
                  ),
                );
              },
            ),
    );
  }
}

String previewOf(String text, int lines) {
  final ls = text.split('\n').where((l) => l.trim().isNotEmpty).take(lines);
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
      openMeta: n.openMeta,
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
      openMeta: n.openMeta,
      version: n.version + 1,
      syncedVersion: n.syncedVersion,
      updatedAt: core.nowIso(),
      dirty: true,
      text: n.text,
      meta: meta);
  await ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
}
