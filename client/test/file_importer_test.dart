import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/import/file_importer.dart';

void main() {
  group('шаблонизатор JSON', () {
    test('SimpleNote NDJSON → заметка на строку, notebook в теги', () {
      const src = '{"entity":"note","content":"Купить молоко","title":"Список",'
          '"notebook":"Покупки"}\n'
          '{"entity":"note","content":"Позвонить в сервис","title":"Звонок",'
          '"notebook":"Работа"}\n';
      final notes = templateize('simplenote.json', src);
      expect(notes.length, 2);
      expect(notes[0].title, 'Список');
      expect(notes[0].body, 'Купить молоко');
      expect(notes[0].tags, contains('Покупки'));
      expect(notes[1].title, 'Звонок');
    });

    test('JSON-массив объектов → заметка на элемент', () {
      const src = '[{"title":"Заметка А","text":"содержимое А"},'
          '{"title":"Заметка Б","text":"содержимое Б"}]';
      final notes = templateize('out.json', src);
      expect(notes.map((n) => n.title), ['Заметка А', 'Заметка Б']);
      expect(notes[1].body, 'содержимое Б');
    });

    test('одиночная запись SimpleNote (не NDJSON)', () {
      const src = '{"entity":"note","content":"одна мысль","title":"Мысль"}';
      final notes = templateize('one.json', src);
      expect(notes.length, 1);
      expect(notes.single.title, 'Мысль');
      expect(notes.single.body, 'одна мысль');
    });

    test('словарь секций → заметка на секцию', () {
      const src = '{"Работа":[{"task":"пилить"}],"Дом":{"ремонт":"окно"}}';
      final notes = templateize('sections.json', src);
      expect(notes.length, 2);
      expect(notes.map((n) => n.title).toSet(), {'Работа', 'Дом'});
    });
  });

  group('шаблонизатор Markdown/TXT', () {
    test('разбивает по заголовкам #/##', () {
      const src = '# Проект\nвступление\n'
          '## Архитектура\nсхемы\n'
          '## Команда\nлюди\n';
      final notes = templateize('notes.md', src);
      expect(notes.map((n) => n.title), ['Проект', 'Архитектура', 'Команда']);
      expect(notes[1].body, contains('схемы'));
    });

    test('TXT без заголовков — одна заметка с автозаголовком', () {
      const src = 'Первая строка как заголовок\nи текст далее';
      final notes = templateize('memo.txt', src);
      expect(notes.length, 1);
      expect(notes.single.title, 'Первая строка как заголовок');
    });

    test('битый JSON-расширение → текстовый разбор, не падение', () {
      final notes = templateize('broken.json', '{это не json\nвторая строка');
      expect(notes, isNotEmpty);
    });
  });

  group('парсер LLM-ответа', () {
    test('чистый JSON-массив', () {
      final notes = parseLlmNotes(
          '[{"title":"А","body":"раз","tags":["т1"]},'
          '{"title":"Б","body":"два"}]');
      expect(notes.length, 2);
      expect(notes.first.tags, ['т1']);
    });

    test('терпимость к ```-ограждению и обрамляющему тексту', () {
      final notes = parseLlmNotes(
          'Вот результат:\n```json\n[{"title":"А","body":"раз"}]\n```\nготово');
      expect(notes.single.title, 'А');
    });

    test('пустой список — FormatException', () {
      expect(() => parseLlmNotes('[]'), throwsFormatException);
      expect(() => parseLlmNotes('извините, не могу'), throwsFormatException);
    });
  });

  test('chunkText режет по абзацам', () {
    final raw = List.generate(200, (_) => 'абзац текста для нарезки.' * 3)
        .join('\n\n');
    final chunks = chunkText(raw, 9000);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 9000), isTrue);
    // склейка чанков восстанавливает исходник (разделитель остаётся в чанке)
    expect(chunks.join(''), raw);
  });

  test('draftsToRecords: заголовок из тела, если пустой, и автозаголовок', () {
    final recs = draftsToRecords([
      const ImportNoteDraft('', '# Заголовок из тела\nсодержимое'),
    ]);
    expect(recs.single.kind, 'note');
    expect(((recs.single.meta as Map)['title'] as String).isNotEmpty, isTrue);
    expect(recs.single.dirty, isTrue);
  });
}
