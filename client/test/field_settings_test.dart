/// v1.2 «настройки поля» (disk revision — ping/migrate removed):
/// (1) AppBar со шестерёнкой в узком layout → SettingsScreen;
/// (2) автоблокировка: lockInMemory + lifecycle paused → locked, постоянный
///     unlock-гейт на старте;
/// (4) CountingDiskTransport байты + formatBytes граничные;
/// (6) importRecords: export→wipe→import round-trip;
/// (7) wipeAllLocal: items/ghosts/fts пустые.
library;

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
import 'package:crypto/crypto.dart' show sha256;
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/export/archive.dart';
import 'package:personalnotes/main.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/sync/counting_transport.dart';
import 'package:personalnotes/storage/local_storage.dart';
import 'package:personalnotes/sync/orchestrator.dart';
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

/// Fake in-memory DiskTransport (pattern of pn-core disk_test FakeDisk):
/// one E2EE container blob + sha of it.
class FakeDisk implements core.DiskTransport {
  Uint8List? data;
  @override
  Future<Uint8List?> get() async => data;
  @override
  Future<void> put(Uint8List d) async {
    data = d;
  }

  @override
  Future<String?> sha() async =>
      data == null ? null : sha256.convert(data!).toString();
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session,
    core.DiskTransport Function(String token, String path) tf) {
  return SyncOrchestrator(
    db: db,
    session: session,
    diskToken: () async => 'DISK-TOK',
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
    CountingDiskTransport.resetTotals();
  });
  tearDown(() async => db.close());

  // ---------- ФИЧА 2b: lifecycle paused → лок ----------

  testWidgets('lifecycle paused: lockedProvider=true, session.mk=null, '
      'pn.mk survives in storage', (tester) async {
    SharedPreferences.setMockInitialValues({});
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

  // ---------- v1.9.5: SAF-пикер не считается сворачиванием ----------

  testWidgets('chooseFolder active: paused keeps MK, resume opens no gate',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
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
    // имитация открытого системного пикера папки (экспорт «Выбрать папку…»)
    LocalStorage.pickerActive = true;
    addTearDown(() => LocalStorage.pickerActive = false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(session.mk, isNotNull,
        reason: 'MK must survive pause while SAF picker is open');
    // валидная машина состояний binding'а: paused → detached → resumed
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(container.read(lockedProvider), isFalse,
        reason: 'return from folder picker must not open the unlock gate');
  });

  // ---------- v1.9.6: окно разблокировки 3 минуты ----------

  Future<ProviderContainer> _pumpShellUnlocked(
      WidgetTester tester, DateTime? graceUntil) async {
    SharedPreferences.setMockInitialValues({});
    session.mkOverrideForTest(_mk);
    await session.setMk(_mk);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      lockedProvider.overrideWith((ref) => false),
      unlockGraceUntilProvider.overrideWith((ref) => graceUntil),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: Scaffold(body: ShellScreen()))));
    await tester.pump(const Duration(milliseconds: 100));
    return container;
  }

  Future<void> _pauseResume(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(session.mk, isNull, reason: 'pause must drop MK regardless');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('grace window open: resume restores MK silently, no gate',
      (tester) async {
    final container = await _pumpShellUnlocked(
        tester, DateTime.now().add(const Duration(minutes: 3)));
    await _pauseResume(tester);
    expect(session.mk, isNotNull,
        reason: 'inside grace window MK must come back from secure storage');
    expect(container.read(lockedProvider), isFalse,
        reason: 'grace window must not open the unlock gate');
  });

  testWidgets('grace window expired: resume opens the gate as before',
      (tester) async {
    final container = await _pumpShellUnlocked(
        tester, DateTime.now().subtract(const Duration(seconds: 1)));
    await _pauseResume(tester);
    expect(container.read(lockedProvider), isTrue,
        reason: 'expired grace must fall back to the challenge');
  });

  testWidgets('no grace set: resume opens the gate (unchanged default)',
      (tester) async {
    final container = await _pumpShellUnlocked(tester, null);
    await _pauseResume(tester);
    expect(container.read(lockedProvider), isTrue);
  });

  // ---------- ФИЧА 2c: постоянный unlock-гейт на старте ----------

  testWidgets('boot with email + stored MK lands on UnlockScreen (not shell)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('pn_account', 'default');
    await session.setMk(_mk); // pn.mkHex теперь в mem-хранилище
    await tester.pumpWidget(appScope(db,
        extra: [mkSessionProvider.overrideWithValue(session)]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(Key('unlock-password')), findsOneWidget,
        reason: 'restore() must NOT skip the unlock gate anymore');
    expect(find.byType(ShellScreen), findsNothing);
  });

  // ---------- ФИЧА 4: CountingDiskTransport + formatBytes ----------

  test('formatBytes boundaries: Б / КБ / МБ with RU comma', () {
    expect(formatBytes(0), '0 Б');
    expect(formatBytes(1023), '1023 Б');
    expect(formatBytes(1024), '1,0 КБ');
    expect(formatBytes(1536), '1,5 КБ');
    expect(formatBytes(1044480), '1020,0 КБ'); // 1020 KiB < 1 MiB
    expect(formatBytes(1048576), '1,0 МБ');
    expect(formatBytes(2411520), '2,3 МБ');
  });

  test('CountingDiskTransport counts container bytes, per-cycle + session',
      () async {
    final inner = FakeDisk();
    final t = CountingDiskTransport(inner);
    expect(await t.get(), isNull);
    expect(t.up, 0);
    expect(t.down, 0);
    await t.put(Uint8List.fromList(List.filled(100, 7)));
    expect(t.up, 100);
    expect(CountingDiskTransport.totalUp, 100);
    expect(await t.get(), hasLength(100));
    expect(t.down, 100);
    expect(CountingDiskTransport.totalDown, 100);
    final t2 = CountingDiskTransport(inner);
    await t2.get();
    expect(t2.up, 0);
    expect(t2.down, 100);
    expect(CountingDiskTransport.totalUp, 100,
        reason: 'instance = last cycle only; static = session accumulator');
    expect(CountingDiskTransport.totalDown, 200);
  });

  testWidgets(
      'syncNow through CountingDiskTransport: SyncStatus carries bytes',
      (tester) async {
    await session.setMk(_mk);
    await seedNote(dao, '01AA00000000000000000001', 'лететь', dirty: true);
    final o = makeOrch(
        db, session, (t, p) => CountingDiskTransport(FakeDisk()));
    addTearDown(o.dispose);
    await o.syncNow();
    expect(o.status.phase, 'idle');
    // пустой диск: pull ничего не скачал (down=0), push записал контейнер
    expect(o.status.bytesUp, greaterThan(0));
    expect(CountingDiskTransport.totalUp,
        greaterThanOrEqualTo(o.status.bytesUp));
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
    final o = makeOrch(db, session, (t, p) => FakeDisk());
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
    final o = makeOrch(db, session, (t, p) => FakeDisk());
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
    await dao.metaSet('pn_account', 'default');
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
    expect(await dao.metaGet('pn_account'), 'default',
        reason: 'account/settings must survive the wipe');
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
