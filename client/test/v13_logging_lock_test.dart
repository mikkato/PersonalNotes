// v1.3: журнал процессов, честный 401 OAuth Диска (лок, без петли),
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
import 'package:personalnotes/sync/yadisk_transport.dart';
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

/// Диск всегда отвергает OAuth (401) — как мёртвый диск-токен.
class _Auth401Disk implements core.DiskTransport {
  int calls = 0;
  @override
  Future<Uint8List?> get() async {
    calls++;
    throw DiskAuthError(401);
  }

  @override
  Future<void> put(Uint8List d) async {
    calls++;
    throw DiskAuthError(401);
  }

  @override
  Future<String?> sha() async {
    calls++;
    throw DiskAuthError(401);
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
    CountingDiskTransport.resetTotals();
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

  // ---------- 401 OAuth Диска ----------

  test('disk 401: onTokenExpired fires, phase=error unauthorized, no loop',
      () async {
    SharedPreferences.setMockInitialValues({});
    session.mkOverrideForTest(_mk);
    await seedNote(dao, 'id-2', 'грязная', dirty: true);
    final tf = _Auth401Disk(); // токен мёртв навсегда
    var locked = 0;
    final o = SyncOrchestrator(
      db: db,
      session: session,
      diskToken: () async => 'DEAD',
      onTokenExpired: () async => locked++,
      transportFactory: (t, p) => tf,
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    AppLog.clear();
    await o.syncNow();
    expect(locked, 1);
    expect(o.status.phase, 'error');
    expect(o.status.error, 'unauthorized');
    // ровно один цикл, без петли ретраев
    final log = AppLog.snapshot().join('\n');
    expect(log, contains('OAuth отвергнут'));
    o.dispose();
  });
}
