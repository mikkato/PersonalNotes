// v1.9.8: диктовка — плавающая PTT-кнопка над полем редактора, видна только
// при enabled+установленной модели; hold → запись → транскрипция → вставка.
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
import 'package:personalnotes/speech/stt_settings_screen.dart';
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

  testWidgets('диктовка выключена — плавающей PTT-кнопки нет', (tester) async {
    SharedPreferences.setMockInitialValues({});
    mockSpeechChannel(tester);
    final nid = await seedNote('исходник');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stt-mic')), findsNothing);
  });

  testWidgets('включена + модель: PTT-кнопка над полем; hold → вставка',
      (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester, transcribed: 'купить молока');
    final nid = await seedNote('');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    // плавающая кнопка появилась над канвой редактора
    expect(find.byKey(const Key('stt-mic')), findsOneWidget);
    // hold: старт записи → отпускание → транскрипция → вставка
    final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('stt-mic'))));
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.up();
    await tester.pumpAndSettle();
    final ctl =
        tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    expect(ctl.text, contains('купить молока'));
  });

  testWidgets('нет установленной модели — PTT-кнопки нет', (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester, installed: false);
    final nid = await seedNote('исходник');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stt-mic')), findsNothing);
  });


  test('correctDictation: связь с LLM мертва — исходный текст + warning',
      () async {
    // 127.0.0.1:9 (discard) — соединение гарантированно отказывает
    final r = await correctDictation('http://127.0.0.1:9/v1', 'k', 'm',
        'купить молока');
    expect(r.text, 'купить молока');
    expect(r.warning, isNotNull);
    expect(r.warning, contains('вставлен исходный текст'));
  });

  test('correctDictation: пустой текст — без запроса и без warning',
      () async {
    final r =
        await correctDictation('http://127.0.0.1:9/v1', 'k', 'm', '   ');
    expect(r.text, '   ');
    expect(r.warning, isNull);
  });


  testWidgets('отключение тумблера на лету — PTT-кнопка исчезает',
      (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester);
    final nid = await seedNote('исходник');
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    heldContainer = container;
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            home: EditorScreen(noteId: nid, startEditing: true))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stt-mic')), findsOneWidget);
    // пользователь выключил диктовку в настройках — редактор подхватывает
    await container.read(sttSettingsProvider.notifier).setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stt-mic')), findsNothing);
  });


  testWidgets('замок выбора: locked — radio неактивны; unlock → смена '
      'модели; «По умолчанию» — фиксирует и блокирует', (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester);
    final container = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      mkSessionProvider.overrideWithValue(session),
    ]);
    heldContainer = container;
    addTearDown(container.dispose);
    // экран настроек диктовки требует канал pn/speech — уже замокан
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SttSettingsScreen())));
    await tester.pumpAndSettle();
    // по умолчанию замок закрыт
    expect(container.read(sttSettingsProvider).modelLocked, isTrue);
    final radio = find.byKey(const Key('stt-choose-gigaam-v3-ctc'));
    expect(tester.widget<RadioListTile<String>>(radio).onChanged, isNull);
    // «Смена модели» — radio активны
    await tester.tap(find.byKey(const Key('stt-unlock')));
    await tester.pumpAndSettle();
    expect(
        tester.widget<RadioListTile<String>>(radio).onChanged, isNotNull);
    // «По умолчанию» — снова блок
    await tester.tap(find.byKey(const Key('stt-lock')));
    await tester.pumpAndSettle();
    expect(container.read(sttSettingsProvider).modelLocked, isTrue);
    expect(tester.widget<RadioListTile<String>>(radio).onChanged, isNull);
  });


  testWidgets('регресс v1.9.10: серии PTT вставляют текст в каретку без '
      'перевода строки', (tester) async {
    SharedPreferences.setMockInitialValues({'stt.enabled': true});
    mockSpeechChannel(tester, transcribed: 'привет мир');
    final nid = await seedNote('исходник');
    await tester.pumpWidget(app(EditorScreen(noteId: nid, startEditing: true)));
    await tester.pumpAndSettle();
    final ctl =
        tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    // каретка в конец (atEnd) — раньше сюда вставлялось '\n'+текст
    ctl.selection = ctl.selection.copyWith(
        baseOffset: ctl.text.length, extentOffset: ctl.text.length);
    for (var round = 0; round < 2; round++) {
      final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(const Key('stt-mic'))));
      await tester.pump(const Duration(milliseconds: 700));
      await gesture.up();
      await tester.pumpAndSettle();
    }
    expect(ctl.text, 'исходникпривет мирпривет мир');
    expect(ctl.text.contains('\n'), isFalse);
  });

}
