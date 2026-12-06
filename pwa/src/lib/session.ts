/**
 * App-level auth/sync wiring: E2EE handshake, offline queue drain, SSE nudge.
 * Kept out of main.ts so it stays unit-testable with a fetch stub.
 */
import { ApiClient } from './api';
import { SyncClient, verifierHex, KDF_PARAMS } from './sync';
import { SyncStore, memStore, STATE_KEY, type KVStore } from './store';
import type { SyncReport } from './sync';

export interface SessionCallbacks {
  onStatus(s: { online: boolean; queued: number; conflicts: number; synced: boolean }): void;
  onError?(e: unknown): void;
}

export interface AppSession {
  api: ApiClient;
  store: SyncStore;
  client: SyncClient | null;
  login(email: string, password: string): Promise<void>;
  /** Recovery-kit path (§1): MK from kit hex while the refresh session lives. */
  loginWithMasterKey(email: string, masterKeyHex: string): Promise<void>;
  register(params: { inviteCode: string; email: string; password: string; kitFp?: string }): Promise<void>;
  logout(): Promise<void>;
  /** One-shot honest notice after register (no kit minted per D1); cleared on read. */
  readonly pendingNotice: string | null;
  /** Online cycle: push queue → pull → push. Safe to call while offline (no-op). */
  syncNow(): Promise<SyncReport | null>;
  /** Editor save path: seal + mark dirty + queue flush; pushes if online. */
  saveNote(id: string | null, text: string, meta: Record<string, unknown>, openMeta?: Record<string, unknown>): string;
}

export function createSession(
  opts: { baseUrl?: string; kv?: KVStore; fetchImpl?: typeof fetch },
  cb: SessionCallbacks,
): AppSession {
  const api = new ApiClient({ baseUrl: opts.baseUrl, fetchImpl: opts.fetchImpl });
  const store = new SyncStore(opts.kv ?? defaultKv());
  store.load();
  // RE2026 H11: переполнение localStorage — честное одноразовое уведомление
  // (pendingNotice — штатный канал честных notice этого UI).
  let quotaWarned = false;
  store.onQuotaError = () => {
    if (quotaWarned) return;
    quotaWarned = true;
    pendingNotice = 'Локальное хранилище переполнено — несохранённые правки '
      + 'живут только до закрытия вкладки. Подключитесь к сети и дождитесь '
      + 'синхронизации.';
    console.warn('sync store: localStorage quota exceeded');
  };
  let client: SyncClient | null = null;
  let syncing: Promise<SyncReport | null> | null = null;
  let pendingNotice: string | null = null;

  const status = (synced: boolean, conflicts = 0) =>
    cb.onStatus({
      online: !!api.access,
      queued: store.dirtyCount(),
      conflicts,
      synced,
    });

  const session: AppSession = {
    api,
    store,
    get client() {
      return client;
    },

    get pendingNotice() {
      const n = pendingNotice;
      pendingNotice = null; // one-shot: cleared on read
      return n;
    },

    async login(email, password) {
      status(false);
      await api.login(email, password);
      client = new SyncClient(api, store, email, password);
      status(false);
      void session.syncNow().catch((e) => cb.onError?.(e));
    },

    async loginWithMasterKey(email, masterKeyHex) {
      if (!api.refresh) throw new Error('no session to restore (log in with password first)');
      const { hexToBytes } = await import('./crypto');
      const mk = hexToBytes(masterKeyHex);
      client = new SyncClient(api, store, email, mk);
      status(false);
      void session.syncNow().catch((e) => cb.onError?.(e));
    },

    async register({ inviteCode, email, password, kitFp }) {
      // E2EE handshake identical to pncore: verifier = hex(Argon2id(pw, KDF_SALT)),
      // MK never leaves the device. No kit file is minted or downloaded here
      // (D1 bans the legacy plaintext-MK .pnrecovery.json): if no kitFp is
      // supplied, the server keeps kit_fp = NULL and the honest notice below
      // tells the user to create the kit in the mobile app.
      await api.register({
        inviteCode,
        email,
        password,
        kdfParams: { ...KDF_PARAMS },
        verifier: verifierHex(email, password),
        ...(kitFp ? { kitFp } : {}),
      });
      client = new SyncClient(api, store, email, password);
      if (!kitFp) {
        pendingNotice =
          'Recovery Kit не создан: создайте его в мобильном приложении, ' +
          'без него забытый пароль = потеря заметок';
      }
      status(false);
      void session.syncNow().catch((e) => cb.onError?.(e));
    },

    async logout() {
      await api.logout().catch(() => undefined);
      client = null;
      // Local envelopes are useless without the MK, but the queue may hold
      // unsynced edits — wipe only after a successful final push attempt.
      if (store.dirtyCount() === 0) store.wipe();
      status(false);
    },

    async syncNow() {
      if (!client || !api.access) return null;
      if (syncing) return syncing;
      syncing = (async () => {
        try {
          const rep = await client!.sync();
          status(true, rep.conflicted.length);
          return rep;
        } catch (e) {
          status(false);
          throw e;
        } finally {
          syncing = null;
        }
      })();
      return syncing;
    },

    saveNote(id, text, meta, openMeta) {
      if (!client) throw new Error('not logged in');
      const it = id ? client.setNote(id, text, meta, openMeta) : client.newNote(text, meta, openMeta);
      status(false);
      void session.syncNow().catch(() => status(false));
      return it.id;
    },
  };
  return session;
}

