/// Локальный детектор похожих заметок (v1.7.3, «поиск повторов»).
/// Без LLM и без сети: FTS5 отдаёт кандидатов по пересечению слов, Jaccard по
/// нормализованным токенам ранжирует. Ничего не меняет — только показывает.
library;

final _ws = RegExp(r'\s+');
final _punct = RegExp(r'[^\p{L}\p{N}\s]', unicode: true);

Set<String> tokenize(String text) {
  final t = text.toLowerCase().replaceAll(_punct, ' ');
  return t.split(_ws).where((w) => w.length > 2).toSet();
}

/// |A∩B| / |A∪B|; 0 для пустых/односимвольных текстов.
double jaccard(Set<String> a, Set<String> b) {
  if (a.isEmpty || b.isEmpty) return 0;
  final inter = a.intersection(b).length;
  if (inter == 0) return 0;
  return inter / (a.length + b.length - inter);
}

String _normPara(String p) => p.trim().toLowerCase().replaceAll(_ws, ' ');

/// Блоки, разделённые пустой строкой (одна и более пустых строк между ними).
List<String> _paragraphs(String text) => text
    .split(RegExp(r'\n[ \t]*\n+'))
    .map((p) => p.trim())
    .where((p) => p.isNotEmpty)
    .toList();

String? _firstLine(String text) {
  for (final line in text.split('\n')) {
    final t = line.trim();
    if (t.isNotEmpty) return t;
  }
  return null;
}

/// v2.0.5: Детерминированное слияние пары БЕЗ LLM. Заголовок — первая строка
/// более длинной заметки (при равенстве длины — первой, она «раньше»); тело —
/// первая заметка целиком + абзацы второй (блоки через пустую строку),
/// нормализованно (trim, lowercase, схлопнутые пробелы) отсутствующие в первой.
/// Полностью совпадающие абзацы пропускаются. Чистая функция — для теста и
/// экрана.
String mergePairText(String a, String b) {
  final longer = b.trim().length > a.trim().length ? b : a;
  final merged = <String>[];
  final seen = <String>{};
  void add(String p) {
    if (seen.add(_normPara(p))) merged.add(p);
  }

  final title = _firstLine(longer);
  if (title != null) add(title);
  for (final p in _paragraphs(a)) add(p);
  for (final p in _paragraphs(b)) add(p);
  return merged.join('\n\n');
}

class SimilarPair {
  final String aId;
  final String bId;
  final double score;
  const SimilarPair(this.aId, this.bId, this.score);
}

/// Кандидаты из FTS: для каждой заметки — её топ-слова, MATCH, сравнение.
/// [texts] — id→текст всех живых заметок. Порог по умолчанию 0.5: устойчиво
/// к русским переформулировкам коротких заметок, ложных срабатываний мало.
/// Сложность O(N * кандидатов), для сотен заметок — доли секунды.
Future<List<SimilarPair>> findSimilarPairs(
    Map<String, String> texts,
    {required Future<List<String>> Function(String query) ftsCandidates,
    double threshold = 0.5,
    int maxPerNote = 8}) async {
  final tokens = <String, Set<String>>{
    for (final e in texts.entries) e.key: tokenize(e.value),
  };
  final seen = <String>{}; // 'idA|idB' (lexicographic) — пары один раз
  final out = <SimilarPair>[];
  for (final entry in texts.entries) {
    final mine = tokens[entry.key]!;
    if (mine.isEmpty) continue;
    final top = mine.take(maxPerNote).join(' ');
    List<String> cands;
    try {
      cands = await ftsCandidates(top);
    } catch (_) {
      continue; // FTS недоступен — не роняем экран
    }
    for (final cid in cands) {
      if (cid == entry.key) continue;
      final theirs = tokens[cid];
      if (theirs == null) continue;
      final key =
          entry.key.compareTo(cid) < 0 ? '${entry.key}|$cid' : '$cid|${entry.key}';
      if (!seen.add(key)) continue;
      final s = jaccard(mine, theirs);
      if (s >= threshold) out.add(SimilarPair(entry.key, cid, s));
    }
  }
  out.sort((a, b) => b.score.compareTo(a.score));
  return out;
}
