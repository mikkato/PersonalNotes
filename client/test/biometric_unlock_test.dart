/// Biometric / device-PIN unlock (v1) — fakes the local_auth platform channel
/// ('plugins.flutter.io/local_auth') + in-memory secure storage (MkSession
/// memStore, as in fixes_test), covers:
///   flag+bytes => button visible & unlock without password;
///   auth denied => «Не вышло, используйте пароль», password fallback intact;
///   flag but stale bytes => flag cleared silently, stay on password;
///   disable in Settings => wipes mk_unlock + flag; enable prompts auth first;
///   device unsupported => no button, Settings says «Устройство не поддерживает».
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/crypto/biometric_unlock.dart';
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/settings_screen.dart';
import 'package:personalnotes/ui/screens/unlock_screen.dart';
import 'package:personalnotes/ui/shell.dart';
import 'package:collection/collection.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open(local.absolute.path));
  }
}

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 1));
String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

const _authChannel = MethodChannel('plugins.flutter.io/local_auth');

/// Scriptable channel answers + call log.
class FakeAuth {
  bool deviceSupported = true;
  bool authOk = true;
  final List<MethodCall> calls = [];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_authChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'isDeviceSupported':
          return deviceSupported;
        case 'authenticate':
          return authOk;
        case 'getAvailableBiometrics':
          return <String>['fingerprint'];
        default:
          return null;
      }
    });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_authChannel, null);
  }

  MethodCall? get authCall =>
      calls.where((c) => c.method == 'authenticate').firstOrNull;
}

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late Map<String, String> mem;
  late MkSession session;
  late ProviderContainer container;
  late FakeAuth auth;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    mem = {};
    session = MkSession(memStore: mem);
    auth = FakeAuth()..install();
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    container.read(emailProvider.notifier).state = 'x@y.z';
  });
  tearDown(() async {
    auth.dispose();
    container.dispose();
    await db.close();
  });

  Future<void> pumpUnlock(WidgetTester tester) async {
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const MaterialApp(home: UnlockScreen())));
    await tester.pumpAndSettle();
  }

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SettingsScreen())));
    await tester.pumpAndSettle();
  }

  // v1.2: Settings стал длиннее (тест соединения, импорт, переезд, зачистка)
  // — биометрический tile теперь загибается за нижний край ListView (ленивая
  // прокрутка): ensureVisible падает «No element», нужен scrollUntilVisible.
  Future<void> _revealBio(WidgetTester tester) => tester.scrollUntilVisible(
      find.byKey(const Key('biometric-unlock-tile')), 200,
      scrollable: find.byType(Scrollable).first);

  // ---------- unlock screen ----------

  testWidgets('flag + bytes => biometric button visible', (tester) async {
    await dao.metaSet('biometric_unlock', '1');
    mem['mk_unlock'] = _hex(_mk);
    await pumpUnlock(tester);
    expect(find.byKey(const Key('unlock-biometric')), findsOneWidget);
    expect(find.text('Разблокировать по пальцу или PIN'), findsOneWidget);
    // password fallback remains
    expect(find.byKey(const Key('unlock-password')), findsOneWidget);
  });

  testWidgets('biometric unlock: no password, no server call, goes to Shell',
      (tester) async {
    await dao.metaSet('biometric_unlock', '1');
    mem['mk_unlock'] = _hex(_mk);
    await pumpUnlock(tester);
    await tester.tap(find.byKey(const Key('unlock-biometric')));
    await tester.pumpAndSettle();
    expect(session.mk, _mk, reason: 'MK restored from mk_unlock');
    expect(container.read(lockedProvider), false);
    expect(find.byType(ShellScreen), findsOneWidget);
    // challenge asked for the right reason and allowed device credential
    final args = auth.authCall!.arguments as Map;
    expect(args['localizedReason'], 'Личные заметки');
    expect(args['biometricOnly'], false);
    expect(args['stickyAuth'], true);
    // password was NEVER typed and no /api/auth/login was attempted (offline
    // path: nothing in accessTokenProvider, notes render from local DB only)
    expect(container.read(accessTokenProvider), isNull);
  });

  testWidgets('auth denied => «Не вышло, используйте пароль», stay locked',
      (tester) async {
    await dao.metaSet('biometric_unlock', '1');
    mem['mk_unlock'] = _hex(_mk);
    auth.authOk = false;
    await pumpUnlock(tester);
    await tester.tap(find.byKey(const Key('unlock-biometric')));
    await tester.pumpAndSettle();
    expect(find.text('Не вышло, используйте пароль'), findsOneWidget);
    expect(session.mk, isNull);
    expect(container.read(lockedProvider), true);
    expect(find.byType(UnlockScreen), findsOneWidget);
    // password fallback still there
    expect(find.byKey(const Key('unlock-password')), findsOneWidget);
  });

  testWidgets('flag set but bytes missing => flag cleared silently, no error',
      (tester) async {
    await dao.metaSet('biometric_unlock', '1');
    // mem has NO 'mk_unlock' (keystore wiped / stale)
    await pumpUnlock(tester);
    expect(find.byKey(const Key('unlock-biometric')), findsOneWidget);
    await tester.tap(find.byKey(const Key('unlock-biometric')));
    await tester.pumpAndSettle();
    expect(container.read(daoProvider).metaGet('biometric_unlock'),
        completion(isNull),
        reason: 'stale opt-in silently dropped');
    expect(find.text('Не вышло, используйте пароль'), findsNothing);
    expect(find.byKey(const Key('unlock-biometric')), findsNothing,
        reason: 'button gone after opt-in cleared');
    expect(session.mk, isNull);
    expect(container.read(lockedProvider), true);
  });

  testWidgets('device unsupported => no button despite flag+bytes',
      (tester) async {
    auth.deviceSupported = false;
    await dao.metaSet('biometric_unlock', '1');
    mem['mk_unlock'] = _hex(_mk);
    await pumpUnlock(tester);
    expect(find.byKey(const Key('unlock-biometric')), findsNothing);
    expect(find.byKey(const Key('unlock-password')), findsOneWidget);
  });

  // ---------- settings tile ----------

  testWidgets('enable: prompts auth, saves mk_unlock + flag', (tester) async {
    session.mkOverrideForTest(_mk); // Settings is behind the gate: session live
    await pumpSettings(tester);
    await _revealBio(tester);
    await tester.tap(find.byKey(const Key('biometric-unlock-tile')));
    await tester.pumpAndSettle();
    expect(auth.authCall, isNotNull, reason: 'enable requires a challenge');
    expect(mem['mk_unlock'], _hex(_mk));
    expect(await dao.metaGet('biometric_unlock'), '1');
  });

  testWidgets('disable: prompts auth, wipes bytes + flag', (tester) async {
    session.mkOverrideForTest(_mk);
    await dao.metaSet('biometric_unlock', '1');
    mem['mk_unlock'] = _hex(_mk);
    await pumpSettings(tester);
    await _revealBio(tester);
    await tester.tap(find.byKey(const Key('biometric-unlock-tile')));
    await tester.pumpAndSettle();
    expect(auth.authCall, isNotNull, reason: 'disable also prompts');
    expect(mem.containsKey('mk_unlock'), isFalse);
    expect(await dao.metaGet('biometric_unlock'), isNull);
  });

  testWidgets('enable refused when auth denied — nothing stored',
      (tester) async {
    session.mkOverrideForTest(_mk);
    auth.authOk = false;
    await pumpSettings(tester);
    await _revealBio(tester);
    await tester.tap(find.byKey(const Key('biometric-unlock-tile')));
    await tester.pumpAndSettle();
    expect(mem.containsKey('mk_unlock'), isFalse);
    expect(await dao.metaGet('biometric_unlock'), isNull);
    expect(find.text('Не вышло, используйте пароль'), findsOneWidget);
  });

  testWidgets('no biometric support => tile says «Устройство не поддерживает»',
      (tester) async {
    auth.deviceSupported = false;
    await pumpSettings(tester);
    await _revealBio(tester);
    expect(find.text('Устройство не поддерживает'), findsOneWidget);
    // rendered as a plain ListTile, never a switch (SwitchListTile is not a
    // ListTile subclass; the font-size switch has another title)
    expect(find.widgetWithText(ListTile, 'Разблокировка по пальцу или PIN'),
        findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, 'Разблокировка по пальцу или PIN'),
        findsNothing);
  });
}
