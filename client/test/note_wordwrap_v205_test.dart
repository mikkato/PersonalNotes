// v2.0.5: автоперенос строки в редакторе заметки (CodeEditor wordWrap: true).
// Длинная однострочная заметка в режиме правки должна переноситься по границе
// экрана: без горизонтального скролла и с сохранёнными номерами строк.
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
import 'package:re_editor/re_editor.dart';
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

  // v2.0.5: открываем редактор сразу в режиме правки (startEditing: true).
  Future<void> pumpEditorEditing(WidgetTester tester, String nid) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: EditorScreen(noteId: nid, startEditing: true))));
    await tester.pumpAndSettle();
  }

  // dispose редактора пишет через оркестратор НАСТОЯЩИМ таймером (MAJOR-1
  // flush в ui_android_test) — гасим унос реальных таймеров тем же паттерном.
  Future<void> drainEditor(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(const SizedBox());
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  }

  testWidgets('длинная строка переносится: нет горизонтального скролла в редакторе',
      (tester) async {
    const nid = '01LONGWORDWRAPNOTE00000001';
    // Одна очень длинная строка (без \n) — переносит её на десятки строк,
    // заведомо выше тестового вьюпорта 800x600.
    final longLine = ('слова ' * 400).trim();
    await seed(dao, nid, longLine.trim());
    await pumpEditorEditing(tester, nid);

    // Редактор на экране есть.
    expect(find.byType(CodeEditor), findsOneWidget);

    // v2.0.5: при wordWrap: true re_editor не строит горизонтальный
    // _CodeScrollable — все Scrollable внутри CodeEditor только вертикальные.
    final scrollables = find.descendant(
        of: find.byType(CodeEditor), matching: find.byType(Scrollable));
    expect(scrollables, findsWidgets);
    for (final element in scrollables.evaluate()) {
      final axis = (element.widget as Scrollable).axisDirection;
      expect(axis == AxisDirection.down || axis == AxisDirection.up, isTrue,
          reason: 'редактор не должен прокручиваться по горизонтали');
    }

    // Текст действительно перенесён: вертикальное содержимое заведомо выше
    // вьюпорта (одна физическая строка не дала бы прокрутки по вертикали).
    final vertical = tester.state<ScrollableState>(find.descendant(
        of: find.byType(CodeEditor),
        matching: find.byWidgetPredicate((w) =>
            w is Scrollable && w.axisDirection == AxisDirection.down),
        matchRoot: true));
    expect(vertical.position.maxScrollExtent, greaterThan(0),
        reason: 'длинная строка должна перенестись на несколько строк');
    expect(vertical.position.pixels, 0.0,
        reason: 'offset вертикального скролла на старте = 0');
    await drainEditor(tester);
  });

  testWidgets('номера строк остаются при включённом автопереносе',
      (tester) async {
    const nid = '01WORDWRAPLINENOS000000001';
    await seed(dao, nid, ('длинная строка заметки для переноса ' * 40).trim());
    await pumpEditorEditing(tester, nid);

    // Индикатор (номера строк + chunk-индикатор) остался в редакторе.
    expect(find.byType(DefaultCodeLineNumber), findsOneWidget);
    expect(find.byType(DefaultCodeChunkIndicator), findsOneWidget);
    // Индикатор реально отрисован слева от поля (ширина номеров строк).
    final ind = tester.getRect(find
        .descendant(of: find.byType(CodeEditor),
            matching: find.byType(DefaultCodeLineNumber)));
    final screen = tester.getRect(find.byType(Scaffold));
    expect(ind.left, greaterThanOrEqualTo(screen.left));
    expect(ind.width, greaterThan(0));
    await drainEditor(tester);
  });

  testWidgets('короткая заметка: редактор без горизонтального скролла тоже ок',
      (tester) async {
    const nid = '01SHORTWRAPCHECK000000001';
    await seed(dao, nid, 'короткая заметка');
    await pumpEditorEditing(tester, nid);
    final scrollables = find.descendant(
        of: find.byType(CodeEditor), matching: find.byType(Scrollable));
    for (final element in scrollables.evaluate()) {
      final axis = (element.widget as Scrollable).axisDirection;
      expect(axis == AxisDirection.down || axis == AxisDirection.up, isTrue);
    }
    expect(find.byType(DefaultCodeLineNumber), findsOneWidget);
    await drainEditor(tester);
  });
}
