/**
 * 3-way merge conformance: the SAME canonical vectors as pncore-py
 * (pn-core/vectors/merge-*.json + openmeta-*.json, generator
 * pncore/py/gen_vectors.py) — copied verbatim into tests/fixtures/. The TS
 * port must match pncore byte-for-byte, including §5.3 side-updatedAt LWW
 * (tie -> remote) and diff3 conflict-marker spacing.
 */
import { describe, it, expect } from 'vitest';
import { merge, mergeTags, mergeOpenMeta, tokenize } from '../src/lib/merge';

import v01 from './fixtures/merge-01-clean-parallel-inserts.json';
import v02 from './fixtures/merge-02-disjoint-ends.json';
import v03 from './fixtures/merge-03-overlap-markers.json';
import v04 from './fixtures/merge-04-same-edit-both.json';
import v05 from './fixtures/merge-05-local-unchanged.json';
import v06 from './fixtures/merge-06-remote-unchanged.json';
import v07 from './fixtures/merge-07-tags-union.json';
import v08 from './fixtures/merge-08-tags-removal.json';
import v09 from './fixtures/merge-09-meta-lww.json';
import v10 from './fixtures/merge-10-unicode-ru-emoji.json';
import v11 from './fixtures/merge-11-empty-base-both-insert.json';
import v12 from './fixtures/merge-12-deleted-one-side.json';
import v13 from './fixtures/merge-13-deleted-both.json';
import v14 from './fixtures/merge-14-insert-vs-delete.json';
import v15 from './fixtures/merge-15-multiline-conflict.json';
import v16 from './fixtures/merge-16-lww-remote-newer.json';
import v17 from './fixtures/merge-17-lww-tie-remote.json';
import v18 from './fixtures/merge-18-lww-local-newer.json';

import om01 from './fixtures/openmeta-01-object-value-equal.json';
import om02 from './fixtures/openmeta-02-object-value-local-one-sided-partial.json';
import om03 from './fixtures/openmeta-03-object-local-delete-server-unchanged.json';
import om04 from './fixtures/openmeta-04-object-fullremote-server-delete-untouched.json';
import om05 from './fixtures/openmeta-05-object-value-tie-server.json';

const VECTOR_FILES = [v01, v02, v03, v04, v05, v06, v07, v08, v09, v10, v11, v12, v13, v14, v15, v16, v17, v18];

const OM_VECTOR_FILES = [om01, om02, om03, om04, om05];

interface OmVector {
  name: string;
  base: Record<string, unknown>;
  local: Record<string, unknown>;
  server: Record<string, unknown>;
  localTs: string;
  serverTs: string;
  fullRemote: boolean;
  expected: Record<string, unknown>;
}

interface Side {
  text: string;
  meta: Record<string, unknown>;
  updatedAt: string;
}
interface Vector extends Side {
  name: string;
  base: Side;
  local: Side;
  remote: Side;
  expected: Side & { flags?: Record<string, unknown> };
}

describe('pncore canonical merge vectors (§5)', () => {
  for (const raw of VECTOR_FILES) {
    const v = raw as unknown as Vector;
    it(`merge: ${v.name}`, () => {
      const got = merge(v.base, v.local, v.remote);
      expect(got.text).toBe(v.expected.text);
      expect(got.meta).toEqual(v.expected.meta);
      expect(got.updatedAt).toBe(v.expected.updatedAt);
      expect(got.flags).toEqual(v.expected.flags ?? {});
    });
  }
});

describe('tokenizer mirrors pncore regex \\s+|\\w+|[^\\w\\s] (Unicode)', () => {
  it('concatenation is lossless; word/punct/space classes', () => {
    const s = 'привет, мир!\n  two\ttabs 🦊x';
    expect(tokenize(s).join('')).toBe(s);
    expect(tokenize('hello world')).toEqual(['hello', ' ', 'world']);
    expect(tokenize('a.б')).toEqual(['a', '.', 'б']);
    expect(tokenize('')).toEqual([]);
  });
});

describe('mergeTags (§5.2)', () => {
  it('union keeps base order; removed-in-both disappears; new sorted', () => {
    expect(mergeTags(['b', 'a'], ['b', 'a', 'z'], ['b', 'a', 'c'])).toEqual(['b', 'a', 'c', 'z']);
    expect(mergeTags(['gone'], [], [])).toEqual([]);
    expect(mergeTags(['x'], [], ['x'])).toEqual(['x']);
  });
});

describe('pncore canonical openMeta vectors (§6 B3.1, structural values)', () => {
  for (const raw of OM_VECTOR_FILES) {
    const v = raw as unknown as OmVector;
    it(`mergeOpenMeta: ${v.name}`, () => {
      const got = mergeOpenMeta(v.base, v.local, v.server, v.localTs, v.serverTs, v.fullRemote);
      expect(got).toEqual(v.expected);
    });
  }
});

describe('mergeOpenMeta (§6 + Rev 1.1 R1.1-2)', () => {
  it('per-key LWW with server-tie; local-only key survives', () => {
    const om = mergeOpenMeta(
      { sortKey: 'a', published: false },
      { sortKey: 'b', published: false, extra: 1 },
      { sortKey: 'a', published: true },
      '2026-01-05',
      '2026-01-03',
    );
    expect(om.sortKey).toBe('b'); // local newer wins for differing keys
    // pncore compares ONLY timestamps — localTs > serverTs -> local value wins
    // for every differing key (no per-side change detection): published=false.
    expect(om.published).toBe(false);
    expect(om.extra).toBe(1); // local-only key survives
  });

  it('full_remote: key in base but absent on server + untouched locally -> deleted', () => {
    const om = mergeOpenMeta(
      { sortKey: 'k', folderOpenId: 'F' },
      { sortKey: 'k' },
      { sortKey: 'k' },
      '2026-01-01',
      '2026-01-02',
      true,
    );
    expect('folderOpenId' in om).toBe(false);
  });

  it('full_remote: local edit over server deletion -> local wins', () => {
    const om = mergeOpenMeta(
      { folderOpenId: 'F' },
      { folderOpenId: 'G' },
      {},
      '2026-01-01',
      '2026-01-02',
      true,
    );
    expect(om.folderOpenId).toBe('G');
  });

  it('partial path: missing server key is no-change, NOT deletion', () => {
    const om = mergeOpenMeta({ folderOpenId: 'F' }, { folderOpenId: 'F' }, {}, '2026-01-01', '2026-01-02', false);
    expect(om.folderOpenId).toBe('F');
  });

  it('locally deleted + server unchanged -> stays deleted', () => {
    const om = mergeOpenMeta({ sortKey: 'a', published: true }, { sortKey: 'a' }, { sortKey: 'a', published: true }, 'x', 'y', false);
    expect('published' in om).toBe(false);
  });
});
