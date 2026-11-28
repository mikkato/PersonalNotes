/// T3: SequenceMatcher opcodes must match difflib golden exactly.
import 'dart:convert';
import 'dart:io';

import 'package:pncore/pncore.dart';
import 'package:test/test.dart';

void main() {
  test('opcodes golden vs py difflib', () {
    final golden = jsonDecode(
            File('test/fixtures/opcodes_golden.json').readAsStringSync())
        as List;
    for (final c in golden.cast<Map>()) {
      final a = (c['a'] as List).cast<String>();
      final b = (c['b'] as List).cast<String>();
      final want = (c['opcodes'] as List)
          .map((o) => o as List)
          .toList();
      final got = SequenceMatcher(a, b).getOpcodes();
      expect(got.map((o) => [o.tag, o.i1, o.i2, o.j1, o.j2]).toList(), want,
          reason: 'pair a=$a b=$b');
    }
  });

  test('tokenize invariants on golden pairs', () {
    final golden = jsonDecode(
            File('test/fixtures/opcodes_golden.json').readAsStringSync())
        as List;
    // golden stored tokens; rebuild strings by join and re-tokenize
    for (final c in golden.cast<Map>()) {
      final joined = (c['a'] as List).join();
      expect(tokenize(joined).join(), joined);
    }
  });
}
