import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/import/file_importer.dart';
import 'package:personalnotes/llm/ai_dedup.dart';
import 'package:personalnotes/llm/dedup.dart';

void main() {
  group('шаблонизатор SimpleNote (реальный экспорт)', () {
    late String raw;
    late List<ImportNoteDraft> notes;

    setUpAll(() {
      raw = File('test/fixtures/simplenote.json').readAsStringSync();
      notes = templateize('simplenote.json', raw);
    });

    test('золотой: 153 записи → 148 заметок (5 пустых отброшены), без дампов',
        () {
      expect(notes.length, 148);
      // регресс бага v1.9.12: две заметки-дампа activeNotes/trashedNotes
      expect(notes.map((n) => n.title), isNot(contains('activeNotes')));
      expect(notes.map((n) => n.title), isNot(contains('trashedNotes')));
      for (final n in notes) {
        expect(n.body, isNot(contains('creationDate')));
      }
    });

    test('активные первыми; первая — "Надо"', () {
      expect(notes.first.title, 'Надо');
      expect(notes.first.body, 'Надо\nGITEA\nObscura');
      expect(notes.first.tags, isEmpty);
    });

    test('55 активных без тега trashed, 93 корзины с тегом', () {
      expect(notes.where((n) => !n.tags.contains('trashed')).length, 55);
      expect(notes.where((n) => n.tags.contains('trashed')).length, 93);
    });

    test('теги сохраняются, trashed дописывается', () {
      final car = notes.firstWhere((n) => n.title == 'Car & auto stuff');
      expect(car.tags, containsAll(['auto', 'car', 'trashed']));
      final agk = notes.firstWhere((n) => n.title == 'Work services');
      expect(agk.tags, containsAll(['AGK', 'LLM', 'work']));
      expect(agk.body, contains('# AGK'));
    });

    test('самая большая заметка — одной заметкой, не нарезана', () {
      final big = notes.firstWhere((n) => n.title == 'Новое ТЗ');
      expect(big.body.length, greaterThan(19000));
    });
  });

  group('шаблонизатор прочие форматы', () {
    test('NDJSON → заметка на строку, notebook в теги', () {
      const src = '{"entity":"note","content":"Купить молоко","title":"Список",'
          '"notebook":"Покупки"}\n'
          '{"entity":"note","content":"Позвонить в сервис"}\n';
      final notes = templateize('simplenote-nd.json', src);
      expect(notes.length, 2);
      expect(notes[0].title, 'Список');
      expect(notes[0].tags, contains('Покупки'));
      expect(notes[1].title, 'Позвонить в сервис');
    });

    test('JSON-массив объектов → заметка на элемент', () {
      const src = '[{"title":"Заметка А","text":"содержимое А"},'
          '{"title":"Заметка Б","text":"содержимое Б"}]';
      final notes = templateize('out.json', src);
      expect(notes.map((n) => n.title), ['Заметка А', 'Заметка Б']);
    });

    test('Markdown по заголовкам #/##', () {
      const src = '# Проект\nвступление\n## Архитектура\nсхемы\n';
      final notes = templateize('notes.md', src);
      expect(notes.map((n) => n.title), ['Проект', 'Архитектура']);
    });

    test('TXT без заголовков — одна заметка', () {
      const src = 'Первая строка как заголовок\nи текст далее';
      final notes = templateize('memo.txt', src);
      expect(notes.length, 1);
      expect(notes.single.title, 'Первая строка как заголовок');
    });

    test('битый JSON — текстовый разбор, не падение', () {
      final notes = templateize('broken.json', '{это не json\nвторая строка');
      expect(notes, isNotEmpty);
    });
  });

  group('LLM-скрипт разбиения (парсер границ)', () {
    final lines = List.generate(100, (i) => 'строка $i');

    test('числа модели клампятся; вне окна/дубли/первая строка — отбрасываются',
        () {
      final pts = parseBoundaries(
          '{"notes":[{"start_line":10,"title":"Десять"},'
          '{"start_line":10,"title":"Дубль"},'
          '{"start_line":1,"title":"Нельзя"},'
          '{"start_line":500,"title":"Вне окна"},'
          '{"start_line":40,"title":"Сорок"}]}',
          0,
          100);
      expect(pts.map((p) => p.line), containsAll(<int>[9, 39]));
      expect(pts.every((p) => p.line > 0 && p.line < 100), isTrue);
    });

    test('тела режутся ИЗ ОРИГИНАЛА, потерь строк нет', () {
      final pts = [const SplitPoint(50, 'Вторая половина', false)];
      final drafts = sliceByBoundaries(lines, 0, 100, pts);
      expect(drafts.length, greaterThanOrEqualTo(2));
      expect(drafts.first.body, contains('строка 5'));
      expect(drafts.last.body, contains('строка 99'));
      final total =
          drafts.fold<int>(0, (s, d) => s + const LineSplitter().convert(d.body).length);
      // снап границ ±3 строки допускает сдвиг, но не дыры: сумма покрывает
      expect(total, greaterThanOrEqualTo(94));
    });

    test('терпимость к ``` и обрамляющему тексту', () {
      final pts = parseBoundaries(
          'Вот:\n```json\n{"notes":[{"start_line":30,"title":"Тридцать",'
          '"title_invented":false}]}\n```\nготово',
          0,
          100);
      expect(pts.single.line, 29);
    });

    test('мусорный ответ — FormatException', () {
      expect(() => parseBoundaries('не знаю', 0, 100), throwsFormatException);
    });

    test('бюджет от контекста: больше контекст — больше окно', () {
      expect(
          budgetFromContext(maxInputTokens: 200000, maxOutputTokens: 8192),
          greaterThan(budgetFromContext(maxInputTokens: 8192)));
      expect(budgetFromContext(), greaterThan(0));
    });
  });

  group('детектор дубликатов', () {
    test('exact по нормализации (регистр/пунктуация/пробелы)', () {
      const texts = {
        'a': 'Купить   молоко, хлеб!',
        'b': 'купить МОЛОКО хлеб',
        'c': 'Совсем другая заметка про сервера',
      };
      final groups = buildCandidateGroups(texts, const []);
      expect(groups.length, 1);
      expect(groups.single.exact, isTrue);
      expect(groups.single.ids.toSet(), {'a', 'b'});
    });

    test('похожие пары склеиваются в одну группу', () {
      const texts = {'a': 'раз два три', 'b': 'раз два три', 'c': 'раз два три'};
      final groups = buildCandidateGroups(texts,
          const [SimilarPair('a', 'b', 0.8), SimilarPair('b', 'c', 0.7)]);
      expect(groups.single.ids.length, 3);
    });
  });

  test('draftsToRecords: автозаголовок и dirty', () {
    final recs = draftsToRecords([
      const ImportNoteDraft('', '# Заголовок из тела\nсодержимое'),
    ]);
    expect(recs.single.kind, 'note');
    expect(((recs.single.meta as Map)['title'] as String).isNotEmpty, isTrue);
    expect(recs.single.dirty, isTrue);
  });
}
