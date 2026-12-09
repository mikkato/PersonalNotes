import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:pncore/pncore.dart' as core;

import '../../db/dao.dart';
import '../../llm/ai_dedup.dart';
import '../../llm/dedup.dart';
import '../../llm/llm_health.dart';
import '../../llm/llm_settings.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import 'editor_screen.dart';
import 'notes_list.dart' show moveToTrash;
import '../snack.dart';

/// v1.9.12 «Умные дубликаты»: черновой локальный поиск + подтверждение ИИ.
/// Действия: удалить лишние при ПОЛНОМ совпадении; слить — ИИ собирает новую
/// заметку из неповторяющегося, оригиналы уходят в корзину. При недоступном
/// ИИ кнопки действий неактивны (статус — ватчдог llmHealthProvider, кэш
/// 5 минут, фоновых пингов нет).
class AiDuplicatesScreen extends ConsumerStatefulWidget {
  const AiDuplicatesScreen({super.key});

  @override
  ConsumerState<AiDuplicatesScreen> createState() =>
      _AiDuplicatesScreenState();
}

class _AiDuplicatesScreenState extends ConsumerState<AiDuplicatesScreen> {
  List<DupGroup> _groups = const [];
  bool _busy = false;
  String _stage = '';
  double _frac = 0;
  static const _maxLlmGroups = 25; // потолок нагрузки на модель за проход

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _stage = 'Проверяю доступность ИИ…';
      _frac = 0;
    });
    final health = ref.read(llmHealthProvider.notifier);
    await health.check();
    final usable = ref.read(llmHealthProvider).usable;
    setState(() {
      _stage = 'Ищу кандидатов локально…';
      _frac = 0.1;
    });
    // 1) локальные кандидаты (FTS + Jaccard + exact по нормализации)
    final notes = ref.read(notesProvider).allLive;
    final texts = {
      for (final n in notes.values)
        if (!n.deleted && !n.undecryptable && n.text.trim().length > 10)
          n.id: n.text,
    };
    final dao = ref.read(daoProvider);
    final pairs = await findSimilarPairs(texts,
        ftsCandidates: (q) async =>
            (await dao.search(q, limit: 12)).keys.toList(),
        threshold: 0.5);
    var groups = buildCandidateGroups(texts, pairs);
    if (!mounted) return;
    // 2) ИИ-подтверждение не-exact групп (пары) — с прогрессом
    if (usable) {
      final llm = ref.read(llmClientProvider)!;
      final settings = ref.read(llmSettingsProvider);
      final key =
          await ref.read(llmSettingsProvider.notifier).apiKey() ?? '';
      final todo = groups.where((g) => !g.exact).take(_maxLlmGroups).toList();
      for (var i = 0; i < todo.length; i++) {
        if (!mounted) return;
        setState(() {
          _stage = 'ИИ сравнивает пары: ${i + 1} из ${todo.length}…';
          _frac = 0.15 + 0.8 * i / todo.length;
        });
        await verifyGroupWithLlm(todo[i], (id) => texts[id] ?? '',
            (system, user) async {
          final reply = await llm.send(
              baseUrl: settings.baseUrl,
              apiKey: key,
              model: settings.model,
              system: system,
              messages: [
                {'role': 'user', 'content': user}
              ],
              temperature: 0,
              maxTokens: 2000);
          return reply.text;
        });
      }
      groups = groups
          .where((g) => g.exact || g.llmConfirmed)
          .toList(); // без подтверждения — не дубликат
    } else {
      groups = groups.where((g) => g.exact).toList();
    }
    if (!mounted) return;
    setState(() {
      _groups = groups;
      _busy = false;
    });
    AppLog.i('dedup',
        'ИИ-дедуп: групп ${groups.length} (exact ${groups.where((g) => g.exact).length}) из заметок ${texts.length}, ИИ=${usable ? "да" : "нет"}');
  }

  bool get _actionsEnabled => ref.read(llmHealthProvider).usable;

  /// Полное совпадение: оставляем самую свежую, остальные — в корзину.
  Future<void> _deleteExtras(DupGroup g) async {
    final notes = ref.read(notesProvider).allLive;
    final keep = g.ids
        .map((id) => notes[id])
        .whereType<NoteRow>()
        .reduce((a, b) => a.updatedAt.compareTo(b.updatedAt) >= 0 ? a : b);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Удалить полные дубликаты?'),
        content: Text('Останется «${keep.title.isEmpty ? "Без названия" : keep.title}».\n'
            '${g.ids.length - 1} '
            'копий будут убраны в корзину (восстановимо).'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена')),
          FilledButton(
              key: const Key('dup-delete-confirm'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('В корзину')),
        ],
      ),
    );
    if (ok != true) return;
    for (final id in g.ids) {
      if (id == keep.id) continue;
      final row = notes[id];
      if (row != null) await moveToTrash(ref, row);
    }
    if (!mounted) return;
    setState(() => _groups = _groups.where((x) => x != g).toList());
    _toast('Копии убраны в корзину');
  }

  /// Хелпер ИИ-вызова из состояния экрана.
  Future<String?> _llmCall(String system, String user) async {
    final llm = ref.read(llmClientProvider);
    if (llm == null) return null;
    final settings = ref.read(llmSettingsProvider);
    final key = await ref.read(llmSettingsProvider.notifier).apiKey() ?? '';
    try {
      final reply = await llm.send(
          baseUrl: settings.baseUrl,
          apiKey: key,
          model: settings.model,
          system: system,
          messages: [
            {'role': 'user', 'content': user}
          ],
          temperature: 0,
          maxTokens: 4000);
      return reply.text;
    } catch (e) {
      AppLog.e('dedup', 'ИИ-вызов не удался: $e');
      return null;
    }
  }

  /// Слияние: ИИ собирает новую заметку из неповторяющегося, оригиналы — в
  /// корзину. Если слитый текст не собран заранее (или это полное
  /// совпадение и ИИ его не просили), собираем ЛЕНИВО прямо сейчас.
  Future<void> _merge(DupGroup g) async {
    var merged = g.merged;
    if (merged == null) {
      setState(() => _busy = true);
      merged = await mergeGroupWithLlm(g.ids, (id) {
        final n = ref.read(notesProvider).allLive[id];
        return n?.text ?? '';
      }, _llmCall);
      if (!mounted) return;
      setState(() => _busy = false);
      if (merged == null) {
        _toast('ИИ не собрал слитый текст — проверь доступность ИИ и '
            'нажми «Пересчитать»');
        return;
      }
      setState(() => g.merged = merged);
    }
    final text = merged; // non-null после проверки выше
    final notes = ref.read(notesProvider).allLive;
    final originals = g.ids.map((id) => notes[id]).whereType<NoteRow>().toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Слить заметки?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
              child: Text(
                  'Будет создана новая заметка с объединённым содержанием '
                  '(${text.length} симв.). Оригиналы (${originals.length}) '
                  'уйдут в корзину — удалишь сам, если что-то потерялось.\n\n'
                  'Предпросмотр:\n$text',
                  maxLines: 30,
                  overflow: TextOverflow.ellipsis)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена')),
          FilledButton(
              key: const Key('dup-merge-confirm'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Слить')),
        ],
      ),
    );
    if (ok != true) return;
    // новая заметка
    final id = await createMergedNote(ref, text);
    for (final row in originals) {
      await moveToTrash(ref, row);
    }
    if (!mounted) return;
    setState(() => _groups = _groups.where((x) => x != g).toList());
    _toast('Слито в новую заметку, оригиналы в корзине');
    if (mounted) {
      Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => EditorScreen(noteId: id, startEditing: false)));
    }
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showPnSnack(SnackBar(key: const Key('dup-toast'), content: Text(m)));
  }

  @override
  Widget build(BuildContext context) {
    final health = ref.watch(llmHealthProvider);
    final notes = ref.watch(notesProvider).allLive;
    final actionsEnabled = !_busy && health.usable;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Умные дубликаты'),
        actions: [
          IconButton(
              key: const Key('aidup-rerun'),
              tooltip: health.ok == null
                  ? 'ИИ: статус не проверялся'
                  : (health.usable
                      ? 'ИИ доступен (проверен '
                          '${health.checkedAt?.toLocal().toString().substring(11, 16)})'
                      : 'ИИ: ${health.reason ?? "недоступен"} — нажми для повторной проверки'),
              icon: Icon(health.usable
                  ? Icons.bolt
                  : (health.ok == null ? Icons.help_outline : Icons.cloud_off)),
              onPressed:
                  _busy ? null : () => ref.read(llmHealthProvider.notifier).check(force: true)),
          IconButton(
              key: const Key('aidup-refresh'),
              tooltip: 'Пересчитать',
              icon: const Icon(Icons.refresh),
              onPressed: _busy ? null : _run),
        ],
      ),
      body: Column(children: [
        if (!health.usable)
          MaterialBanner(
              key: const Key('aidup-offline-banner'),
              content: Text(
                  '${health.reason ?? "ИИ недоступен"} — действия недоступны, '
                  'показаны только полные совпадения.'),
              backgroundColor: Theme.of(context).colorScheme.errorContainer,
              actions: [
                TextButton(
                    onPressed: _busy
                        ? null
                        : () =>
                            ref.read(llmHealthProvider.notifier).check(force: true),
                    child: const Text('Проверить снова'))]),
        if (_busy)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(children: [
              LinearProgressIndicator(
                  key: const Key('aidup-progress'),
                  value: _frac > 0 ? _frac : null,
                  minHeight: 6),
              const SizedBox(height: 8),
              Text(_stage),
            ]),
          ),
        Expanded(
          child: (!_busy && _groups.isEmpty)
              ? const Center(
                  child: Text('Дубликатов не найдено',
                      key: Key('aidup-empty')))
              : ListView.separated(
                  itemCount: _groups.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (c, i) {
                    final g = _groups[i];
                    String label(String id) {
                      final n = notes[id];
                      if (n == null) return id;
                      return n.title.isEmpty ? 'Без названия' : n.title;
                    }

                    return Card(
                      margin: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              g.exact
                                  ? 'Полное совпадение × ${g.ids.length}'
                                  : 'ИИ подтвердил дубликат '
                                      '(${(g.score * 100).round()}% похожесть)',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            for (final id in g.ids)
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                title: Text(label(id),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Text(
                                    (notes[id]?.text ?? '')
                                        .replaceAll('\n', ' ')
                                        .substring(
                                            0,
                                            (notes[id]?.text.length ?? 0) <
                                                    90
                                                ? (notes[id]?.text.length ?? 0)
                                                : 90),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () =>
                                    Navigator.of(context).push(MaterialPageRoute(
                                        builder: (_) =>
                                            EditorScreen(noteId: id))),
                              ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                if (g.exact)
                                  TextButton.icon(
                                    key: Key('aidup-delete-${g.ids.join("-")}'),
                                    onPressed:
                                        actionsEnabled ? () => _deleteExtras(g) : null,
                                    icon: const Icon(Icons.delete_outline),
                                    label: Text('Удалить копии'),
                                  ),
                                TextButton.icon(
                                  key: Key('aidup-merge-${g.ids.join("-")}'),
                                  onPressed: (actionsEnabled &&
                                          (g.exact || g.merged != null))
                                      ? () => _merge(g)
                                      : null,
                                  icon: const Icon(Icons.merge_type),
                                  label: const Text('Слить'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

/// Новая заметка со слитым текстом (title — первая строка).
Future<String> createMergedNote(WidgetRef ref, String text) async {
  final id = core.ulid();
  final dao = ref.read(daoProvider);
  final mk = ref.read(mkSessionProvider).mk!;
  final title = autoTitleOf(text);
  final meta = <String, dynamic>{
    'title': title,
    'tags': <String>[],
    'pinned': false,
    'folderId': null,
    'markdown': true,
    'deleted': false,
    'trashedAt': null,
  };
  final env = core.sealNote(id, mk, text, meta);
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {},
      version: 0,
      syncedVersion: 0,
      updatedAt: core.nowIso(),
      dirty: true,
      text: text,
      meta: meta);
  ref.read(notesProvider.notifier).refresh();
  ref.read(orchestratorProvider).scheduleSoon();
  return id;
}

String autoTitleOf(String body) {
  for (final line in body.split('\n')) {
    final t = line.replaceFirst(RegExp(r'^#+\s*'), '').trim();
    if (t.isNotEmpty) return t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }
  return 'Слияние';
}
