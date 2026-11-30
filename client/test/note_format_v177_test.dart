// v1.7.7: определение формата заметки + строка статистики.
import 'package:flutter_test/flutter_test.dart';
import 'package:personalnotes/util/note_format.dart';

void main() {
  group('looksLikeMarkdown', () {
    test('сильные признаки', () {
      expect(looksLikeMarkdown('# Заголовок\nтекст'), isTrue);
      expect(looksLikeMarkdown('```\ncode\n```'), isTrue);
      expect(looksLikeMarkdown('смотри [документ](https://x.ru)'), isTrue);
      expect(looksLikeMarkdown('- [ ] задача\n- [x] готово'), isTrue);
      expect(looksLikeMarkdown('![карт](img.png)'), isTrue);
    });
    test('обычный текст — не markdown', () {
      expect(looksLikeMarkdown('просто заметка в несколько строк\nвторая строка'),
          isFalse);
      expect(looksLikeMarkdown('- один пункт в списке это ещё не md'), isFalse);
      expect(looksLikeMarkdown('купить молоко, 2*3=6 и 5 - 1'), isFalse);
      expect(looksLikeMarkdown(''), isFalse);
    });
    test('два слабых признака — markdown', () {
      expect(looksLikeMarkdown('- раз\n- два\n- три\n\n> важная цитата'), isTrue);
      expect(looksLikeMarkdown('итого **5 000** за `месяц`'), isTrue);
    });
  });

  group('plainPreview', () {
    test('срезает заголовки, списки, чек-боксы, ссылки, жирный', () {
      final out = plainPreview('# План\n'
          '- [ ] сделать A\n'
          '1. шаг один\n'
          'подробности в [отчёте](https://r.ru)\n'
          '**важно**: не забыть\n');
      expect(out, contains('План'));
      expect(out, isNot(contains('# ')));
      expect(out, isNot(contains('- [ ]')));
      expect(out, isNot(contains('**')));
      expect(out, contains('отчёте'));
      expect(out, isNot(contains('https://r.ru')));
      expect(out, contains('☐ сделать A'));
    });
    test('обычный текст не меняется', () {
      const t = 'обычная строка\nвторая строка';
      expect(plainPreview(t), t);
    });
  });

  group('NoteStats', () {
    test('корректный подсчёт', () {
      final s = NoteStats.of('привет\nмир');
      expect(s.bytes, 6 * 2 + 1 + 3 * 2); // UTF-8: 12 + 1 + 6 = 19
      expect(s.lines, 2);
      expect(s.chars, 10);
      expect(NoteStats.of('').lines, 0);
      expect(NoteStats.of('').bytes, 0);
    });
    test('человеческий размер и склонения', () {
      expect(NoteStats.humanBytes(512), '512 Б');
      expect(NoteStats.humanBytes(2048), '2,0 КБ');
      expect(NoteStats.humanBytes(1536), '1,5 КБ');
      expect(NoteStats.of('a\nb\nc').label, contains('3 строки'));
      expect(NoteStats.of('a\nb\nc\nd').label, contains('4 строки'));
      expect(NoteStats.of('a\nb\nc\nd\ne\nf\ng').label, contains('7 строк'));
      expect(NoteStats.of('a').label, contains('1 строка'));
      expect(NoteStats.of('a' * 1234).label, contains('1 234 символа'));
    });
  });
}
