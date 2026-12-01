import 'dart:isolate';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:workmanager/workmanager.dart';

import 'crypto/biometric_unlock.dart';
import 'db/database.dart';
import 'state/providers.dart';
import 'sync/orchestrator.dart';
import 'theme/app_theme.dart';
import 'util/applog.dart';
import 'ui/screens/login_screen.dart';
import 'ui/screens/unlock_screen.dart';
import 'ui/shell.dart';

/// WorkManager background entrypoint (design §4e): periodic 15-min sync.
/// GAP-4: report failure to WorkManager on network/server errors so Android
/// applies its exponential backoff instead of re-firing on the next window.
/// 'idle'/'no-session' (nothing to do or success) => true.
bool wmTaskShouldRetry(String phase) => phase == 'error' || phase == 'offline';

@pragma('vm:entry-point')
void wmCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    try {
      final phase = await syncNowBackgroundStatus();
      return !wmTaskShouldRetry(phase);
    } catch (_) {
      // unexpected crash in the sync plumbing => let WorkManager back off
      return false;
    }
  });
}

Future<void> initWorkManager() async {
  try {
    await Workmanager().initialize(wmCallbackDispatcher);
    await Workmanager().registerPeriodicTask(
        'pn-sync', 'pn-sync-periodic',
        frequency: const Duration(minutes: 15));
  } catch (_) {
    // non-Android platforms / plugin unavailable in tests — flag off (SSE=false,
    // WorkManager is a stub outside Android by design)
  }
}

void main() {
  // v1.7.2: любая ошибка приложения (виджеты/билд, unawaited futures,
  // isolate) идёт в AppLog — экран «Журнал» показывает её без пересборки.
  // Порядок: binding сначала, потом перехватчики (иначе onError не переживёт
  // инициализацию), runApp внутри защищённой зоны.
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    AppLog.e('error',
        'FlutterError: ${details.exception} [${details.library}]',
        details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.e('error', 'Uncaught: $error', stack);
    return false; // стандартная реакция (лог в консоль) сохраняется
  };
  Isolate.current.addErrorListener(RawReceivePort((pair) {
    final err = pair as List;
    AppLog.e('error', 'Isolate error: ${err.first}',
        err.length > 1 ? err.last as StackTrace : null);
  }).sendPort);
  AppLog.i('app', 'приложение запущено');
  initWorkManager();
  runApp(appScope(AppDatabase.open()));
}

class PersonalNotesApp extends ConsumerWidget {
  const PersonalNotesApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = switch (ref.watch(settingsProvider).theme) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      'amoled' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    return MaterialApp(
      title: 'PersonalNotes',
      locale: const Locale('ru'),
      supportedLocales: const [Locale('ru'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      themeMode: themeMode,
      // v1.4: ползунок «Размер шрифта» из настроек реально управляет текстом
      // всего приложения (75–150%, шаг 25%)
      builder: (context, child) {
        final mq = MediaQuery.maybeOf(context);
        return MediaQuery(
          data: (mq ?? const MediaQueryData()).copyWith(
              textScaler:
                  TextScaler.linear(ref.watch(settingsProvider).fontScale)),
          child: child ?? const SizedBox.shrink(),
        );
      },
      restorationScopeId: 'pn',
      // M3 ThemeSeed 0xFF2F6FED — token table in lib/theme/app_theme.dart
      // (docs/UI_ANDROID_BEST_PRACTICES.md §1.4, FROZEN).
      theme: AppTheme.light(),
      darkTheme: ref.watch(settingsProvider).theme == 'amoled'
          ? AppTheme.amoled()
          : AppTheme.dark(),
      home: const RootGate(key: Key('root-gate')),
    );
  }
}

/// login if no email configured, unlock if MK missing, shell otherwise.
class RootGate extends ConsumerStatefulWidget {
  const RootGate({super.key});

  @override
  ConsumerState<RootGate> createState() => _RootGateState();
}

class _RootGateState extends ConsumerState<RootGate>
    with WidgetsBindingObserver {
  late final Future<String> _boot;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _boot = _bootGate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// (F) Capability can change while the process is alive (user enrolls or
  /// removes biometrics/PIN in system settings): re-probe on resume. The
  /// probe itself is one cheap platform call.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ref.read(biometricUnlockProvider).invalidateCapabilityCache();
      ref.invalidate(deviceSupportsBiometricsProvider);
    }
  }

  Future<String> _bootGate() async {
    final dao = ref.read(daoProvider);
    final email = await dao.metaGet('email');
    if (email == null) return 'login';
    ref.read(emailProvider.notifier).state = email;
    // v1.4.1: apiClientProvider (История/Revert) живёт на serverUrlProvider —
    // без этого bootstrap он навсегда видел заглушку notes.example.com и
    // страница Истории кричала «сервер недоступен».
    final storedUrl = await dao.metaGet('server_url');
    if (storedUrl is String && storedUrl.isNotEmpty) {
      ref.read(serverUrlProvider.notifier).state = storedUrl;
    }
    final session = ref.read(mkSessionProvider);
    final restored = await session.restore();
    if (restored) {
      // BLOCKER-1: boot refresh — if a refresh token is in secure storage but
      // no (live) access, rotate via POST /api/auth/refresh before first sync.
      // v1.8.0: локальный режим — сеть не трогаем (токенов там всё равно нет).
      try {
        if (await dao.metaGet('local_only') != '1') {
          final url = await dao.metaGet('server_url');
          if (url != null) {
            final t = await session.ensureAccessToken(url, httpPostJson,
                current: ref.read(accessTokenProvider));
            if (t != null) ref.read(accessTokenProvider.notifier).state = t;
          }
        }
      } catch (_) {
        // offline boot: orchestrator rotates on demand
      }
    }
    // v1.2 «автоблокировка»: приложение заблокировано ВСЕГДА, кроме
    // разблокированной сессии — при каждом старте показываем UnlockScreen
    // (пароль или палец/PIN). restore() выше по-прежнему поднимает MK для
    // фоновых путей; UnlockScreen при наличии mk_unlock сразу предлагает
    // биометрию как основной путь.
    return 'unlock';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(lockedProvider, (_, locked) {
      if (locked && mounted) {
        Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const UnlockScreen()),
            (_) => false);
      }
    });
    return FutureBuilder<String>(
      future: _boot,
      builder: (context, snap) {
        if (!snap.hasData) {
          return const Scaffold(
              body: Center(child: CircularProgressIndicator()));
        }
        return switch (snap.data!) {
          'login' => const LoginScreen(),
          'unlock' => const UnlockScreen(),
          _ => const ShellScreen(),
        };
      },
    );
  }
}

/// ProviderScope with the DB override (tests inject NativeDatabase.memory()).
ProviderScope appScope(AppDatabase db, {List<Override> extra = const []}) =>
    ProviderScope(
      overrides: [databaseProvider.overrideWithValue(db), ...extra],
      child: const PersonalNotesApp(),
    );
