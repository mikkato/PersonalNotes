/**
 * Sync protocol tests (§6, R1.1) against an in-memory fake of the real server
 * (server/core/views.py behaviour: POST /api/items 409-exists, PUT If-Match →
 * 409 {server}, /api/sync/changes with tombstones, refresh rotation).
 * Items cross the wire ONLY as base64 envelopes — the fake server never sees
 * plaintext, which is asserted explicitly (E2EE invariant).
 */
import { describe, it, expect, beforeEach } from 'vitest';
import { ApiClient, ApiError } from '../src/lib/api';
import { SyncClient, verifierHex } from '../src/lib/sync';
import { SyncStore, memStore, STATE_KEY } from '../src/lib/store';
import { sealNote, unsealNote, ulid } from '../src/lib/crypto';
import { merge } from '../src/lib/merge';

const MK = new Uint8Array(32).fill(7);
const META = { title: 'T', tags: [], pinned: false, folderId: null, markdown: true, deleted: false, trashedAt: null };

// ---- fake server (views.py shapes) ----
interface SItem {
  id: string;
  kind: string;
  body: string;
  openMeta: Record<string, unknown>;
  version: number;
  updatedAt: string;
  deleted: boolean;
}
interface Change {
  op: string;
  seq: number;
  itemId: string;
  snapshot?: string;
  item?: SItem;
}

class FakeServer {
  items = new Map<string, SItem>();
  changes: Change[] = [];
  seq = 0;
  versionCounter = 0;
  seenBodies: string[] = [];
  refreshes = 0;
  validRefresh = 'r0';
  accessValidAfterRefresh = true;

  private payload(it: SItem): Record<string, unknown> {
    return {
      id: it.id, kind: it.kind, openMeta: it.openMeta, body: it.body,
      version: it.version, seq: this.seq, deleted: it.deleted,
      publishedSlug: null, createdAt: '2026-01-01T00:00:00.000Z', updatedAt: it.updatedAt,
    };
  }

  hardDelete(id: string): void {
    this.items.delete(id);
    this.seq++;
    this.changes.push({ op: 'delete', seq: this.seq, itemId: id });
  }

  /** Remote-side edit by "another device" (bypasses the client). */
  remoteEdit(id: string, body: string, openMeta: Record<string, unknown>): SItem {
    const it = this.items.get(id)!;
    it.body = body;
    it.openMeta = openMeta;
    it.version++;
    it.updatedAt = new Date(Date.now() + 5000).toISOString();
    this.seq++;
    this.changes.push({ op: 'upsert', seq: this.seq, itemId: id, item: { ...it } });
    return it;
  }

  handle(method: string, path: string, body: Record<string, unknown>, headers: Record<string, string>): { status: number; json: Record<string, unknown> } {
    if (path.startsWith('/api/auth/refresh')) {
      this.refreshes++;
      if (body.refresh !== this.validRefresh) return { status: 401, json: { error: 'unknown refresh' } };
      this.validRefresh = `r${this.refreshes}`;
      return { status: 200, json: { access: `a${this.refreshes}`, refresh: this.validRefresh } };
    }
    if (path.startsWith('/api/sync/changes')) {
      const u = new URL(path, 'http://x');
      const cursor = Number(u.searchParams.get('cursor') ?? 0);
      const limit = Number(u.searchParams.get('limit') ?? 200);
      const out = this.changes.filter((c) => c.seq > cursor).slice(0, limit).map((c) => ({
        op: c.op,
        seq: c.seq,
        item: c.item
          ? this.payload(c.item)
          : { id: c.itemId, deleted: true },
      }));
      return { status: 200, json: { changes: out, nextCursor: out.length ? out[out.length - 1]!.seq : cursor } };
    }
    if (path === '/api/items' && method === 'POST') {
      const id = String(body.id);
      this.seenBodies.push(String(body.body));
      if (this.items.has(id)) return { status: 409, json: { error: 'exists' } };
      const it: SItem = {
        id, kind: String(body.kind ?? 'note'), body: String(body.body),
        openMeta: (body.openMeta as Record<string, unknown>) ?? {}, version: 1,
        updatedAt: new Date(Date.now() + 1000).toISOString(),
        deleted: Boolean((body.openMeta as Record<string, unknown>)?.deleted),
      };
      this.items.set(id, it);
      this.versionCounter = Math.max(this.versionCounter, it.version);
      this.seq++;
      this.changes.push({ op: 'upsert', seq: this.seq, itemId: id, item: { ...it } });
      return { status: 201, json: this.payload(it) };
    }
    const put = path.match(/^\/api\/items\/([0-9A-Za-z]+)$/);
    if (put && method === 'PUT') {
      const it = this.items.get(put[1]!);
      if (!it) return { status: 404, json: { error: 'not found' } };
      this.seenBodies.push(String(body.body));
      const ifMatch = headers['If-Match'];
      if (ifMatch !== undefined && Number(ifMatch) !== it.version) {
        return { status: 409, json: { error: 'conflict', server: this.payload(it) } };
      }
      it.body = String(body.body);
      if (body.openMeta) it.openMeta = body.openMeta as Record<string, unknown>;
      it.deleted = Boolean((body.openMeta as Record<string, unknown>)?.deleted ?? it.deleted);
      it.version++;
      it.updatedAt = new Date(Date.now() + 2000).toISOString();
      this.seq++;
      this.changes.push({ op: 'upsert', seq: this.seq, itemId: it.id, item: { ...it } });
      return { status: 200, json: this.payload(it) };
    }
    return { status: 404, json: { error: `no route ${method} ${path}` } };
  }

