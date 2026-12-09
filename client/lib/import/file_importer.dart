/// v1.9.12: импорт произвольных файлов (JSON / TXT / MD) в заметки.
/// Два пути адаптации текста:
///  1) LLM — текст режется на чанки, модель разбивает его на заметки по
///     смыслу и возвращает строгий JSON [{title, body, tags}];
///  2) встроенный шаблонизатор (fallback, офлайн) — заголовки Markdown,
///     записи SimpleNote (NDJSON/JSON), элементы JSON-массивов.
/// Чистые функции без виджетов — тестируются напрямую.
library;

import 'dart:convert';

import 'package:pncore/pncore.dart' as core;

import '../export/archive.dart';

/// Отправка одного чанка текста в LLM и получение ответа (обвязка строит UI).
typedef LlmChunk = Future<String> Function(String chunk);

class ImportNoteDraft {
  final String title;
  final String body;
  final List<String> tags;
  const ImportNoteDraft(this.title, this.body, [this.tags = const []]);
}

class ImportOutcome {
  final List<ExportRecord> records;

  /// 'llm' | 'template' | 'snapshot'
  final String via;

  /// чем UI должен предупредить (LLM недоступен и т.п.)
  final String? warning;
  const ImportOutcome(this.records, this.via, [this.warning]);
}

List<ExportRecord> draftsToRecords(List<ImportNoteDraft> drafts) {
  final now = DateTime.now().toUtc().toIso8601String();
  final out = <ExportRecord>[];
  for (final d in drafts) {
    final body = d.body.trim();
    if (body.isEmpty && d.title.trim().isEmpty) continue;
    final title = d.title.trim().isNotEmpty
        ? d.title.trim()
        : autoTitle(body);
    final meta = <String, dynamic>{
      'title': title,
      'tags': d.tags,
      'pinned': false,
      'folderId': null,
      'markdown': true,
      'deleted': false,
      'trashedAt': null,
    };
    out.add(ExportRecord(
      id: core.ulid(),
      kind: 'note',
      text: body.isEmpty ? title : body,
      meta: meta,
      version: 0,
      dirty: true,
      updatedAt: now,
    ));
  }
  return out;
}

String autoTitle(String body) {
  for (final line in const LineSplitter().convert(body)) {
    final t = line.replaceFirst(RegExp(r'^#+\s*'), '').trim();
    if (t.isNotEmpty) return t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }
  return 'Импорт';
}

// --------------------------- LLM-путь ----------------------------

const llmSystemPrompt =
    'Ты конвертируешь содержимое внешнего файла в заметки приложения '
    'PersonalNotes. Разбей текст на ОТДЕЛЬНЫЕ заметки по смыслу '
    '(тема, сущность, запись) — НЕ объединяй всё в одну заметку и не '
    'сокращай: сохраняй исходное содержание полностью, без пересказа. '
    'Верни ТОЛЬКО JSON-массив вида [{"title": string, "body": string, '
    '"tags": [string]}] без пояснений и без markdown-ограждений. '
    'Язык заметок — как в исходном тексте. В body допускаются переводы '
    'строк (экранируй их как \\n).';

List<String> chunkText(String raw, [int maxChars = 9000]) {
  if (raw.length <= maxChars) return [raw];
  final chunks = <String>[];
  var rest = raw;
  while (rest.length > maxChars) {
    // режем по границе абзаца, иначе — по переводу строки, иначе — грубо
    var cut = rest.lastIndexOf('\n\n', maxChars);
    if (cut < maxChars ~/ 2) cut = rest.lastIndexOf('\n', maxChars);
    if (cut < maxChars ~/ 2) cut = maxChars;
    chunks.add(rest.substring(0, cut));
    rest = rest.substring(cut);
  }
  if (rest.trim().isNotEmpty) chunks.add(rest);
  return chunks;
}

/// Разбор ответа модели: терпимо к ```-ограждениям и обрамляющему тексту.
List<ImportNoteDraft> parseLlmNotes(String out) {
  final s = out.indexOf('['), e = out.lastIndexOf(']');
  if (s < 0 || e <= s) throw const FormatException('ответ LLM без JSON-массива');
  final decoded = jsonDecode(out.substring(s, e + 1));
  if (decoded is! List) throw const FormatException('не массив');
  final notes = <ImportNoteDraft>[];
  for (final item in decoded) {
    if (item is! Map) continue;
    final title = (item['title'] ?? item['заголовок'] ?? '').toString();
    final body = (item['body'] ?? item['text'] ?? item['content'] ?? '')
        .toString();
    if (title.trim().isEmpty && body.trim().isEmpty) continue;
    final tags = (item['tags'] is List)
        ? (item['tags'] as List).map((t) => t.toString()).toList()
        : const <String>[];
    notes.add(ImportNoteDraft(title, body, tags));
  }
  if (notes.isEmpty) throw const FormatException('LLM вернул пустой список');
  return notes;
}

