import 'dart:convert';

/// v1.7.7: определение формата заметки по содержанию + чистый предпросмотр.
/// Флаг meta['markdown'] исторически ненадёжен (создавался то true, то
/// false), поэтому источник истины — сам текст. Эвристика консервативна:
/// обычный текст с дефисом в начале строки в markdown не записываем.

final _mdHeading = RegExp(r'^#{1,6}\s+\S', multiLine: true);
final _mdFence = RegExp(r'^```', multiLine: true);
final _mdListUl = RegExp(r'^\s*[-*+]\s+\S', multiLine: true);
final _mdListOl = RegExp(r'^\s*\d+[.)]\s+\S', multiLine: true);
final _mdQuote = RegExp(r'^>\s+\S', multiLine: true);
final _mdCheck = RegExp(r'^\s*[-*+]\s+\[[ xX]\]\s+', multiLine: true);
final _mdBold = RegExp(r'\*\*[^*\n]+\*\*');
final _mdItalic = RegExp(r'(?<![\w*])\*[^*\n]+\*(?![\w*])');
final _mdCode = RegExp(r'`[^`\n]+`');
final _mdLink = RegExp(r'\[([^\]\n]+)\]\([^)\n]+\)');
final _mdImage = RegExp(r'!\[([^\]\n]*)\]\([^)\n]+\)');
final _mdTable = RegExp(r'^\|.+\|\s*$', multiLine: true);
final _mdHr = RegExp(r'^\s*(-{3,}|\*{3,})\s*$', multiLine: true);

/// Да/нет «это markdown». Сильные признаки (заголовок #, ```-блок, ссылка
/// [t](u), картинка, чек-бокс) — достаточно одного. Слабые (список, цитата,
/// **жирный**, `код`, таблица, черта) — нужны два разных: одиночный дефис
/// или звёздочка в обычном тексте — не markdown.
bool looksLikeMarkdown(String text) {
  if (text.isEmpty) return false;
  if (_mdHeading.hasMatch(text) ||
      _mdFence.hasMatch(text) ||
      _mdLink.hasMatch(text) ||
      _mdImage.hasMatch(text) ||
      _mdCheck.hasMatch(text)) {
    return true;
  }
  var weak = 0;
  if (_mdListUl.hasMatch(text)) weak++;
  if (_mdListOl.hasMatch(text)) weak++;
  if (_mdQuote.hasMatch(text)) weak++;
  if (_mdBold.hasMatch(text)) weak++;
  if (_mdItalic.hasMatch(text)) weak++;
  if (_mdCode.hasMatch(text)) weak++;
  if (_mdTable.hasMatch(text)) weak++;
  if (_mdHr.hasMatch(text)) weak++;
  return weak >= 2;
}

/// Текст для предпросмотра в списке: у markdown-заметок срезаем служебную
/// разметку, чтобы «## Заголовок» не показывался как «## Заголовок».
String plainPreview(String text) {
  var t = text;
  // блок кода: оставляем содержимое без ```-ограждений
  t = t.replaceAllMapped(RegExp(r'^```[^\n]*\n?', multiLine: true), (_) => '');
  // картинки и ссылки → человекочитаемый текст
  t = t.replaceAllMapped(_mdImage, (m) => m.group(1) ?? '');
  t = t.replaceAllMapped(_mdLink, (m) => m.group(1) ?? '');
  // заголовки, цитаты, списки, чек-боксы: префиксы строк
  t = t.replaceAllMapped(
      RegExp(r'^(\s*)#{1,6}\s+', multiLine: true), (m) => m.group(1)!);
  t = t.replaceAllMapped(RegExp(r'^(\s*)>\s?', multiLine: true), (m) => m.group(1)!);
  t = t.replaceAllMapped(
      RegExp(r'^(\s*)[-*+]\s+\[[ xX]\]\s+', multiLine: true), (m) => '${m.group(1)}☐ ');
  t = t.replaceAllMapped(
      RegExp(r'^(\s*)(?:[-*+]|\d+[.)])\s+', multiLine: true), (m) => m.group(1)!);
  t = t.replaceAllMapped(_mdHr, (_) => '');
  // инлайн-маркеры
  t = t.replaceAllMapped(_mdBold, (m) => m.group(0)!.substring(2, m.group(0)!.length - 2));
  t = t.replaceAllMapped(RegExp(r'(?<!\*)\*([^*\n]+)\*(?!\*)'), (m) => m.group(1)!);
  t = t.replaceAllMapped(RegExp(r'(?<!\w)_([^_\n]+)_(?!\w)'), (m) => m.group(1)!);
  t = t.replaceAllMapped(_mdCode, (m) => m.group(0)!.substring(1, m.group(0)!.length - 1));
  return t;
}

/// Строка статистики «1,2 КБ · 45 строк · 3 210 символов» — байты считаем
/// как UTF-8 (реальный размер контента), символы — code points.
class NoteStats {
  final int bytes;
  final int lines;
  final int chars;
  const NoteStats(this.bytes, this.lines, this.chars);

  factory NoteStats.of(String text) {
    final bytes = utf8.encode(text).length;
    final chars = text.runes.length;
    // число строк = переводов строк + 1 (пустой текст = 0, не 1)
    final lines = text.isEmpty ? 0 : '\n'.allMatches(text).length + 1;
    return NoteStats(bytes, lines, chars);
  }

  static String humanBytes(int b) {
    if (b < 1024) return '$b Б';
    final kb = b / 1024;
    if (kb < 1024) {
      final s = kb >= 100 ? kb.toStringAsFixed(0) : kb.toStringAsFixed(1);
      return '${s.replaceAll('.', ',')} КБ';
    }
    final mb = kb / 1024;
    final s = mb >= 100 ? mb.toStringAsFixed(0) : mb.toStringAsFixed(1);
    return '${s.replaceAll('.', ',')} МБ';
  }

  static String _groupThousands(int n) {
    final s = n.toString();
    final out = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) out.write(' ');
      out.write(s[i]);
    }
    return out.toString();
  }

  static String _plural(int n, String one, String few, String many) {
    final m10 = n % 10, m100 = n % 100;
    if (m10 == 1 && m100 != 11) return one;
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return few;
    return many;
  }

  /// «1,2 КБ · 45 строк · 3 210 символов»
  String get label =>
      '$humanBytesShort · ${_groupThousands(lines)} ${_plural(lines, 'строка', 'строки', 'строк')}'
      ' · ${_groupThousands(chars)} ${_plural(chars, 'символ', 'символа', 'символов')}';

  String get humanBytesShort => humanBytes(bytes);
}
