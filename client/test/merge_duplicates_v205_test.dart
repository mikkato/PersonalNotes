/// v2.0.5: локальное слияние дубликатов на экране «Похожие заметки».
/// Unit: mergePairText (чистая функция, без LLM). Widget: экран находит пару,
/// «Слить» → предпросмотр → «Слить и удалить оригиналы» → новая заметка +
/// оригиналы в корзине + снэк.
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
import 'package:personalnotes/llm/dedup.dart';
import 'package:personalnotes/llm/llm_settings.dart';
import 'package:personalnotes/state/providers.dart';
import 'package:personalnotes/ui/screens/duplicates_screen.dart';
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

Future<void> seed(Dao dao, String id, String title, String text) async {
  final env = core.sealNote(id, _mk, text, metaOf(title));
  await dao.upsertDecrypted(
      id: id,
      kind: 'note',
      envelopeB64: env,
      openMeta: {'pinned': false},
      version: 1,
      syncedVersion: 1,
      updatedAt: '2026-01-01T00:00:00.000Z',
      dirty: false,
      text: text,
      meta: metaOf(title));
}

// пара с одинаковым набором токенов (FTS-запрос — AND слов, поэтому каждый
// топ-слово должно встречаться в обеих), разный порядок абзацев: jaccard=1.0
const aText =
    'Отчёт по продажам\n\nподготовить и отправить в бурсервис до пятницы';
const bText =
    'Отчёт по продажам\n\nв бурсервис подготовить и отправить до пятницы';

void main() {
  // ---------- unit: mergePairText ----------
  group('mergePairText (v2.0.5)', () {
    test('полный дубль: дубли абзацев не попадают, заголовок один', () {
      final a = 'Список покупок\n\nмолоко и хлеб\n\nсвечи зажигания';
      final b = 'Список покупок\n\nмолоко и хлеб\n\nсвечи зажигания';
      final m = mergePairText(a, b);
      expect(m.split('\n\n'), ['Список покупок', 'молоко и хлеб', 'свечи зажигания']);
    });

    test('полный дубль с шумом формата: trim/lowercase/пробелы', () {
      final a = 'Итоги\n\nПервый   абзац текста';
      final b = 'ИТОГИ\n\n  первый абзац текста  ';
      // нормализация совпала → из b ничего не добавилось, вид a сохранён
      expect(mergePairText(a, b), 'Итоги\n\nПервый   абзац текста');
      expect(mergePairText(a, b).split('\n\n').length, 2);
    });

    test('частичное пересечение: уникальные абзацы второй дописываются', () {
      final a = 'Командировка в Казань\n\nпоезд в четверг вечером\n\nгостиница у центра';
      final b = 'Командировка в Казань\n\nгостиница у центра\n\nвзять зарядку и пауэрбанк';
      final m = mergePairText(a, b);
      expect(m, 'Командировка в Казань\n\nпоезд в четверг вечером\n\n'
          'гостиница у центра\n\nвзять зарядку и пауэрбанк');
    });

    test('заголовок — первая строка более длинной заметки', () {
      final a = 'Короткий заголовок\n\nтело первое';
      final b = 'Заголовок длиннее и увесистей\n\nтело второе';
      final m = mergePairText(a, b);
      expect(m.split('\n\n').first, 'Заголовок длиннее и увесистей');
      expect(m, contains('тело первое'));
      expect(m, contains('тело второе'));
    });

    test('регистр/пробелы при сравнении: ABSTRAKТ == абстракт нет, но case-insensitive', () {
      final a = 'Тема\n\nОдин И Два';
      final b = 'тема\n\nодин и два';
      expect(mergePairText(a, b).split('\n\n'), ['Тема', 'Один И Два']);
    });
  });

  // ---------- widget: экран с реальным DAO ----------
  _ensureSqliteLib();
  late AppDatabase db;
  late Dao dao;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = Dao(db);
    final session = MkSession(memStore: {})..mkOverrideForTest(_mk);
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

  testWidgets('Слить пару: новая заметка, оригиналы в корзине, снэк',
      (tester) async {
    const idA = '01MDUPA0000000000000000A1';
    const idB = '01MDUPB0000000000000000B1';
    await seed(dao, idA, 'Отчёт A', aText);
    await seed(dao, idB, 'Отчёт B', bText);
    SharedPreferences.setMockInitialValues({});
    await dao.metaSet('pn_account', 'default');
    await container.read(notesProvider.notifier).refresh();

    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: DuplicatesScreen())));

    await tester.runAsync(() async {
      // детектор крутится post-frame с реальными future'ами drift
      Future<void> settle() async {
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          await Future<void>.delayed(const Duration(milliseconds: 10));
          if (find.byKey(const Key('dupm-merge-$idA-$idB')).evaluate().isNotEmpty ||
              find.byKey(const Key('dup-empty')).evaluate().isNotEmpty) return;
        }
      }

      await settle();
      final mergeBtn = find.byKey(Key('dupm-merge-$idA-$idB'));
      expect(mergeBtn, findsOneWidget,
          reason: 'экран не показал пару со слитой кнопкой');

      await tester.tap(mergeBtn);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byKey(const Key('dupm-merge-confirm')).evaluate().isNotEmpty) break;
      }
      // предпросмотр объединённого текста в диалоге
      expect(find.textContaining('Предпросмотр'), findsOneWidget);
      expect(find.textContaining('в бурсервис подготовить и отправить'),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('dupm-merge-confirm')));

      // дождаться снэка (создание + два moveToTrash + refresh через drift)
      var snacked = false;
      for (var i = 0; i < 150 && !snacked; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        snacked =
            find.text('Слито, оригиналы в корзине').evaluate().isNotEmpty;
      }
      expect(snacked, isTrue, reason: 'снэк о слиянии не появился');

      // проверка БД: оригиналы помечены удалёнными, новая заметка жива
      Future<({String text, Map meta})?> rowOf(String id) async {
        final rows =
            await (db.select(db.items)..where((t) => t.id.equals(id))).get();
        if (rows.isEmpty) return null;
        return core.unsealNote(id, _mk, rows.single.bodyEnvelopeB64);
      }

      expect((await rowOf(idA))!.meta['deleted'], isTrue);
      expect((await rowOf(idB))!.meta['deleted'], isTrue);
      final all = await (db.select(db.items)
            ..where((t) => t.kind.equals('note')))
          .get();
      final fresh = all.firstWhere((r) => r.id != idA && r.id != idB);
      final merged = core.unsealNote(fresh.id, _mk, fresh.bodyEnvelopeB64);
      expect(merged.meta['deleted'], isFalse);
      // тело a целиком + уникальный по нормализации абзац из b
      expect(merged.text, contains('подготовить и отправить в бурсервис'));
      expect(merged.text, contains('в бурсервис подготовить и отправить'));

      // гасим таймеры оркестратора до закрытия БД (паттерн ui_android_test)
      await tester.pumpWidget(const SizedBox());
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  });
}
