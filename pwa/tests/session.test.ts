/**
 * session.ts wiring: login gates the client, offline saves encrypt + queue and
 * drain on sync; recovery-kit path rebuilds the client from MK hex (§1).
 */
import { describe, it, expect } from 'vitest';
import { createSession } from '../src/lib/session';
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
});