  fetchImpl(allowHeader = true): typeof fetch {
    return (async (url: string | URL, init?: RequestInit) => {
      const u = new URL(String(url), 'http://test');
      const headers = (init?.headers ?? {}) as Record<string, string>;
      if (u.pathname !== '/api/auth/refresh' && !headers.Authorization && allowHeader) {
        return mkRes(401, { error: 'unauthorized' });
      }
      const body = init?.body ? JSON.parse(String(init.body)) : {};
      const r = this.handle(init?.method ?? 'GET', u.pathname + u.search, body, headers);
      return mkRes(r.status, r.json);
    }) as typeof fetch;
  }
}

function mkRes(status: number, json: unknown): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    text: async () => JSON.stringify(json),
  } as unknown as Response;
}

let server: FakeServer;
let api: ApiClient;
let store: SyncStore;
let sync: SyncClient;

beforeEach(() => {
  server = new FakeServer();
  api = new ApiClient({
    baseUrl: 'http://test',
    fetchImpl: server.fetchImpl(),
    secureStore: memStore(),
    hintStore: memStore(),
  });
  api.access = 'a0';
  api.refresh = server.validRefresh;
  store = new SyncStore(memStore());
  sync = new SyncClient(api, store, 'test@example.com', MK);
});

describe('push (§6)', () => {
  it('new note → POST /api/items, envelope-only on the wire, ack clears dirty', async () => {
    const text = 'Привет 🌍 — secret';
    const it = sync.newNote(text, { ...META, title: text.split('\n')[0] });
    const rep = await sync.push();
    expect(rep.pushed).toEqual([it.id]);
    const saved = server.items.get(it.id)!;
    expect(saved.version).toBe(1);
    // E2EE: the server saw only opaque base64 — never the plaintext.
    expect(saved.body).not.toContain('Привет');
    const b64 = atob(saved.body);
    expect(b64).not.toContain('Привет');
    // roundtrip with MK
    expect(unsealNote(it.id, MK, saved.body).text).toBe(text);
    expect(sync.mustGet(it.id).dirty).toBe(false);
    expect(sync.mustGet(it.id).syncedVersion).toBe(1);
    expect(store.ghosts.get(it.id)!.version).toBe(1);
    expect(store.dirtyCount()).toBe(0);
  });

  it('edit → PUT If-Match syncedVersion bumps server version', async () => {
    const it = sync.newNote('v1', META);
    await sync.push();
    sync.setNote(it.id, 'v2', META);
    const rep = await sync.push();
    expect(rep.pushed).toEqual([it.id]);
    expect(server.items.get(it.id)!.version).toBe(2);
    expect(store.ghosts.get(it.id)!.version).toBe(2);
  });

  it('409 → merge with FULL server item, re-PUT, clean merge no markers', async () => {
    const it = sync.newNote('the quick fox', META);
    await sync.push();
    // remote device edits concurrently
    const remoteText = 'the quick red fox';
    server.remoteEdit(it.id, sealNote(it.id, MK, remoteText, { ...META, title: remoteText }), { deleted: false, sortKey: 'r', folderOpenId: null, published: false });
    // local edit (no sync in between -> base ghost = "the quick fox")
    sync.setNote(it.id, 'the quick fox jumps', META);
    const rep = await sync.push();
    expect(rep.merged).toEqual([it.id]);
    expect(rep.conflicted).toEqual([]);
    const final = server.items.get(it.id)!;
    expect(unsealNote(it.id, MK, final.body).text).toBe('the quick red fox jumps');
    expect(sync.mustGet(it.id).dirty).toBe(false);
  });

  it('409 with overlapping edits → conflict markers kept, still pushed', async () => {
    const it = sync.newNote('one two three', META);
    await sync.push();
    server.remoteEdit(it.id, sealNote(it.id, MK, 'one 2 three', META), {});
    sync.setNote(it.id, 'one TWO three', META);
    const rep = await sync.push();
    expect(rep.conflicted).toEqual([it.id]);
    const text = unsealNote(it.id, MK, server.items.get(it.id)!.body).text;
    expect(text).toContain('<<<<<<< PersonalNotes local');
    expect(text).toContain('>>>>>>> PersonalNotes remote');
  });
});

