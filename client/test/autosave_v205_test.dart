// v2.0.5: автосохранение редактора на всех путях выхода — усилие MAJOR-1:
// (1) pop-навигация до истечения 2с дебаунса (PopScope.onPopInvokedWithResult),
// (2) lifecycle paused/inactive (сворачивание),
// (3) hidden/detached (свайп из recents на Android — процесс может быть убит
//     без полного прохода paused→detached).
// Паттерн подъёма приложения скопирован с MAJOR-1 из test/fixes_test.dart.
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

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;
  late Map<String, String> mem;

  setUp(() {
    // редактор слушает sttSettingsProvider → SharedPreferences обязан быть
    // замокан (паттерн stt_dictation_test.dart)
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    mem = {};
    session = MkSession(memStore: mem);
    session.mkOverrideForTest(_mk);
  });
  tearDown(() async => db.close());

  Future<String> seedNote(String id, String text) async {
    await dao.upsertDecrypted(
        id: id,
        kind: 'note',
        envelopeB64: core.sealNote(id, _mk, text, metaOf(text)),
        openMeta: const {},
        version: 1,
        syncedVersion: 1,
        updatedAt: '2026-01-01T00:00:00.000Z',
        dirty: false,
        text: text,
        meta: metaOf(text));
    return id;
  }

  /// Заметка открыта вторым роутом (back-кнопка AppBar реально pop-ит).
  Future<void> pumpEditor(WidgetTester tester, ProviderContainer container,
      String nid) async {
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: Builder(builder: (context) => Scaffold(
                body: Center(
                    child: ElevatedButton(
                        onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                                builder: (_) => EditorScreen(
                                    noteId: nid, startEditing: true))),
                        child: const Text('открыть'))))))));
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    expect(find.byType(CodeEditor), findsOneWidget);
  }

  /// Реальный async: fire-and-forget drift-письмо должно реально исполниться
  /// (fake-async в testWidgets его бы заморозил). Как в MAJOR-1 fixes_test.
  Future<void> expectSaved(WidgetTester tester, String nid, String want) async {
    String? got;
    for (var i = 0; i < 100; i++) {
      final row = await (db.select(db.items)..where((t) => t.id.equals(nid)))
          .getSingle();
      got = core.unsealNote(nid, _mk, row.bodyEnvelopeB64).text;
      if (got == want) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(got, want);
  }

  /// re_editor 0.10 bug: startBlink() на Android/iOS планируют
  /// Future.delayed(100ms){value=true}, который НЕ отменяется в dispose —
  /// после выхода с редактора он будит уже утилизированный notifier и роняет
  /// тест «after completed». Пауза 150ms реального времени внутри runAsync
  /// consumo этот одноразовый колбэк, пока контроллер ещё жив.
  Future<void> swallowBlinkFuture() =>
      Future<void>.delayed(const Duration(milliseconds: 150));

  // ---------- ТЗ-1: pop (тап выхода/назад) < 2с после правки ----------
  testWidgets('v2.0.5: pop из правки до истечения дебаунса сохраняет текст',
      (tester) async {
    const nid = '01AUTOSVPOP0000000000001';
    await seedNote(nid, 'исходник');
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await pumpEditor(tester, container, nid);
    final ctl = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    await tester.runAsync(() async {
      // программная правка — тот же путь, что набор (listener → dirty)
      ctl.text = 'набрано и сразу back';
      await Future<void>.delayed(Duration.zero); // НЕ ждём 2с дебаунса
      await swallowBlinkFuture(); // погасить blink-Future при живом редакторе
      // back-кнопка AppBar → Navigator.pop: onPopInvokedWithResult+dispose
      // отрабатывают синхронно на pop(); dispose — внутри runAsync, как в
      // MAJOR-1 fixes_test (гасит реальный blink-таймер re_editor до конца теста)
      Navigator.of(tester.element(find.byType(EditorScreen))).pop();
      await tester.pumpWidget(const SizedBox());
      await expectSaved(tester, nid, 'набрано и сразу back');
    });
  });

  // ---------- ТЗ-2: сворачивание (paused) ----------
  testWidgets('v2.0.5: lifecycle paused до истечения дебаунса сохраняет текст',
      (tester) async {
    const nid = '01AUTOSVLFC0000000000001';
    await seedNote(nid, 'исходник');
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await pumpEditor(tester, container, nid);
    final ctl = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    await tester.runAsync(() async {
      ctl.text = 'свёрнули в фон';
      await Future<void>.delayed(Duration.zero);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await expectSaved(tester, nid, 'свёрнули в фон');
      await swallowBlinkFuture();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pumpAndSettle();
  });

  // ---------- ТЗ-3: hidden/detached (свайп из recents, kill без paused) ----------
  testWidgets('v2.0.5: hidden и detached сохраняют недобуференный текст',
      (tester) async {
    const nid = '01AUTOSVHID0000000000001';
    await seedNote(nid, 'исходник');
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    addTearDown(container.dispose);
    await pumpEditor(tester, container, nid);
    final ctl = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    await tester.runAsync(() async {
      // свайп из recents: paused не пришёл, но hidden/detached приходят
      ctl.text = 'задача убита свайпом';
      await Future<void>.delayed(Duration.zero);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await expectSaved(tester, nid, 'задача убита свайпом');
      await swallowBlinkFuture();
      // вернуть binding в resumed — валидная машина состояний detached→resumed
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pumpAndSettle();
  });
}