import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../llm/llm_settings.dart';
import '../state/providers.dart';
import '../util/applog.dart';
import 'stt.dart';
import '../ui/snack.dart';

/// v1.9.7: «Диктовка» — включение, выбор/скачивание STT-модели, опция
/// LLM-коррекции. Скачивание — с живым прогрессом (канал pn/speech),
/// докачка с обрыва на стороне нативного установщика.
class SttSettingsScreen extends ConsumerStatefulWidget {
  const SttSettingsScreen({super.key});

  @override
  ConsumerState<SttSettingsScreen> createState() => _SttSettingsScreenState();
}

class _SttSettingsScreenState extends ConsumerState<SttSettingsScreen> {
  List<SttModel> _models = const [];
  bool _loading = true;
  String? _error;

  /// активное скачивание: id модели -> (done, total, unit)
  final Map<String, (int, int, String)> _progress = {};
  StreamSubscription<SttInstallEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = ref.read(speechServiceProvider).events.listen(_onEvent);
    _refresh();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _onEvent(SttInstallEvent e) {
    if (!mounted) return;
    setState(() {
      switch (e.status) {
        case 'progress':
          _progress[e.id] = (e.done, e.total, e.unit);
        case 'installed':
        case 'cancelled':
          _progress.remove(e.id);
          _refresh();
        case 'failed':
          _progress.remove(e.id);
          _error = 'Скачивание не удалось: ${e.error ?? 'ошибка'}';
      }
    });
  }

