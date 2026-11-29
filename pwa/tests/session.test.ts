/**
 * session.ts wiring: login gates the client, offline saves encrypt + queue and
 * drain on sync; recovery-kit path rebuilds the client from MK hex (§1).
 */
import { describe, it, expect, vi } from 'vitest';
import { createSession, createSyncRetry } from '../src/lib/session';
import { memStore, type KVStore } from '../src/lib/store';
import { unsealNote, bytesToHex } from '../src/lib/crypto';

const MK = new Uint8Array(32).fill(9);
const LOGIN_RESP = { access: 'a1', refresh: 'r1', user: { id: 1, email: 'a@b.c', role: 'user' } };

interface Posted {
  id: string;
  kind: string;
  body: string;
  openMeta: Record<string, unknown>;
}

function fakeFetch(posted: Posted[]) {
  return (async (url: string | URL, init?: RequestInit) => {
    const u = new URL(String(url), 'http://t');
    const body = (init?.body ? JSON.parse(String(init.body)) : {}) as Posted;
    if (u.pathname === '/api/auth/login') return res(200, LOGIN_RESP);
    if (u.pathname === '/api/items' && (init?.method ?? 'GET') === 'POST') {
      posted.push(body);
      return res(201, {
        id: body.id, kind: body.kind, openMeta: body.openMeta, body: body.body,
        version: 1, seq: 1, deleted: false, publishedSlug: null,
        createdAt: '2026-01-01T00:00:00.000Z', updatedAt: '2026-01-01T00:00:01.000Z',
      });
    }
    if (u.pathname === '/api/sync/changes') return res(200, { changes: [], nextCursor: 0 });
    return res(404, { error: 'no route' });
  }) as typeof fetch;
}
function res(status: number, json: unknown): Response {
  return { ok: status < 300, status, text: async () => JSON.stringify(json) } as Response;
}

const META = { title: 'секрет 🌍', tags: [], pinned: false, folderId: null, markdown: true, deleted: false, trashedAt: null };

describe('session wiring', () => {
  it('recovery-kit login: saveNote encrypts with the MK; queue drains on sync', async () => {
    const posted: Posted[] = [];
    const statuses: number[] = [];
    const kv: KVStore = memStore();
    const s = createSession({ baseUrl: '', kv, fetchImpl: fakeFetch(posted) }, {
      onStatus: (st) => statuses.push(st.queued),
    });
    expect(s.client).toBeNull();
    // a refresh session must exist first (the password-login Argon2 cost is covered in crypto.test.ts)
    s.api.adoptSession(LOGIN_RESP);
    await s.loginWithMasterKey('a@b.c', bytesToHex(MK));
    expect(s.client).not.toBeNull();
    const id = s.saveNote(null, 'секрет 🌍', META);
    expect(s.store.dirtyCount()).toBe(1); // queued while the POST is in flight
    await s.syncNow();
    expect(posted.length).toBe(1);
    expect(posted[0]!.id).toBe(id);
    expect(posted[0]!.body).not.toContain('секрет'); // E2EE over the wire
    expect(unsealNote(id, MK, posted[0]!.body).text).toBe('секрет 🌍');
    expect(s.store.dirtyCount()).toBe(0);
    expect(statuses[statuses.length - 1]).toBe(0);
  });

  it('loginWithMasterKey refuses without a session', async () => {
    sessionStorage.clear(); // jsdom shares storage across tests in a file
    const s = createSession({ baseUrl: '', kv: memStore(), fetchImpl: fakeFetch([]) }, { onStatus: () => undefined });
    await expect(s.loginWithMasterKey('a@b.c', bytesToHex(MK))).rejects.toThrow(/session/i);
  });

  it('without access token syncNow is a no-op (offline-safe)', async () => {
    const s = createSession({ baseUrl: '', kv: memStore(), fetchImpl: fakeFetch([]) }, { onStatus: () => undefined });
    expect(await s.syncNow()).toBeNull();
  });

  // D1/D3: the PWA never mints the legacy plaintext-MK .pnrecovery.json.
  it('register downloads NO kit file and sets the honest one-shot notice', { timeout: 120_000 }, async () => {
    const created: Element[] = [];
    const clickSpy = vi.fn();
    const origCreate = document.createElement.bind(document);
    vi.spyOn(document, 'createElement').mockImplementation((tag: string, ...rest) => {
      const el = origCreate(tag as keyof HTMLElementTagNameMap, ...rest);
      if (tag.toLowerCase() === 'a') {
        el.click = clickSpy;
        created.push(el);
      }
      return el;
    });
    // jsdom may not implement createObjectURL at all — plant it, then spy.
    const U = URL as unknown as { createObjectURL?: (b: Blob) => string };
    if (typeof U.createObjectURL !== 'function') U.createObjectURL = () => 'blob:unset';
    const objectUrlSpy = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:fake');
    try {
      const bodies: Record<string, unknown>[] = [];
      const fetchImpl = (async (url: string | URL, init?: RequestInit) => {
        const u = new URL(String(url), 'http://t');
        if (u.pathname === '/api/auth/register') {
          bodies.push(JSON.parse(String(init?.body)) as Record<string, unknown>);
          return res(200, LOGIN_RESP);
        }
        if (u.pathname === '/api/sync/changes') return res(200, { changes: [], nextCursor: 0 });
        return res(404, { error: 'no route' });
      }) as typeof fetch;
      const s = createSession({ baseUrl: '', kv: memStore(), fetchImpl }, { onStatus: () => undefined });
      await s.register({ inviteCode: 'inv', email: 'a@b.c', password: 'pw' });
      // no legacy kit download: no anchor, no click, no object URL
      expect(created).toHaveLength(0);
      expect(clickSpy).not.toHaveBeenCalled();
      expect(objectUrlSpy).not.toHaveBeenCalled();
      // register body must NOT carry kitFp (kit_fp stays NULL on the server)
      expect('kitFp' in bodies[0]!).toBe(false);
      // honest notice, exactly one-shot
      expect(s.pendingNotice).toBe(
        'Recovery Kit не создан: создайте его в мобильном приложении, без него забытый пароль = потеря заметок',
      );
      expect(s.pendingNotice).toBeNull();
    } finally {
      vi.unstubAllGlobals();
      vi.mocked(document.createElement).mockRestore?.();
      vi.restoreAllMocks();
    }
  });
});

