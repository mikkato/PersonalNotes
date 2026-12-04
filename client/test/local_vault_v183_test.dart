// v1.8.3: локальное хранилище «с нуля» — при активном чекбоксе
// «Хранить локально» и пустом хранилище вместо «Войти» показывается
// «Создать пароль»; диалог Новый пароль/Подтверждение создаёт хранилище
// (MK = email+пароль) и ведёт сразу в оболочку, минуя «Разблокировку».
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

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

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 3));

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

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

  Future<void> seed(Dao dao, String id, String text) => dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: core.sealNote(id, _mk, text, metaOf(text)),
      openMeta: const {},
      version: 1,
      syncedVersion: 1,
      updatedAt: '2026-01-01T00:00:00.000Z',
      dirty: false,
      text: text,
      meta: metaOf(text));

  // «Argon2» под тестом — мгновенно и предсказуемо (инъекция deriveMk)
  Future<Uint8List> fakeDerive(String email, String pw) async =>
      Uint8List.fromList(List.generate(32, (i) => (i + pw.length) % 251));

  Future<void> pumpLogin(WidgetTester tester) => tester.pumpWidget(
      UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
              home: LoginScreen(deriveMk: fakeDerive))));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> checkLocal(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('login-local-only')));
    await settle(tester);
  }

  testWidgets('локальный режим + пустое хранилище: «Войти» → «Создать пароль»',
      (tester) async {
    await pumpLogin(tester);
    await settle(tester);
    // без чекбокса — обычный вход
    expect(find.widgetWithText(FilledButton, 'Войти'), findsOneWidget);
    expect(find.byKey(const Key('login-create-vault')), findsNothing);

    await checkLocal(tester);
    expect(find.byKey(const Key('login-create-vault')), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Войти'), findsNothing);
  });

  testWidgets('хранилище уже есть (строки в БД): остаётся «Войти»',
      (tester) async {
    await seed(dao, '01NOTE000000000000000000N1', 'существует');
    await pumpLogin(tester);
    await settle(tester);
    await checkLocal(tester);
    expect(find.byKey(const Key('login-create-vault')), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Войти'), findsOneWidget);
  });

  testWidgets('диалог: несовпадение и короткий пароль — inline-ошибки, '
      'хранилище не создаётся',      (tester) async {
    await pumpLogin(tester);
    await settle(tester);
    await tester.enterText(find.byKey(const Key('login-email')), 'x@y.z');
    await checkLocal(tester);
    await tester.tap(find.byKey(const Key('login-create-vault')));
    await tester.pump();
    expect(find.byKey(const Key('login-vault-dialog')), findsOneWidget);

    // короткий
    await tester.enterText(
        find.byKey(const Key('login-vault-pw1')), 'короткий');
    await tester.enterText(
        find.byKey(const Key('login-vault-pw2')), 'короткий');
    await tester.tap(find.byKey(const Key('login-vault-confirm')));
    await tester.pump();
    expect(find.text('Минимум 12 символов'), findsOneWidget);
    expect(session.mk, isNull);

    // несовпадение
    await tester.enterText(
        find.byKey(const Key('login-vault-pw1')), 'парольДлинаДостаточна');
    await tester.enterText(
        find.byKey(const Key('login-vault-pw2')), 'другойДлинаДостаточна');
    await tester.tap(find.byKey(const Key('login-vault-confirm')));
    await tester.pump();
    expect(find.text('Пароли не совпадают'), findsOneWidget);
    expect(session.mk, isNull);
    expect(await dao.metaGet('local_only'), isNull);
  });

  testWidgets('подтверждение: MK выведен и сохранён, meta записаны, '
      'переход сразу в оболочку', (tester) async {
    await pumpLogin(tester);
    await settle(tester);

    // email обязателен — MK = f(email, пароль)
    await tester.enterText(find.byKey(const Key('login-email')), 'x@y.z');
    await checkLocal(tester);
    await tester.tap(find.byKey(const Key('login-create-vault')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const Key('login-vault-pw1')), 'длинныйЛокальныйПароль99');
    await tester.enterText(
        find.byKey(const Key('login-vault-pw2')), 'длинныйЛокальныйПароль99');
    await tester.tap(find.byKey(const Key('login-vault-confirm')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(session.mk, isNotNull); // ключ в сессии (и в secure storage)
    expect(await dao.metaGet('email'), 'x@y.z');
    expect(await dao.metaGet('local_only'), '1');
    expect(find.byType(ShellScreen), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
  });

  testWidgets('без email создание запрещено (ошибка у кнопки, диалог не нужен)',
      (tester) async {
    await pumpLogin(tester);
    await settle(tester);
    await checkLocal(tester);
    await tester.tap(find.byKey(const Key('login-create-vault')));
    await tester.pump();
    // рой I2: неактивная кнопка без объяснения — теперь проверка по тапу
    expect(find.byKey(const Key('login-vault-dialog')), findsNothing);
    expect(find.text('Сначала укажите email'), findsOneWidget);
    expect(session.mk, isNull);
  });

  testWidgets('рой C1: Enter в поле пароля в режиме создания ведёт в диалог, '
      'а не на «Разблокировку»', (tester) async {
    await pumpLogin(tester);
    await settle(tester);
    await tester.enterText(find.byKey(const Key('login-email')), 'x@y.z');
    await checkLocal(tester);
    // фокус в поле пароля login-формы + Enter → _submit обязан перенаправить
    await tester.tap(find.byKey(const Key('login-email'))); // снять фокус email
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Пароль'), 'чтоугодно');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const Key('login-vault-dialog')), findsOneWidget);
  });

  testWidgets('рой C2: локальный vault без server_url/cursor — вход на '
      'сервер НЕ показывает wipe-диалог «Смена аккаунта»', (tester) async {
    // состояние после «Создать пароль» + выхода из режима: строки есть,
    // email есть, server_url и cursor — нет
    await seed(dao, '01NOTE000000000000000000N1', 'локальная');
    await dao.metaSet('email', 'x@y.z');
    await pumpLogin(tester);
    await settle(tester);
    await tester.enterText(
        find.widgetWithText(TextField, 'Сервер (https://…)'), 'https://srv.test');
    await tester.enterText(find.byKey(const Key('login-email')), 'x@y.z');
    await tester.enterText(find.widgetWithText(TextField, 'Пароль'), 'пароль');
    await tester.tap(find.widgetWithText(FilledButton, 'Войти'));
    await settle(tester);
    expect(find.byKey(const Key('login-switch-account')), findsNothing);
  });

  testWidgets('отмена в диалоге ничего не создаёт', (tester) async {
    await pumpLogin(tester);
    await settle(tester);
    await tester.enterText(find.byKey(const Key('login-email')), 'x@y.z');
    await checkLocal(tester);
    await tester.tap(find.byKey(const Key('login-create-vault')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('login-vault-cancel')));
    await settle(tester);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(session.mk, isNull);
    expect(await dao.metaGet('local_only'), isNull);
  });
}
