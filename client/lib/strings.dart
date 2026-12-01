/// Shared RU display strings (MINOR-10: no raw 'untitled' in the UI).
library;

const String kUntitled = 'Без названия';

/// RU plural: one/two/few/many form for a countable noun set.
/// UI/UX Pro Max рой (v1.8.1): was duplicated ad-hoc and broke in
/// folders_screen («22 заметок»). Forms: [one, few, many].
String pluralRu(int n, String one, String few, String many) {
  final m = n % 10, h = n % 100;
  if (m == 1 && h != 11) return one;
  if (m >= 2 && m <= 4 && (h < 12 || h > 14)) return few;
  return many;
}
