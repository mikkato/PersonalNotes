/**
 * 3-way merge per PROTOCOL.md §5 — TypeScript port of pn-core/py/pncore/merge.py
 * (+ merge_open_meta from pncore/sync.py, incl. Rev 1.1 §R1.1-2 full_remote).
 *
 * Deterministic and byte-compatible with pncore-py: SequenceMatcher replicates
 * difflib (autojunk=False): same greedy longest-match recursion, same
 * earliest-in-a / earliest-in-b tie-break, same opcode construction.
 *
 * Tokenization mirrors Python regex \s+|\w+|[^\w\s] with Unicode semantics:
 * JS \w is ASCII-only, so \p{L}\p{N}\p{M}\p{Pc} (≈ Python's Unicode \w) is used.
 */

export const LOCAL_MARKER = '<<<<<<< PersonalNotes local';
export const SEPARATOR = '=======';
export const REMOTE_MARKER = '>>>>>>> PersonalNotes remote';

const TOKEN_RE = /\s+|[\p{L}\p{N}\p{M}\p{Pc}_]+|[^\s\p{L}\p{N}\p{M}\p{Pc}_]/gu;

export function tokenize(s: string): string[] {
  return s.match(TOKEN_RE) ?? [];
}

// ---- difflib.SequenceMatcher(autojunk=False) port ----
export interface Opcode {
  tag: 'replace' | 'delete' | 'insert' | 'equal';
  i1: number;
  i2: number;
  j1: number;
  j2: number;
}

type Match = [i: number, j: number, k: number];

function findLongestMatch(
  a: string[],
  b: string[],
  b2j: Map<string, number[]>,
  alo: number,
  ahi: number,
  blo: number,
  bhi: number,
): Match {
  let besti = alo;
  let bestj = blo;
  let bestsize = 0;
  let j2len = new Map<number, number>();
  for (let i = alo; i < ahi; i++) {
    const newj2len = new Map<number, number>();
    const js = b2j.get(a[i]!);
    if (js) {
      for (const j of js) {
        if (j < blo) continue;
        if (j >= bhi) break;
        const k = (j2len.get(j - 1) ?? 0) + 1;
        newj2len.set(j, k);
        if (k > bestsize) {
          besti = i - k + 1;
          bestj = j - k + 1;
          bestsize = k;
        }
      }
    }
    j2len = newj2len;
  }
  // extend backwards / forwards over equal elements (no junk in our use)
  while (besti > alo && bestj > blo && a[besti - 1] === b[bestj - 1]) {
    besti--;
    bestj--;
    bestsize++;
  }
  while (besti + bestsize < ahi && bestj + bestsize < bhi && a[besti + bestsize] === b[bestj + bestsize]) {
    bestsize++;
  }
  return [besti, bestj, bestsize];
}

export function getOpcodes(a: string[], b: string[]): Opcode[] {
  // __chain_b
  const b2j = new Map<string, number[]>();
  for (let i = 0; i < b.length; i++) {
    const arr = b2j.get(b[i]!);
    if (arr) arr.push(i);
    else b2j.set(b[i]!, [i]);
  }
  // get_matching_blocks (queue-based recursion, no junk, no popular)
  const la = a.length;
  const lb = b.length;
  const queue: [number, number, number, number][] = [[0, la, 0, lb]];
  let blocks: Match[] = [];
  while (queue.length) {
    const [alo, ahi, blo, bhi] = queue.pop()!;
    const [i, j, k] = findLongestMatch(a, b, b2j, alo, ahi, blo, bhi);
    if (k) {
      blocks.push([i, j, k]);
      if (alo < i && blo < j) queue.push([alo, i, blo, j]);
      if (i + k < ahi && j + k < bhi) queue.push([i + k, ahi, j + k, bhi]);
    }
  }
  blocks.sort((x, y) => x[0] - y[0] || x[1] - y[1] || x[2] - y[2]);
  // collapse adjacent equal blocks
  const nonAdjacent: Match[] = [];
  let i1 = 0;
  let j1 = 0;
  let k1 = 0;
  for (const [i2, j2, k2] of blocks) {
    if (i1 + k1 === i2 && j1 + k1 === j2) {
      k1 += k2;
    } else {
      if (k1) nonAdjacent.push([i1, j1, k1]);
      i1 = i2;
      j1 = j2;
      k1 = k2;
    }
  }
  if (k1) nonAdjacent.push([i1, j1, k1]);
  nonAdjacent.push([la, lb, 0]);

  // get_opcodes
  const answer: Opcode[] = [];
  let i = 0;
  let j = 0;
  for (const [ai, bj, size] of nonAdjacent) {
    let tag: Opcode['tag'] | '' = '';
    if (i < ai && j < bj) tag = 'replace';
    else if (i < ai) tag = 'delete';
    else if (j < bj) tag = 'insert';
    if (tag) answer.push({ tag, i1: i, i2: ai, j1: j, j2: bj });
    i = ai + size;
    j = bj + size;
    if (size) answer.push({ tag: 'equal', i1: ai, i2: i, j1: bj, j2: j });
  }
  return answer;
}

