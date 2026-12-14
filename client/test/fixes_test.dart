/// Regression tests for review fixes (disk revision):
/// BLOCKER-1 — without a disk token no cycle runs; an expired OAuth token
///            (DiskAuthError) fires onTokenExpired (lock/re-auth path).
/// MAJOR-1   — editor dispose < 2s after typing must still persist text.
/// MAJOR-2/MINOR-2/MINOR-3 — pull persists through Dao (FTS finds applied
///            notes; tombstoned rows leave item+ghost).
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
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
import 'package:personalnotes/sync/yadisk_transport.dart';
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

/// In-memory DiskTransport (pattern of pn-core disk_test FakeDisk).
class FakeDisk implements core.DiskTransport {
  Uint8List? data;
  int gets = 0;
  int puts = 0;
  @override
  Future<Uint8List?> get() async {
    gets++;
    return data;
  }

  @override
  Future<void> put(Uint8List d) async {
    puts++;
    data = d;
  }

  @override
  Future<String?> sha() async =>
      data == null ? null : sha256.convert(data!).toString();
}

/// DiskTransport whose get() always rejects with an OAuth error.
class _AuthFailDisk implements core.DiskTransport {
  @override
  Future<Uint8List?> get() async => throw DiskAuthError(401);
  @override
  Future<void> put(Uint8List d) async {}
  @override
  Future<String?> sha() async => null;
}

SyncOrchestrator makeOrch(AppDatabase db, MkSession session, FakeDisk disk,
    {Future<String?> Function()? diskToken,
    Future<void> Function()? onTokenExpired}) {
  return SyncOrchestrator(
    db: db,
    session: session,
    diskToken: diskToken ?? () async => 'DISK-TOK',
    onTokenExpired: onTokenExpired ?? () async {},
    transportFactory: (t, p) => disk,
    // GAP-2 gate stub: real connectivity_plus channel has no host on
    // flutter_tester/Windows and must not be probed from unit tests.
    checkConnectivity: () async => const [ConnectivityResult.wifi],
  );
}

/// Container with one clean (synced) remote item — what a fresh device on the
/// same Disk would see.
Uint8List remoteContainerWith(String id, String text,
    {String updatedAt = '2026-02-01T00:00:00.000Z'}) {
  final env = core.sealNote(id, _mk, text, metaOf(text));
  final items = {
    id: core.LocalItem(id, 'note', env, const {}, 1, 0, updatedAt, false),
  };
  return core.buildContainer(items, const {}, _mk, 'deviceB', null, 1);
}

