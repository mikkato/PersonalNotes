// v1.7.8: «Расшифровать» — баннер на главном + смена MK проверенным ключом.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/crypto/rekey.dart';
import 'package:personalnotes/crypto/session.dart';
import 'package:personalnotes/db/dao.dart';
import 'package:personalnotes/db/database.dart';
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/notes_list.dart';
import 'package:personalnotes/ui/widgets/rekey.dart';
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

final _mkRight = Uint8List.fromList(List.generate(32, (i) => i + 1));
final _mkWrong = Uint8List.fromList(List.generate(32, (i) => i + 100));

Map<String, dynamic> metaOf(String title) => {
      'title': title,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };

/// заметка, запечатанная mk (в БД лежит всегда один и тот же конверт)
Future<void> seedSealed(Dao dao, String id, String text, Uint8List mk) async {
  final meta = metaOf(text);
  final env = core.sealNote(id, mk, text, meta);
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

  ProviderContainer makeContainer(MkDerive derive) =>
      ProviderContainer(overrides: [
        databaseProvider.overrideWithValue(db),
        mkSessionProvider.overrideWithValue(session),
        llmSettingsStoreProvider.overrideWithValue(LlmSettingsStore(memStore: {})),
        rekeyServiceProvider.overrideWith((ref) => RekeyService(ref.read,
            derive: derive)
          // isolate-порты не живут в FakeAsync — в тестах проба синхронная
          ..opener = ((pairs, mk) async {
            var n = 0;
            for (final (id, env) in pairs) {
              try {
                core.unsealNote(id, mk, env);
                n++;
              } catch (_) {}
            }
            return n;
          })),
      ]);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    session = MkSession(memStore: {});
    session.mkOverrideForTest(_mkWrong); // «неверный» ключ сессии
    container = makeContainer((e, p) async => _mkWrong);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<void> pumpList(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('server_url', 'http://localhost');
    await dao.metaSet('email', 'right@x.z');
    container = makeContainer((e, p) async => _mkRight);
    container.read(emailProvider.notifier).state = 'right@x.z';
    await container.read(notesProvider.notifier).refresh();
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: NotesListScreen(onSelect: (_) {}))));
    await tester.pumpAndSettle();
  }

  test('rekey: неверный кандидат отвергнут, MK сессии не тронут', () async {
    await seedSealed(dao, '01NOTESEALEDWITHRIGHTKEY0001', 'секрет', _mkRight);
    container = makeContainer((e, p) async => _mkWrong);
    final r = await container.read(rekeyServiceProvider)
        .rekey(email: 'right@x.z', password: 'pw');
    expect(r, RekeyResult.rejected);
    expect(session.mk, _mkWrong);
  });

  test('rekey: проверенный кандидат становится MK, заметки читаемы', () async {
    await seedSealed(dao, '01NOTESEALEDWITHRIGHTKEY0002', 'секрет', _mkRight);
    container = makeContainer((e, p) async => _mkRight);
    final r = await container.read(rekeyServiceProvider)
        .rekey(email: 'Right@X.Z', password: 'pw');
    expect(r, RekeyResult.ok);
    expect(session.mk, _mkRight);
    // заметка после refresh читается
    final state = container.read(notesProvider);
    expect(state.notes.any((n) => n.undecryptable), isFalse);
    expect(state.notes.first.text, 'секрет');
    // email сохранён в нижнем регистре
    expect(await dao.metaGet('email'), 'right@x.z');
  });

  test('rekey: кандидат, открывающий МЕНЬШЕ текущего ключа, отвергнут '
      '(защита от понижения MK), состояние не тронуто', () async {
    // текущий MK сессии (_mkWrong из setUp) открывает две заметки;
    // кандидат (_mkRight) открывает только одну -> rejected, MK тот же.
    await seedSealed(dao, '01NOTESEALEDWITHRIGHTKEY000A', 'одна', _mkRight);
    await seedSealed(dao, '01NOTESEALEDWITHWRONGKEY000A', 'другая', _mkWrong);
    await seedSealed(dao, '01NOTESEALEDWITHWRONGKEY000B', 'третья', _mkWrong);
    container = makeContainer((e, p) async => _mkRight);
    final r = await container.read(rekeyServiceProvider)
        .rekey(email: 'right@x.z', password: 'pw');
    expect(r, RekeyResult.rejected);
    expect(session.mk, _mkWrong); // не заменён
    expect(await dao.metaGet('email'), isNot('right@x.z')); // email не переписан
  });

  testWidgets('баннер виден на нечитаемых и исчезает после расшифровки',
      (tester) async {
    await seedSealed(dao, '01NOTESEALEDWITHRIGHTKEY0003', 'секрет', _mkRight);
    await pumpList(tester);
    // текущий MK сессии — неверный: строка нечитаемая, баннер на месте
    expect(find.byKey(const Key('rekey-banner')), findsOneWidget);
    expect(find.byKey(const Key('rekey-open')), findsOneWidget);

    await tester.tap(find.byKey(const Key('rekey-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rekey-dialog')), findsOneWidget);

    await tester.enterText(
        find.byKey(const Key('rekey-password')), 'correct-pw');
    await tester.tap(find.byKey(const Key('rekey-submit')));
    // v1.7.9: проба кандидата идёт через compute (реальный isolate) —
    // пока он работает, крутится LinearProgressIndicator и pumpAndSettle
    // бы таймаутился. Докатываем до результата диалога polls-кадрами.
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.byKey(const Key('rekey-close')).evaluate().isNotEmpty ||
          find.byKey(const Key('rekey-error')).evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rekey-close')), findsOneWidget);
    await tester.tap(find.byKey(const Key('rekey-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rekey-banner')), findsNothing);
  });

  testWidgets('баннера нет, когда всё читается', (tester) async {
    session.mkOverrideForTest(_mkRight);
    await seedSealed(dao, '01NOTESEALEDWITHRIGHTKEY0004', 'ок', _mkRight);
    await pumpList(tester);
    expect(find.byKey(const Key('rekey-banner')), findsNothing);
  });
}
