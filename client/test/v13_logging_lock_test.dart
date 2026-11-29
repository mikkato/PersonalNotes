// v1.3: журнал процессов, честный 401 (ротация refresh + ретрай),
// авто-челлендж гейта.
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/sync/counting_transport.dart';
import 'package:personalnotes/sync/orchestrator.dart';
import 'package:personalnotes/util/applog.dart';

// sqlite binary for drift/native (тот же паттерн, что в других тестах)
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

/// Первый цикл — всегда 401; после [flipAt] — успех как _RecordingTransport.
class _Flaky401Transport implements core.Transport {
  int calls = 0;
  bool authorized = false; // ставит тест после ротации
  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    calls++;
    if (!authorized) return core.Resp(401, {'error': 'unauthorized'});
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

  // ---------- журнал ----------

  test('AppLog: ring buffer, snapshot order, listeners, clear', () {
    AppLog.clear();
    final seen = <int>[];
    void cb() => seen.add(AppLog.snapshot().length);
    AppLog.addListener(cb);
    AppLog.i('sync', 'событие 1');
    AppLog.i('lock', 'событие 2');
    final snap = AppLog.snapshot();
    expect(snap.length, 2);
    expect(snap.first, contains('[sync] событие 1'));
    expect(snap.last, contains('[lock] событие 2'));
    expect(snap.first, contains('[')); // timestamp есть
    expect(seen, isNotEmpty);
    AppLog.clear();
    expect(AppLog.snapshot(), isEmpty);
    AppLog.removeListener(cb);
  });

  // ---------- 401 → ротация refresh → ретрай ----------

  test('401 on sync: rotates refresh, retries once, succeeds; logs the flow',
      () async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://test.local');
    session.mkOverrideForTest(_mk);
    await seedNote(dao, 'id-1', 'грязная', dirty: true);
    final tf = _Flaky401Transport();
    var rotateCalls = 0, staleCalls = 0, locked = 0;
    final o = SyncOrchestrator(
      db: db,
      session: session,
      serverUrl: () async => 'http://test.local',
      email: () async => 'x@y.z',
      accessToken: () async => 'DEAD',
      onTokenExpired: () async => locked++,
      onAccessStale: () => staleCalls++,
      rotateToken: () async {
        rotateCalls++;
        tf.authorized = true; // сервер принимает refresh → новые 200
        return 'FRESH';
      },
      transportFactory: (_) => tf,
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    AppLog.clear();
    await o.syncNow();
    expect(rotateCalls, 1);
    expect(staleCalls, 1, reason: 'мёртвый access выброшен из памяти UI');
    expect(locked, 0, reason: 'лок не нужен — refresh живой');
    expect(o.status.phase, 'idle');
    expect((await dao.dirtyIds()), isEmpty);
    final log = AppLog.snapshot().join('\n');
    expect(log, contains('HTTP 401'));
    expect(log, contains('refresh принят'));
    expect(log, contains('ок: курсор'));
    o.dispose();
  });

  test('401 + dead refresh: onTokenExpired fires, phase=error unauthorized',
      () async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://test.local');
    session.mkOverrideForTest(_mk);
    await seedNote(dao, 'id-2', 'грязная', dirty: true);
    final tf = _Flaky401Transport(); // никогда не авторизуем
    var rotateCalls = 0, locked = 0;
    final o = SyncOrchestrator(
      db: db,
      session: session,
      serverUrl: () async => 'http://test.local',
      email: () async => 'x@y.z',
      accessToken: () async => 'DEAD',
      onTokenExpired: () async => locked++,
      rotateToken: () async {
        rotateCalls++;
        return null; // refresh мёртв
      },
      transportFactory: (_) => tf,
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    AppLog.clear();
    await o.syncNow();
    expect(rotateCalls, 1);
    expect(locked, 1);
    expect(o.status.phase, 'error');
    expect(o.status.error, 'unauthorized');
    // ровно один ретрай на цикл, без петли
    final log = AppLog.snapshot().join('\n');
    expect('HTTP 401'.allMatches(log).length, lessThanOrEqualTo(2));
    o.dispose();
  });
}
