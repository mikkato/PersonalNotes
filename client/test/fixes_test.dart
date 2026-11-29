/// Regression tests for review fixes:
/// BLOCKER-1 — sync requests must carry 'Authorization: Bearer <access>';
///            background/boot rotation of refresh → access.
/// MAJOR-1   — editor dispose < 2s after typing must still persist text.
/// MAJOR-2/MINOR-2/MINOR-3 — pull persists through Dao (FTS finds applied
///            notes; per-page commit txn; tombstoned rows leave item+ghost).
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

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
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:personalnotes/ui/screens/editor_screen.dart';
import 'package:re_editor/re_editor.dart';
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

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

/// Records every request; answers sync calls with scripted pages.
class FakeTransport implements core.Transport {
  final List<({String method, String path, Map<String, String> headers})>
      requests = [];
  List<Map<String, dynamic>> changes = const [];
  int nextCursor = 0;

  @override
  Future<core.Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    requests.add((
      method: method,
      path: path,
      headers: Map.of(headers ?? const {})
    ));
    if (path.startsWith('/api/sync/changes')) {
      return core.Resp(200,
          {'changes': changes, 'nextCursor': nextCursor, 'cursor': nextCursor});
    }
    if (method == 'PUT' || method == 'POST') {
      return core.Resp(200, {
        'id': jsonBody?['id'] ?? 'x',
        'version': 1,
        'openMeta': jsonBody?['openMeta'] ?? {},
        'updatedAt': '2026-01-02T00:00:00.000Z',
      });
    }
    return core.Resp(200, {});
  }
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session,
    FakeTransport t,
    {String? Function()? accessToken,
    Future<String?> Function()? rotateToken}) {
  return SyncOrchestrator(
    db: db,
    session: session,
    serverUrl: () async => 'http://test.local',
    email: () async => 'x@y.z',
    accessToken: accessToken != null
        ? () async => accessToken()
        : () async => 'ACCESS-1',
    onTokenExpired: () async {},
    rotateToken: rotateToken,
    transportFactory: (_) => t,
    // GAP-2 gate stub: real connectivity_plus channel has no host on
    // flutter_tester/Windows and must not be probed from unit tests.
    checkConnectivity: () async => const [ConnectivityResult.wifi],
  );
}

void main() {
  _ensureSqliteLib();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late Map<String, String> mem;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    mem = {};
    session = MkSession(memStore: mem);
    session.mkOverrideForTest(_mk);
  });
  tearDown(() async => db.close());

  // ---------- BLOCKER-1 ----------
  testWidgets('sync sends Authorization: Bearer <access> on every request',
      (tester) async {
    final t = FakeTransport();
    final o = makeOrch(db, session, t);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(t.requests, isNotEmpty);
    for (final r in t.requests) {
      expect(r.headers['Authorization'], 'Bearer ACCESS-1',
          reason: '${r.method} ${r.path} lacks Bearer header');
    }
  });

  testWidgets('boot/background: no access + refresh in secure storage → '
      'rotate before sync (BLOCKER-1)', (tester) async {
    mem['pn.refresh'] = 'REFRESH-9';
    final t = FakeTransport();
    var rotations = 0;
    final o = makeOrch(db, session, t,
        accessToken: () => null, // no in-memory / provider access
        rotateToken: () async {
          rotations++;
          return session.ensureAccessToken('http://test.local',
              (url, json) async {
            expect(url, 'http://test.local/api/auth/refresh');
            expect(json['refresh'], 'REFRESH-9');
            return (status: 200, body: {'access': 'ACC-2', 'refresh': 'REF-3'});
          });
        });
    addTearDown(o.dispose);
    await o.syncNow();
    expect(rotations, 1);
    expect(t.requests, isNotEmpty);
    for (final r in t.requests) {
      expect(r.headers['Authorization'], 'Bearer ACC-2');
    }
    // rotated tokens persisted for the next boot
    expect(mem['pn.access'], 'ACC-2');
    expect(mem['pn.refresh'], 'REF-3');
  });

  // ---------- MAJOR-2 / MINOR-3 ----------
  testWidgets('pull via fake server → FTS search finds the applied note',
      (tester) async {
    const nid = '01PULLED0000000000000001';
    final env = core.sealNote(nid, _mk, 'отчёт по экспедиции', metaOf('Экспедиция'));
    final t = FakeTransport();
    t.changes = [
      {
        'seq': 1,
        'op': 'upsert',
        'item': {
          'id': nid,
          'kind': 'note',
          'body': env,
          'openMeta': {},
          'version': 3,
          'updatedAt': '2026-02-01T00:00:00.000Z',
        }
      }
    ];
    t.nextCursor = 1;
    final o = makeOrch(db, session, t);
    addTearDown(o.dispose);
    await o.syncNow();
    // item persisted via Dao (MAJOR-2) → search works
    final hits = await dao.search('экспедиции');
    expect(hits.keys, contains(nid));
    // cursor persisted per page (MINOR-3/B3.3)
    expect(await dao.metaGet('cursor'), '1');
    // ghost persisted for the applied row (three-way base)
    final g = await (db.select(db.ghosts)
          ..where((tbl) => tbl.id.equals(nid)))
        .getSingleOrNull();
    expect(g, isNotNull);
  });

  testWidgets('pull tombstone removes item + ghost + FTS row', (tester) async {
    const nid = '01GONE00000000000000000001';
    final env = core.sealNote(nid, _mk, 'сдохнет текст', metaOf('Труп'));
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: env,
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'сдохнет текст',
        meta: metaOf('Труп'));
    expect((await dao.search('сдохнет')).keys, contains(nid));
    final t = FakeTransport();
    t.changes = [
      {
        'seq': 5,
        'op': 'delete',
        'item': {'id': nid, 'updatedAt': '2026-02-02T00:00:00.000Z'}
      }
    ];
    t.nextCursor = 5;
    final o = makeOrch(db, session, t);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(
        await (db.select(db.items)..where((tbl) => tbl.id.equals(nid)))
            .getSingleOrNull(),
        isNull);
    expect(
        await (db.select(db.ghosts)..where((tbl) => tbl.id.equals(nid)))
            .getSingleOrNull(),
        isNull);
    expect((await dao.search('сдохнет')).keys, isNot(contains(nid)));
    expect(await dao.metaGet('cursor'), '5');
  });

  // ---------- MAJOR-1 ----------
  testWidgets('editor: immediate dispose after typing still writes drift',
      (tester) async {
    const nid = '01EDITOR0000000000000001';
    final env = core.sealNote(nid, _mk, 'исходник', metaOf('исходник'));
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: env,
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'исходник',
        meta: metaOf('исходник'));
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: EditorScreen(noteId: nid, startEditing: true))));
    await tester.pumpAndSettle();
    final ctl = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    // real-time zone: dispose-time fire-and-forget drift write must actually
    // run (fake-async in testWidgets would starve it forever)
    await tester.runAsync(() async {
      // programmatic edit — same path as typing (controller listener → dirty)
      ctl.text = 'дописано за миг до back';
      await Future<void>.delayed(Duration.zero); // no 2s debounce wait!
      // immediate dispose (< debounce window)
      await tester.pumpWidget(const SizedBox());
      String? got;
      for (var i = 0; i < 100; i++) {
        final row = await (db.select(db.items)
              ..where((tbl) => tbl.id.equals(nid)))
            .getSingle();
        got = core.unsealNote(nid, _mk, row.bodyEnvelopeB64).text;
        if (got == 'дописано за миг до back') break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(got, 'дописано за миг до back');
    });
  });
}
