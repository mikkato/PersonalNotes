import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../llm/dedup.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import 'editor_screen.dart';

/// v1.7.3 «Похожие заметки» — локальный поиск повторов без LLM и сети.
/// Только показывает; ничего не меняет и не удаляет.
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
                            trailing: const Icon(Icons.chevron_right),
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