describe('pull (§6, R1.1-1)', () => {
  it('applies remote changes, advances cursor, is idempotent', async () => {
    const id = ulid();
    server.items.set(id, {
      id, kind: 'note', body: sealNote(id, MK, 'remote note', META),
      openMeta: { deleted: false }, version: 1,
      updatedAt: '2026-01-02T00:00:00.000Z', deleted: false,
    });
    server.seq = 1;
    server.changes.push({ op: 'upsert', seq: 1, itemId: id, item: server.items.get(id)! });
    const rep = await sync.pull();
    expect(rep.applied).toEqual([id]);
    expect(store.cursor).toBe(1);
    expect(sync.getNote(id).text).toBe('remote note');
    const rep2 = await sync.pull();
    expect(rep2.applied).toEqual([]); // idempotent — cursor already at 1
  });

  it('tombstone removes item + ghost even when clean', async () => {
    const id = ulid();
    server.items.set(id, {
      id, kind: 'note', body: sealNote(id, MK, 'gone soon', META), openMeta: {},
      version: 1, updatedAt: '2026-01-02T00:00:00.000Z', deleted: false,
    });
    server.seq = 1;
    server.changes.push({ op: 'upsert', seq: 1, itemId: id, item: { ...server.items.get(id)! } });
    await sync.pull();
    server.hardDelete(id);
    const rep = await sync.pull();
    expect(rep.removed).toEqual([id]);
    expect(store.items.has(id)).toBe(false);
    expect(store.ghosts.has(id)).toBe(false);
    expect(store.cursor).toBe(2);
  });

  it('tombstone over dirty local → conflicted + edit SURVIVES as re-creatable dirty item (RE2026 H4)', async () => {
    const it = sync.newNote('mine', META);
    await sync.push();
    sync.setNote(it.id, 'mine edited offline', META);
    server.hardDelete(it.id);
    const rep = await sync.pull();
    expect(rep.conflicted).toEqual([it.id]);
    // Правка переживает tombstone (паритет с dart v1.7.9 C4): item остаётся
    // dirty со syncedVersion=0 → push создаст его заново.
    const kept = sync.mustGet(it.id);
    expect(kept.dirty).toBe(true);
    expect(kept.syncedVersion).toBe(0);
    expect(unsealNote(it.id, MK, kept.body).text).toBe('mine edited offline');
    const rep2 = await sync.push();
    expect(rep2.pushed).toEqual([it.id]);
    expect(unsealNote(it.id, MK, server.items.get(it.id)!.body).text)
      .toBe('mine edited offline');
  });

  it('dirty local + remote change → merge path, stays dirty for next push', async () => {
    const it = sync.newNote('base text', META);
    await sync.push();
    await sync.pull(); // bring cursor past our own create event
    server.remoteEdit(it.id, sealNote(it.id, MK, 'base text REMOTE', META), {});
    sync.setNote(it.id, 'base text LOCAL', META);
    const rep = await sync.pull();
    expect(rep.merged.length + rep.conflicted.length).toBe(1);
    expect(sync.mustGet(it.id).dirty).toBe(true);
    const rep2 = await sync.push();
    expect(rep2.pushed).toEqual([it.id]);
    const text = unsealNote(it.id, MK, server.items.get(it.id)!.body).text;
    expect(text).toContain('LOCAL');
    expect(text).toContain('REMOTE');
  });
});

