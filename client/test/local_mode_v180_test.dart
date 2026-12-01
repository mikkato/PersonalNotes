// v1.8.0: «Хранить локально» — выбор при стартовой настройке, гейт sync,
// пункт «Локальное хранилище» в настройках, выбор папки сохранения экспорта.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/storage/local_storage.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/ui/screens/export_screen.dart';
import 'package:personalnotes/ui/screens/local_storage_screen.dart';
import 'package:personalnotes/ui/screens/login_screen.dart';
import 'package:personalnotes/ui/screens/settings_screen.dart';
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

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 7));

/// LocalStorage с подменённым MethodChannel-движущим кодом недоступен
/// напрямую (const), поэтому тесты бьют по поведению через meta/гейты,
/// а канал — TestDefaultBinaryMessenger.
class _FakePathProvider extends PathProviderPlatform {
  @override
  Future<String?> getTemporaryPath() async =>
      Directory.systemTemp.createTempSync('pnexport').path;
}

void main() {
  _ensureSqliteLib();
  PathProviderPlatform.instance = _FakePathProvider();
  late AppDatabase db;
  late Dao dao;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
  });
  tearDown(() async => db.close());

  test('оркестратор: local_only=1 — syncNow не трогает сеть, фаза local',
      () async {
    await dao.metaSet('local_only', '1');
    var transportCalls = 0;
    final o = SyncOrchestrator(
      db: db,
      session: MkSession(memStore: {}),
      serverUrl: () async => 'https://x.test',
      email: () async => 'a@b.c',
      accessToken: () async => 't',
      onTokenExpired: () async {},
      transportFactory: (_) {
        transportCalls++;
        throw StateError('network must not be touched in local mode');
      },
      localOnly: () async => await dao.metaGet('local_only') == '1',
      checkConnectivity: () async => [],
      connectivityChanges: () => const Stream.empty(),
    );
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'local');
    expect(transportCalls, 0); // ни одного транспорта — заметки не уходят
  });

  test('оркестратор: без local_only гейт не срабатывает', () async {
    final o = SyncOrchestrator(
      db: db,
      session: MkSession(memStore: {}),
      serverUrl: () async => 'https://x.test',
      email: () async => 'a@b.c',
      accessToken: () async => null, // нет токена и ротации -> no-op клиент
      onTokenExpired: () async {},
      localOnly: () async => await dao.metaGet('local_only') == '1',
      checkConnectivity: () async => [],
      connectivityChanges: () => const Stream.empty(),
    );
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, isNot('local'));
  });

  testWidgets('логин: чекбокс «Хранить локально» есть и переключается',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(ProviderScope(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: const MaterialApp(home: LoginScreen())));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('login-local-only')), findsOneWidget);
    expect(find.text('Хранить локально'), findsOneWidget);
    final box = tester.widget<CheckboxListTile>(
        find.byKey(const Key('login-local-only')));
    expect(box.value, isFalse);
    await tester.tap(find.byKey(const Key('login-local-only')));
    await tester.pump();
    expect(
        tester
            .widget<CheckboxListTile>(
                find.byKey(const Key('login-local-only')))
            .value,
        isTrue);
  });

  testWidgets('страница «Локальное хранилище» рендерится без папки',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          mkSessionProvider.overrideWithValue(MkSession(memStore: {})),
        ],
        child: const MaterialApp(home: LocalStorageScreen())));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('local-storage-list')), findsOneWidget);
    expect(find.byKey(const Key('local-folder-none')), findsOneWidget);
    expect(find.textContaining('Хранить локально'), findsWidgets);
  });

  testWidgets('экспорт: диалог «Куда сохранить» с выбором папки',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    // одна читаемая заметка, чтобы _run дошёл до диалога
    final id = '01EXPORTV18TEST0000000000A';
    final meta = {
      'title': 'т',
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': false,
      'deleted': false,
      'trashedAt': null,
    };
    await dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk, 'текст', meta),
        openMeta: {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'текст',
        meta: meta);
    final session = MkSession(memStore: {})..mkOverrideForTest(_mk);
    await tester.pumpWidget(ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          mkSessionProvider.overrideWithValue(session),
        ],
        child: const MaterialApp(home: ExportScreen())));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export-json')));
    // LinearProgressIndicator анимируется всё время _busy — pumpAndSettle
    // здесь никогда не завершится; прокручиваем кадрами до диалога
    for (var i = 0; i < 30 && !find.byKey(const Key('export-save-where')).evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byKey(const Key('export-save-where')), findsOneWidget);
    // папка не выбрана — предлагается выбрать
    expect(find.byKey(const Key('export-save-pick')), findsOneWidget);
    expect(find.text('Выбрать папку…'), findsOneWidget);
    expect(find.text('Отправить…'), findsOneWidget);
    // отмена диалога наружу (тап по barrier) не роняет экран
    await tester.tapAt(const Offset(5, 5));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byKey(const Key('export-save-where')), findsNothing);
  });

  testWidgets('настройки: тил «Локальное хранилище» только при local_only=1',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    Future<void> pump() async {
      await tester.pumpWidget(ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            mkSessionProvider.overrideWithValue(MkSession(memStore: {})),
          ],
          child: const MaterialApp(home: SettingsScreen())));
      await tester.pumpAndSettle();
    }

    // без флага — тила нет
    await pump();
    expect(find.byKey(const Key('settings-local-storage')), findsNothing);

    // с флагом — есть, ведёт на страницу хранилища
    await dao.metaSet('local_only', '1');
    await tester.pumpWidget(ProviderScope(
        // новый контейнер = свежий резолв localOnlyProvider
        key: UniqueKey(),
        overrides: [
          databaseProvider.overrideWithValue(db),
          mkSessionProvider.overrideWithValue(MkSession(memStore: {})),
        ],
        child: const MaterialApp(home: SettingsScreen())));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
        find.byKey(const Key('settings-local-storage')), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.byKey(const Key('settings-local-storage')), findsOneWidget);
  });

  test('LocalStorage.writeExport: ошибка канала превращается в Exception',
      () async {
    // канал не зарегистрирован под тестом — MissingPluginException из
    // invokeMapMethod обязан всплыть как ошибка записи (вызывающий слой
    // показывает её в _error), а не повесить экспорт
    final ls = LocalStorage();
    expect(() => ls.writeExport('content://tree', 'a.json', bytes: [1, 2]),
        throwsA(anything));
  });
}
