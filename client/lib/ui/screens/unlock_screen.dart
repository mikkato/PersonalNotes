import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../crypto/biometric_unlock.dart';
import '../../crypto/kit.dart';
import '../../crypto/rekey.dart';
import '../../crypto/session.dart';
import '../../state/api_provider.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import '../recover_flow.dart';
import '../shell.dart';
import '../user_error.dart';
import 'kit_screen.dart';

/// Unlock: password → mkFromPassword in isolate (compute), spinner
/// «Это займёт ~10 секунд» (design D3/§6).
class UnlockScreen extends ConsumerStatefulWidget {
  const UnlockScreen({super.key, this.autoChallenge = true});

  /// v1.3: показывать системный челлендж сразу при открытии гейта.
  final bool autoChallenge;

  @override
  ConsumerState<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends ConsumerState<UnlockScreen>
    with SingleTickerProviderStateMixin {
  final _pw = TextEditingController();
  bool _busy = false;
  bool _showPw = false;
  String? _error;
  late final AnimationController _shake;
  // UX-3: «Забыли пароль?» needs the stored server url (same source as
  // _maybeShowKitScreen reads).
  String? _serverUrl;

  @override
  void initState() {
    super.initState();
    _shake = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 300))
      ..value = 1; // иначе FadeTransition стартует с opacity 0 — форма невидима
    ref.read(daoProvider).metaGet('server_url').then((v) {
      if (mounted && v is String && v.isNotEmpty) _serverUrl = v;
    });
    // v1.3: включённая биометрия = при старте СРАЗУ просим палец/PIN (без
    // тапа по кнопке). Отказ/ошибка — остаёмся на форме с паролем (он и так
    // под кнопкой). Только Android: на тест-хостах плагина нет, а авточеллендж
    // ломал бы widget-тесты (тот же паттерн, что connectivity-гейт).
    // v1.7.1: после cold start (снятие задачи свайпом → повторный запуск)
    // BiometricPrompt на части прошивок мгновенно отваливается, если вызвать
    // его до полного foreground: ждём первый кадр + короткий паузу, и при
    // ошибке НЕ отмены делаем один ретрай.
    if (Platform.isAndroid && widget.autoChallenge) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await Future.delayed(const Duration(milliseconds: 400));
        if (!mounted || _busy) return;
        if (await ref.read(daoProvider).metaGet('biometric_unlock') != '1') {
          return;
        }
        if (!mounted) return;
        if (!await ref.read(biometricUnlockProvider).deviceSupported()) return;
        if (!mounted) return;
        await _autoChallenge();
      });
    }
  }

  @override
  void dispose() {
    _pw.dispose();
    _shake.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    final email = ref.read(emailProvider);
    if (email == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final mk = await CryptoIsolate.mkFromPassword(email, _pw.text);
      // v1.7.9 (данные-безопасность, C1): хранимый pn.mk открывает заметки,
      // а кандидат — нет: это опечатка в пароле. Не записываем — иначе
      // единственный рабочий ключ перезаписывается мусором и весь список
      // становится «не читается» (реальный инцидент владельца). Если же
      // хранимый ключ тоже ничего не открывает (сломанное состояние),
      // писать нечего не хуже: пускаем — путь к «Расшифровать» жив.
      final session = ref.read(mkSessionProvider);
      final svc = ref.read(rekeyServiceProvider);
      final pairs = await svc.noteEnvelopes();
      if (pairs.isNotEmpty) {
        final candMk = Uint8List.fromList(mk);
        final opened = await svc.opener(pairs, candMk);
        if (opened == 0) {
          final hadMem = session.mk != null;
          final storedOk = hadMem || await session.restore();
          final stored = session.mk;
          var storedOpened = 0;
          if (storedOk && stored != null) {
            storedOpened = await svc.opener(pairs, stored);
          }
          if (!hadMem) session.lockInMemory();
          if (storedOpened > 0) {
            AppLog.i('unlock',
                'кандидат MK не открыл ни один конверт, хранимый открывает $storedOpened — разблокировка отвергнута, ключ не тронут');
            _shake.forward(from: 0);
            if (mounted) {
              setState(() => _error =
                  'Пароль не подошёл — заметки этим ключом не открываются');
            }
            return;
          }
        }
      }
      await ref.read(mkSessionProvider).setMk(mk);
      // Opted in? Re-arm the biometric copy of the MK after every *successful
      // password* unlock (spec: mk_unlock only ever comes from a real
      // password-unlocked session).
      if (await ref.read(daoProvider).metaGet('biometric_unlock') == '1') {
        await ref.read(mkSessionProvider).storeBiometricMk(mk);
      }
      // BLOCKER-1: re-issue access/refresh on every unlock (server checks pw;
      // the same MK derivation proves it). Refresh lives in secure storage.
      // v1.8.0: в локальном режиме сервер не трогаем вообще — иначе креды
      // ушли бы на произвольный сохранённый URL, а режим обещает ноль трафика.
      if (await ref.read(daoProvider).metaGet('local_only') != '1') {
        try {
          final stored = await ref.read(daoProvider).metaGet('server_url');
          final url = stored is String ? stored : ref.read(serverUrlProvider);
          await mountAuth(ref, url, email, _pw.text,
              ref.read(settingsProvider).deviceName);
        } catch (_) {
          // offline unlock still works; orchestrator rotates refresh on demand
        }
      }
      await _finishUnlock(email);
    } catch (e) {
      AppLog.i('unlock', 'пароль не подошёл');
      _shake.forward(from: 0);
      if (mounted) setState(() => _error = 'Не удалось разблокировать');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// v1.7.1: авто-челлендж на старте/блокировке. При транзиентной ошибке
  /// прошивки (не отказе пользователя) — один ретрай: после cold start
  /// BiometricPrompt на части ROM отваливается при гонке с Activity resume.
  Future<void> _autoChallenge() async {
    try {
      await _unlockBiometric(retryOnCancel: false);
    } on BiometricAuthFailed catch (e) {
      if (e.reason == 'error' && mounted) {
        AppLog.i('unlock', 'авто-челлендж сорвался — один ретрай');
        await Future.delayed(const Duration(milliseconds: 600));
        if (mounted && _busy) return; // параллельный ручной тап
        if (!mounted) return;
        await _unlockBiometric(retryOnCancel: false);
      }
    }
  }

  /// Biometric / device-PIN path (opt-in, v1): system challenge → mk_unlock
  /// from secure storage → exactly the same post-unlock flow as password.
  /// The password field below always remains the fallback.
  Future<void> _unlockBiometric({bool retryOnCancel = true}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(biometricUnlockProvider).ensureAuthenticated();
      final session = ref.read(mkSessionProvider);
      var mk = await session.readBiometricMk();
      if (mk == null && retryOnCancel) {
        // v1.7.1: байты biometric-копии пропали (keystore инвалидирован —
        // новая биометрия/сброс). НЕ сносим opt-in молча: просим челлендж
        // ещё раз и перезаряжаем копию (ниже), чтобы пользователь не
        /// скатывался к паролю навсегда.
        AppLog.i('unlock', 'mk_unlock пуст — перезаряд после челленджа');
        if (await session.restore()) {
          final fresh = session.mk;
          if (fresh != null) {
            await session.storeBiometricMk(fresh);
            mk = fresh;
          }
        }
      }
      if (mk == null) {
        await ref.read(daoProvider).metaDelete('biometric_unlock');
        ref.invalidate(canBiometricUnlockProvider);
        if (!mounted) return;
        setState(() => _busy = false);
        return;
      }
      await session.setMk(mk);
      AppLog.i('unlock', 'разблокировка пальцем/PIN — успех');
      final email = ref.read(emailProvider);
      if (email == null) return;
      await _finishUnlock(email, biometric: true);
    } catch (e) {
      AppLog.i('unlock', 'палец/PIN не прошёл — нужен пароль');
      _shake.forward(from: 0);
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Shared post-unlock flow: notes refresh → locked=false → Shell → bg sync
  /// (+ first-unlock kit offer on the password path only — the biometric
  /// path never re-derives from the password, so kit nagging stays on pw).
  Future<void> _finishUnlock(String email, {bool biometric = false}) async {
    AppLog.i('unlock',
        biometric ? 'сессия открыта (биометрия)' : 'сессия открыта (пароль)');
    if (!mounted) return;
    await ref.read(notesProvider.notifier).refresh();
    if (!mounted) return;
    ref.read(lockedProvider.notifier).state = false;
    Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const ShellScreen()), (_) => false);
    // kick a background sync after unlock
    ref.read(orchestratorProvider).syncNow();
    // D6 deterministic trigger: first unlock + server says kit missing →
    // Recovery Kit wizard (only on an explicit created:false response;
    // network errors must NOT nag).
    if (!biometric) unawaited(_maybeShowKitScreen(email));
  }

  Future<void> _maybeShowKitScreen(String email) async {
    try {
      final dao = ref.read(daoProvider);
      // v1.8.0: локальный режим — kit-статус у сервера не спрашиваем
      if (await dao.metaGet('local_only') == '1') return;
      final stored = await dao.metaGet('server_url');
      final url = stored is String && stored.isNotEmpty
          ? stored
          : ref.read(serverUrlProvider);
      final status = await kitStatus(ref, url, email);
      if (status.created || !mounted) return;
      // D6: capture MK + session NOW — this screen is removed from the tree
      // right after unlock; touching `ref` from KitScreen callbacks later
      // throws "Cannot use ref after the widget was disposed".
      final mk = ref.read(mkSessionProvider).mk;
      if (mk == null) return;
      final api = ref.read(apiClientProvider);
      Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => KitScreen(
                email: email,
                generate: (e) => generateClientKit(e, mk),
                exportFile: (bytes) async {
                  await exportKitFile(bytes);
                },
                onConfirmed: (kit) async {
                  // D3: server truth for the badge + recovery is kit_fp —
                  // publish it now (PUT /api/auth/kit also stamps created_at).
                  try {
                    await api.kitRotate(kit.kitFpHex);
                  } catch (_) {
                    // offline: kit stays local; next unlock re-offers upload
                    // via Settings (out of v1 scope) — codes were shown once.
                  }
                },
              )));
    } catch (_) {
      // kit-status unreachable — silent (no nagging on transport errors)
    }
  }

  @override
  Widget build(BuildContext context) {
    // spec 4: button visible only when the opt-in flag is set AND the device
    // can authenticate; unknown yet (loading) => no button, no flicker later.
    final canBio =
        ref.watch(canBiometricUnlockProvider).valueOrNull == true;
    // brief §2.5: back on the unlock gate exits the app (nothing to go back to)
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) SystemNavigator.pop();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Разблокировка')),
        // UI/UX Pro Max рой I2: скролл переживает клавиатуру
        body: SafeArea(
          child: LayoutBuilder(builder: (context, vp) => SingleChildScrollView(
                reverse: true,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: vp.maxHeight),
                  child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: FadeTransition(
                  opacity: _shake.view,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Password field + button below remain the fallback.
                      if (canBio && !_busy) ...[
                        FilledButton.icon(
                          key: const Key('unlock-biometric'),
                          onPressed: _unlockBiometric,
                          icon: const Icon(Icons.fingerprint),
                          label: const Text('Разблокировать по пальцу или PIN'),
                        ),
                        const SizedBox(height: 16),
                      ],
                      TextField(
                        key: const Key('unlock-password'),
                        controller: _pw,
                        obscureText: !_showPw,
                        // I1: toggle показа пароля (Argon2 ~10с на попытку —
                        // опечатка вслепую стоит дорого)
                        decoration: InputDecoration(
                          labelText: 'Пароль',
                          suffixIcon: IconButton(
                            tooltip: _showPw ? 'Скрыть' : 'Показать',
                            icon: Icon(_showPw
                                ? Icons.visibility_off
                                : Icons.visibility),
                            onPressed: () =>
                                setState(() => _showPw = !_showPw),
                          ),
                        ),
                        enabled: !_busy,
                        textInputAction: TextInputAction.done,
                        autofillHints: const [AutofillHints.password],
                        onSubmitted: (_) => _unlock(),
                      ),
                      // M6: стабильная раскладка — кнопка остаётся на месте,
                      // спиннер внутри (не прыгающие block'и)
                      if (_busy)
                        const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: Text('Это займёт ~10 секунд…',
                              key: Key('unlock-spinner-label')),
                        ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_error!,
                              style: TextStyle(
                                  color: Theme.of(context).colorScheme.error)),
                        ),
                      const SizedBox(height: 16),
                      FilledButton(
                        key: const Key('unlock-submit'),
                        onPressed: _busy ? null : _unlock,
                        child: _busy
                            ? const SizedBox(
                                height: 18,
                                width: 18,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Text('Разблокировать'),
                      ),
                      if (!_busy) ...[
                        // UX-3: no dead-end — recovery entry from the unlock
                        // gate too (same wizard as login_screen).
                        TextButton(
                          key: const Key('unlock-forgot-password'),
                          onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => recoverFlow(ref,
                                      serverUrl: () => _serverUrl ??
                                          ref.read(serverUrlProvider),
                                      email: ref.read(emailProvider),
                                      onDone: () =>
                                          Navigator.of(context).pop()))),
                          child: const Text('Забыли пароль?'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
                ))),
        ),
      ),
    );
  }
}
