/// Local archive & export (offline snapshots, plaintext by design — the UI
/// must warn «архив открытым текстом»).
///
/// * JSON snapshot — schema-compatible with pncore-py `export_user` json
///   branch: `{"version":1,"exportedAt":ISO,"items":[records]}` where each
///   record mirrors `SyncClient.exportJson()` rows (id/kind/text/meta/
///   openMeta/version/dirty/updatedAt) plus `name`/`index` for tag/folder.
/// * Markdown — port of pncore/py/pncore/export.py md-branch: one `.md` per
///   note, `<ULID> <slug>.md`, YAML front-matter, folders as subfolders.
/// * Archive — zip (`archive` pkg) with notes.json + notes/*.md +
///   manifest.json {exportedAt, count, version}, shared as
///   `PersonalNotes-YYYY-MM-DD.pnzip` via the same share_plus path as .pnkit.
///
/// NO encryption — explicitly out of scope (plain local archive requested).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:pncore/pncore.dart' as core;

/// One decrypted local row projected for export (kind: note|tag|folder).
class ExportRecord {
  final String id;
  final String kind;
  final String? text; // null = undecryptable with the current MK
  final Map? meta;
  final Map openMeta;
  final String? name; // tag/folder display name
  final int? index;
  final int version;
  final bool dirty;
  final String updatedAt;
  const ExportRecord({
    required this.id,
    required this.kind,
    this.text,
    this.meta,
    this.openMeta = const {},
    this.name,
    this.index,
    this.version = 0,
    this.dirty = false,
    this.updatedAt = '',
  });

  Map<String, dynamic> toJsonRecord() => {
        'id': id,
        'kind': kind,
        'text': text,
        'meta': meta,
        'openMeta': openMeta,
        'version': version,
        'dirty': dirty,
        'updatedAt': updatedAt,
        if (kind != 'note') 'name': name ?? '',
        if (kind != 'note') 'index': index ?? 0,
      };
}

/// Full JSON snapshot (pncore export_user shape). Undated fields mirror
/// SyncClient.exportJson() so a pncore import can read it back.
String exportJsonSnapshot(List<ExportRecord> records,
    {String? exportedAt}) {
  final sorted = [...records]..sort((a, b) => a.id.compareTo(b.id));
  return const JsonEncoder.withIndent(' ').convert({
    'version': 1,
    'exportedAt': exportedAt ??
        "${DateTime.now().toUtc().toIso8601String().substring(0, 19)}Z",
    'items': [for (final r in sorted) r.toJsonRecord()],
  });
}

/// File/folder-name slug, port of pncore export.py `_slug`: whitespace ->
/// '-', unicode letters/digits/underscore/hyphen kept (Cyrillic survives),
/// everything else cut, cap 40 chars, fallback 'note'.
String slug(String? name) {
  var s = (name ?? '').trim().toLowerCase();
  s = s.replaceAll(RegExp(r'\s+'), '-');
  s = s.replaceAllMapped(
      RegExp(r'[^\p{L}\p{N}_\-]', unicode: true), (m) => '');
  if (s.length > 40) s = s.substring(0, 40);
  s = s.replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
  return s.isEmpty ? 'note' : s;
}

/// md-branch port: rel path -> bytes. One .md per note (skips undecryptable
/// notes and non-notes); folder name becomes a subfolder.
Map<String, Uint8List> exportMarkdown(List<ExportRecord> records) {
  final folders = {
    for (final r in records)
      if (r.kind == 'folder') r.id: (r.name ?? '')
  };
  final out = <String, Uint8List>{};
  for (final rec in records) {
    if (rec.kind != 'note' || rec.text == null) continue;
    final meta = rec.meta ?? const {};
    final title = (meta['title'] as String?)?.isNotEmpty == true
        ? meta['title'] as String
        : (rec.text!.split('\n').first);
    final fname = '${rec.id} ${slug(title)}.md';
    final fid = meta['folderId'] ?? rec.openMeta['folderOpenId'];
    final folderName = fid is String ? (folders[fid] ?? '') : '';
    final rel = folderName.isNotEmpty
        ? '${slug(folderName)}/$fname'
        : fname;
    final fm = [
      '---',
      'title: ${jsonEncode(title)}',
      'tags: ${jsonEncode(meta['tags'] ?? <String>[])}',
      'folderId: ${jsonEncode(meta['folderId'])}',
      'pinned: ${meta['pinned'] == true ? 'true' : 'false'}',
      'markdown: ${meta['markdown'] == false ? 'false' : 'true'}',
      'created: ${rec.updatedAt}',
      'updated: ${rec.updatedAt}',
      'source-id: ${rec.id}',
      '---',
      '',
    ];
    out[rel] =
        Uint8List.fromList(utf8.encode('${fm.join('\n')}${rec.text!}\n'));
  }
  return out;
}

