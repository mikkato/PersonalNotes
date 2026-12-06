import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/session.dart';
import '../../state/providers.dart';
import '../../sync/orchestrator.dart' show kDiskFileDefault;
import '../shell.dart';
import '../user_error.dart';
import 'unlock_screen.dart';
import '../../util/applog.dart';

/// First-run setup (server-less revision): master password + account
/// ('pn_account', default 'default') + Yandex Disk OAuth token (paste).
/// No server, no register button — the vault is ONE E2EE container on the
/// user's own Disk. MK = Argon2id(account, password); the same account+
/// password on any device opens the same container.
///
/// The old v1.8.3 local-vault wizard (_createVaultDialog/_createLocalVault)
/// is now the BASE flow: password with confirmation, then straight into the
/// shell — except the vault additionally remembers the disk token, so the
/// first sync can go out.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key, this.deriveMk});

  /// Вывод MK из account+пароля (Argon2id). Инъецируется в тестах.
  final Future<Uint8List> Function(String account, String password)? deriveMk;

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _account = TextEditingController(text: 'default');
  final _token = TextEditingController();
  bool _busy = false;
  String? _error;
  bool _showToken = false;

  /// S8 (ревизия): «Хранить локально» прямо на первом запуске — без этого
  /// тумблера юзер без токена Диска не мог создать хранилище ВООБЩЕ (токен
  /// был обязателен в валидации, а настройка режима живёт в Настройках,
  /// куда без аккаунта не попасть).
  bool _localOnly = false;

  // есть ли уже локальные данные, но account потерян (например legacy-база
  // из серверной версии): тогда создаваемое хранилище перезапишет ключ —
  // предлагаем сначала разблокировку
  bool _hasLocalData = false;

  @override
  void initState() {
    super.initState();
    _account.addListener(() => setState(() {}));
    _token.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final dao = ref.read(daoProvider);
      final has = (await dao.metaGet('pn.counter')) != null ||
          (await dao.anyLocalRows());
      if (mounted) setState(() => _hasLocalData = has);
    });
  }

  @override
  void dispose() {
    _account.dispose();
    _token.dispose();
    super.dispose();
  }

  String get _accountName =>
      _account.text.trim().isEmpty ? 'default' : _account.text.trim();

  /// Валидация формы: account всегда валиден (default). OAuth-токен обязан
  /// быть — кроме режима «Хранить локально» (заметки не покидают устройство).
  String? _validate() {
    if (!_localOnly && _token.text.trim().isEmpty) {
      return 'Вставьте OAuth-токен Яндекс.Диска';
    }
    return null;
  }

  /// v1.8.3 (теперь базовый режим): диалог «Новый пароль» + «Подтверждение».
  /// Валидация inline (политика ≥12); подтверждения без повтора быть не
  /// может, иначе опечатка молча создаёт хранилище под ключом, который никто
  /// не вспомнит (данные = приоритет №1).
  Future<void> _createVaultDialog() async {
    final pw1 = TextEditingController();
    final pw2 = TextEditingController();
    String? err1, err2;
    var show1 = false, show2 = false;
    String? result;
    // рой I2: кнопку не глушим без объяснений — проверка по тапу
    final verr = _validate();
    if (verr != null) {
      if (mounted) setState(() => _error = verr);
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
                : (pw2.text.isEmpty ? 'Введите мастер-пароль ещё раз' : null);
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
          title: const Text('Новый мастер-пароль'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Мастер-пароль шифрует заметки в контейнере на '
                'Яндекс.Диске. Восстановить его невозможно.'),
            const SizedBox(height: 12),
            TextField(
              key: const Key('login-vault-pw1'),
              controller: pw1,
              obscureText: !show1,
              autofocus: true,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.next,
              autofillHints: const [AutofillHints.newPassword],
              decoration: field('Мастер-пароль (мин. 12 символов)', err1, show1,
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
    await _createVault(result!);
  }

  /// MK = Argon2id(account, пароль) — тот же вывод, что на «Разблокировке»;
  /// пишем ключ в secure storage, account/путь/режим в meta, OAuth-токен в
  /// secure storage и ведём сразу в оболочку (пароль уже подтверждён).
  Future<void> _createVault(String password) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final account = _accountName;
      final dao = ref.read(daoProvider);
      final derive = widget.deriveMk ?? CryptoIsolate.mkFromPassword;
      final mk = await derive(account, password);
      // рой I2: derive ≈ 10 с (Argon2) — длинная пауза, после неё ref трогать
      // можно только убедившись, что экран жив (паттерн зафиксирован в D6)
      if (!mounted) return;
      await dao.metaSet('pn_account', account);
      await dao.metaSet('device_name', ref.read(settingsProvider).deviceName);
      if (_localOnly) {
        // S8: локальный режим — синк полностью выключен, токен не обязателен
        await dao.metaSet('local_only', '1');
        await dao.metaSet('disk_file', kDiskFileDefault);
      } else {
        await dao.metaDelete('local_only');
        await dao.metaSet('disk_file', kDiskFileDefault);
        await ref.read(mkSessionProvider).saveDiskToken(_token.text.trim());
      }
      await ref.read(mkSessionProvider).setMk(mk);
      // рой M2: свежий MK обязан обновить биометрическую копию — иначе
      // biometric_unlock вернёт ключ прежнего хранилища
      if (await dao.metaGet('biometric_unlock') == '1') {
        await ref.read(mkSessionProvider).storeBiometricMk(mk);
      }
      ref.invalidate(localOnlyProvider);
      ref.read(accountProvider.notifier).state = account;
      AppLog.i('auth',
          'хранилище создано (пароль подтверждён, диск-токен сохранён)');
      ref.read(lockedProvider.notifier).state = false;
      Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const ShellScreen()), (_) => false);
    } catch (e) {
      AppLog.e('auth', 'создание хранилища не удалось: $e');
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Есть локальные данные без account (legacy-переезд): MK не выводим —
  /// идём на «Разблокировку» и задаём account там.
  Future<void> _toUnlock() async {
    final verr = _validate();
    if (verr != null) {
      setState(() => _error = verr);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final dao = ref.read(daoProvider);
      await dao.metaSet('pn_account', _accountName);
      await dao.metaSet('disk_file', kDiskFileDefault);
      if (_localOnly) {
        await dao.metaSet('local_only', '1');
      } else {
        await ref.read(mkSessionProvider).saveDiskToken(_token.text.trim());
      }
      ref.read(accountProvider.notifier).state = _accountName;
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => const UnlockScreen()));
    } catch (e) {
      AppLog.e('ui', 'setup continue failed: $e');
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
                  key: const Key('login-account'),
                  controller: _account,
                  decoration: const InputDecoration(
                      labelText: 'Имя хранилища (аккаунт)',
                      helperText: 'участвует в шифровании — укажите одно и '
                          'то же имя на всех устройствах'),
                  textInputAction: TextInputAction.next,
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('login-token'),
                  controller: _token,
                  obscureText: !_showToken,
                  keyboardType: TextInputType.text,
                  textInputAction: TextInputAction.done,
                  maxLines: 1,
                  decoration: InputDecoration(
                    labelText: 'OAuth-токен Яндекс.Диска',
                    helperText: 'вставляется с Яндекс-ID → «Приложения» → '
                        '«Создать приложение-пароль/токен» с правом на Диск',
                    suffixIcon: IconButton(
                      tooltip: _showToken ? 'Скрыть' : 'Показать',
                      icon: Icon(_showToken
                          ? Icons.visibility_off
                          : Icons.visibility),
                      onPressed: () => setState(() => _showToken = !_showToken),
                    ),
                  ),
                  onSubmitted: (_) =>
                      _hasLocalData ? _toUnlock() : _createVaultDialog(),
                ),
                // S8: локальный режим — выбор прямо при первой настройке
                CheckboxListTile(
                  key: const Key('login-local-only'),
                  value: _localOnly,
                  onChanged: (v) => setState(() => _localOnly = v ?? false),
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('Хранить локально',
                      style: TextStyle(fontSize: 14)),
                  subtitle: const Text(
                      'без Яндекс.Диска: заметки не покидают устройство; '
                      'синк включится позже в Настройках',
                      style: TextStyle(fontSize: 12)),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_error!,
                        style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                const SizedBox(height: 16),
                if (_hasLocalData)
                  // локальные данные есть, account потерян — не пересоздаём
                  // хранилище поверх живого ключа, а ведём на разблокировку
                  FilledButton(
                    key: const Key('login-unlock'),
                    onPressed: _busy ? null : _toUnlock,
                    child: _busy
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Продолжить (разблокировка)'),
                  )
                else
                  FilledButton(
                    key: const Key('login-create-vault'),
                    onPressed: _busy ? null : _createVaultDialog,
                    child: _busy
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Создать мастер-пароль'),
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
