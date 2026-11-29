/// 3-way merge per PROTOCOL.md §5 — 1:1 port of pncore/merge.py.
///
/// Tokenization: regex ``\s+|\w+|[^\w\s]`` (whitespace runs / word runs incl.
/// Unicode letters+digits / single punctuation char). Concatenation of tokens
/// == original string exactly.
///
/// Diff: SequenceMatcher(autojunk=False) on token sequences, opcodes
/// ``(tag, i1, i2, j1, j2)`` in base coords.
///
/// Three-way walk (diff3-style):
/// * intervals of local and remote change that do NOT interact -> both applied;
/// * a pure insert at position p gets effective width [p, p+1) for interaction
///   tests, so insert-at-p vs delete-covering-p is a conflict;
/// * interacting intervals are chained into one conflict zone; the side texts
///   are the full side slices spanning the zone (git diff3 style);
/// * if both side slices are string-equal -> no markers (shared edit);
/// * conflict block occupies its own lines, single pre/post '\n' rules —
///   literally from merge.py.
library;

import 'sequence_matcher.dart';

final RegExp _tokenRe = RegExp(r'\s+|\w+|[^\w\s]', unicode: true);

const String localMarker = '<<<<<<< PersonalNotes local';
const String separator = '=======';
const String remoteMarker = '>>>>>>> PersonalNotes remote';

const List<String> lwwFields = ['pinned', 'folderId', 'markdown', 'trashedAt'];

List<String> tokenize(String s) =>
    [for (final m in _tokenRe.allMatches(s)) m[0]!];

/// non-equal opcodes of SequenceMatcher(None, base, other, autojunk:false).
List<Opcode> _diffOps(List<String> base, List<String> other) {
  final sm = SequenceMatcher(base, other);
  return [for (final op in sm.getOpcodes()) if (op.tag != 'equal') op];
}

/// effective width: (i1, max(i2, i1+1))
(int, int) _effWidth(Opcode op) => (op.i1, op.i2 > op.i1 + 1 ? op.i2 : op.i1 + 1);

bool _interacts(Opcode a, Opcode b) {
  final (a1, a2) = _effWidth(a);
  final (b1, b2) = _effWidth(b);
  return a1 < b2 && b1 < a2;
}

class MergeTextResult {
  final String text;
  final int conflicts;
  const MergeTextResult(this.text, this.conflicts);
}

/// Return (merged_text, conflict_count). diff3-walk from merge.py.
MergeTextResult mergeText(String base, String local, String remote) {
  final bt = tokenize(base), lt = tokenize(local), rt = tokenize(remote);
  final lc = _diffOps(bt, lt), rc = _diffOps(bt, rt);
  final out = StringBuffer();
  var conflicts = 0;
  var i = 0, li = 0, ri = 0;
  final nb = bt.length;
  while (i < nb || li < lc.length || ri < rc.length) {
    Opcode? ln = li < lc.length ? lc[li] : null;
    Opcode? rn = ri < rc.length ? rc[ri] : null;
    if (ln == null && rn == null) {
      if (i < nb) out.write(bt.sublist(i).join());
      break;
    }
    if (ln != null && rn != null && _interacts(ln, rn)) {
      final zl = <Opcode>[ln];
      final zr = <Opcode>[rn];
      final z0 = ln.i1 < rn.i1 ? ln.i1 : rn.i1;
      var z1 = ln.i2 > rn.i2 ? ln.i2 : rn.i2;
      var grew = true;
      while (grew) {
        grew = false;
        while (li + 1 < lc.length && lc[li + 1].i1 < z1) {
          li++;
          zl.add(lc[li]);
          if (lc[li].i2 > z1) z1 = lc[li].i2;
          grew = true;
        }
        while (ri + 1 < rc.length && rc[ri + 1].i1 < z1) {
          ri++;
          zr.add(rc[ri]);
          if (rc[ri].i2 > z1) z1 = rc[ri].i2;
          grew = true;
        }
      }
      out.write(bt.sublist(i, z0).join());
      final ltxt = lt.sublist(zl.first.j1, zl.last.j2).join();
      final rtxt = rt.sublist(zr.first.j1, zr.last.j2).join();
      if (ltxt == rtxt) {
        out.write(ltxt);
      } else {
        conflicts++;
        final soFar = out.toString();
        final pre = soFar.isNotEmpty && !soFar.endsWith('\n') ? '\n' : '';
        final rest = bt.sublist(z1).join();
        final post = rest.isNotEmpty && !rest.startsWith('\n') ? '\n' : '';
        out.write(pre +
            localMarker +
            '\n' +
            ltxt +
            '\n' +
            separator +
            '\n' +
            rtxt +
            '\n' +
            remoteMarker +
            post);
      }
      i = z1;
      li++;
      ri++;
      continue;
    }
    final takeLocal = rn == null || (ln != null && ln.i1 <= rn.i1);
    final Opcode ch = takeLocal ? ln! : rn;
    final src = takeLocal ? lt : rt;
    out.write(bt.sublist(i, ch.i1).join());
    out.write(src.sublist(ch.j1, ch.j2).join());
    i = ch.i2;
    if (takeLocal) {
      li++;
    } else {
      ri++;
    }
  }
  return MergeTextResult(out.toString(), conflicts);
}