/// Build the .pnzip: `notes.json` + `notes/<slug>.md` + `manifest.json`.
/// `count` = exported markdown notes (the human-visible note count).
Uint8List buildArchiveZip(List<ExportRecord> records, {String? nowIso}) {
  final when = nowIso ??
      "${DateTime.now().toUtc().toIso8601String().substring(0, 19)}Z";
  final md = exportMarkdown(records);
  final archive = Archive();
  void add(String name, List<int> bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('notes.json', utf8.encode(exportJsonSnapshot(records, exportedAt: when)));
  md.forEach((rel, bytes) => add('notes/$rel', bytes));
  add(
      'manifest.json',
      utf8.encode(jsonEncode({
        'exportedAt': when,
        'count': md.length,
        'version': 1,
      })));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// PersonalNotes-YYYY-MM-DD.pnzip (UTC date, D-scheme naming).
String archiveFileName({DateTime? at}) {
  final d = (at ?? DateTime.now().toUtc());
  String two(int v) => v.toString().padLeft(2, '0');
  return 'PersonalNotes-${d.year}-${two(d.month)}-${two(d.day)}.pnzip';
}

/// Markdown-only zip (rel paths preserved) for the «Markdown» button.
Uint8List mdArchive(Map<String, Uint8List> md) {
  final a = Archive();
  md.forEach((rel, bytes) =>
      a.addFile(ArchiveFile('notes/$rel', bytes.length, bytes)));
  return Uint8List.fromList(ZipEncoder().encode(a));
}

/// Parse a JSON snapshot back into records (v1.2 ФИЧА 6 — импорт).
/// Формат = exportJsonSnapshot (version==1); любое отклонение — FormatException
/// («Файл не похож на снимок PersonalNotes» маппит UI).
List<ExportRecord> parseSnapshot(String src) {
  late final dynamic raw;
  try {
    raw = jsonDecode(src);
  } catch (_) {
    throw const FormatException('not-json');
  }
  if (raw is! Map || raw['version'] != 1 || raw['items'] is! List) {
    throw const FormatException('not-a-snapshot');
  }
  final out = <ExportRecord>[];
  for (final e in raw['items'] as List) {
    if (e is! Map || e['id'] is! String || e['kind'] is! String) continue;
    out.add(ExportRecord(
      id: e['id'] as String,
      kind: e['kind'] as String,
      text: e['text'] as String?,
      meta: e['meta'] is Map ? Map.from(e['meta'] as Map) : null,
      openMeta: e['openMeta'] is Map ? Map.from(e['openMeta'] as Map) : const {},
      name: e['name'] as String?,
      index: e['index'] is int ? e['index'] as int : 0,
      version: e['version'] is int ? e['version'] as int : 0,
      dirty: e['dirty'] == true,
      updatedAt: e['updatedAt'] as String? ?? '',
    ));
  }
  return out;
}

/// Decrypt DB rows into export records (note: unsealNote; tag/folder:
/// unsealTagFolder). Undecryptable rows keep text=null (schema parity with
/// pncore export, which marks them).
List<ExportRecord> recordsFromRows(
    Iterable<({String id, String kind, String envelope, String openMeta,
        int version, bool dirty, String updatedAt})>
        rows,
    Uint8List mk) {
  final out = <ExportRecord>[];
  for (final r in rows) {
    Map openMeta;
    try {
      openMeta = jsonDecode(r.openMeta) as Map;
    } catch (_) {
      openMeta = {};
    }
    String? text;
    Map? meta;
    String? name;
    int? index;
    try {
      if (r.kind == 'note') {
        final res = core.unsealNote(r.id, mk, r.envelope);
        text = res.text;
        meta = res.meta;
      } else {
        final tf = core.unsealTagFolder(r.id, mk, r.envelope);
        name = tf['name'] as String? ?? '';
        index = tf['index'] as int? ?? 0;
      }
    } catch (_) {
      text = null;
      meta = null;
    }
    out.add(ExportRecord(
        id: r.id,
        kind: r.kind,
        text: text,
        meta: meta,
        openMeta: openMeta,
        name: name,
        index: index,
        version: r.version,
        dirty: r.dirty,
        updatedAt: r.updatedAt));
  }
  return out;
}
