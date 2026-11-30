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
