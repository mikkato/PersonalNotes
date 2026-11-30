import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../llm/llm_client.dart';
import '../../llm/llm_settings.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import '../user_error.dart';

/// v1.7.3: отдельная страница настройки эндпоинта ИИ-ассистента.
/// Поток: заполнить URL/модель/ключ → «Проверить» (результат под кнопкой) →
/// «ОК» (сохраняет и включает; включение подтверждается диалогом с именем
/// сервиса — согласие привязано к хосту эндпоинта).
class LlmEndpointScreen extends ConsumerStatefulWidget {
  const LlmEndpointScreen({super.key});

  @override
  ConsumerState<LlmEndpointScreen> createState() => _LlmEndpointScreenState();
}

class _LlmEndpointScreenState extends ConsumerState<LlmEndpointScreen> {
  late final TextEditingController _url;
  late final TextEditingController _model;
  late final TextEditingController _key;
  bool _keyVisible = false;
  bool _testing = false;
  String? _testMsg;
  bool _testOk = false;
  String? _urlErr;
  bool _draftDirty = false; // пользователь уже печатал — черновик не подтирать
  bool _restoring = false; // установка текста из черновика — не «правка»
  Timer? _draftTimer;

  @override
  void initState() {
    super.initState();
    final s = ref.read(llmSettingsProvider);
    _url = TextEditingController(text: s.baseUrl);
    _model = TextEditingController(text: s.model);
    _key = TextEditingController(); // введённый ключ назад не показываем
    for (final c in [_url, _model, _key]) {
      c.addListener(_onEdit);
    }
    // v1.7.6: после блокировки стек гаснет на UnlockScreen и эта страница
    // создаётся заново — поднимаем несохранённый черновик, иначе форма
    // «пустая» именно в тот момент, когда пользователь к ней возвращается.
    unawaited(_restoreDraft());
  }

  Future<void> _restoreDraft() async {
    _restoring = true;
    try {
      final d = await ref.read(llmSettingsStoreProvider).loadDraft();
      if (!mounted || _draftDirty) return;
      if (d.baseUrl.isNotEmpty) _url.text = d.baseUrl;
      if (d.model.isNotEmpty) _model.text = d.model;
      if (d.hasKey) {
        final k = await ref.read(llmSettingsStoreProvider).draftApiKey();
        if (mounted && !_draftDirty && (k ?? '').isNotEmpty) _key.text = k!;
      }
    } finally {
      _restoring = false;
    }
  }

  /// Дебаунс 400 мс: на каждое нажатие клавиши писать в хранилище незачем,
  /// но между паузами ввода состояние переживает смерть стека/процесса.
  void _onEdit() {
    if (_restoring) return;
    _draftTimer?.cancel();
    _draftDirty = true;
    _draftTimer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      final store = ref.read(llmSettingsStoreProvider);
      unawaited(store
          .saveDraft(baseUrl: _url.text, model: _model.text)
          .catchError((_) {}));
      // ключ — секрет: только secure storage, тем же дебаунсом
      unawaited(store.saveDraftKey(_key.text.trim()));
    });
  }

  @override
  void dispose() {
    _draftTimer?.cancel();
    for (final c in [_url, _model, _key]) {
      c.removeListener(_onEdit);
    }
    _url.dispose();
    _model.dispose();
    _key.dispose();
    super.dispose();
  }

  bool get _hasNewKey => _key.text.trim().isNotEmpty;

  Future<String> _effectiveKey() async {
    if (_hasNewKey) return _key.text.trim();
    return (await ref.read(llmSettingsProvider.notifier).apiKey()) ?? '';
  }

  bool _validate() {
    final err = validateLlmBaseUrl(_url.text);
    setState(() => _urlErr = err);
    return err == null && _model.text.trim().isNotEmpty;
  }

  /// Ключ для теста: новый из поля или сохранённый (пустой = 401, так и скажем).
  Future<void> _test() async {
    if (!_validate()) {
      if (_model.text.trim().isEmpty) {
        setState(() => _testMsg = 'Укажите модель');
      }
      return;
    }
    setState(() {
      _testing = true;
      _testMsg = null;
    });
    String msg;
    bool ok;
    try {
      final key = await _effectiveKey();
      if (key.isEmpty) {
        setState(() {
          _testing = false;
          _testOk = false;
          _testMsg = 'Введите ключ API';
        });
        return;
      }
      ok = await LlmClient().testConnection(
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
      _testing = false;
      _testOk = ok;
      _testMsg = msg;
    });
  }

  Future<void> _ok() async {
    if (!_validate()) {
      if (_model.text.trim().isEmpty && mounted) {
        setState(() => _testMsg = 'Укажите модель');
      }
      return;
    }
    final cur = ref.read(llmSettingsProvider);
    // включение/смена хоста — согласие с явным названием получателя
    final host = Uri.tryParse(_url.text.trim())?.host ?? _url.text.trim();
    if (!cur.enabled || cur.baseUrl != _url.text.trim()) {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(cur.enabled
              ? 'Эндпоинт изменили'
              : 'Включить ИИ-ассистент?'),
          content: Text(
              'Текст заметок будет отправляться на сервис $host в открытом '
              'виде для обработки. Сервер PNote этих данных не видит. '
              'Ассистент ничего не меняет в заметке сам — только предлагает.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Отмена')),
            FilledButton(
                key: const Key('llm-consent-yes'),
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Подтвердить')),
          ],
        ),
      );
      if (ok != true) return;
    }
    if (!mounted) return;
    await ref.read(llmSettingsProvider.notifier).save(
        baseUrl: _url.text, model: _model.text, enabled: true);
    if (_hasNewKey) {
      await ref.read(llmSettingsProvider.notifier).setApiKey(_key.text.trim());
    }
    AppLog.i('llm', 'эндпоинт сохранён и включён: $host');
    if (!mounted) return;
    _key.clear();
    _draftTimer?.cancel();
    _draftDirty = false;
    unawaited(ref
        .read(llmSettingsStoreProvider)
        .clearDraft()
        .catchError((_) {}));
    final m = ScaffoldMessenger.of(context);
    m.clearSnackBars();
    m.showSnackBar(const SnackBar(content: Text('Сохранено — ассистент включён')));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(llmSettingsProvider);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Эндпоинт ИИ-ассистента')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            key: const Key('llm-url'),
            controller: _url,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
                labelText: 'Эндпоинт (OpenAI-формат)',
                hintText: 'https://api.example.com/v1',
                errorText: _urlErr),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('llm-model'),
            controller: _model,
            decoration: const InputDecoration(labelText: 'Модель'),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('llm-key'),
            controller: _key,
            obscureText: !_keyVisible,
            decoration: InputDecoration(
              labelText: s.hasKey ? 'Ключ (сохранён — пусто = без изменений)' : 'Ключ API',
              suffixIcon: IconButton(
                icon: Icon(
                    _keyVisible ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _keyVisible = !_keyVisible),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              OutlinedButton(
                key: const Key('llm-test'),
                onPressed: _testing ? null : _test,
                child: _testing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Проверить'),
              ),
              if (_testMsg != null) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: Text(_testMsg!,
                      key: const Key('llm-test-result'),
                      style: TextStyle(
                          fontSize: 13,
                          color: _testOk ? cs.primary : cs.error)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Отмена')),
              const SizedBox(width: 8),
              FilledButton(
                  key: const Key('llm-ok'),
                  onPressed: _ok,
                  child: const Text('ОК')),
            ],
          ),
        ],
      ),
    );
  }
}