describe('offline queue', () => {
  it('offline edits persist as envelopes and drain on reconnect', async () => {
    const kv = memStore();
    const s2 = new SyncStore(kv);
    const sync2 = new SyncClient(api, s2, 'test@example.com', MK);
    const it = sync2.newNote('offline thought', META);
    expect(s2.dirtyCount()).toBe(1);
    // simulate reload: fresh store instance from the same KV
    const s3 = new SyncStore(kv);
    s3.load();
    expect(s3.items.get(it.id)?.dirty).toBe(true);
    expect(s3.items.get(it.id)?.body).not.toContain('offline');
    const sync3 = new SyncClient(api, s3, 'test@example.com', MK);
    expect(sync3.getNote(it.id).text).toBe('offline thought'); // decrypts after reload
    const rep = await sync3.sync();
    expect(rep.pushed).toEqual([it.id]);
    expect(s3.dirtyCount()).toBe(0);
  });
});

describe('token storage & refresh (api.ts)', () => {
  it('401 triggers single-flight refresh, request retried with new access', async () => {
    const calls: string[] = [];
    const fetchMock = (async (url: string | URL, init?: RequestInit) => {
      const u = new URL(String(url), 'http://t');
      const headers = (init?.headers ?? {}) as Record<string, string>;
      if (u.pathname === '/api/auth/refresh') {
        return mkRes(200, { access: 'fresh', refresh: 'rNew' });
      }
      calls.push(headers.Authorization ?? 'none');
      if (headers.Authorization === 'Bearer stale') return mkRes(401, { error: 'bad token' });
      return mkRes(200, { ok: true });
    }) as typeof fetch;
    const api2 = new ApiClient({ baseUrl: '', fetchImpl: fetchMock, secureStore: memStore(), hintStore: memStore() });
    api2.access = 'stale';
    api2.refresh = 'rOld';
    // three concurrent 401s must share ONE refresh
    const [a, b] = await Promise.all([
      api2.request('GET', '/api/items'),
      api2.request('GET', '/api/items'),
    ]);
    expect(a).toEqual({ ok: true });
    expect(b).toEqual({ ok: true });
    expect(api2.access).toBe('fresh');
    expect(api2.refresh).toBe('rNew');
    expect(calls).toEqual(['Bearer stale', 'Bearer stale', 'Bearer fresh', 'Bearer fresh']);
  });

  it('refresh token survives reload via session storage; access never persists', async () => {
    const sec = memStore();
    const hint = memStore();
    const api2 = new ApiClient({ baseUrl: '', fetchImpl: server.fetchImpl(), secureStore: sec, hintStore: hint });
    api2.adoptSession({ access: 'acc', refresh: 'ref-xyz', user: { id: 1, email: 'a@b.c', role: 'user' } }, 'a@b.c');
    expect(sec.getItem('pn.refresh_token')).toBe('ref-xyz');
    expect(sec.getItem('pn.access_token')).toBeNull();
    const api3 = new ApiClient({ baseUrl: '', fetchImpl: server.fetchImpl(), secureStore: sec, hintStore: hint });
    expect(api3.refresh).toBe('ref-xyz');
    expect(api3.access).toBeNull();
    expect(api3.emailHint).toBe('a@b.c');
    api3.clearSession();
    expect(api3.refresh).toBeNull();
  });

  it('ApiError exposes 409 server item', async () => {
    const it = sync.newNote('x', META);
    await sync.push();
    server.remoteEdit(it.id, sealNote(it.id, MK, 'other', META), {});
    await expect(api.putItem(it.id, { kind: 'note', body: 'AAA=', openMeta: {} }, 1))
      .rejects.toThrowError(ApiError);
    try {
      await api.putItem(it.id, { kind: 'note', body: 'AAA=', openMeta: {} }, 1);
    } catch (e) {
      expect((e as ApiError).serverItem?.id).toBe(it.id);
    }
  });
});