function diffOps(base: string[], other: string[]): Opcode[] {
  return getOpcodes(base, other).filter((o) => o.tag !== 'equal');
}

interface Interval {
  i1: number;
  i2: number;
  j1: number;
  j2: number;
}

/** Pure insert at p gets effective width [p, p+1) for interaction tests. */
function effWidth(op: Interval): [number, number] {
  return [op.i1, Math.max(op.i2, op.i1 + 1)];
}

function interacts(a: Interval, b: Interval): boolean {
  const [a1, a2] = effWidth(a);
  const [b1, b2] = effWidth(b);
  return a1 < b2 && b1 < a2;
}

/** Returns [mergedText, conflictCount]. */
export function mergeText(base: string, local: string, remote: string): [string, number] {
  const bt = tokenize(base);
  const lt = tokenize(local);
  const rt = tokenize(remote);
  const lc: Interval[] = diffOps(bt, lt);
  const rc: Interval[] = diffOps(bt, rt);
  const out: string[] = [];
  let conflicts = 0;
  let i = 0;
  let li = 0;
  let ri = 0;
  const nb = bt.length;
  while (i < nb || li < lc.length || ri < rc.length) {
    const ln = li < lc.length ? lc[li] ?? null : null;
    const rn = ri < rc.length ? rc[ri] ?? null : null;
    if (ln === null && rn === null) {
      if (i < nb) out.push(bt.slice(i).join(''));
      break;
    }
    if (ln && rn && interacts(ln, rn)) {
      const zl = [ln];
      const zr = [rn];
      const z0 = Math.min(ln.i1, rn.i1);
      let z1 = Math.max(ln.i2, rn.i2);
      let grew = true;
      while (grew) {
        grew = false;
        while (li + 1 < lc.length && lc[li + 1]!.i1 < z1) {
          li++;
          zl.push(lc[li]!);
          z1 = Math.max(z1, lc[li]!.i2);
          grew = true;
        }
        while (ri + 1 < rc.length && rc[ri + 1]!.i1 < z1) {
          ri++;
          zr.push(rc[ri]!);
          z1 = Math.max(z1, rc[ri]!.i2);
          grew = true;
        }
      }
      out.push(bt.slice(i, z0).join(''));
      const ltxt = lt.slice(zl[0]!.j1, zl[zl.length - 1]!.j2).join('');
      const rtxt = rt.slice(zr[0]!.j1, zr[zr.length - 1]!.j2).join('');
      if (ltxt === rtxt) {
        out.push(ltxt);
      } else {
        conflicts++;
        const soFar = out.join('');
        const pre = soFar && !soFar.endsWith('\n') ? '\n' : '';
        const rest = bt.slice(z1).join('');
        const post = rest && !rest.startsWith('\n') ? '\n' : '';
        out.push(`${pre}${LOCAL_MARKER}\n${ltxt}\n${SEPARATOR}\n${rtxt}\n${REMOTE_MARKER}${post}`);
      }
      i = z1;
      li++;
      ri++;
      continue;
    }
    const takeLocal = rn === null || (ln !== null && ln.i1 <= rn.i1);
    const ch = (takeLocal ? ln : rn)!;
    const src = takeLocal ? lt : rt;
    out.push(bt.slice(i, ch.i1).join(''));
    out.push(src.slice(ch.j1, ch.j2).join(''));
    i = ch.i2;
    if (takeLocal) li++;
    else ri++;
  }
  return [out.join(''), conflicts];
}

export function mergeTags(base: string[], local: string[], remote: string[]): string[] {
  const lset = new Set(local);
  const rset = new Set(remote);
  const bset = new Set(base);
  const out: string[] = [];
  const seen = new Set<string>();
  for (const t of base) {
    // base order survives unless deleted in BOTH branches
    if (!seen.has(t) && (lset.has(t) || rset.has(t))) {
      out.push(t);
      seen.add(t);
    }
  }
  // new tags appended, sorted by Unicode code point
  const nw = [...new Set([...lset, ...rset])].filter((t) => !bset.has(t)).sort((x, y) => (x < y ? -1 : x > y ? 1 : 0));
  for (const t of nw) if (!seen.has(t)) out.push(t);
  return out;
}

type Meta = Record<string, unknown>;
export interface MergeSide {
  text?: string;
  meta?: Meta;
  updatedAt?: string;
}
export interface MergeResult {
  text: string;
  meta: Meta;
  updatedAt: string;
  flags: Record<string, unknown>;
}

