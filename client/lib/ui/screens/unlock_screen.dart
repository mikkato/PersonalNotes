import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';

import '../../crypto/biometric_unlock.dart';
import '../../crypto/kit.dart';
import '../../crypto/rekey.dart';
import '../../crypto/session.dart';
import '../../state/providers.dart';
import '../../util/applog.dart';
import '../shell.dart';
import '../user_error.dart';
import 'kit_screen.dart';

/// Unlock: password → mkFromPassword(account, password) in isolate (compute),
/// spinner «Это займёт ~10 секунд» (design D3/§6).
class UnlockScreen extends ConsumerStatefulWidget {
  const UnlockScreen({super.key, this.autoChallenge = true, this.overlay = false});

  /// v1.3: показывать системный челлендж сразу при открытии гейта.
  final bool autoChallenge;

  /// Оверлей поверх основного окна (размытый фон от LockBarrierRoute):
  /// без AppBar, прозрачный Scaffold, после успеха — pop, а не reset стека.
  final bool overlay;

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

  @override
  void initState() {
    super.initState();
    _shake = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 300))
      ..value = 1; // иначе FadeTransition стартует с opacity 0 — форма невидима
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
    final account = ref.read(accountProvider) ?? 'default';
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final mk = await CryptoIsolate.mkFromPassword(account, _pw.text);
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
                  'Мастер-пароль не подошёл — заметки этим ключом не открываются');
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
      await _finishUnlock();
    } catch (e) {
      AppLog.i('unlock', 'пароль не подошёл');
      _shake.forward(from: 0);
      if (mounted) setState(() => _error = 'Не удалось разблокировать — проверьте мастер-пароль');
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
        // скатывался к паролю навсегда.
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
      await _finishUnlock(biometric: true);
    } catch (e) {
      AppLog.i('unlock', 'палец/PIN не прошёл — нужен пароль');
      _shake.forward(from: 0);
      if (mounted) setState(() => _error = userError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Shared post-unlock flow: notes refresh → locked=false → Shell → bg sync
  /// (+ local Recovery Kit offer on the password path only — the biometric
  /// path never re-derives from the password, so kit nagging stays on pw).
  Future<void> _finishUnlock({bool biometric = false}) async {
    AppLog.i('unlock',
        biometric ? 'хранилище открыто (биометрия)' : 'хранилище открыто (мастер-пароль)');
    if (!mounted) return;
    await ref.read(notesProvider.notifier).refresh();
    if (!mounted) return;
    // v1.9.6: окно разблокировки 3 мин — переключение между приложениями
    // (копирование/вставка) не требует повторной разблокировки.
    ref.read(unlockGraceUntilProvider.notifier).state =
        DateTime.now().add(kUnlockGrace);
    ref.read(lockedProvider.notifier).state = false;
    if (widget.overlay) {
      // оверлей поверх размытого окна: снимаем барьер — Shell под ним тот же
      Navigator.of(context).pop();
    } else {
      Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const ShellScreen()), (_) => false);
    }
    // kick a background sync after unlock
    ref.read(orchestratorProvider).syncNow();
    // Server-less trigger: no local kit yet (meta flag) → Recovery Kit
    // wizard on the password path only.
    if (!biometric) unawaited(_maybeShowKitScreen());
  }

  Future<void> _maybeShowKitScreen() async {
    try {
      final dao = ref.read(daoProvider);
      // локальный режим — никуда не пишем, kit-навязывание не нужно
      if (await dao.metaGet('local_only') == '1') return;
      // триггер = нет локального .pnkit (флаг ставится при подтверждении)
      if (await dao.metaGet('pn.kit_created') == '1') return;
      final mk = ref.read(mkSessionProvider).mk;
      if (mk == null) return;
      final account = ref.read(accountProvider) ?? 'default';
      // D6: capture MK now — this screen is removed from the tree right
      // after unlock; touching `ref` from KitScreen callbacks later throws
      // "Cannot use ref after the widget was disposed".
      Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => KitScreen(
                account: account,
                generate: (a) => generateClientKit(a, mk),
                exportFile: (bytes) async {
                  await exportKitFile(bytes);
                },
                onConfirmed: (kit) async {
                  // флаг «kit создан» — локальная истина, больше не nagging
                  try {
                    await dao.metaSet('pn.kit_created', '1');
                  } catch (_) {}
                },
              )));
    } catch (e) {
      // meta unreachable — silent (no nagging on errors)
      AppLog.i('unlock', 'kit-offer пропущен: $e');
    }
  }

  /// S11 (ревизия): честный экран забытого пароля. Сервера нет — MK выводим
  /// только из account+пароля, поэтому без Recovery Kit (.pnkit + ≥4 кода
  /// или 12 слов) заметки не восстановить НИКАК. Обещать «сброс» было бы
  /// ложью: предложить можно только восстановление из комплекта.
  Future<void> _forgotPassword(BuildContext context) async {
    final useKit = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        key: const Key('forgot-dialog'),
        title: const Text('Мастер-пароль не восстанавливается'),
        content: const Text(
            'Заметки шифрует только ваш мастер-пароль. Сервера нет — '
            'поддержать и сбросить пароль некому. Единственный путь — '
            'Recovery Kit: файл .pnkit и ≥4 кода (или 12 слов), сохранённые '
            'при настройке. Без комплекта заметки не восстановить.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Закрыть')),
          FilledButton(
              key: const Key('forgot-use-kit'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Восстановить из .pnkit…')),
        ],
      ),
    );
    if (useKit != true || !mounted) return;
    // файл комплекта
    final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom, allowedExtensions: const ['pnkit']);
    final path = picked?.files.single.path;
    if (path == null || !mounted) return;
    // ≥4 кода (формат 14-14-14-14, построчно)
    if (!mounted) return;
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        key: const Key('kit-restore-dialog'),
        title: const Text('Коды из комплекта'),
        content: TextField(
          key: const Key('kit-restore-codes'),
          controller: ctl,
          minLines: 4,
          maxLines: 8,
          decoration: const InputDecoration(
              labelText: 'Не менее 4 кодов, по одному в строке'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена')),
          FilledButton(
              key: const Key('kit-restore-submit'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Восстановить')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final codes = ctl.text
        .split(RegExp(r'[\n,;]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await File(path).readAsBytes();
      final account = ref.read(accountProvider) ?? 'default';
      final mk = await restoreMkFromFile(bytes, account, codes: codes);
      final session = ref.read(mkSessionProvider);
      await session.setMk(mk);
      // восстановленный MK — новый источник истины: перезаряжаем биом.копию
      if (await ref.read(daoProvider).metaGet('biometric_unlock') == '1') {
        await session.storeBiometricMk(mk);
      }
      AppLog.i('unlock', 'MK восстановлен из .pnkit (коды приняты)');
      await _finishUnlock();
    } catch (e) {
      AppLog.i('unlock', 'восстановление из .pnkit не удалось');
      _shake.forward(from: 0);
      // D6/E1: restoreMkFromFile уже отдаёт единственный текст без деталей
      if (mounted) {
        setState(() =>
            _error = e is StateError ? e.message : userError(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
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
        backgroundColor: widget.overlay
            ? Colors.transparent
            : Theme.of(context).scaffoldBackgroundColor,
        resizeToAvoidBottomInset: true,
        appBar:
            widget.overlay ? null : AppBar(title: const Text('Разблокировка')),
        body: widget.overlay
            // «жесткий блюр» основного окна: весь контент под маршрутом
            // (opaque:false) размывается BackdropFilter + затемняется —
            // заметки не читаются, пока не введён мастер-пароль.
            ? ClipRect(
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                  child: ColoredBox(
                    color: Theme.of(context)
                        .colorScheme
                        .surface
                        .withValues(alpha: 0.68),
                    child: _form(canBio),
                  ),
                ),
              )
            : _form(canBio),
      ),
    );
  }

  Widget _form(bool canBio) => SafeArea(
        // UI/UX Pro Max рой I2: скролл переживает клавиатуру
        child: LayoutBuilder(
            builder: (context, vp) => SingleChildScrollView(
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
                          labelText: 'Мастер-пароль',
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
                      // S11 (ревизия): забытый пароль — единственный путь,
                      // Recovery Kit (.pnkit + коды/слова). Честно: без него
                      // заметки не восстановить, сервера нет.
                      TextButton(
                        key: const Key('unlock-forgot-password'),
                        onPressed: _busy ? null : () => _forgotPassword(context),
                        child: const Text('Забыли мастер-пароль?'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
                ))),
      );
}
