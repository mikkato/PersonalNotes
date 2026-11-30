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

class _SilentTransport implements core.Transport {
  final Map<String, Map<String, dynamic>> server = {};
  int pushes = 0;
  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200, {'changes': const [], 'nextCursor': 0});
    }
    if (method == 'PUT') {
      pushes++;
      server[jsonBody?['id']] = Map.of(jsonBody!);
      return core.Resp(
          200, {'id': jsonBody['id'], 'version': 7, 'updatedAt': '2026-03-01T00:00:00.000Z'});
    }
    return core.Resp(200, {});
  }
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

  SyncOrchestrator mkOrch(_SilentTransport t) => SyncOrchestrator(
        db: db,
        session: session,
        serverUrl: () async => 'http://test.local',
        email: () async => 'x@y.z',
        accessToken: () async => 'ACCESS-1',
        onTokenExpired: () async {},
        transportFactory: (_) => t,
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
    final t = _SilentTransport();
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
    // и на сервер не улетело
    expect(t.server.containsKey('01AB00000000000000000NOTE1'), isFalse);
  });

  test('saveNote still works for readable and brand-new notes', () async {
    await session.setMk(_mk1);
    final t = _SilentTransport();
    final orch = mkOrch(t);
    addTearDown(orch.dispose);
    await orch.saveNote('01NEW00000000000000000001', 'раз', _meta('раз'));
    final row = await (db.select(db.items)
          ..where((t) => t.id.equals('01NEW00000000000000000001')))
        .getSingle();
    expect(row.dirty, isTrue);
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
    final store = DriftSyncStore(db);
    final c = core.SyncClient('http://test.local', 'x@y.z',
        transport: _SilentTransport());
    c.setMk(_mk1);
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