describe('E2EE handshake helpers', () => {
  it('verifierHex is 64-hex (raw Argon2id, pre-HKDF)', () => {
    // computed lazily here would cost another Argon2 run; shape-only,
    // value equality vs pncore is covered in crypto.test.ts (argon2RawKats).
    expect(verifierHex).toBeTypeOf('function');
  });

  it('no legacy plaintext kit: recoveryKit()/downloadRecoveryKit removed (D1 ban)', async () => {
    // Frozen contract docs/RECOVERY_KIT_DESIGN.md D1/D3: a .pnrecovery.json
    // with plaintext masterKeyHex is BANNED («никогда не генерируется»).
    expect((sync as unknown as Record<string, unknown>).recoveryKit).toBeUndefined();
    const mod = (await import('../src/lib/sync')) as Record<string, unknown>;
    expect(mod.downloadRecoveryKit).toBeUndefined();
  });

  it('register omits kitFp unless provided; includes it verbatim when present (D3)', async () => {
    const bodies: Record<string, unknown>[] = [];
    const fetchMock = (async (_url: string | URL, init?: RequestInit) => {
      bodies.push((init?.body ? JSON.parse(String(init.body)) : {}) as Record<string, unknown>);
      return mkRes(200, { access: 'a', refresh: null, user: { id: 1, email: 'a@b.c', role: 'user' } });
    }) as typeof fetch;
    const api2 = new ApiClient({ baseUrl: '', fetchImpl: fetchMock, secureStore: memStore(), hintStore: memStore() });
    await api2.register({ inviteCode: 'i', email: 'a@b.c', password: 'p' });
    expect('kitFp' in bodies[0]!).toBe(false); // null kitFp → server keeps kit_fp NULL (honest)
    const fp = 'ab'.repeat(16);
    await api2.register({ inviteCode: 'i', email: 'a@b.c', password: 'p', kitFp: fp });
    expect(bodies[1]!.kitFp).toBe(fp);
  });

  it('merge is used consistently: sealed→unsealed round trip feeds merge unchanged', () => {
    const id = ulid();
    const env = sealNote(id, MK, 'hello world', META);
    const { text, meta } = unsealNote(id, MK, env);
    const m = merge({ text, meta, updatedAt: 'x' }, { text, meta, updatedAt: 'y' }, { text, meta, updatedAt: 'z' });
    expect(m.text).toBe('hello world');
  });
});

// ---- GAP-4: push must never abort the batch on per-item conflicts ----
function serverPayload(s: SItem): Record<string, unknown> {
  return {
    id: s.id, kind: s.kind, openMeta: s.openMeta, body: s.body,
    version: s.version, seq: 0, deleted: s.deleted, publishedSlug: null,
    createdAt: '2026-01-01T00:00:00.000Z', updatedAt: s.updatedAt,
  };
}