  Future<void> _refresh() async {
    try {
      final m = await ref.read(speechServiceProvider).models();
      if (mounted) {
        setState(() {
          _models = m;
          _loading = false;
        });
      }
    } catch (e) {
      AppLog.e('stt', e);
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Диктовка доступна только на Android-устройстве';
        });
      }
    }
  }

  String _fmtBytes(int b) {
    if (b >= 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(0)} МБ';
    if (b >= 1024) return '${(b / 1024).toStringAsFixed(0)} КБ';
    return '$b Б';
  }

  Future<void> _install(SttModel m) async {
    setState(() => _error = null);
    // разрешение на микрофон просим ДО скачивания: диалог системы — это
    // чужая активность, но скачивание живёт в нативе и паузы не боится
    final granted = await ref.read(speechServiceProvider).micPermission();
    if (!granted && mounted) {
      setState(() => _error = 'Для диктовки нужно разрешение на микрофон');
      return;
    }
    if (!mounted) return;
    await ref.read(speechServiceProvider).installModel(m.id);
    if (mounted) {
      setState(() => _progress[m.id] = (0, m.approxMb * 1024 * 1024, 'bytes'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final stt = ref.watch(sttSettingsProvider);
    final llm = ref.watch(llmSettingsProvider);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Диктовка')),
      body: ListView(
        key: const Key('stt-list'),
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile(
            key: const Key('stt-enabled'),
            title: const Text('Диктовка в заметках'),
            subtitle: const Text(
                'кнопка микрофона при редактировании: держи и говори — '
                'текст вставится в заметку. Распознавание локальное, '
                'звук не покидает устройство'),
            value: stt.enabled,
            onChanged: (v) async {
              if (v) {
                final granted =
                    await ref.read(speechServiceProvider).micPermission();
                if (!granted) {
                  if (mounted) {
                    ScaffoldMessenger.of(context).showPnSnack(const SnackBar(
                        key: Key('stt-mic-denied'),
                        content: Text(
                            'Разрешение на микрофон не выдано — диктовка '
                            'не включена')));
                  }
                  return;
                }
              }
              await ref.read(sttSettingsProvider.notifier).setEnabled(v);
            },
          ),
          const Divider(),
          Text('Модели распознавания',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          if (_loading)
            const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator())),
          for (final m in _models)
            Card(
              key: Key('stt-model-${m.id}'),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(m.title,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600)),
                        ),
                        if (_progress.containsKey(m.id))
                          TextButton(
                              key: Key('stt-cancel-${m.id}'),
                              onPressed: () => ref
                                  .read(speechServiceProvider)
                                  .cancelInstall(),
                              child: const Text('Отменить'))
                        else if (m.installed)
                          TextButton(
                              key: Key('stt-delete-${m.id}'),
                              onPressed: () async {
                                await ref
                                    .read(speechServiceProvider)
                                    .deleteModel(m.id);
                                _refresh();
                              },
                              child: const Text('Удалить'))
                        else
                          FilledButton.tonal(
                              key: Key('stt-download-${m.id}'),
                              onPressed: () => _install(m),
                              child: Text('Скачать ~${m.approxMb} МБ')),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      m.installed
                          ? '${m.note} · установлено ${_fmtBytes(m.bytes)}'
                          : m.note,
                      style: TextStyle(
                          fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    if (_progress[m.id] != null) ...[
                      const SizedBox(height: 8),
                      Builder(builder: (_) {
                        final (done, total, unit) = _progress[m.id]!;
                        final v = unit == 'bytes' && total > 0
                            ? (done / total).clamp(0.0, 1.0)
                            : null;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            LinearProgressIndicator(
                                value: v,
                                key: Key('stt-progress-${m.id}')),
                            const SizedBox(height: 2),
                            Text(
                              unit == 'bytes'
                                  ? '${_fmtBytes(done)}'
                                      '${total > 0 ? ' / ${_fmtBytes(total)}' : ''}'
                                  : 'файл $done из $total',
                              style: const TextStyle(fontSize: 11),
                            ),
                          ],
                        );
                      }),
                    ],
                    if (m.installed)
                      RadioListTile<String>(
                        key: Key('stt-choose-${m.id}'),
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                            m.id == stt.modelId && stt.modelLocked
                                ? 'Рабочая модель (зафиксирована)'
                                : 'Использовать эту модель',
                            style: const TextStyle(fontSize: 13)),
                        value: m.id,
                        groupValue: stt.modelId,
                        // выбор активен только в режиме смены модели —
                        // случайное переключение движка исключено
                        onChanged: stt.modelLocked
                            ? null
                            : (v) => ref
                                .read(sttSettingsProvider.notifier)
                                .setModel(v!),
                      ),
                  ],
                ),
              ),
            ),
          // замок выбора: «По умолчанию» фиксирует выбранную модель и
          // блокирует radio; «Смена модели» разблокирует. Скачивание и
          // удаление доступны всегда — блокируется только выбор.
          Row(
            children: [
              Expanded(
                child: stt.modelLocked
                    ? FilledButton.tonal(
                        key: const Key('stt-unlock'),
                        onPressed: () => ref
                            .read(sttSettingsProvider.notifier)
                            .setModelLocked(false),
                        child: const Text('Смена модели'))
                    : FilledButton(
                        key: const Key('stt-lock'),
                        onPressed: () => ref
                            .read(sttSettingsProvider.notifier)
                            .setModelLocked(true),
                        child: const Text('По умолчанию')),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  stt.modelLocked
                      ? 'выбор заблокирован: рабочая модель зафиксирована'
                      : 'выберите модель и закрепите «По умолчанию»',
                  key: const Key('stt-lock-hint'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const Divider(),
          SwitchListTile(
            key: const Key('stt-correct-llm'),
            title: const Text('Автокоррекция через ИИ'),
            subtitle: Text(llm.configured
                ? 'после распознавания текст правит подключённая модель '
                    '(${llm.model}) — только ошибки распознавания, '
                    'без перефразирования'
                : 'сначала настройте ИИ-ассистента'),
            value: stt.correctWithLlm && llm.configured,
            onChanged: llm.configured
                ? (v) => ref
                    .read(sttSettingsProvider.notifier)
                    .setCorrectWithLlm(v)
                : null,
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!,
                  key: const Key('stt-error'),
                  style: TextStyle(color: cs.error)),
            ),
        ],
      ),
    );
  }
}