Future<ImportOutcome> importViaLlm({
  required String raw,
  required LlmChunk llm,
  void Function(String status)? onProgress,
}) async {
  final chunks = chunkText(raw);
  final drafts = <ImportNoteDraft>[];
  for (var i = 0; i < chunks.length; i++) {
    onProgress?.call(
        'ИИ разбирает файл: фрагмент ${i + 1} из ${chunks.length}…');
    final answer = await llm(chunks[i]);
    drafts.addAll(parseLlmNotes(answer));
    onProgress?.call('ИИ разобрал ${drafts.length} заметок');
  }
  return ImportOutcome(draftsToRecords(drafts), 'llm');
}

// ------------------- встроенный шаблонизатор ---------------------

/// Офлайн-разбиение: JSON (SimpleNote NDJSON, массив записей, объект),
/// Markdown по заголовкам #/##, TXT — абзацами/одной заметкой.
List<ImportNoteDraft> templateize(String filename, String raw) {
  final lower = filename.toLowerCase();
  if (lower.endsWith('.json')) {
    try {
      final notes = fromJson(raw);
      if (notes.isNotEmpty) return notes;
    } catch (_) {/* падаем в текстовый разбор */}
  }
  return fromMarkdownOrText(raw);
}

List<ImportNoteDraft> fromJson(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const [];
  // 1) обычный JSON
  try {
    final data = jsonDecode(trimmed);
    if (data is List) {
      return data
          .map((e) => e is Map
              ? noteFromMap(Map<String, dynamic>.from(e))
              : ImportNoteDraft(autoTitle(renderValue(e)), renderValue(e)))
          .where((n) => n.body.trim().isNotEmpty || n.title.trim().isNotEmpty)
          .toList();
    }
    if (data is Map) {
      final m = Map<String, dynamic>.from(data);
      // одиночная запись (SimpleNote entity и т.п.)
      if (m['entity'] == 'note' ||
          m.containsKey('content') ||
          m.containsKey('text') ||
          m.containsKey('body')) {
        return [noteFromMap(m)];
      }
      final entries = m.entries.toList();
      // словарь секций → заметка на секцию
      if (entries.length >= 2 &&
          entries.any((e) => e.value is Map || e.value is List)) {
        return entries
            .map((e) =>
                ImportNoteDraft(e.key.toString(), renderValue(e.value)))
            .toList();
      }
      return [ImportNoteDraft(autoTitle(renderValue(m)), renderValue(m))];
    }
    return [ImportNoteDraft('Импорт', renderValue(data))];
  } catch (_) {}
  // 2) NDJSON: по одной JSON-записи на строку (экспорт SimpleNote)
  final notes = <ImportNoteDraft>[];
  for (final line in const LineSplitter().convert(trimmed)) {
    final t = line.trim();
    if (t.isEmpty || !t.startsWith('{')) continue;
    try {
      final o = jsonDecode(t);
      if (o is Map) notes.add(noteFromMap(Map<String, dynamic>.from(o)));
    } catch (_) {
      // строка не JSON — не критично, если хотя бы часть разобрана
    }
  }
  if (notes.isNotEmpty) return notes;
  throw const FormatException('файл не является JSON/NDJSON');
}

ImportNoteDraft noteFromMap(Map<String, dynamic> m) {
  // SimpleNote: entity/notebook/content/tags; вообще: title|name, text|content|body
  String? pick(List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.trim().isNotEmpty) return v;
    }
    return null;
  }

  final content =
      pick(['content', 'text', 'body', 'description']) ?? renderValue(m);
  final title = pick(['title', 'name', 'subject']) ?? autoTitle(content);
  final tags = <String>[
    if (m['tags'] is List) ...(m['tags'] as List).map((t) => t.toString()),
    if (m['notebook'] is String && (m['notebook'] as String).isNotEmpty)
      m['notebook'] as String,
  ];
  return ImportNoteDraft(title, content, tags);
}

String renderValue(dynamic v) {
  if (v is String) return v;
  try {
    return const JsonEncoder.withIndent('  ').convert(v);
  } catch (_) {
    return v.toString();
  }
}

List<ImportNoteDraft> fromMarkdownOrText(String raw) {
  final lines = const LineSplitter().convert(raw);
  final heading = RegExp(r'^(#{1,2})\s+(.+)$');
  final drafts = <ImportNoteDraft>[];
  String? title;
  final buf = StringBuffer();
  void flush() {
    final body = buf.toString().trim();
    if (title != null || body.isNotEmpty) {
      drafts.add(ImportNoteDraft(title ?? autoTitle(body), body));
    }
    buf.clear();
    title = null;
  }

  for (final line in lines) {
    final m = heading.firstMatch(line);
    if (m != null) {
      flush();
      title = m.group(2)!.trim();
    } else {
      buf.writeln(line);
    }
  }
  flush();
  // заголовков нет и файл один огромным куском — режем по абзацам
  if (drafts.length == 1 && drafts.single.body.length > 6000) {
    return chunkText(drafts.single.body, 4000)
        .map((c) => ImportNoteDraft(drafts.single.title, c))
        .toList();
  }
  return drafts
      .where((d) => d.body.trim().isNotEmpty || d.title.trim().isNotEmpty)
      .toList();
}
