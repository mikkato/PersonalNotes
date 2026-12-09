// v1.9.7: диктовка — push-to-talk в редакторе: микрофон в тулбаре появляется
// только при enabled+модель, hold-жест → запись → транскрипция → вставка.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/speech/stt.dart';
import 'package:personalnotes/ui/screens/editor_screen.dart';
import 'package:re_editor/re_editor.dart';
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

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 3));

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

const _speechChannel = MethodChannel('pn/speech');

/// Мок нативного pn/speech: модель установлена, запись/транскрипция мгновенны.
void mockSpeechChannel(WidgetTester tester,
    {String transcribed = 'привет мир', bool installed = true}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_speechChannel, (call) async {
    switch (call.method) {
      case 'models':
        return [
          {
            'id': 'gigaam-v3-ctc',
            'title': 'GigaAM',
            'note': '',
            'approxMb': 120,
            'installed': installed,
            'bytes': 0,
          }
        ];
      case 'recordStart':
        return {'ok': true};
      case 'recordStop':
        return {'path': '/tmp/voice-test.wav', 'durationMs': 2000};
      case 'recordCancel':
        return true;
      case 'amplitude':
        return 0.3;
      case 'transcribe':
        return {'text': transcribed};
      case 'micPermission':
        return true;
      default:
        return null;
    }
  });
}

void main() {
  _ensureSqliteLib();
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Dao dao;
  late MkSession session;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
    session.mkOverrideForTest(_mk);
  });
  tearDown(() async => db.close());

  Future<String> seedNote(String text) async {
    final id = 'n1';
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

  ProviderContainer? heldContainer;

  Widget app(Widget child) {
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    heldContainer = container;
    addTearDown(container.dispose);
    return UncontrolledProviderScope(
        container: container, child: MaterialApp(home: child));
  }

  testWidgets('диктовка выключена — микрофона в тулбаре нет', (tester) async {
    SharedPreferences.setMockInitialValues({});
    mockSpeechChannel(tester);
    final nid = await seedNote('исходник');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.mic_none), findsNothing);
  });

  testWidgets('включена + модель: микрофон есть; hold → вставка расшифровки',
      (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester, transcribed: 'купить молока');
    final nid = await seedNote('');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    // микрофон появился
    expect(find.byIcon(Icons.mic_none), findsOneWidget);
    // тап по нему — строка push-to-talk
    await tester.tap(find.byIcon(Icons.mic_none));
    await tester.pump();
    expect(find.byKey(const Key('stt-bar')), findsOneWidget);
    // hold: старт записи → отпускание → транскрипция → вставка
    final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('stt-mic'))));
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.byKey(const Key('stt-status')), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    final ctl =
        tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    expect(ctl.text, contains('купить молока'));
  });

  testWidgets('отмена до записи — строка закрыта, текст не тронут',
      (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester, transcribed: 'не должно появиться');
    final nid = await seedNote('исходник');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.mic_none));
    await tester.pump();
    expect(find.byKey(const Key('stt-bar')), findsOneWidget);
    await tester.tap(find.byKey(const Key('stt-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stt-bar')), findsNothing);
    final ctl =
        tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    expect(ctl.text, contains('исходник'));
    expect(ctl.text, isNot(contains('не должно появиться')));
  });
}