describe('sync retry backoff (GAP-6)', () => {
  it('failure schedules 5s/10s/20s… capped 5min; success resets; cancel stops', async () => {
    const timers: Array<{ fn: () => void; ms: number }> = [];
    let fail = true;
    let attempts = 0;
    const retry = createSyncRetry({
      syncNow: async () => {
        attempts++;
        if (fail) throw new Error('offline');
      },
      setTimer: (fn, ms) => {
        timers.push({ fn, ms });
        return timers.length - 1;
      },
      clearTimer: () => undefined,
    });
    retry.trigger();
    await Promise.resolve();
    await Promise.resolve();
    expect(attempts).toBe(1);
    expect(timers.at(-1)!.ms).toBe(5_000);
    // fire the retry three more times, all failing → exponential
    for (const [, expected] of [1, 2].map((i) => [i, 5_000 * 2 ** i])) {
      timers.at(-1)!.fn();
      await Promise.resolve();
      await Promise.resolve();
      expect(timers.at(-1)!.ms).toBe(expected);
    }
    expect(attempts).toBe(3);
    // success resets the counter
    fail = false;
    timers.at(-1)!.fn();
    await Promise.resolve();
    await Promise.resolve();
    expect(attempts).toBe(4);
    expect(timers.length).toBe(3); // no new timer after success
    // next failure starts again from base 5s
    fail = true;
    retry.trigger();
    await Promise.resolve();
    await Promise.resolve();
    expect(timers.at(-1)!.ms).toBe(5_000);
    // cap at 5 minutes
    const retryBig = createSyncRetry({
      syncNow: async () => {
        throw new Error('down');
      },
      setTimer: (fn, ms) => {
        timers.push({ fn, ms });
        return timers.length - 1;
      },
      clearTimer: () => undefined,
    });
    retryBig.trigger();
    await Promise.resolve();
    await Promise.resolve();
    for (let i = 0; i < 8; i++) {
      timers.at(-1)!.fn();
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(timers.at(-1)!.ms).toBe(300_000); // 5·2^7=640s → capped to 5min
    retryBig.cancel();
    const before = timers.length;
    retryBig.trigger();
    await Promise.resolve();
    await Promise.resolve();
    expect(timers.length).toBe(before + 1);
    expect(timers.at(-1)!.ms).toBe(5_000); // cancel reset the backoff
  });
});
