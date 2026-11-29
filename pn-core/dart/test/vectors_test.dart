/// T1: all 15 merge vectors + mk.json must pass byte-exact (design §8).
import 'dart:convert';
import 'dart:io';

import 'package:pncore/pncore.dart';
import 'package:test/test.dart';

String vectorsDir() =>
    Platform.environment['PN_VECTORS_DIR'] ?? '../vectors';

bool deepEq(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k)) return false;
      if (!deepEq(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!deepEq(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

String hexOf(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final dir = vectorsDir();

  test('all merge vectors deep-equal expected', () {
    final files = Directory(dir)
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('merge-') && f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files.length, greaterThanOrEqualTo(15),
        reason: 'expected 15 merge vectors in $dir');
    for (final f in files) {
      final v = jsonDecode(f.readAsStringSync()) as Map;
      final res = merge(
        Map<String, dynamic>.from(v['base'] as Map),
        Map<String, dynamic>.from(v['local'] as Map),
        Map<String, dynamic>.from(v['remote'] as Map),
      );
      final expected = v['expected'] as Map;
      expect(res.text, expected['text'], reason: 'text: ${v['name']}');
      expect(deepEq(res.meta, expected['meta']), isTrue,
          reason: 'meta mismatch ${v['name']}: ${jsonEncode(res.meta)} != ${jsonEncode(expected['meta'])}');
      if (expected.containsKey('flags')) {
        expect(deepEq(res.flags, expected['flags']), isTrue,
            reason: 'flags mismatch ${v['name']}: ${jsonEncode(res.flags)}');
      }
      if (expected.containsKey('updatedAt')) {
        expect(res.updatedAt, expected['updatedAt'],
            reason: 'updatedAt: ${v['name']}');
      }
    }
  });

  test('tokenize join == source (invariant) for all vector texts', () {
    final files = Directory(dir)
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('merge-') && f.path.endsWith('.json'))
        .toList();
    for (final f in files) {
      final v = jsonDecode(f.readAsStringSync()) as Map;
      for (final side in ['base', 'local', 'remote']) {
        final t = (v[side] as Map)['text'] as String;
        expect(tokenize(t).join(), t, reason: '${v['name']}.$side');
      }
    }
  });

  test('all openmeta vectors deep-equal expected', () {
    final files = Directory(dir)
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('openmeta-') && f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files.length, greaterThanOrEqualTo(5),
        reason: 'expected 5 openmeta vectors in $dir');
    for (final f in files) {
      final v = jsonDecode(f.readAsStringSync()) as Map;
      final res = mergeOpenMeta(
        Map<String, dynamic>.from(v['base'] as Map),
        Map<String, dynamic>.from(v['local'] as Map),
        Map<String, dynamic>.from(v['server'] as Map),
        v['localTs'] as String,
        v['serverTs'] as String,
        fullRemote: v['fullRemote'] as bool,
      );
      expect(deepEq(res, v['expected']), isTrue,
          reason: 'openmeta mismatch ${v['name']}: ${jsonEncode(res)} != ${jsonEncode(v['expected'])}');
    }
  });

  test('mk.json: MK hex byte-exact (slow Argon2, pure Dart)', () {
    final f = File('$dir/mk.json');
    final d = jsonDecode(f.readAsStringSync()) as Map;
    for (final v in (d['vectors'] as List).cast<Map>()) {
      final mk = mkFromPassword(v['email'] as String, v['password'] as String);
      expect(hexOf(mk), v['masterKeyHex'], reason: 'MK for ${v['email']}');
    }
  }, timeout: const Timeout(Duration(minutes: 30)));
}
