// v1.7.7: строка статуса заметки в редакторе (размер/строки/символы + формат)
// и чистый предпросмотр markdown-заметок в списке.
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
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/editor_screen.dart';
import 'package:personalnotes/ui/screens/notes_list.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

Future<void> seed(Dao dao, String id, String text) async {
  final meta = metaOf(text.split('\n').first);
  final env = core.sealNote(id, _mk, text, meta);
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {},
      version: 1,
      syncedVersion: 1,
      updatedAt: '2026-01-01T00:00:00.000Z',
      dirty: false,
      text: text,
      meta: meta);
}

void main() {
  _ensureSqliteLib();
  late AppDatabase db;
  late Dao dao;
  late ProviderContainer container;
  late MkSession session;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
    session.mkOverrideForTest(_mk);
    container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
      llmSettingsStoreProvider.overrideWithValue(LlmSettingsStore(memStore: {})),
    ]);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<void> pumpEditor(WidgetTester tester, String nid) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: EditorScreen(noteId: nid))));
    await tester.pumpAndSettle();
  }

  testWidgets('просмотр: строка статуса с размером, строками, символами и форматом',
      (tester) async {
    const nid = '01NOTEWITHMDFORMAT000000001';
    await seed(dao, nid, '# План\n- задача одна\n- задача две');
    await pumpEditor(tester, nid);
    expect(find.byKey(const Key('note-stats-bar')), findsOneWidget);
    expect(find.text('Markdown'), findsOneWidget);
    expect(find.textContaining('строк'), findsOneWidget);
    expect(find.textContaining('символа'), findsOneWidget);
  });

  testWidgets('обычный текст помечен как «Обычный текст»', (tester) async {
    const nid = '01NOTEWITHPLAINTEXT00000001';
    await seed(dao, nid, 'просто текст заметки\nбез какой-либо разметки');
    await pumpEditor(tester, nid);
    expect(find.text('Обычный текст'), findsOneWidget);
    expect(find.text('Markdown'), findsNothing);
  });

  testWidgets('предпросмотр в списке без markdown-тегов', (tester) async {
    const nid = '01NOTEFORCLEANPREVIEW00001';
    await seed(dao, nid, '# План работ\nобычная строка предпросмотра');
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    await container.read(notesProvider.notifier).refresh();
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: NotesListScreen(onSelect: (_) {}))));
    await tester.pumpAndSettle();
    expect(find.textContaining('План работ'), findsWidgets);
    expect(find.textContaining('# План'), findsNothing);
  });
}
