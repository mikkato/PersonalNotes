/// Android UI-polish tests (docs/UI_ANDROID_BEST_PRACTICES.md):
/// 1. M3 ThemeSeed 0xFF2F6FED + AMOLED canvas #000 + text cap #E6E6E9.
/// 4. swipe/long-press trash → undo snackbar restores the note.
/// 3. sticky «Закреплённые» header renders when a pinned note exists.
/// 5. editor markdown toolbar exists and rides above the IME area.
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
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/main.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/theme/app_theme.dart';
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

Map<String, dynamic> metaOf(String title, {bool pinned = false}) => {
      'title': title,
      'tags': <String>[],
      'pinned': pinned,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

Future<void> seed(Dao dao, String id, String title,
    {bool pinned = false}) async {
  final env = core.sealNote(id, _mk, title, metaOf(title, pinned: pinned));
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
      meta: metaOf(title, pinned: pinned));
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
      // v1.7.3: LLM-настройки на мем-сторе — без плагина secure storage
      llmSettingsStoreProvider
          .overrideWithValue(LlmSettingsStore(memStore: {})),
    ]);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<void> pumpList(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'x@y.z');
    await container.read(notesProvider.notifier).refresh();
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          restorationScopeId: 'pn',
          theme: AppTheme.light(),
          home: NotesListScreen(onSelect: (_) {}),
        )));
    await tester.pumpAndSettle();
  }

  // ---------- item 1: theme tokens ----------
  test('M3 token table: seed, AMOLED #000 canvas, text caps', () {
    final light = AppTheme.light();
    final dark = AppTheme.dark();
    final amoled = AppTheme.amoled();
    expect(AppTheme.seed, const Color(0xFF2F6FED));
    expect(light.useMaterial3, isTrue);
    expect(light.colorScheme.primary, const Color(0xFF2F6FED));
    expect(light.scaffoldBackgroundColor, const Color(0xFFF7F7F5));
    // dark text never above #E6E6E9 (halation cap)
    expect(dark.colorScheme.onSurface, const Color(0xFFE6E6E9));
    expect(dark.scaffoldBackgroundColor, const Color(0xFF17171A));
    // AMOLED: pure black canvas + near-black containers, no tint/shadows
    expect(amoled.scaffoldBackgroundColor, const Color(0xFF000000));
    expect(amoled.colorScheme.surfaceContainerLow,
        const Color(0xFF0C0C0E));
    expect(amoled.colorScheme.surfaceContainerHigh,
        const Color(0xFF161619));
    expect(amoled.cardTheme.shadowColor, Colors.transparent);
    // PersonalNotesApp must actually wire the amoled scheme as darkTheme
  });

  testWidgets('amoled setting switches MaterialApp darkTheme canvas to #000',
      (tester) async {
    SharedPreferences.setMockInitialValues({'theme': 'amoled'});
    await tester.pumpWidget(appScope(db));
    await tester.pump(const Duration(milliseconds: 100));
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.themeMode, ThemeMode.dark); // amoled maps to dark + amoled scheme
    expect(app.darkTheme?.scaffoldBackgroundColor, const Color(0xFF000000));
    expect(app.theme?.colorScheme.primary, const Color(0xFF2F6FED));
  });

  // ---------- item 3: sticky pinned header + row metrics ----------
  testWidgets('pinned section shows sticky «Закреплённые» header',
      (tester) async {
    await seed(dao, '01PIN000000000000000000H1', 'Важное', pinned: true);
    await seed(dao, '01REG000000000000000000H2', 'Обычное');
    await pumpList(tester);
    expect(find.text('Закреплённые'), findsOneWidget);
    expect(find.byType(SliverPersistentHeader), findsOneWidget);
    // untitled rule: empty title renders «Без названия» italic — title here
    // is non-empty, rows must show it
    expect(find.text('Важное'), findsOneWidget);
    // row minHeight 68dp (brief §2.1)
    final box = tester.renderObject<RenderBox>(find.byKey(Key('note-01REG000000000000000000H2')));
    expect(box.size.height, greaterThanOrEqualTo(kRowMinHeight));
  });

  // ---------- item 4: trash + undo via the long-press duplicate path ------
  testWidgets('trash action (menu-duplicate of swipe) → undo snackbar restores',
      (tester) async {
    const nid = '01UNDO000000000000000000U1';
    await seed(dao, nid, 'К удалению');
    await pumpList(tester);
    // swipe path is covered by the same handlers; menu path is the testable
    // a11y duplicate (brief §2.2: swipe must not be the only way)
    await tester.longPress(find.byKey(Key('note-$nid')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('menu-trash')), findsOneWidget);
    // everything DB-touched runs inside runAsync: fake-async starves drift's
    // native-thread replies (same pattern as fixes_test MAJOR-1)
    await tester.runAsync(() async {
      await tester.tap(find.byKey(Key('menu-trash')));
      var trashed = false, restored = false;
      for (var i = 0; i < 60 && !trashed; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final row = await (db.select(db.items)
              ..where((tbl) => tbl.id.equals(nid)))
            .getSingle();
        trashed = core.unsealNote(nid, _mk, row.bodyEnvelopeB64).meta['deleted'] == true;
      }
      expect(trashed, isTrue, reason: 'menu trash did not persist');
      // let the snackbar slide fully in before tapping undo
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byKey(Key('trash-undo-snackbar')), findsOneWidget);
      await tester.tap(find.text('Отменить'));
      for (var i = 0; i < 60 && !restored; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final row = await (db.select(db.items)
              ..where((tbl) => tbl.id.equals(nid)))
            .getSingle();
        restored = core.unsealNote(nid, _mk, row.bodyEnvelopeB64).meta['deleted'] == false;
      }
      expect(restored, isTrue, reason: 'undo did not restore the note');
    });
  });

  testWidgets('pin toggle via long-press menu persists pinned=true',
      (tester) async {
    const nid = '01PNMENU00000000000000P1';
    await seed(dao, nid, 'К закреп');
    await pumpList(tester);
    await tester.longPress(find.byKey(Key('note-$nid')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(Key('menu-pin')));
      var pinned = false;
      for (var i = 0; i < 60 && !pinned; i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final row = await (db.select(db.items)
              ..where((tbl) => tbl.id.equals(nid)))
            .getSingle();
        pinned = core.unsealNote(nid, _mk, row.bodyEnvelopeB64).meta['pinned'] == true;
      }
      expect(pinned, isTrue, reason: 'menu pin did not persist');
    });
  });

  // ---------- item 2/5: editor PopScope + IME toolbar ----------
  testWidgets('editor has PopScope + markdown toolbar above bottom insets',
      (tester) async {
    const nid = '01EDITOOL0000000000000E1';
    await seed(dao, nid, 'правка');
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: EditorScreen(noteId: nid, startEditing: true))));
    await tester.pumpAndSettle();
    // PopScope<Object?> — exact byType(PopScope) wouldn't match the generic
    // instantiation, so predicate-match the raw type.
    expect(
        find.byWidgetPredicate((w) =>
            w is PopScope && w.canPop == true),
        findsOneWidget);
    // markdown toolbar buttons render (bold/italic/list/…)
    expect(find.byTooltip('Жирный'), findsOneWidget);
    expect(find.byTooltip('Курсив'), findsOneWidget);
    expect(find.byTooltip('Чек-лист'), findsOneWidget);
    // toolbar sits at the very bottom of the screen (AnimatedContainer there;
    // viewInsets padding is 0 without IME in tests, position proves docking)
    final tb = tester.getRect(find.byTooltip('Жирный'));
    final screen = tester.getRect(find.byType(Scaffold));
    expect(tb.bottom, lessThanOrEqualTo(screen.bottom + 0.5));
    // MAJOR-1 flush in dispose writes via the orchestrator (real timers) —
    // unmount + drain inside runAsync before tearDown closes the DB.
    await tester.runAsync(() async {
      await tester.pumpWidget(const SizedBox());
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  });

  testWidgets('list has restorationId for scroll restore (§5.3)',
      (tester) async {
    // UX-4: an empty list now renders the empty-state, so seed one row to
    // keep asserting on the real CustomScrollView.
    await seed(dao, '01REST000000000000000000R1', 'Для restoration');
    await pumpList(tester);
    final svc = tester.widget<CustomScrollView>(find.byKey(Key('notes-list')));
    expect(svc.restorationId, 'noteList');
  });

  // ---------- UX-4: empty states ----------
  testWidgets('empty list shows «Заметок пока нет» with hint',
      (tester) async {
    await pumpList(tester); // no notes seeded
    expect(find.byKey(Key('notes-empty')), findsOneWidget);
    expect(find.text('Заметок пока нет'), findsOneWidget);
    expect(find.text('Создайте первую заметку кнопкой внизу справа'),
        findsOneWidget);
  });

  testWidgets('empty search shows «Ничего не найдено» + reset filters',
      (tester) async {
    await seed(dao, '01FILT000000000000000000F1', 'Что-то');
    await pumpList(tester);
    await tester.enterText(find.byKey(Key('search-field')), 'йцукен-нет');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
    await tester.tap(find.byKey(Key('empty-reset-filters')));
    await tester.pumpAndSettle();
    // filters reset: the seeded note row is back in the tree
    expect(find.byKey(Key('note-01FILT000000000000000000F1')), findsOneWidget);
  });
}
