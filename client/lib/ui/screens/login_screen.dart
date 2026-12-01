import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/api_provider.dart';
import '../../state/providers.dart';
import '../recover_flow.dart';
import '../user_error.dart';
import 'recover_screen.dart';
import 'unlock_screen.dart';
import '../../util/applog.dart';

/// Login: server URL + email + password (design §6 — no register button,
/// no recovery-kit button in M2). Server checks the password itself (§7);
/// MK derivation happens on the Unlock screen.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _server = TextEditingController();
  final _email = TextEditingController();
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;
  // v1.8.0: «Хранить локально» — аккаунт нужен (MK = ключ от пароля), но
  // синхронизация выключается: заметки не покидают устройство.
  bool _localOnly = false;
  bool _showPw = false;

  @override
  void dispose() {
    _server.dispose();
    _email.dispose();
    _pw.dispose();
    super.dispose();
  }

  /// D6 wiring: shared wizard construction (recover_flow.dart) — same entry
  /// as UnlockScreen «Забыли пароль?».
  RecoverScreen _recoverScreen() => recoverFlow(ref,
      serverUrl: _serverUrl,
      email: _email.text.trim().toLowerCase(),
      onDone: () => Navigator.of(context).pop());

  String _serverUrl() {
    final t = _server.text.trim();
    return t.isNotEmpty ? t : ref.read(serverUrlProvider);
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final dao = ref.read(daoProvider);
      final settings = ref.read(settingsProvider);
      // v1.7.9 (данные-безопасность, C2): локальная БД и sync-курсор
      // привязаны к аккаунту+серверу (глобальный seq на сервере). Вход под
      // другим email/сервером поверх чужой базы = «немые» строки, утечка
      // dirty-строк в чужое облако и потеря изменений под курсором. При
      // смене учётки/сервера — явный сброс локальной базы с подтверждением.
      final newEmail = _email.text.trim().toLowerCase();
      final newUrl = _server.text.trim();
      final oldEmail = await dao.metaGet('email');
      final oldUrl = await dao.metaGet('server_url');
      final hasLocal = (await dao.metaGet('cursor')) != null ||
          (await dao.anyLocalRows());
      if (hasLocal && (oldEmail != newEmail || oldUrl != newUrl)) {
        if (!mounted) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            key: const Key('login-switch-account'),
            title: const Text('Смена аккаунта или сервера'),
            content: const Text(
                'Локальные заметки и история синхронизации относятся к '
                'прежнему аккаунту/серверу и будут очищены, затем данные '
                'загрузятся заново с нового сервера. Несинхронизированные '
                'изменения будут потеряны. Продолжить?'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('Отмена')),
              FilledButton(
                  key: const Key('login-switch-confirm'),
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('Очистить и войти')),
            ],
          ),
        );
        if (ok != true) {
          if (mounted) setState(() => _busy = false);
          return;
        }
        await dao.wipeAllLocal(); // поднимает dbEpoch — in-flight sync встанет
        AppLog.i('auth', 'смена аккаунта/сервера — локальная база сброшена');
      }
      await dao.metaSet('server_url', _server.text.trim());
      await dao.metaSet('email', _email.text.trim().toLowerCase());
      await dao.metaSet('device_name', settings.deviceName);
      // v1.8.0: локальный режим включается на месте и снимается, если
      // пользователь передумал (тогда синхронизация снова жива).
      if (_localOnly) {
        await dao.metaSet('local_only', '1');
        AppLog.i('auth', 'режим «Хранить локально» включён при настройке');
      } else {
        await dao.metaDelete('local_only');
      }
      // тил «Локальное хранилище» в настройках резолвится из meta — пусть
      // увидит свежее значение без перезапуска процесса
      ref.invalidate(localOnlyProvider);
      ref.read(serverUrlProvider.notifier).state = _server.text.trim();
      ref.read(emailProvider.notifier).state = _email.text.trim().toLowerCase();
      // BLOCKER-1: login issues access+refresh; mount them before Unlock.
      // v1.8.0: в локальном режиме сервер не нужен вообще (учётка — только
      // источник ключа MK=email+пароль): не дёргаем /api/auth/login, иначе
      // настройка без сети была бы невозможна.
      if (!_localOnly) {
        await mountAuth(ref, _server.text.trim(),
            _email.text.trim().toLowerCase(), _pw.text, settings.deviceName);
      } else {
        AppLog.i('auth', 'локальный режим — вход на сервер пропущен');
      }
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => const UnlockScreen()));
    } catch (e) {
      AppLog.e('ui', 'login failed: $e'); // raw goes to logs, user gets mapped text
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PersonalNotes')),
      // UI/UX Pro Max рой I2: форма должна переживать клавиатуру — скролл
      // с сохранением центрирования (reverse + minHeight через LayoutBuilder)
      body: SafeArea(
        child: LayoutBuilder(builder: (context, vp) => SingleChildScrollView(
              reverse: true,
              child: ConstrainedBox(
                constraints:
                    BoxConstraints(minHeight: vp.maxHeight),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                TextField(
                  controller: _server,
                  decoration: const InputDecoration(labelText: 'Сервер (https://…)'),
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.next,
                  textCapitalization: TextCapitalization.none,
                  autofillHints: const [AutofillHints.url],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _email,
                  decoration: const InputDecoration(labelText: 'Email'),
                  keyboardType: TextInputType.emailAddress,
                  textInputAction: TextInputAction.next,
                  textCapitalization: TextCapitalization.none,
                  autofillHints: const [AutofillHints.username],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _pw,
                  obscureText: !_showPw,
                  // UI/UX Pro Max рой I1: toggle показа пароля (как на
                  // экране LLM) + автофилл менеджеров паролей
                  autofillHints: const [AutofillHints.password],
                  decoration: InputDecoration(
                    labelText: 'Пароль',
                    suffixIcon: IconButton(
                      tooltip: _showPw ? 'Скрыть' : 'Показать',
                      icon: Icon(_showPw
                          ? Icons.visibility_off
                          : Icons.visibility),
                      onPressed: () => setState(() => _showPw = !_showPw),
                    ),
                  ),
                  onSubmitted: (_) => _submit(),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_error!,
                        style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                const SizedBox(height: 16),
                CheckboxListTile(
                  key: const Key('login-local-only'),
                  value: _localOnly,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('Хранить локально'),
                  subtitle: const Text(
                      'заметки не синхронизируются с сервером; '
                      'резервные копии — экспорт в папку'),
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _localOnly = v ?? false),
                ),
                FilledButton(
                  onPressed: _busy ? null : _submit,
                  child: _busy
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Войти'),
                ),
                // D6: «Забыли пароль?» -> wizard (.pnkit + words/codes)
                TextButton(
                  key: const Key('login-forgot-password'),
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => _recoverScreen())),
                  child: const Text('Забыли пароль?'),
                ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
        )),
      ),
    );
  }
}