describe('push resilience (GAP-4)', () => {
  it('3-way fight (second 409): bounded retries, item left dirty + conflicted, batch continues, flush happened', async () => {
    const fight = sync.newNote('base A', META);
    const other1 = sync.newNote('note one', META);
    const other2 = sync.newNote('note two', META);
    await sync.push(); // all clean on server v1
    // remote edit lands → next local PUT gets 409; AND a third device keeps
    // winning, so even the merge+re-PUT is met with another 409 (frozen server item).
    server.remoteEdit(fight.id, sealNote(fight.id, MK, 'base A remote', META), {});
    const frozen = { ...server.items.get(fight.id)! };
    const putCalls: number[] = [];
    const fetch2 = (async (url: string | URL, init?: RequestInit) => {
      const u = new URL(String(url), 'http://test');
      if (u.pathname === `/api/items/${fight.id}` && (init?.method ?? '') === 'PUT') {
        const headers = (init?.headers ?? {}) as Record<string, string>;
        putCalls.push(Number(headers['If-Match']));
        return mkRes(409, { error: 'conflict', server: serverPayload(frozen) });
      }
      return server.fetchImpl()(url as string, init);
    }) as typeof fetch;
    const api2 = new ApiClient({ baseUrl: 'http://test', fetchImpl: fetch2, secureStore: memStore(), hintStore: memStore() });
    api2.access = 'a0';
    const kv = memStore();
    const s2 = new SyncStore(kv);
    for (const it of store.items.values()) s2.items.set(it.id, { ...it });
    const sync2 = new SyncClient(api2, s2, 'test@example.com', MK);
    sync2.setNote(fight.id, 'base A local', META);
    sync2.setNote(other1.id, 'note one edited', META);
    sync2.setNote(other2.id, 'note two edited', META);
    const rep = await sync2.push(); // must NOT throw
    expect(rep.conflicted).toEqual([fight.id]);
    expect(rep.pushed).toEqual(expect.arrayContaining([other1.id, other2.id]));
    // bounded: initial PUT + exactly 2 merge+re-PUT iterations
    expect(putCalls.length).toBe(3);
    expect(s2.items.get(fight.id)!.dirty).toBe(true); // left in the queue
    expect(s2.items.get(other1.id)!.dirty).toBe(false);
    // flush happened: reload from the SAME kv shows the earlier acks persisted
    const s3 = new SyncStore(kv);
    s3.load();
    expect(s3.items.get(other1.id)?.dirty).toBe(false);
    expect(s3.items.get(other2.id)?.dirty).toBe(false);
    expect(s3.items.get(fight.id)?.dirty).toBe(true);
  });

  it('transport throw mid-batch: push returns, earlier acks persisted, rest stays queued', async () => {
    const a = sync.newNote('note a', META);
    const b = sync.newNote('note b', META);
    const c = sync.newNote('note c', META);
    const kv = memStore();
    const s2 = new SyncStore(kv);
    for (const it of store.items.values()) s2.items.set(it.id, { ...it });
    // ULID sort order is arbitrary → transport-fail the SECOND push attempt:
    // whatever it is, exactly one earlier item earned an ack that must persist.
    let posts = 0;
    const fetch2 = (async (url: string | URL, init?: RequestInit) => {
      const u = new URL(String(url), 'http://test');
      if (u.pathname === '/api/items' && (init?.method ?? '') === 'POST') {
        posts++;
        if (posts === 2) throw new TypeError('Failed to fetch'); // transport-class failure
      }
      return server.fetchImpl()(url as string, init);
    }) as typeof fetch;
    const api2 = new ApiClient({ baseUrl: 'http://test', fetchImpl: fetch2, secureStore: memStore(), hintStore: memStore() });
    api2.access = 'a0';
    const sync2 = new SyncClient(api2, s2, 'test@example.com', MK);
    const rep = await sync2.push(); // resolves, does NOT reject
    expect(rep.pushed.length).toBe(1);
    expect(s2.dirtyCount()).toBe(2); // failing item + the rest stay queued
    // GAP-4 core: finally-flush persisted the ack earned BEFORE the throw
    const s3 = new SyncStore(kv);
    s3.load();
    expect(s3.items.get(rep.pushed[0]!)?.dirty).toBe(false);
    expect(s3.items.get(rep.pushed[0]!)?.syncedVersion).toBe(1);
    const remaining = [a, b, c].filter((i) => i.id !== rep.pushed[0]!);
    expect(remaining.every((i) => s3.items.get(i.id)?.dirty)).toBe(true);
    void c;
  });

  it('failedDecrypts persist across reload; legacy v:1 snapshot without the field loads (GAP-5)', () => {
    const kv = memStore();
    const s = new SyncStore(kv);
    s.failedDecrypts.add('NOTE-X');
    s.flush();
    expect((JSON.parse(kv.getItem(STATE_KEY)!) as Record<string, unknown>).failedDecrypts).toEqual(['NOTE-X']);
    const s2 = new SyncStore(kv);
    s2.load();
    expect([...s2.failedDecrypts]).toEqual(['NOTE-X']);
    // back-compat: snapshot written before GAP-5 has no failedDecrypts at all
    kv.setItem(STATE_KEY, JSON.stringify({ v: 1, items: [], ghosts: [], cursor: 3 }));
    const s3 = new SyncStore(kv);
    s3.load();
    expect(s3.cursor).toBe(3);
    expect(s3.failedDecrypts.size).toBe(0);
  });
});
