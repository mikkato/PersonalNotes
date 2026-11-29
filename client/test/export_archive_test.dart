/// Archive/export tests (feature «Архив и экспорт заметок локально»):
/// 1. JSON snapshot shape parity with pncore export_user (version/exportedAt/
///    items rows; round-trip parses back).
/// 2. markdown slug sanitization (Cyrillic kept, junk cut, cap 40, fallback).
/// 3. zip contains notes.json + notes/*.md + manifest.json {count,version}.
/// 4. folder nesting -> subfolder; recordsFromRows decrypts note+tag/folder.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:personalnotes/export/archive.dart';

final _mk = Uint8List.fromList(List.generate(32, (i) => i + 1));

ExportRecord noteRec(String id, String title, String text,
        {String? folderId, Map? extraMeta}) =>
    ExportRecord(
        id: id,
        kind: 'note',
        text: text,
        meta: {
          'title': title,
          'tags': <String>['работа'],
          'folderId': folderId,
          'pinned': false,
          'markdown': true,
          'deleted': false,
          'trashedAt': null,
          ...?extraMeta,
        },
        version: 1,
        updatedAt: '2026-11-29T00:00:00.000Z');

void main() {
  final records = <ExportRecord>[
    ExportRecord(
        id: '01FOLDER0000000000000000F1',
        kind: 'folder',
        name: 'Проект X',
        index: 0,
        updatedAt: '2026-11-01T00:00:00.000Z'),
    ExportRecord(
        id: '01TAG00000000000000000T11',
        kind: 'tag',
        name: 'важно',
        index: 1,
        updatedAt: '2026-11-01T00:00:00.000Z'),
    noteRec('01NOTE000000000000000000N1', 'Привет мир!!', 'текст одной',
        folderId: '01FOLDER0000000000000000F1'),
    noteRec('01NOTE000000000000000000N2',
        'Очень длинное название папки заметки которое точно больше сорока символов',
        'текст другой'),
    ExportRecord(
        id: '01NOTE000000000000000000N3',
        kind: 'note',
        text: null, // undecryptable marker parity with pncore export
        meta: null,
        updatedAt: '2026-11-02T00:00:00.000Z'),
  ];

  test('JSON snapshot: pncore export_user shape + round-trip parse', () {
    final raw = exportJsonSnapshot(records, exportedAt: '2026-11-29T00:00:00Z');
    final doc = jsonDecode(raw) as Map<String, dynamic>;
    expect(doc['version'], 1);
    expect(doc['exportedAt'], '2026-11-29T00:00:00Z');
    final items = doc['items'] as List;
    expect(items.length, 5);
    // sorted by id, note rows carry text+meta, folder rows name+index
    expect((items[0] as Map)['id'], '01FOLDER0000000000000000F1');
    final n1 = items.firstWhere((e) => e['id'] == '01NOTE000000000000000000N1');
    expect(n1['text'], 'текст одной');
    expect(n1['meta']['title'], 'Привет мир!!');
    expect(n1['version'], 1);
    expect(n1.containsKey('dirty'), isTrue);
    final f = items.firstWhere((e) => e['id'] == '01FOLDER0000000000000000F1');
    expect(f['name'], 'Проект X');
    expect(f['index'], 0);
    // undecryptable note keeps null text/meta (export.py parity)
    final n3 = items.firstWhere((e) => e['id'] == '01NOTE000000000000000000N3');
    expect(n3['text'], isNull);
    // round-trip: re-parse the snapshot as pncore import would
    final back = jsonDecode(exportJsonSnapshot(
        (jsonDecode(raw)['items'] as List)
            .map((e) => ExportRecord(
                id: e['id'],
                kind: e['kind'],
                text: e['text'],
                meta: e['meta'] == null ? null : Map.from(e['meta']),
                openMeta: Map.from(e['openMeta'] ?? {}),
                name: e['name'],
                index: e['index'],
                version: e['version'] ?? 0,
                dirty: e['dirty'] ?? false,
                updatedAt: e['updatedAt'] ?? ''))
            .toList()));
    expect(back['items'].length, 5);
  });

  test('slug: cyrillic kept, junk/space handled, 40-cap, fallback', () {
    expect(slug('Привет мир!!'), 'привет-мир');
    expect(slug('  '), 'note');
    expect(slug('a/b\\c:d?e'), 'abcde');
    expect(slug('x' * 60).length, 40);
    expect(slug('Todo list — v2!'), 'todo-list--v2');
    expect(slug('___trim___'), 'trim');
  });

  test('markdown: one .md per note, folders as subfolders, front-matter', () {
    final md = exportMarkdown(records);
    expect(md.length, 2, reason: 'undecryptable + non-notes skipped');
    final inFolder = md.keys.where((k) => k.startsWith('проект-x/'));
    expect(inFolder.length, 1);
    final key = inFolder.first;
    expect(key, contains('01NOTE000000000000000000N1 привет-мир.md'));
    final body = utf8.decode(md[key]!);
    expect(body, startsWith('---\ntitle: "Привет мир!!"'));
    expect(body, contains('tags: ["работа"]'));
    expect(body, contains('source-id: 01NOTE000000000000000000N1'));
    expect(body, endsWith('текст одной\n'));
    // long title capped in filename
    final flat = md.keys.firstWhere((k) => !k.contains('/'));
    expect(flat.split('/').last.length, lessThan(80));
  });

  test('zip archive: notes.json + notes/*.md + manifest.json', () {
    final bytes = buildArchiveZip(records, nowIso: '2026-11-29T12:00:00Z');
    final zip = ZipDecoder().decodeBytes(bytes);
    final names = zip.map((f) => f.name).toList();
    expect(names, containsAll(['notes.json', 'manifest.json']));
    expect(names.where((n) => n.startsWith('notes/') && n.endsWith('.md')),
        hasLength(2));
    final manifest =
        jsonDecode(utf8.decode(zip.firstWhere((f) => f.name == 'manifest.json').content as List<int>))
            as Map<String, dynamic>;
    expect(manifest['exportedAt'], '2026-11-29T12:00:00Z');
    expect(manifest['count'], 2);
    expect(manifest['version'], 1);
    final snap = jsonDecode(
        utf8.decode(zip.firstWhere((f) => f.name == 'notes.json').content as List<int>));
    expect(snap['items'].length, 5);
    expect(archiveFileName(at: DateTime.utc(2026, 11, 29)),
        'PersonalNotes-2026-11-29.pnzip');
  });

  test('recordsFromRows: seals/unseals note + tag/folder via pncore', () {
    final noteEnv = core.sealNote('01AAA00000000000000000A11', _mk, 'тело',
        {'title': 'Заголовок', 'tags': <String>[], 'folderId': null,
         'pinned': false, 'markdown': true, 'deleted': false,
         'trashedAt': null});
    final tagEnv = core.sealTagFolder(
        '01BBB00000000000000000B11', _mk, {'name': 'тег', 'index': 3}, {});
    final recs = recordsFromRows([
      (id: '01AAA00000000000000000A11', kind: 'note', envelope: noteEnv,
          openMeta: '{}', version: 2, dirty: false,
          updatedAt: '2026-11-29T00:00:00.000Z'),
      (id: '01BBB00000000000000000B11', kind: 'tag', envelope: tagEnv,
          openMeta: '{}', version: 1, dirty: true,
          updatedAt: '2026-11-29T00:00:00.000Z'),
    ], _mk);
    expect(recs[0].text, 'тело');
    expect(recs[0].meta!['title'], 'Заголовок');
    expect(recs[1].name, 'тег');
    expect(recs[1].index, 3);
    // wrong key -> text=null marker, still exports structurally
    final bad = recordsFromRows([
      (id: '01AAA00000000000000000A11', kind: 'note', envelope: noteEnv,
          openMeta: '{}', version: 2, dirty: false,
          updatedAt: '2026-11-29T00:00:00.000Z'),
    ], Uint8List(32));
    expect(bad.single.text, isNull);
  });
}
