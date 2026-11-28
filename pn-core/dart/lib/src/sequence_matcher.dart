/// Port of CPython `difflib.SequenceMatcher` (junk=None, autojunk=False).
///
/// Per design D4: the reference merge.py uses `difflib.SequenceMatcher(
/// autojunk=False)` and vectors were generated with it — diff_match_patch has
/// a different algorithm and would shift opcode boundaries. This is a literal
/// port of find_longest_match / get_matching_blocks / get_opcodes with the
/// junk machinery removed (junk=None ⇒ isbjunk() is False everywhere, so the
/// junk-extension loops of CPython are no-ops and were folded away).
library;

import 'dart:collection';

class Opcode {
  final String tag; // 'equal' | 'delete' | 'insert' | 'replace'
  final int i1, i2, j1, j2;
  const Opcode(this.tag, this.i1, this.i2, this.j1, this.j2);

  @override
  String toString() => '($tag, $i1, $i2, $j1, $j2)';

  @override
  bool operator ==(Object o) =>
      o is Opcode &&
      o.tag == tag &&
      o.i1 == i1 &&
      o.i2 == i2 &&
      o.j1 == j1 &&
      o.j2 == j2;

  @override
  int get hashCode => Object.hash(tag, i1, i2, j1, j2);
}

class MatchingBlock {
  final int i, j, size;
  const MatchingBlock(this.i, this.j, this.size);

  @override
  String toString() => '($i, $j, $size)';
}

class SequenceMatcher {
  final List<String> a;
  final List<String> b;

  /// element -> sorted positions in b (Python b2j dict).
  final Map<String, List<int>> b2j = HashMap<String, List<int>>();

  SequenceMatcher(this.a, this.b) {
    for (var j = 0; j < b.length; j++) {
      b2j.putIfAbsent(b[j], () => <int>[]).add(j);
    }
  }

  /// find_longest_match(alo, ahi, blo, bhi) -> (i, j, k), junk-free path
  /// (CPython j2len chaining; popular/never sets are empty with junk=None).
  (int, int, int) findLongestMatch(int alo, int ahi, int blo, int bhi) {
    var besti = alo;
    var bestj = blo;
    var bestsize = 0;

    var j2len = <int, int>{};
    for (var i = alo; i < ahi; i++) {
      final newJ2Len = <int, int>{};
      final bj = b2j[a[i]];
      if (bj != null) {
        for (final j in bj) {
          if (j < blo) continue;
          if (j >= bhi) break;
          final k = (j2len[j - 1] ?? 0) + 1;
          newJ2Len[j] = k;
          if (k > bestsize) {
            besti = i - k + 1;
            bestj = j - k + 1;
            bestsize = k;
          }
        }
      }
      j2len = newJ2Len;
    }

    // CPython keeps these extension loops even with junk=None (they extend
    // the best match by adjacent equal elements at window bounds).
    while (besti > alo && bestj > blo && a[besti - 1] == b[bestj - 1]) {
      besti--;
      bestj--;
      bestsize++;
    }
    while (besti + bestsize < ahi &&
        bestj + bestsize < bhi &&
        a[besti + bestsize] == b[bestj + bestsize]) {
      bestsize++;
    }
    return (besti, bestj, bestsize);
  }

  List<MatchingBlock> getMatchingBlocks() {
    final la = a.length, lb = b.length;
    final queue = <List<int>>[
      [0, la, 0, lb],
    ];
    final blocks = <MatchingBlock>[];
    while (queue.isNotEmpty) {
      final q = queue.removeLast();
      final alo = q[0], ahi = q[1], blo = q[2], bhi = q[3];
      final (i, j, k) = findLongestMatch(alo, ahi, blo, bhi);
      if (k > 0) {
        blocks.add(MatchingBlock(i, j, k));
        if (alo < i && blo < j) queue.add([alo, i, blo, j]);
        if (i + k < ahi && j + k < bhi) queue.add([i + k, ahi, j + k, bhi]);
      }
    }
    blocks.sort((x, y) => x.i != y.i
        ? x.i - y.i
        : (x.j != y.j ? x.j - y.j : x.size - y.size));

    // collapse adjacent blocks
    final merged = <MatchingBlock>[];
    var i1 = 0, j1 = 0, k1 = 0;
    for (final blk in blocks) {
      final i2 = blk.i, j2 = blk.j, k2 = blk.size;
      if (i1 + k1 == i2 && j1 + k1 == j2) {
        k1 += k2;
      } else {
        if (k1 != 0) merged.add(MatchingBlock(i1, j1, k1));
        i1 = i2;
        j1 = j2;
        k1 = k2;
      }
    }
    if (k1 != 0) merged.add(MatchingBlock(i1, j1, k1));
    merged.add(MatchingBlock(la, lb, 0)); // sentinel
    return merged;
  }

  List<Opcode> getOpcodes() {
    final opcodes = <Opcode>[];
    var i = 0, j = 0;
    for (final blk in getMatchingBlocks()) {
      final ai = blk.i, bj = blk.j, size = blk.size;
      String? tag;
      if (i < ai && j < bj) {
        tag = 'replace';
      } else if (i < ai) {
        tag = 'delete';
      } else if (j < bj) {
        tag = 'insert';
      }
      if (tag != null) {
        opcodes.add(Opcode(tag, i, ai, j, bj));
      }
      i = ai + size;
      j = bj + size;
      if (size > 0) opcodes.add(Opcode('equal', ai, i, bj, j));
    }
    return opcodes;
  }
}
