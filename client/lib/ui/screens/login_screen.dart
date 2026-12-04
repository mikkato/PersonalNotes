import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/session.dart';
import '../../state/api_provider.dart';
import '../../state/providers.dart';
import '../recover_flow.dart';
import '../shell.dart';
import '../user_error.dart';
import 'recover_screen.dart';
import 'unlock_screen.dart';
import '../../util/applog.dart';

/// Login: server URL + email + password (design §6 — no register button,
/// no recovery-kit button in M2). Server checks the password itself (§7);
/// MK derivation happens on the Unlock screen.
/// v1.8.3: локальное хранилище «с нуля» — при «Хранить локально» и пустой
/// базе кнопка «Создать пароль» задаёт пароль (с подтверждением) и открывает
/// приложение сразу, минуя «Разблокировку»: раньше тот экран просил пароль,
/// которого ещё нет, а проверка MK на пустой базе принимала любой опечатанный
/// ввод — хранилище создавалось под битым ключом молча.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key, this.deriveMk});

  /// Вывод MK из email+пароля (Argon2id). Инъецируется в тестах.
  final Future<Uint8List> Function(String email, String password)? deriveMk;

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
  // v1.8.3: есть ли уже локальные данные (тогда пароль уже существует —
  // вход идёт через «Разблокировку», создание хранилища не предлагаем)
  bool _hasLocalData = false;

  @override
  void initState() {
    super.initState();
    // кнопка «Создать пароль» требует email (MK = f(email, пароль)) —
    // перерисовываем enabled-состояние по мере ввода
    _email.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // рой I1: «есть данные» = строки ИЛИ sync-курсор (тот же предикат,
      // что у wipe-гейта _submit) — иначе полностью очищенная на сервере
      // база предлагала бы создать новое хранилище поверх живого аккаунта
      final dao = ref.read(daoProvider);
      final has = (await dao.metaGet('cursor')) != null ||
          (await dao.anyLocalRows());
      if (mounted) setState(() => _hasLocalData = has);
    });
  }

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

  /// v1.8.3: диалог «Новый пароль» + «Подтверждение». Валидация inline
  /// (политика ≥12 — как в восстановлении ключа); подтверждения без
  /// повтора здесь быть не может, иначе опечатка молча создаёт хранилище
  /// под ключом, который никто не вспомнит (данные = приоритет №1).
  Future<void> _createVaultDialog() async {
    final pw1 = TextEditingController();
    final pw2 = TextEditingController();
    String? err1, err2;
    var show1 = false, show2 = false;
    String? result;
    // рой I2: кнопку не глушим без объяснений — проверка по тапу (тот же
    // путь, что Enter в поле пароля через _submit)
    if (_email.text.trim().isEmpty) {
      if (mounted) setState(() => _error = 'Сначала укажите email');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(builder: (c, setLocal) {
        void confirm() {
          final p = pw1.text;
          setLocal(() {
            err1 = p.length < 12 ? 'Минимум 12 символов' : null;
            err2 = p.length >= 12 && p != pw2.text
                ? 'Пароли не совпадают'
                : (pw2.text.isEmpty ? 'Введите пароль ещё раз' : null);
          });
          if (p.length < 12 || p != pw2.text) return;
          result = p;
          Navigator.pop(c);
        }

        // рой I3/I4/I5: ошибка привязана к полю (errorText), политика
        // видна в label до провала, менеджер паролей и «next» доступны
        InputDecoration field(String label, String? err, bool show,
                void Function() toggle) =>
            InputDecoration(
              labelText: label,
              errorText: err,
              suffixIcon: IconButton(
                  tooltip: show ? 'Скрыть' : 'Показать',
                  icon: Icon(show ? Icons.visibility_off : Icons.visibility),
                  onPressed: toggle),
            );
        return AlertDialog(
          key: const Key('login-vault-dialog'),
          // рой C1: с клавиатурой на маленьких экранах контент без
          // прокрутки переполнялся — скроллируемый диалог
          scrollable: true,
          title: const Text('Новый пароль'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Пароль шифрует заметки на этом устройстве. '
                'Восстановить его невозможно.'),
            const SizedBox(height: 12),
            TextField(
              key: const Key('login-vault-pw1'),
              controller: pw1,
              obscureText: !show1,
              autofocus: true,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.next,
              autofillHints: const [AutofillHints.newPassword],
              decoration: field('Новый пароль (мин. 12 символов)', err1, show1,
                  () => setLocal(() => show1 = !show1)),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('login-vault-pw2'),
              controller: pw2,
              obscureText: !show2,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.done,
              decoration: field('Подтверждение', err2, show2,
                  () => setLocal(() => show2 = !show2)),
              onSubmitted: (_) => confirm(),
            ),
          ]),
          actions: [
            TextButton(
                key: const Key('login-vault-cancel'),
                onPressed: () => Navigator.pop(c),
                child: const Text('Отмена')),
            FilledButton(
                key: const Key('login-vault-confirm'),
                onPressed: confirm,
                child: const Text('Создать')),
          ],
        );
      }),
    );
    pw1.dispose();
    pw2.dispose();
    if (result == null || !mounted) return;
    await _createLocalVault(result!);
  }

  /// v1.8.3: MK = Argon2id(email, пароль) — тот же вывод, что на
  /// «Разблокировке»; пишем ключ в secure storage, режим и email в meta и
  /// ведём сразу в оболочку (пароль уже известен и подтверждён).
  Future<void> _createLocalVault(String password) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final email = _email.text.trim().toLowerCase();
      final dao = ref.read(daoProvider);
      final derive = widget.deriveMk ?? CryptoIsolate.mkFromPassword;
      final mk = await derive(email, password);
      // рой I2: derive ≈ 10 с (Argon2) — длинная пауза, после неё ref трогать
      // можно только убедившись, что экран жив (паттерн зафиксирован в D6)
      if (!mounted) return;
      await dao.metaSet('email', email);
      await dao.metaSet('device_name', ref.read(settingsProvider).deviceName);
      await dao.metaSet('local_only', '1');
      await ref.read(mkSessionProvider).setMk(mk);
      // рой M2: свежий MK обязан обновить биометрическую копию — иначе
      // biometric_unlock вернёт ключ прежней учётки
      if (await dao.metaGet('biometric_unlock') == '1') {
        await ref.read(mkSessionProvider).storeBiometricMk(mk);
      }
      ref.invalidate(localOnlyProvider);
      ref.read(emailProvider.notifier).state = email;
      AppLog.i('auth', 'локальное хранилище создано (пароль подтверждён)');
      ref.read(lockedProvider.notifier).state = false;
      Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const ShellScreen()), (_) => false);
    } catch (e) {
      AppLog.e('auth', 'создание локального хранилища не удалось: $e');
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    // рой C1: Enter в поле пароля обязан идти через диалог подтверждения —
    // иначе возрождается исходный баг (хранилище под неподтверждённым
    // паролем на пустой базе)
    if (_localOnly && !_hasLocalData) {
      if (_email.text.trim().isEmpty) {
        setState(() => _error = 'Сначала укажите email');
        return;
      }
      return _createVaultDialog();
    }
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
      final cursor = await dao.metaGet('cursor');
      final hasLocal = cursor != null || (await dao.anyLocalRows());
      // рой C2: локальное хранилище, созданное без сервера, не имеет
      // server_url — «смена сервера» отсюда это переезд ЛОКАЛЬНОГО vault,
      // а не вход под чужой базой: стирать его нельзя (обещание выхода из
      // режима — «заметки загрузятся на сервер»). Привязка = server_url
      // или курсор; ни того, ни другого нет → wipe-диалог не показываем.
      final wasBound = oldUrl != null || cursor != null;
      if (hasLocal && (oldEmail != newEmail || (wasBound && oldUrl != newUrl))) {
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
                  key: const Key('login-email'),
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
                // v1.8.3: локальный режим «с нуля» — пароль ещё не создан:
                // вместо «Войти» (который уводил на «Разблокировку» с
                // несуществующим паролем) — «Создать пароль» с подтверждением.
                if (_localOnly && !_hasLocalData)
                  FilledButton(
                    key: const Key('login-create-vault'),
                    // рой I2: не глушимся без email — проверка по тапу
                    // («Сначала укажите email»), кнопка живая всегда
                    onPressed: _busy ? null : _createVaultDialog,
                    child: _busy
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Создать пароль'),
                  )
                else
                  FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Войти'),
                  ),
                // D6: «Забыли пароль?» -> wizard (.pnkit + words/codes).
                // рой M10: в режиме создания хранилища восстанавливать нечего
                if (!(_localOnly && !_hasLocalData))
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
