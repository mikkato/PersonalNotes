/// v1.2 «настройки поля» — фичи 1–7:
/// (1) AppBar со шестерёнкой в узком layout → SettingsScreen;
/// (2) автоблокировка: lockInMemory + lifecycle paused → locked, постоянный
///     unlock-гейт на старте;
/// (3) pingServer: 401 = доступен (нужен вход);
/// (4) CountingTransport байты + formatBytes граничные;
/// (5) migrateServer: login 200 → dirty+cursor 0+meta; login 401 → без изменений;
/// (6) importRecords: export→wipe→import round-trip;
/// (7) wipeAllLocal: items/ghosts/fts пустые.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:ui' as ui;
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
import 'package:personalnotes/export/archive.dart';
import 'package:personalnotes/main.dart';
import 'package:personalnotes/state/migration.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/sync/counting_transport.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/sync/ping.dart';
import 'package:personalnotes/ui/screens/settings_screen.dart';
import 'package:personalnotes/ui/shell.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => ffi.DynamicLibrary.open(local.absolute.path));
  }
}

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 1));

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

Future<void> seedNote(Dao dao, String id, String text,
    {bool dirty = false}) async {
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: core.sealNote(id, _mk, text, metaOf(text)),
      openMeta: const {},
      version: 1,
      syncedVersion: 1,
      updatedAt: '2026-01-01T00:00:00.000Z',
      dirty: dirty,
      text: text,
      meta: metaOf(text));
}

/// Fake HttpClient (implements only what pingServer uses).
class _FakeHttpClient implements HttpClient {
  final int status;
  final bool hang;
  _FakeHttpClient({this.status = 401, this.hang = false});
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (hang) return Completer<HttpClientRequest>().future;
    return _FakeRequest(status);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Future.value(_FakeResponse(status));
}

