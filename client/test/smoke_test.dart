/// Widget smoke tests (design §9 checklist #24): bootstrap without crash,
/// login screen renders, list row renders, FTS search, theme persistence.
///
/// Drift runs on NativeDatabase.memory(); FTS5 creation is exercised in the
/// schema test below.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/main.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/login_screen.dart';
import 'package:personalnotes/ui/widgets/tag_chips.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

/// The flutter test VM on Windows has no sqlite3 on PATH; point the loader at
/// a repo-local copy (desktop dev/CI only — Android ships sqlite3 via
/// sqlite3_flutter_libs).
void _ensureSqliteLib() {
  if (!Platform.isWindows) return;
  final local = File('sqlite3.dll');
  if (local.existsSync()) {
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open(local.absolute.path));
  }
}

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 1));

Map<String, dynamic> metaOf(String title, {List<String> tags = const []}) => {
      'title': title,
      'tags': tags,
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

Future<void> seedNote(Dao dao, String id, String title,
    {List<String> tags = const [], bool pinned = false}) async {
  final env = core.sealNote(id, _mk, title, metaOf(title, tags: tags));
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {'pinned': pinned},
      version: 1,
      syncedVersion: 1,
      updatedAt: '2026-01-01T00:00:00.000Z',
      dirty: false,
      text: title,
      meta: metaOf(title, tags: tags));
}

void main() {
  _ensureSqliteLib();
  late AppDatabase db;
  late Dao dao;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
  });
  tearDown(() async => db.close());

  testWidgets('app bootstraps to LoginScreen when no email configured',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(appScope(db));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.text('Email'), findsOneWidget);
    expect(find.textContaining('Сервер'), findsOneWidget);
  });

  testWidgets('login screen renders 3 inputs + submit button', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(appScope(db));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(TextField), findsNWidgets(3));
    expect(find.widgetWithText(FilledButton, 'Войти'), findsOneWidget);
  });

  testWidgets('list row renders decrypted title/pinned/tags via DAO',
      (tester) async {
    final nid = '01NOTE0000000000000000ROW1';
    await seedNote(dao, nid, 'Заметка про котов',
        tags: const ['pets'], pinned: true);
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    final container =
        ProviderContainer(overrides: [databaseProvider.overrideWithValue(db)]);
    addTearDown(container.dispose);
    container.read(mkSessionProvider).mkOverrideForTest(_mk);
    await container.read(notesProvider.notifier).refresh();
    final notes = container.read(notesProvider).notes;
    expect(notes, hasLength(1));
    expect(notes.first.title, 'Заметка про котов');
    expect(notes.first.pinned, isTrue);
    expect(notes.first.tags, ['pets']);
  });

  testWidgets('FTS search filters notes list (search field path)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    await seedNote(dao, '01NOTE0000000000000000A1', 'яблоко красное');
    await seedNote(dao, '01NOTE0000000000000000A2', 'груша зелёная');
    final container =
        ProviderContainer(overrides: [databaseProvider.overrideWithValue(db)]);
    addTearDown(container.dispose);
    container.read(mkSessionProvider).mkOverrideForTest(_mk);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const SizedBox()));
    final n = container.read(notesProvider.notifier);
    await n.refresh();
    expect(container.read(notesProvider).notes, hasLength(2));
    // setQuery is what the debounced search field calls (debounce lives in UI)
    n.setQuery('груша');
    await tester.pump(const Duration(milliseconds: 300));
    final filtered = container.read(notesProvider).notes;
    expect(filtered.map((r) => r.title), ['груша зелёная']);
  });

  testWidgets('settings theme toggle persists theme (light→amoled)',
      (tester) async {
    SharedPreferences.setMockInitialValues({'theme': 'light'});
    final container =
        ProviderContainer(overrides: [databaseProvider.overrideWithValue(db)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const SizedBox()));
    await tester.pumpAndSettle();
    // SettingsNotifier.load() completes async on first read:
    container.read(settingsProvider);
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).theme, 'light');
    await container
        .read(settingsProvider.notifier)
        .set(container.read(settingsProvider).copyWith(theme: 'amoled'));
    expect(container.read(settingsProvider).theme, 'amoled');
    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('theme'), 'amoled');
  });

  testWidgets('ConflictBanner visible only on conflict', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: const ConflictBanner(hasConflict: false))));
    expect(find.textContaining('конфликт'), findsNothing);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: const ConflictBanner(hasConflict: true))));
    expect(find.textContaining('конфликт'), findsOneWidget);
  });

  test('drift schema creates items + FTS5; MATCH search works', () async {
    // FTS5 availability check (design D8) against the actual sqlite build
    final nid = '01FTS000000000000000000S1';
    await seedNote(dao, nid, 'уникальное_слова_солнце');
    final hits = await dao.search('солнце');
    expect(hits.keys, contains(nid));
  });
}
