import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:workmanager/workmanager.dart';

import 'db/database.dart';
import 'state/providers.dart';
import 'sync/orchestrator.dart';
import 'ui/screens/login_screen.dart';
import 'ui/screens/unlock_screen.dart';
import 'ui/shell.dart';

/// WorkManager background entrypoint (design §4e): periodic 15-min sync.
@pragma('vm:entry-point')
void wmCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    try {
      await syncNowBackground();
    } catch (_) {
      // swallow: WorkManager retries per backoff
    }
    return true;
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
  WidgetsFlutterBinding.ensureInitialized();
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
      theme: ThemeData(colorSchemeSeed: const Color(0xFF6750A4)),
      darkTheme: _darkOrAmoled(ref.watch(settingsProvider).theme == 'amoled'),
      home: const RootGate(key: Key('root-gate')),
    );
  }

  static ThemeData _darkOrAmoled(bool amoled) {
    final base = ThemeData(
      brightness: Brightness.dark,
      colorSchemeSeed: const Color(0xFF6750A4),
    );
    if (!amoled) return base;
    final scheme = base.colorScheme;
    return base.copyWith(
      colorScheme: scheme.copyWith(
        surface: const Color(0xFF000000),
        surfaceContainerHighest: const Color(0xFF0A0A0A),
      ),
    );
  }
}

/// login if no email configured, unlock if MK missing, shell otherwise.
class RootGate extends ConsumerStatefulWidget {
  const RootGate({super.key});

  @override
  ConsumerState<RootGate> createState() => _RootGateState();
}

class _RootGateState extends ConsumerState<RootGate> {
  late final Future<String> _boot;

  @override
  void initState() {
    super.initState();
    _boot = _bootGate();
  }

  Future<String> _bootGate() async {
    final dao = ref.read(daoProvider);
    final email = await dao.metaGet('email');
    if (email == null) return 'login';
    ref.read(emailProvider.notifier).state = email;
    final session = ref.read(mkSessionProvider);
    final restored = await session.restore();
    if (restored) {
      // BLOCKER-1: boot refresh — if a refresh token is in secure storage but
      // no (live) access, rotate via POST /api/auth/refresh before first sync.
      try {
        final url = await dao.metaGet('server_url');
        if (url != null) {
          final t = await session.ensureAccessToken(url, httpPostJson,
              current: ref.read(accessTokenProvider));
          if (t != null) ref.read(accessTokenProvider.notifier).state = t;
        }
      } catch (_) {
        // offline boot: orchestrator rotates on demand
      }
    }
    return restored ? 'shell' : 'unlock';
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
