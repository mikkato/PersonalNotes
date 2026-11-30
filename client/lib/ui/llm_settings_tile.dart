import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../llm/llm_client.dart';
import '../../llm/llm_settings.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import 'user_error.dart';

/// v1.7.3 «ИИ-ассистент»: эндпоинт (OpenAI-формат), модель, ключ, тест связи.
/// Конфиденциальность проговаривается явно: при включении — диалог согласия,
/// называющий хост эндпоинта; смена URL повторяет согласие.
class LlmSettingsSection extends ConsumerStatefulWidget {
  const LlmSettingsSection({super.key});

  @override
  ConsumerState<LlmSettingsSection> createState() => _LlmSettingsSectionState();
}

class _LlmSettingsSectionState extends ConsumerState<LlmSettingsSection> {
  late final TextEditingController _url;
  late final TextEditingController _model;
  late final TextEditingController _key;
  bool _keyVisible = false;
  bool _busyTest = false;
  String? _testResult;
  bool _testOk = false;

  @override
  void initState() {
    super.initState();
    final s = ref.read(llmSettingsProvider);
    _url = TextEditingController(text: s.baseUrl);
    _model = TextEditingController(text: s.model);
    _key = TextEditingController(); // ключ никогда не показываем обратно
  }

  @override
  void dispose() {
    _url.dispose();
    _model.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _save({bool? enabled}) async {
    final cur = ref.read(llmSettingsProvider);
    var nextEnabled = enabled ?? cur.enabled;
    // включение: согласие с явным названием получателя (consent привязан к URL)
    if (enabled == true && !cur.enabled) {
      final host = Uri.tryParse(_url.text.trim())?.host ?? _url.text.trim();
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Включить ИИ-ассистент?'),
          content: Text(
              'Текст заметок будет отправляться на сервис $host '
              'в открытом виде для обработки. Сервер PNote этих данных не видит. '
              'Ассистент ничего не меняет в заметке сам — только предлагает.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Отмена')),
            FilledButton(
                key: const Key('llm-consent-yes'),
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Включить')),
          ],
        ),
      );
      if (ok != true) return;
    }
    // смена URL при включённом — согласие заново
    if (nextEnabled && _url.text.trim() != cur.baseUrl && cur.baseUrl.isNotEmpty) {
      final host = Uri.tryParse(_url.text.trim())?.host ?? _url.text.trim();
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Эндпоинт изменили'),
          content: Text('Подтвердите отправку заметок новому сервису: $host'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Отмена')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Подтвердить')),
          ],
        ),
      );
      if (ok != true) return;
    }
    final err = nextEnabled ? validateLlmBaseUrl(_url.text) : null;
    if (err != null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
      }
      return;
    }
    await ref.read(llmSettingsProvider.notifier).save(
        baseUrl: _url.text, model: _model.text, enabled: nextEnabled);
    if (_key.text.trim().isNotEmpty) {
      await ref.read(llmSettingsProvider.notifier).setApiKey(_key.text.trim());
      _key.clear();
    }
    AppLog.i('llm',
        'настройки сохранены: ${nextEnabled ? "вкл" : "выкл"}, ${Uri.tryParse(_url.text.trim())?.host ?? ""}');
    if (mounted) setState(() => _testResult = null);
  }

  Future<void> _test() async {
    setState(() {
      _busyTest = true;
      _testResult = null;
    });
    String msg;
    bool ok;
    try {
      final key = (await ref.read(llmSettingsProvider.notifier).apiKey()) ?? '';
      final client = LlmClient();
      ok = await client.testConnection(
          baseUrl: _url.text.trim(),
          apiKey: key,
          model: _model.text.trim());
      msg = ok ? 'Связь есть' : 'Не ответил';
    } on LlmError catch (e) {
      ok = false;
      msg = switch (e.kind) {
        'auth' => 'Ключ отклонён (401)',
        'rate' => 'Лимит запросов (429)',
        'timeout' => 'Таймаут',
        'offline' => 'Нет связи с эндпоинтом',
        _ => userError('llm:${e.kind}${e.status ?? ''}'),
      };
    } catch (e) {
      AppLog.e('llm', e);
      ok = false;
      msg = 'Ошибка проверки';
    }
    if (!mounted) return;
    setState(() {
      _busyTest = false;
      _testOk = ok;
      _testResult = msg;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(llmSettingsProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          key: const Key('llm-enabled'),
          title: const Text('ИИ-ассистент'),
          subtitle: Text(s.configured
              ? 'вкл: ${Uri.tryParse(s.baseUrl)?.host ?? ''} · ${s.model}'
              : 'выкл — заметки никуда не отправляются'),
          value: s.enabled,
          onChanged: (v) => _save(enabled: v),
        ),
        if (s.enabled) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                TextField(
                  key: const Key('llm-url'),
                  controller: _url,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                      labelText: 'Эндпоинт (https://…/v1)',
                      hintText: 'https://api.openai.com/v1'),
                  onSubmitted: (_) => _save(),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const Key('llm-model'),
                  controller: _model,
                  decoration:
                      const InputDecoration(labelText: 'Модель'),
                  onSubmitted: (_) => _save(),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const Key('llm-key'),
                  controller: _key,
                  obscureText: !_keyVisible,
                  decoration: InputDecoration(
                    labelText: s.hasKey ? 'Ключ (сохранён)' : 'Ключ API',
                    suffixIcon: IconButton(
                      icon: Icon(_keyVisible
                          ? Icons.visibility_off
                          : Icons.visibility),
                      onPressed: () => setState(() => _keyVisible = !_keyVisible),
                    ),
                  ),
                  onSubmitted: (_) => _save(),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    FilledButton.tonal(
                      key: const Key('llm-save'),
                      onPressed: () => _save(),
                      child: const Text('Сохранить'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const Key('llm-test'),
                      onPressed: _busyTest ? null : _test,
                      child: _busyTest
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                          : const Text('Проверить'),
                    ),
                    if (_testResult != null) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _testResult!,
                          key: const Key('llm-test-result'),
                          style: TextStyle(
                              fontSize: 12,
                              color: _testOk
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context).colorScheme.error),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