function defaultKv(): KVStore {
  try {
    const g = globalThis as { localStorage?: Storage };
    if (g.localStorage?.getItem) return g.localStorage;
  } catch {
    /* private mode */
  }
  return memStore();
}

// ---- GAP-6: sync retry with exponential backoff ----
export interface SyncRetryOptions {
  /** Called for each (re)attempt; returns null when there is nothing to sync. */
  syncNow(): Promise<unknown>;
  onError?(e: unknown): void;
  /** Injectable for tests; defaults to global setTimeout/clearTimeout. */
  setTimer?: (fn: () => void, ms: number) => unknown;
  clearTimer?: (h: unknown) => void;
  baseMs?: number;
  capMs?: number;
}

/**
 * Simple exponential-backoff retry loop around syncNow (GAP-6): on failure
 * schedule the next attempt at baseMs·2^n (5s, 10s, 20s, …) capped at capMs
 * (5 min); any success resets the schedule. Only one attempt/timer is ever
 * in flight. No EventSource/SSE — polling fallback only (deferred scope).
 */
export function createSyncRetry(o: SyncRetryOptions): { trigger(): void; cancel(): void } {
  const setTimer = o.setTimer ?? ((fn: () => void, ms: number) => setTimeout(fn, ms));
  const clearTimer = o.clearTimer ?? ((h: unknown) => clearTimeout(h as ReturnType<typeof setTimeout>));
  const baseMs = o.baseMs ?? 5_000;
  const capMs = o.capMs ?? 300_000;
  let failures = 0;
  let timer: unknown = null;
  let inFlight = false;

  const attempt = async (): Promise<void> => {
    if (inFlight) return;
    inFlight = true;
    timer = null;
    try {
      await o.syncNow();
      failures = 0; // success resets the backoff
    } catch (e) {
      failures++;
      o.onError?.(e);
      const delay = Math.min(baseMs * 2 ** (failures - 1), capMs);
      if (timer === null) timer = setTimer(() => void attempt(), delay);
    } finally {
      inFlight = false;
    }
  };

  return {
    /** Kick an attempt now; if a retry timer is pending, restart from baseMs. */
    trigger() {
      if (timer !== null) {
        clearTimer(timer);
        timer = null;
        failures = 0;
      }
      void attempt();
    },
    cancel() {
      if (timer !== null) {
        clearTimer(timer);
        timer = null;
      }
      failures = 0;
    },
  };
}

export { STATE_KEY };