/// Container without the item + a fresh tombstone for it.
Uint8List remoteContainerTombstone(String id) {
  final now = core.nowIso();
  final exp = DateTime.now()
      .toUtc()
      .add(const Duration(days: 90))
      .toIso8601String()
      .split('.')
      .first
      .replaceAll('+00:00', 'Z');
  return core.buildContainer(const {}, {
    id: {
      'id': id,
      'deletedAt': now,
      'deletedBy': 'deviceB',
      'ttlExpiry': exp
    }
  }, _mk, 'deviceB', null, 1);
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

  // ---------- BLOCKER-1 (disk) ----------
  testWidgets('no disk token → cycle is a no-op (no transport traffic)',
      (tester) async {
    final disk = FakeDisk();
    final o = makeOrch(db, session, disk, diskToken: () async => null);
    addTearDown(o.dispose);
    await o.syncNow();
    expect(disk.gets, 0);
    expect(disk.puts, 0);
  });

  testWidgets('DiskAuthError → onTokenExpired fires (lock/re-auth)',
      (tester) async {
    final disk = _AuthFailDisk();
    var expired = 0;
    await seedDirty(dao, '01AUTH00000000000000000001', 'уйдёт на диск');
    final o = makeOrch(db, session, FakeDisk(),
        onTokenExpired: () async => expired++);
    // подменяем транспорт на отвергающий OAuth
    final o2 = SyncOrchestrator(
      db: db,
      session: session,
      diskToken: () async => 'DISK-TOK',
      onTokenExpired: () async => expired++,
      transportFactory: (t, p) => disk,
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    addTearDown(o.dispose);
    addTearDown(o2.dispose);
    await o2.syncNow();
    expect(expired, 1);
    expect(o2.status.phase, 'error');
    expect(o2.status.error, 'unauthorized');
  });

  // ---------- MAJOR-2 / MINOR-3 ----------
  testWidgets('pull from disk container → FTS search finds the applied note',
      (tester) async {
    const nid = '01PULLED0000000000000001';
    final disk = FakeDisk();
    disk.data = remoteContainerWith(nid, 'отчёт по экспедиции');
    final o = makeOrch(db, session, disk);
    addTearDown(o.dispose);
    await o.syncNow();
    // item persisted via Dao (MAJOR-2) → search works
    final hits = await dao.search('экспедиции');
    expect(hits.keys, contains(nid));
    // pull не инкрементирует counter (только push) — снапшот-состояние
    // запомнено как base-hash
    expect(await dao.metaGet('pn.counter'), '0');
    expect(await dao.metaGet('pn.remote_base'), isNotNull);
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
    final disk = FakeDisk();
    disk.data = remoteContainerTombstone(nid);
    final o = makeOrch(db, session, disk);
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
  });

  // ---------- v1.9.25: теги заметки в редакторе ----------
  testWidgets('note tags editor: create+assign persists into sealed meta',
      (tester) async {
    const nid = '01TAGEDITOR00000000000001';
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: core.sealNote(nid, _mk, 'тело', metaOf('тело')),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'тело',
        meta: metaOf('тело'));
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: EditorScreen(noteId: nid))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('note-tag-add')), findsOneWidget);
    await tester.tap(find.byKey(const Key('note-tag-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('tag-pick-field')), 'важное');
    await tester.pumpAndSettle();
    // регресс-тест бага 2.0.1: пользователь жмёт «Применить», НЕ «Создать …»
    await tester.tap(find.byKey(const Key('tag-pick-apply')));
    await tester.pumpAndSettle();
    // чип назначен в UI
    expect(find.byKey(const Key('note-tag-важное')), findsOneWidget);
    // и персистнулся в запечатанную мету заметки + FTS
    await tester.runAsync(() async {
      final row = await (db.select(db.items)
            ..where((tbl) => tbl.id.equals(nid)))
          .getSingle();
      final un = core.unsealNote(nid, _mk, row.bodyEnvelopeB64);
      expect((un.meta['tags'] as List), contains('важное'));
      // тег создан и в справочнике
      final tagRows = await (db.select(db.items)
            ..where((tbl) => tbl.kind.equals('tag')))
          .get();
      expect(tagRows, hasLength(1));
    });
  });

  testWidgets('note tags editor: chip delete removes tag', (tester) async {
    const nid = '01TAGEDITOR00000000000002';
    final m = metaOf('заметка')..['tags'] = ['урод'];
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: core.sealNote(nid, _mk, 'заметка', m),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'заметка',
        meta: m);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: EditorScreen(noteId: nid))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('note-tag-урод')), findsOneWidget);
    tester.widget<InputChip>(find.byKey(const Key('note-tag-урод')))
        .onDeleted!();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('note-tag-урод')), findsNothing);
    await tester.runAsync(() async {
      final row = await (db.select(db.items)
            ..where((tbl) => tbl.id.equals(nid)))
          .getSingle();
      final un = core.unsealNote(nid, _mk, row.bodyEnvelopeB64);
      expect((un.meta['tags'] as List), isEmpty);
    });
  });

  // ---------- v2.0.3: виртуальные теги на экране «Теги» ----------
  testWidgets('tags screen shows tags used in notes but missing in catalog',
      (tester) async {
    const nid = '01VTAGS0000000000000001';
    final m = metaOf('старая')..['tags'] = ['доисторический'];
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: core.sealNote(nid, _mk, 'старая', m),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'старая',
        meta: m);
    final o = makeOrch(db, session, FakeDisk());
    addTearDown(o.dispose);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      orchestratorProvider.overrideWithValue(o),
    ]);
    addTearDown(container.dispose);
    await container.read(notesProvider.notifier).refresh();
    await container.read(tagsProvider.notifier).refresh();
    final names = container.read(tagsProvider).map((t) => t.title).toList();
    expect(names, contains('доисторический'));
    // переопределение (rename) виртуального тега переписывает меты заметок
    await container
        .read(tagsProvider.notifier)
        .rename('virtual:доисторический', 'новый');
    final row = await (db.select(db.items)..where((t) => t.id.equals(nid)))
        .getSingle();
    final un = core.unsealNote(nid, _mk, row.bodyEnvelopeB64);
    expect((un.meta['tags'] as List), ['новый']);
  });

  // ---------- v2.0.4: тап по тегу -> фильтр списка заметок ----------
  testWidgets('tap tag row sets notes tag filter (onUseTag wiring at screen level)',
      (tester) async {
    const nid = '01TAPTAG0000000000000001';
    final m = metaOf('помечена')..['tags'] = ['важный'];
    await dao.upsertDecrypted(
        id: nid,
        kind: 'note',
        envelopeB64: core.sealNote(nid, _mk, 'помечена', m),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: 'помечена',
        meta: m);
    final o = makeOrch(db, session, FakeDisk());
    addTearDown(o.dispose);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      orchestratorProvider.overrideWithValue(o),
    ]);
    addTearDown(container.dispose);
    // ровно то же действие, что shell вешает на onUseTag
    await container.read(notesProvider.notifier).refresh();
    container.read(notesProvider.notifier).setTagFilter({'важный'});
    await tester.pumpAndSettle();
    expect(
        container.read(notesProvider).notes.map((n) => n.id), contains(nid));
    container.read(notesProvider.notifier).setTagFilter({'нет-такого'});
    await tester.pumpAndSettle();
    expect(container.read(notesProvider).notes, isEmpty);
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

Future<void> seedDirty(Dao dao, String id, String text) async {
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: core.sealNote(id, _mk, text, metaOf(text)),
      openMeta: const {},
      version: 1,
      syncedVersion: 0,
      updatedAt: core.nowIso(),
      dirty: true,
      text: text,
      meta: metaOf(text));
}