const LWW_FIELDS = ['pinned', 'folderId', 'markdown', 'trashedAt'] as const;
const LWW_DEFAULTS: Record<string, unknown> = {
  pinned: false,
  folderId: null,
  markdown: true,
  trashedAt: null,
};

/**
 * Structural equality for JSON values, matching pncore's Python `==`:
 * objects compare key-wise regardless of insertion order, arrays are
 * order-sensitive. Used by mergeOpenMeta so object/array values compare
 * structurally, not by reference.
 */
function canonicalize(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(canonicalize);
  if (v && typeof v === 'object') {
    const o = v as Record<string, unknown>;
    const out: Record<string, unknown> = {};
    for (const k of Object.keys(o).sort()) out[k] = canonicalize(o[k]);
    return out;
  }
  return v;
}

function jsonEq(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (a && b && typeof a === 'object' && typeof b === 'object') {
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    return JSON.stringify(canonicalize(a)) === JSON.stringify(canonicalize(b));
  }
  return false;
}

/**
 * §5.3 LWW by the SIDE `updatedAt` stamps (tie -> remote). The meta dicts
 * never carry an updatedAt, so the side stamps passed here are the only
 * sane comparison basis (matches pncore._lww after the §5.3 fix).
 */
function lww(local: Meta, remote: Meta, field: string,
            localUpdated: string, remoteUpdated: string): unknown {
  const src = localUpdated > remoteUpdated ? local : remote; // equality -> remote
  return field in src ? src[field] : LWW_DEFAULTS[field];
}

/** merge(base, local, remote) → {text, meta, updatedAt, flags} (§5). */
export function merge(base: MergeSide, local: MergeSide, remote: MergeSide): MergeResult {
  const bmeta = base.meta ?? {};
  const lmeta = local.meta ?? {};
  const rmeta = remote.meta ?? {};

  const [text, nconf] = mergeText(base.text ?? '', local.text ?? '', remote.text ?? '');
  const flags: Record<string, unknown> = {};
  if (nconf) flags.textConflict = true;

  const meta: Meta = {};
  meta.title = text.split('\n', 1)[0];
  meta.tags = mergeTags(
    (bmeta.tags as string[]) ?? [],
    (lmeta.tags as string[]) ?? [],
    (rmeta.tags as string[]) ?? [],
  );
  const lu0 = local.updatedAt ?? '';
  const ru0 = remote.updatedAt ?? '';
  // §5.3: LWW by the side updatedAt stamps (tie -> remote).
  for (const f of LWW_FIELDS) {
    meta[f] = lww(lmeta, rmeta, f, lu0, ru0);
  }

  const ld = Boolean(lmeta.deleted);
  const rd = Boolean(rmeta.deleted);
  if (ld && rd) {
    meta.deleted = true;
    flags.deletedConflict = 'both';
  } else if (ld || rd) {
    meta.deleted = false;
    meta.conflict = { deleted: true };
    flags.deletedConflict = true;
  } else {
    meta.deleted = false;
  }

  const lu = local.updatedAt ?? '';
  const ru = remote.updatedAt ?? '';
  const updatedAt = lu > ru ? lu : ru; // tie -> identical strings anyway
  return { text, meta, updatedAt, flags };
}

/**
 * Per-key LWW merge of openMeta (pncore sync.merge_open_meta, Rev 1.1 §R1.1-2).
 * full_remote=true (409 path, server sends the FULL item): a key present in
 * base but missing on the server is a server-side DELETION, symmetric to a
 * local deletion. On partial paths, a missing server key means no-change.
 */
export function mergeOpenMeta(
  base: Meta,
  local: Meta,
  server: Meta,
  localTs: string,
  serverTs: string,
  fullRemote = false,
): Meta {
  const out: Meta = { ...base };
  const b = base ?? {};
  const l = local ?? {};
  const s = server ?? {};
  const keys = new Set<string>([...Object.keys(l), ...Object.keys(s)]);
  if (fullRemote) for (const k of Object.keys(b)) keys.add(k);
  for (const k of keys) {
    const inL = k in l;
    const inS = k in s;
    const lv = l[k];
    const sv = s[k];
    if (!inL && !inS) {
      delete out[k]; // full_remote: deleted on both sides
    } else if (!inL) {
      // locally absent: unchanged server value == base -> local deletion survives
      if (k in b && jsonEq(b[k], sv)) delete out[k];
      else out[k] = sv;
    } else if (!inS) {
      if (fullRemote && k in b) {
        // server (full snapshot) deleted the key: untouched local deletion
        // survives; a local edit over it -> local wins
        if (jsonEq(lv, b[k])) delete out[k];
        else out[k] = lv;
      } else {
        out[k] = lv; // server silent on key = no-change
      }
    } else if (jsonEq(lv, sv)) {
      out[k] = lv;
    } else {
      out[k] = localTs > serverTs ? lv : sv;
    }
  }
  return out;
}
