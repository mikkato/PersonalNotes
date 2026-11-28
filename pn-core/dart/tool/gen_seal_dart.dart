import "dart:io";
/// Генерирует fixtures/seal_dart.json: конверты, запечатанные DART-реализацией,
/// для живого py-unseal теста (dart->py interop). Фикстура коммитится.
import 'dart:convert';
import 'dart:typed_data';
import 'package:pncore/pncore.dart';

String bytesToHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final vectors = <Map<String, dynamic>>[];
  final cases = [
    {
      'id': '01DART2PY000000000000AA01',
      'mkSeed': 7,
      'text': 'привет 🦊 "quotes" \ back\nline2\ttab',
      'meta': {
        'title': 'привет 🦊 "quotes" \ back',
        'tags': ['б', 'a', 'А'],
        'pinned': false, 'folderId': null,
        'markdown': true, 'deleted': false, 'trashedAt': null,
      },
    },
    {
      'id': '01DART2PY000000000000AA02',
      'mkSeed': 13,
      'text': '',
      'meta': {
        'title': '', 'tags': [], 'pinned': true,
        'folderId': '01FOLDER000000000000ZZ',
        'markdown': false, 'deleted': false, 'trashedAt': null,
      },
    },
    {
      'id': '01DART2PY000000000000AA03',
      'mkSeed': 199,
      'text': 'x' * 5000,
      'meta': {
        'title': 'long', 'tags': ['t1','t2','t3'], 'pinned': false,
        'folderId': null, 'markdown': true, 'deleted': true,
        'trashedAt': '2026-11-29T00:00:00+00:00',
      },
    },
  ];
  for (final c in cases) {
    final seed = c['mkSeed'] as int;
    final mk = Uint8List.fromList(List.generate(32, (i) => (i * seed + 3) % 256));
    final env = sealNote(c['id'] as String, mk, c['text'] as String,
        c['meta'] as Map<String, dynamic>);
    vectors.add({
      'id': c['id'],
      'mkHex': bytesToHex(mk),
      'envelope': env,
      'expectText': c['text'],
      'expectMeta': c['meta'],
    });
  }
  File('test/fixtures/seal_dart.json')
      .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(vectors));
  print('wrote ${vectors.length} vectors');
}
