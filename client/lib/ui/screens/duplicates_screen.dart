import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../llm/dedup.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import 'ai_duplicates_screen.dart' show createMergedNote;
import 'editor_screen.dart';
import 'notes_list.dart' show moveToTrash;
import '../snack.dart';

/// v1.7.3 «Похожие заметки» — локальный поиск повторов без LLM и сети.
/// v2.0.5: слияние пар детерминированно (mergePairText, без LLM): новая
/// заметка + оригиналы в корзину.
class DuplicatesScreen extends ConsumerStatefulWidget {
  const DuplicatesScreen({super.key});

  @override
  ConsumerState<DuplicatesScreen> createState() => _DuplicatesScreenState();
}

class _DuplicatesScreenState extends ConsumerState<DuplicatesScreen> {
  List<SimilarPair>? _pairs;
  bool _busy = true;
  double _threshold = 0.5;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    setState(() => _busy = true);
    try {
      // полный корпус, минуя фильтры списка
      final notes = ref.read(notesProvider);
      final rows = {
        for (final n in notes.allLive.values)
          if (!n.deleted && n.text.trim().length > 30) n.id: n.text,
      };
      final dao = ref.read(daoProvider);
      final pairs = await findSimilarPairs(rows,
          ftsCandidates: (q) async =>
              (await dao.search(q, limit: 12)).keys.toList(),
          threshold: _threshold);
      if (!mounted) return;
      setState(() {
        _pairs = pairs;
        _busy = false;
      });
      AppLog.i('llm', 'дубликаты: пар ${pairs.length} из заметок ${rows.length}');
    } catch (e) {
      AppLog.e('llm', e);
      if (!mounted) return;
      setState(() {
        _pairs = [];
        _busy = false;
      });
    }
  }

  void _open(String id) {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => EditorScreen(noteId: id)));
  }

  /// v2.0.5: слияние пары без LLM. Предпросмотр → новая заметка со слитым
  /// текстом → оригиналы в корзину (moveToTrash) → пара убрана из списка.
  Future<void> _merge(SimilarPair p) async {
    final notes = ref.read(notesProvider).allLive;
    final a = notes[p.aId];
    final b = notes[p.bId];
    if (a == null || b == null || a.undecryptable || b.undecryptable) return;
    final text = mergePairText(a.text, b.text);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Слить заметки?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
              child: Text(
                  'Будет создана новая заметка с объединённым содержанием '
                  '(${text.length} симв.). Оригиналы уйдут в корзину.\n\n'
                  'Предпросмотр:\n$text',
                  maxLines: 30,
                  overflow: TextOverflow.ellipsis)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена')),
          FilledButton(
              key: const Key('dupm-merge-confirm'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Слить и удалить оригиналы')),
        ],
      ),
    );
    if (ok != true) return;
    await createMergedNote(ref, text);
    await moveToTrash(ref, a);
    await moveToTrash(ref, b);
    if (!mounted) return;
    setState(() => _pairs = _pairs!.where((x) => x != p).toList());
    ScaffoldMessenger.of(context).showPnSnack(SnackBar(
        key: const Key('dupm-toast'),
        content: const Text('Слито, оригиналы в корзине')));
  }

  @override
  Widget build(BuildContext context) {
    final notes = ref.watch(notesProvider).allLive;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Похожие заметки'),
        actions: [
          IconButton(
              key: const Key('dup-rerun'),
              tooltip: 'Пересчитать',
              icon: const Icon(Icons.refresh),
              onPressed: _busy ? null : _run),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                const Text('Похожесть: '),
                Expanded(
                  child: Slider(
                    key: const Key('dup-threshold'),
                    min: 0.3,
                    max: 0.9,
                    divisions: 12,
                    value: _threshold,
                    label: _threshold.toStringAsFixed(1),
                    onChanged: _busy
                        ? null
                        : (v) {
                            setState(() => _threshold = v);
                            _run();
                          },
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _busy
                ? const Center(child: CircularProgressIndicator())
                : (_pairs!.isEmpty
                    ? const Center(
                        child: Text('Похожих заметок не найдено',
                            key: Key('dup-empty')))
                    : ListView.separated(
                        itemCount: _pairs!.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (c, i) {
                          final p = _pairs![i];
                          final a = notes[p.aId];
                          final b = notes[p.bId];
                          if (a == null || b == null) {
                            return const SizedBox.shrink();
                          }
                          return ListTile(
                            dense: true,
                            title: Text(
                                '${a.title.isEmpty ? 'Без названия' : a.title}'
                                '  ↔  '
                                '${b.title.isEmpty ? 'Без названия' : b.title}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                                'совпадение ${(p.score * 100).round()}%'),
                            // v2.0.5: кнопка слияния прямо на паре
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TextButton.icon(
                                  key: Key('dupm-merge-${p.aId}-${p.bId}'),
                                  onPressed: () => _merge(p),
                                  icon: const Icon(Icons.merge_type),
                                  label: const Text('Слить'),
                                ),
                                const Icon(Icons.chevron_right),
                              ],
                            ),
                            onTap: () => _open(p.aId),
                            onLongPress: () => _open(p.bId),
                          );
                        },
                      )),
          ),
        ],
      ),
    );
  }
}
