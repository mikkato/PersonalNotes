// v1.8.2: переключение локального режима из настроек — включение тумблером,
// выход с подтверждением и возвратом на стартовый экран настройки (LoginScreen),
// баннер «локальный режим» на 5 секунд при запуске оболочкой.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/ui/screens/login_screen.dart';
import 'package:personalnotes/ui/screens/settings_screen.dart';
import 'package:personalnotes/ui/shell.dart';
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

class _SilentTransport implements core.Transport {
  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200, {'changes': const [], 'nextCursor': 0});
    }
    return core.Resp(200, {});
  }
}

void main() {
  _ensureSqliteLib();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late SyncOrchestrator orch;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
    orch = SyncOrchestrator(
      db: db,
      session: session,
      serverUrl: () async => 'http://test.local',
      email: () async => 'x@y.z',
      accessToken: () async => null,
      onTokenExpired: () async {},
      transportFactory: (_) => _SilentTransport(),
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      orchestratorProvider.overrideWithValue(orch),
    ]);
  });
  tearDown(() async {
    container.dispose();
    orch.dispose();
    await db.close();
  });

  Future<void> pumpTree(WidgetTester tester, Widget w) =>
      tester.pumpWidget(UncontrolledProviderScope(
          container: container, child: MaterialApp(home: w)));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> scrollTile(WidgetTester tester, Key key) async {
    await tester.scrollUntilVisible(find.byKey(key), 200,
        scrollable: find.byType(Scrollable).first);
  }

  testWidgets('настройки: серверный режим — есть тумблер «Хранить локально»; '
      'включение пишет local_only=1 и показывает вход выхода', (tester) async {
    await pumpTree(tester, const SettingsScreen());
    await settle(tester);

    await scrollTile(tester, const Key('settings-enable-local-mode'));
    expect(find.byKey(const Key('settings-enable-local-mode')), findsOneWidget);
    expect(find.byKey(const Key('settings-exit-local-mode')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-enable-local-mode')));
    await settle(tester);
    expect(await dao.metaGet('local_only'), '1');
    // рой: включение подтверждается видимой реакцией
    expect(find.byKey(const Key('local-mode-enabled-snackbar')), findsOneWidget);

    // тумблер гаснет, вместо него — вход для выхода из режима
    await scrollTile(tester, const Key('settings-exit-local-mode'));
    expect(find.byKey(const Key('settings-exit-local-mode')), findsOneWidget);
    expect(find.byKey(const Key('settings-enable-local-mode')), findsNothing);
  });

  testWidgets('настройки: тумблер не виден, пока режим уже локальный',
      (tester) async {
    await dao.metaSet('local_only', '1');
    await pumpTree(tester, const SettingsScreen());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const Key('settings-enable-local-mode')), findsNothing);
  });

  testWidgets('выход из локального режима: подтверждение, meta снят, '
      'возврат на стартовый экран настройки', (tester) async {
    await dao.metaSet('local_only', '1');
    await dao.metaSet('email', 'x@y.z');
    await dao.metaSet('server_url', 'http://test.local');
    await pumpTree(tester, const SettingsScreen());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 200));

    await scrollTile(tester, const Key('settings-exit-local-mode'));
    await tester.tap(find.byKey(const Key('settings-exit-local-mode')));
    await tester.pump();
    expect(find.byKey(const Key('settings-exit-local-dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-exit-local-confirm')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(await dao.metaGet('local_only'), isNull);
    // стартовое настроечное окно: поля сервера/email и кнопка входа
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Войти'), findsOneWidget);
    // MK и токен не переживают выход
    expect(session.mk, isNull);
    expect(container.read(accessTokenProvider), isNull);
  });

  testWidgets('выход: отмена в диалоге ничего не меняет и не уводит с экрана',
      (tester) async {
    await dao.metaSet('local_only', '1');
    await pumpTree(tester, const SettingsScreen());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 200));

    await scrollTile(tester, const Key('settings-exit-local-mode'));
    await tester.tap(find.byKey(const Key('settings-exit-local-mode')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('settings-exit-local-cancel')));
    await settle(tester);

    expect(await dao.metaGet('local_only'), '1');
    expect(find.byType(LoginScreen), findsNothing);
  });

  testWidgets('оболочка: локальный режим — баннер при запуске, исчезает через 5 с',
      (tester) async {
    await dao.metaSet('local_only', '1');
    await pumpTree(tester, const ShellScreen());
    await settle(tester);
    expect(find.byKey(const Key('local-mode-banner')), findsOneWidget);

    await tester.pump(const Duration(seconds: 6));
    // hideCurrentMaterialBanner проигрывает reverse-анимацию (~250 мс)
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byKey(const Key('local-mode-banner')), findsNothing);
  });

  testWidgets('оболочка: серверный режим — баннера нет', (tester) async {
    await pumpTree(tester, const ShellScreen());
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('local-mode-banner')), findsNothing);
  });
}