List<String> mergeTags(List<String> base, List<String> local, List<String> remote) {
  final lset = local.toSet(), rset = remote.toSet(), bset = base.toSet();
  final out = <String>[];
  final seen = <String>{};
  for (final t in base) {
    // base order, tag survives unless deleted in BOTH branches
    if (!seen.contains(t) && (lset.contains(t) || rset.contains(t))) {
      out.add(t);
      seen.add(t);
    }
  }
  final fresh = <String>{...lset, ...rset}.where((t) => !bset.contains(t)).toList()
    ..sort(_cmpRunes);
  for (final t in fresh) {
    if (!seen.contains(t)) out.add(t);
  }
  return out;
}

int _cmpRunes(String x, String y) {
  final xr = x.runes.toList(), yr = y.runes.toList();
  for (var i = 0; i < xr.length && i < yr.length; i++) {
    if (xr[i] != yr[i]) return xr[i] - yr[i];
  }
  return xr.length - yr.length;
}

Object? _lww(Map local, Map remote, String field, Object? default_,
    String localUpdated, String remoteUpdated) {
  // §5.3: LWW by the SIDE updatedAt stamps (meta dicts never carry one).
  final src = localUpdated.compareTo(remoteUpdated) > 0
      ? local
      : remote; // equality -> remote
  return src.containsKey(field) ? src[field] : default_;
}

class MergeResult {
  final String text;
  final Map meta;
  final String updatedAt;
  final Map flags;
  const MergeResult(
      {required this.text, required this.meta, required this.updatedAt, required this.flags});

  Map<String, Object?> toJson() =>
      {'text': text, 'meta': meta, 'updatedAt': updatedAt, 'flags': flags};
}

/// merge(base, local, remote) -> {text, meta, updatedAt, flags}.
///
/// Each input is ``{"text": str, "meta": {...}, "updatedAt": iso-str}``.
MergeResult merge(Map<String, dynamic> base, Map<String, dynamic> local,
    Map<String, dynamic> remote) {
  final bmeta = (base['meta'] as Map?) ?? {};
  final lmeta = (local['meta'] as Map?) ?? {};
  final rmeta = (remote['meta'] as Map?) ?? {};

  final tr = mergeText(
      (base['text'] as String?) ?? '',
      (local['text'] as String?) ?? '',
      (remote['text'] as String?) ?? '');
  final text = tr.text;
  final flags = <String, Object?>{};
  if (tr.conflicts > 0) flags['textConflict'] = true;

  final meta = <String, Object?>{};
  final nl = text.indexOf('\n');
  meta['title'] = nl < 0 ? text : text.substring(0, nl);
  meta['tags'] = mergeTags(
      _tagList(bmeta['tags']), _tagList(lmeta['tags']), _tagList(rmeta['tags']));
  const defaults = {
    'pinned': false,
    'folderId': null,
    'markdown': true,
    'trashedAt': null,
  };
  final lu = (local['updatedAt'] as String?) ?? '';
  final ru = (remote['updatedAt'] as String?) ?? '';
  for (final f in lwwFields) {
    meta[f] = _lww(lmeta, rmeta, f, defaults[f], lu, ru);
  }

  final ld = _truthy(lmeta['deleted']), rd = _truthy(rmeta['deleted']);
  if (ld && rd) {
    meta['deleted'] = true;
    flags['deletedConflict'] = 'both';
  } else if (ld || rd) {
    meta['deleted'] = false;
    meta['conflict'] = {'deleted': true};
    flags['deletedConflict'] = true;
  } else {
    meta['deleted'] = false;
  }

  final updatedAt = lu.compareTo(ru) > 0 ? lu : ru; // tie -> identical anyway

  return MergeResult(text: text, meta: meta, updatedAt: updatedAt, flags: flags);
}

List<String> _tagList(Object? v) =>
    v == null ? const [] : (v as List).cast<String>();

bool _truthy(Object? v) => v == true || (v is num && v != 0) || (v is String && v.isNotEmpty);
