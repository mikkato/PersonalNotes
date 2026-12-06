// v1.4.1 волна: корзина показывает удалённые + restore; строка статуса на
// главном экране; undo-банер 30 с; жирная первая строка (подсветка — на
// устройстве, здесь — компилируемость языка).
library;

import 'dart:io';
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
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
import 'package:personalnotes/ui/screens/trash_screen.dart';
import 'package:personalnotes/ui/shell.dart';
import 'package:personalnotes/ui/widgets/status_bar.dart';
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

Map<String, dynamic> metaOf(String title, {bool deleted = false}) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': deleted,
      'trashedAt': deleted ? '2026-01-02T00:00:00.000Z' : null,
    };

Future<void> seed(Dao dao, String id, String text,
        {bool deleted = false}) =>
    dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk, text, metaOf(text, deleted: deleted)),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: text,
        meta: metaOf(text, deleted: deleted));

class _SilentDisk implements core.DiskTransport {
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

/// Диск отвечает 500 — ошибка API (не сеть) → фаза error → красная сфера.
class _BrokenDisk implements core.DiskTransport {
  @override
  Future<Uint8List?> get() async => throw DiskApiError(500, 'boom');
  @override
  Future<void> put(Uint8List d) async {}
  @override
  Future<String?> sha() async => throw DiskApiError(500, 'boom');
}

Future<List<ConnectivityResult>> _wifi() async =>
    const [ConnectivityResult.wifi];

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late SyncOrchestrator orch;
  late _SilentDisk _disk;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
    _disk = _SilentDisk();
    await session.setMk(_mk);
    orch = SyncOrchestrator(
      db: db,
      session: session,
      diskToken: () async => 'DISK-TOK',
      onTokenExpired: () async {},
      transportFactory: (t, p) => _disk,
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

  Future<void> pumpTree(WidgetTester tester, Widget w) =>
      tester.pumpWidget(UncontrolledProviderScope(
          container: container, child: MaterialApp(home: w)));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('trash page lists deleted notes and restores them',
      (tester) async {
    const live = '01LIVE000000000000000000L1';
    const gone = '02GONE000000000000000000G1';
    await seed(dao, live, 'живая');
    await seed(dao, gone, 'в корзине', deleted: true);
    await pumpTree(tester, const TrashScreen());
    await settle(tester);
    // удалённая заметка ВИДНА в корзине (главная страница не показывала)
    expect(find.byKey(Key('trash-$gone')), findsOneWidget);
    expect(find.text('живая'), findsNothing);
    // пиктограмма восстановления есть
    expect(find.byIcon(Icons.restore), findsOneWidget);
    // тап по restore: заметка выходит из корзины (deleted=false в drift)
    await tester.tap(find.byIcon(Icons.restore));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 25));
      final r = await (db.select(db.items)
            ..where((t) => t.id.equals(gone)))
          .getSingle();
      if (core.unsealNote(gone, _mk, r.bodyEnvelopeB64).meta['deleted'] ==
          false) break;
    }
    final row = await (db.select(db.items)
          ..where((t) => t.id.equals(gone)))
        .getSingle();
    expect(core.unsealNote(gone, _mk, row.bodyEnvelopeB64).meta['deleted'],
        isFalse,
        reason: 'restore must clear deleted flag');
    expect(find.byKey(Key('trash-$gone')), findsNothing);
    expect(find.byKey(const Key('trash-empty-state')), findsOneWidget);
    // restore дёргает scheduleSoon(2с) — дать таймеру сгореть до конца теста
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
  });

  testWidgets('status bar: count, size, phase + green sphere after sync ok',
      (tester) async {
    await seed(dao, '01SB0000000000000000000S1', 'одна');
    await container.read(notesProvider.notifier).refresh();
    await pumpTree(tester, SyncStatusBar(connectivity: _wifi));
    await settle(tester);
    // успешный цикл ПОСЛЕ подписки на статус (broadcast-стрим) → зелёная
    await orch.syncNow();
    await settle(tester);
    expect(find.byKey(const Key('sync-status-bar')), findsOneWidget);
    expect(find.textContaining('1 заметка'), findsOneWidget);
    final icon = tester.widget<Icon>(find.byIcon(Icons.circle));
    // v1.8.1 (UI/UX рой C2): семантический зелёный по brightness (light —
    // #2E7D32, проходит 3:1 на белом canvas)
    expect(icon.color, const Color(0xFF2E7D32));
  });

  testWidgets('status bar: red sphere when disk sync failed', (tester) async {
    // оркестратор с умирающим диском: ошибка цикла → красная сфера
    final bad = SyncOrchestrator(
      db: db,
      session: session,
      diskToken: () async => 'DISK-TOK',
      onTokenExpired: () async {},
      transportFactory: (t, p) => _BrokenDisk(),
      checkConnectivity: () async => const [ConnectivityResult.wifi],
      connectivityChanges: () => const Stream.empty(),
    );
    addTearDown(bad.dispose);
    final c2 = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      orchestratorProvider.overrideWithValue(bad),
    ]);
    addTearDown(c2.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c2,
        child: MaterialApp(home: SyncStatusBar(connectivity: _wifi))));
    await settle(tester);
    await bad.syncNow();
    await settle(tester);
    final icon = tester.widget<Icon>(find.byIcon(Icons.circle));
    // v1.8.1: red — это cs.error темы (light #C93B3B)
    final cctx = tester.element(find.byIcon(Icons.circle));
    expect(icon.color, Theme.of(cctx).colorScheme.error);
  });

  testWidgets('status bar: gray sphere in airplane mode', (tester) async {
    await pumpTree(tester, SyncStatusBar(
        connectivity: () async => const [ConnectivityResult.none]));
    await settle(tester);
    final icon = tester.widget<Icon>(find.byIcon(Icons.circle));
    // v1.8.1: gray — cs.onSurfaceVariant
    final cctx = tester.element(find.byIcon(Icons.circle));
    expect(icon.color, Theme.of(cctx).colorScheme.onSurfaceVariant);
  });

  testWidgets('undo snackbar in list lasts 2s and then vanishes', (tester) async {
    await seed(dao, '01UNDO00000000000000000U1', 'удоли');
    await pumpTree(tester, const ShellScreen());
    await settle(tester);
    // тап по корзине строки
    await tester.tap(find.byKey(const Key('row-trash-01UNDO00000000000000000U1')));
    await settle(tester);
    final sb = tester
        .widget<SnackBar>(find.byKey(const Key('trash-undo-snackbar')));
    expect(sb.duration, const Duration(seconds: 2));
    // через 3 с банера быть не должно (ни самого снакбара, ни таймера-страховки)
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.byKey(const Key('trash-undo-snackbar')), findsNothing);
  });

  testWidgets('pull-to-refresh triggers syncNow and re-reads local db',
      (tester) async {
    await seed(dao, '01PULL00000000000000000P1', 'потяни');
    await pumpTree(tester, const ShellScreen());
    await settle(tester);
    expect(find.byKey(const Key('notes-refresh')), findsOneWidget);
    final refresh = tester.widget<RefreshIndicator>(
        find.byKey(const Key('notes-refresh')));
    // вызов onRefresh = синхронизация (SilentDisk молчит 200) + refresh()
    await refresh.onRefresh();
    await settle(tester);
    // заметка на месте — локальная БД перечитана без ошибок
    expect(find.byKey(const Key('note-01PULL00000000000000000P1')),
        findsOneWidget);
  });
}