class _FakeRequest implements HttpClientRequest {
  final int status;
  _FakeRequest(this.status);
  @override
  Future<HttpClientResponse> close() async => _FakeResponse(status);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('fake: ${invocation.memberName}');
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  final int status;
  _FakeResponse(this.status);
  @override
  int get statusCode => status;
  @override
  int get contentLength => 0;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    return const Stream<List<int>>.empty()
        .listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Future<({int ms, int status})> _ping401(String url, {String? token}) async =>
    (ms: 42, status: 401);

/// inner transport записывает запросы; отвечает dict (для байт-счётчика).
class _RecordingTransport implements core.Transport {
  int calls = 0;
  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    calls++;
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200, {'changes': const [], 'nextCursor': 0});
    }
    return core.Resp(200, {
      'id': jsonBody?['id'] ?? 'x',
      'version': 7,
      'openMeta': jsonBody?['openMeta'] ?? {},
      'updatedAt': '2026-03-01T00:00:00.000Z',
    });
  }
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session,
    core.Transport Function(String) tf) {
  return SyncOrchestrator(
    db: db,
    session: session,
    serverUrl: () async => 'http://test.local',
    email: () async => 'x@y.z',
    accessToken: () async => 'ACCESS-1',
    onTokenExpired: () async {},
    transportFactory: tf,
    checkConnectivity: () async => const [ConnectivityResult.wifi],
    connectivityChanges: () => const Stream.empty(),
  );
}

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late Map<String, String> mem;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    mem = {};
    session = MkSession(memStore: mem);
    CountingTransport.resetTotals();
  });
  tearDown(() async => db.close());

  // ---------- ФИЧА 2b: lifecycle paused → лок ----------

  testWidgets('lifecycle paused: lockedProvider=true, session.mk=null, '
      'pn.mk survives in storage', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    session.mkOverrideForTest(_mk);
    await session.setMk(_mk);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      lockedProvider.overrideWith((ref) => false),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: Scaffold(body: ShellScreen()))));
    await tester.pump(const Duration(milliseconds: 100));
    expect(container.read(lockedProvider), isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    // v1.4 контракт: на паузе MK уходит из памяти, но витрину закрывает
    // решение на resumed (телефон могли блокировать и разблокировать —
    // тогда пустим без челленджа).
    expect(container.read(lockedProvider), isFalse,
        reason: 'pause must NOT decide the gate anymore (v1.4)');
    expect(session.mk, isNull, reason: 'MK must leave memory');
    expect(mem['pn.mkHex'], isNotNull,
        reason: 'pn.mk stays for background WorkManager sync');
    // валидная машина состояний binding'а: paused → detached → resumed
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // нет native-канала «pn/device» (MissingPluginException ⇒ deviceUnlocked
    // = false) → возврат в свёрнутое приложение требует гейт
    expect(container.read(lockedProvider), isTrue,
        reason: 'resume without device-unlock must open the gate');
  });

  // ---------- ФИЧА 2c: постоянный unlock-гейт на старте ----------

  testWidgets('boot with email + stored MK lands on UnlockScreen (not shell)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('email', 'x@y.z');
    await dao.metaSet('server_url', 'http://localhost');
    await session.setMk(_mk); // pn.mkHex теперь в mem-хранилище
    await tester.pumpWidget(appScope(db,
        extra: [mkSessionProvider.overrideWithValue(session)]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(Key('unlock-password')), findsOneWidget,
        reason: 'restore() must NOT skip the unlock gate anymore');
    expect(find.byType(ShellScreen), findsNothing);
  });

  // ---------- ФИЧА 3: pingServer ----------

  test('pingServer: 401 counts as reachable (auth needed), ms measured',
      () async {
    final r = await pingServer('https://cloud-api.yandex.net',
        client: _FakeHttpClient(status: 401));
    expect(r.status, 401);
    expect(r.ms, greaterThanOrEqualTo(0));
  });

  testWidgets('connection-test tile shows «требуется вход» on 401',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://test.local');
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
            home: Scaffold(
                body: SingleChildScrollView(
                    child: ConnectionTestTile(
                        ping: _ping401)))))); 
    await tester.tap(find.byKey(Key('connection-test-run')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Сервер доступен, 42 мс'), findsWidgets);
    expect(find.textContaining('нет живой сессии'), findsWidgets);
  });

  // ---------- ФИЧА 4: CountingTransport + formatBytes ----------

  test('formatBytes boundaries: Б / КБ / МБ with RU comma', () {
    expect(formatBytes(0), '0 Б');
    expect(formatBytes(1023), '1023 Б');
    expect(formatBytes(1024), '1,0 КБ');
    expect(formatBytes(1536), '1,5 КБ');
    expect(formatBytes(1044480), '1020,0 КБ'); // 1020 KiB < 1 MiB
    expect(formatBytes(1048576), '1,0 МБ');
    expect(formatBytes(2411520), '2,3 МБ');
  });

  test('CountingTransport counts canonical JSON bytes, per-cycle + session',
      () async {
    final inner = _RecordingTransport();
    final t = CountingTransport(inner);
    await t.request('GET', '/api/sync/changes?cursor=0');
    expect(t.up, utf8.encode(jsonEncode({})).length);
    expect(t.down,
        utf8.encode(jsonEncode({'changes': [], 'nextCursor': 0})).length);
    await t.request('PUT', '/api/items/01', jsonBody: {'id': '01', 'v': 1});
    expect(t.up,
        utf8.encode(jsonEncode({})).length + utf8.encode(jsonEncode({'id': '01', 'v': 1})).length);
    expect(CountingTransport.totalUp, t.up);
    expect(CountingTransport.totalDown, t.down);
    final t2 = CountingTransport(inner);
    await t2.request('GET', '/api/sync/changes');
    expect(t2.up, lessThan(CountingTransport.totalUp),
        reason: 'instance = last cycle only; static = session accumulator');
  });

  testWidgets('syncNow through CountingTransport: SyncStatus carries bytes',
      (tester) async {
    await session.setMk(_mk);
    await seedNote(dao, '01AA00000000000000000001', 'лететь', dirty: true);
    final o = makeOrch(db, session, (u) => CountingTransport(_RecordingTransport()));
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'idle');
    expect(o.status.bytesUp, greaterThan(0));
    expect(o.status.bytesDown, greaterThan(0));
    expect(CountingTransport.totalUp, greaterThanOrEqualTo(o.status.bytesUp));
  });

  // ---------- ФИЧА 5: migrateServer ----------

  test('migrateServer success: server_url set, items dirty, cursor 0',
      () async {
    await seedNote(dao, '01AA00000000000000000001', 'чистая');
    await dao.metaSet('server_url', 'https://old.example');
    await dao.metaSet('cursor', '12345');
    String? access;
    await migrateServer(
        newUrl: 'https://new.example',
        email: 'x@y.z',
        password: 'pw',
        deviceName: 'd',
        dao: dao,
        session: session,
        onAccess: (a) => access = a,
        login: (u, e, p, d) async {
          expect(u, 'https://new.example');
          return (access: 'ACC-NEW', refresh: 'REF-NEW');
        });
    expect(await dao.metaGet('server_url'), 'https://new.example');
    expect(await dao.metaGet('cursor'), '0');
    expect(access, 'ACC-NEW');
    expect(mem['pn.access'], 'ACC-NEW');
    expect(mem['pn.refresh'], 'REF-NEW');
    expect(await dao.dirtyIds(), ['01AA00000000000000000001']);
  });

  test('migrateServer 401: nothing changed (server_url, cursor, dirty)',
      () async {
    await seedNote(dao, '01AA00000000000000000001', 'чистая');
    await dao.metaSet('server_url', 'https://old.example');
    await dao.metaSet('cursor', '777');
    expect(
        () => migrateServer(
            newUrl: 'https://new.example',
            email: 'x@y.z',
            password: 'bad',
            deviceName: 'd',
            dao: dao,
            session: session,
            onAccess: (_) => fail('must not reach'),
            login: (u, e, p, d) async => throw core.HttpError(401, {})),
        throwsA(isA<core.HttpError>()));
    expect(await dao.metaGet('server_url'), 'https://old.example');
    expect(await dao.metaGet('cursor'), '777');
    expect(await dao.dirtyIds(), isEmpty);
  });

  // ---------- ФИЧА 6: importRecords round-trip ----------

  test('export → wipe → import round-trip through importRecords', () async {
    const n1 = '01AA00000000000000000001', n2 = '02BB00000000000000000002';
    await seedNote(dao, n1, 'раз');
    await seedNote(dao, n2, 'два');
    final rows = await db.select(db.items).get();
    final recs = recordsFromRows(
        [
          for (final r in rows)
            (
              id: r.id,
              kind: r.kind,
              envelope: r.bodyEnvelopeB64,
              openMeta: r.openMeta,
              version: r.version,
              dirty: r.dirty,
              updatedAt: r.updatedAt
            )
        ],
        _mk);
    final snap = exportJsonSnapshot(recs);

    await dao.wipeAllLocal();
    expect(await db.select(db.items).get(), isEmpty);

    await session.setMk(_mk);
    final o = makeOrch(db, session, (_) => _RecordingTransport());
    addTearDown(o.dispose);
    // no 2s timer pending: import schedules scheduleSoon — dispose cancels it
    final res = await o.importRecords(parseSnapshot(snap));
    expect(res.imported, 2);
    expect(res.added, 2);
    expect(res.updated, 0);
    expect(res.skipped, 0);
    expect(await dao.dirtyIds(), [n1, n2]);
    // текст вернулся: unseal импортированного конверта
    final it = await (db.select(db.items)..where((t) => t.id.equals(n1)))
        .getSingle();
    final un = core.unsealNote(n1, _mk, it.bodyEnvelopeB64);
    expect(un.text, 'раз');
  });

  test('parseSnapshot: garbage throws FormatException; unknown kind skipped',
      () async {
    expect(() => parseSnapshot('не json'), throwsFormatException);
    expect(() => parseSnapshot('{"version":2,"items":[]}'),
        throwsFormatException);
    await session.setMk(_mk);
    final o = makeOrch(db, session, (_) => _RecordingTransport());
    addTearDown(o.dispose);
    final snap = jsonEncode({
      'version': 1,
      'items': [
        {'id': 'x1', 'kind': 'chart', 'text': 'mystery'},
        {'id': 'x2', 'kind': 'note', 'text': null, 'meta': null},
      ]
    });
    final res = await o.importRecords(parseSnapshot(snap));
    expect(res.imported, 0);
    expect(res.skipped, 2);
  });

  // ---------- ФИЧА 7: wipeAllLocal ----------

  test('wipeAllLocal empties items, ghosts and items_fts; keeps meta',
      () async {
    await seedNote(dao, '01AA00000000000000000001', 'одна');
    await seedNote(dao, '02BB00000000000000000002', 'две');
    await dao.metaSet('email', 'x@y.z');
    await dao.metaSet('cursor', '55');
    await db.into(db.ghosts).insert(GhostsCompanion.insert(
        id: '01AA00000000000000000001',
        baseEnvelopeB64: 'Zm9v',
        baseOpenMeta: '{}',
        baseVersion: 1,
        baseUpdatedAt: '2026-01-01T00:00:00.000Z'));
    expect(await dao.search('одна'), isNotEmpty);
    await dao.wipeAllLocal();
    expect(await db.select(db.items).get(), isEmpty);
    expect(await db.select(db.ghosts).get(), isEmpty);
    expect(await dao.search('одна'), isEmpty);
    expect(await dao.metaGet('cursor'), '0');
    expect(await dao.metaGet('email'), 'x@y.z',
        reason: 'logins/settings must survive the wipe');
  });

  // ---------- ФИЧА 1: шестерёнка в узком layout ----------

  testWidgets('narrow shell: settings-entry opens SettingsScreen full screen',
      (tester) async {
    tester.view.physicalSize = const ui.Size(400 * 3, 800 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: Scaffold(body: ShellScreen()))));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(Key('settings-entry')), findsOneWidget);
    expect(find.text('Заметки'), findsOneWidget);
    await tester.tap(find.byKey(Key('settings-entry')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('settings-list')), findsOneWidget);
  });
}
