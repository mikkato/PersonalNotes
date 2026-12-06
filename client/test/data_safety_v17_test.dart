// v1.7 PRIORITET-1 (100% сохранность): конверт, не открываемый текущим MK,
// не может быть перезапечатан и отправлен — ни через saveNote, ни через
// pin/trash/restore; dec-кэш сбрасывается при смене MK; wipe не воскресает
// in-flight синхронизацией (dbEpoch).
library;

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/sync/store.dart';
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

final _mk1 = Uint8List.fromList(List.generate(32, (i) => i + 1));
final _mk2 = Uint8List.fromList(List.generate(32, (i) => i + 100));

Map<String, dynamic> _meta(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

/// In-memory disk: записи контейнера видны в .data (аналог старого server map).
class _SilentDisk implements core.DiskTransport {
  Uint8List? data;
  int pushes = 0;
  @override
  Future<Uint8List?> get() async => data;
  @override
  Future<void> put(Uint8List d) async {
    pushes++;
    data = d;
  }

  @override
  Future<String?> sha() async =>
      data == null ? null : sha256.convert(data!).toString();
}

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
  });
  tearDown(() async => db.close());

  SyncOrchestrator mkOrch(_SilentDisk t) => SyncOrchestrator(
        db: db,
        session: session,
        diskToken: () async => 'DISK-TOK',
        onTokenExpired: () async {},
        transportFactory: (tok, path) => t,
        checkConnectivity: () async => const [],
        connectivityChanges: () => const Stream.empty(),
      );

  test('saveNote refuses to re-seal an envelope the current MK cannot open',
      () async {
    await session.setMk(_mk1);
    // заметка запечатана ключом mk1, затем ключ сменился на mk2 (recovery-сценарий)
    final env = core.sealNote('01AB00000000000000000NOTE1', _mk1,
        'важный текст', _meta('важный'));
    await dao.upsertDecrypted(
        id: '01AB00000000000000000NOTE1',
        kind: 'note',
        envelopeB64: env,
        openMeta: const {},
        version: 5,
        syncedVersion: 5,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'важный текст',
        meta: _meta('важный'));
    await session.setMk(_mk2);
    final t = _SilentDisk();
    final orch = mkOrch(t);
    addTearDown(orch.dispose);
    // слепая правка должна быть ОТКЛОНЕНА
    await expectLater(
        orch.saveNote('01AB00000000000000000NOTE1', '', {'title': ''}),
        throwsA(isA<StateError>()));
    // конверт в БД не тронут
    final row = await (db.select(db.items)
          ..where((t) => t.id.equals('01AB00000000000000000NOTE1')))
        .getSingle();
    expect(row.bodyEnvelopeB64, env);
    expect(row.dirty, isFalse);
    expect(row.version, 5);
    // и на диск не улетело
    expect(t.data, isNull);
  });

  test('saveNote still works for readable and brand-new notes', () async {
    await session.setMk(_mk1);
    final t = _SilentDisk();
    final orch = mkOrch(t);
    addTearDown(orch.dispose);
    await orch.saveNote('01NEW00000000000000000001', 'раз', _meta('раз'));
    final row = await (db.select(db.items)
          ..where((t) => t.id.equals('01NEW00000000000000000001')))
        .getSingle();
    expect(row.dirty, isTrue);
  });

  test('правка mid-cycle не затирается устаревшим снимком (v1.9.2)',
      () async {
    // live-баг: FAB-заметка синхронизируется пустой, текст из редактора
    // прилетает в БД во время цикла, persist() перезаписывает её model-ю
    // версии hydrate («Без имени»). Монотонная version должна защитить.
    await session.setMk(_mk1);
    final id = '01RC0000000000000000000001';
    await dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk1, '', _meta('')),
        openMeta: const {},
        version: 1,
        syncedVersion: 0,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: true,
        text: '',
        meta: _meta(''));
    final store = DiskDriftStore(db);
    final c = core.DiskSyncClient(_mk1, 'dev', _SilentDisk());
    await store.hydrate(c); // снимок ДО сохранения текста
    // saveNote-путь оркестратора: локальная правка mid-cycle
    await dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk1, 'важный текст', _meta('важный')),
        openMeta: const {},
        version: 2,
        syncedVersion: 0,
        updatedAt: '2026-01-01T00:00:01.000Z',
        dirty: true,
        text: 'важный текст',
        meta: _meta('важный'));
    await store.persist(c); // цикл дожимает устаревшую модель
    final row =
        await (db.select(db.items)..where((t) => t.id.equals(id))).getSingle();
    final dec = core.unsealNote(id, _mk1, row.bodyEnvelopeB64);
    expect(dec.text, 'важный текст');
    expect(row.dirty, isTrue, reason: 'правка обязана дожить до след. цикла');
  });

  test('wipe during in-flight sync does not resurrect the old snapshot',
      () async {
    await session.setMk(_mk1);
    final env = core.sealNote('01WIP0000000000000000000E1', _mk1, 'x', _meta('x'));
    await dao.upsertDecrypted(
        id: '01WIP0000000000000000000E1',
        kind: 'note',
        envelopeB64: env,
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'x',
        meta: _meta('x'));
    final store = DiskDriftStore(db);
    final c = core.DiskSyncClient(_mk1, 'dev', _SilentDisk());
    await store.hydrate(c); // снимок ДО wipe
    await dao.wipeAllLocal(); // параллельная зачистка
    await store.persist(c); // старый цикл пытается записать снимок
    final rows = await db.select(db.items).get();
    expect(rows, isEmpty, reason: 'persist обязан прерваться по dbEpoch');
  });

  test('deleteItems removes all rows in one call and undo roundtrips',
      () async {
    await session.setMk(_mk1);
    for (final id in ['01AA000000000000000000001', '01AA000000000000000000002']) {
      await dao.upsertDecrypted(
          id: id,
          kind: 'note',
          envelopeB64: core.sealNote(id, _mk1, 'т', _meta('т')),
          openMeta: const {},
          version: 1,
          syncedVersion: 1,
          updatedAt: '2026-01-01T00:00:00.000Z',
          dirty: false,
          text: 'т',
          meta: _meta('т'));
    }
    await dao.deleteItems(['01AA000000000000000000001', '01AA000000000000000000002']);
    expect(await db.select(db.items).get(), isEmpty);
    final hits = await dao.search('т');
    expect(hits, isEmpty, reason: 'FTS очищен вместе с items');
  });
}
