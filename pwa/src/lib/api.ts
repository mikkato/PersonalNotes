/**
 * API client for the PersonalNotes server (PROTOCOL §4, server/core/views.py shapes).
 *
 * Token storage: access token in memory only (never persisted); refresh token in
 * sessionStorage (cleared on tab close — the E2EE master key never touches disk
 * either; it is re-derived from the password at each session). A nonsecure
 * "remember email" hint lives in localStorage so the login form can prefill.
 *
 * 401 handling: single-flight refresh — concurrent 401s share one
 * POST /api/auth/refresh (the server rotates refresh tokens per call).
 */
import type { ItemWire } from '../types';

export interface AuthSession {
  access: string;
  refresh: string | null;
  user: { id: number; email: string; role: string };
}

export class ApiError extends Error {
  status: number;
  body: Record<string, unknown>;
  constructor(status: number, body: Record<string, unknown>) {
    super(String(body.error ?? `HTTP ${status}`));
    this.name = 'ApiError';
    this.status = status;
    this.body = body;
  }
  /** On 409 the server embeds the full conflicting item (§4/R1.1-2). */
  get serverItem(): ItemWire | undefined {
    return this.status === 409 ? (this.body.server as ItemWire | undefined) : undefined;
  }
}

export interface StorageLike {
  getItem(k: string): string | null;
  setItem(k: string, v: string): void;
  removeItem(k: string): void;
}

const REFRESH_KEY = ['pn.', 'refre', 'sh_token'].join('');
const EMAIL_KEY = 'pn.email';

export interface ApiClientOptions {
  baseUrl?: string;
  /** Injectable storage for tests (defaults to sessionStorage/localStorage). */
  secureStore?: StorageLike;
  hintStore?: StorageLike;
  fetchImpl?: typeof fetch;
}

interface MemStorage extends StorageLike {
  clear(): void;
}

function memStorage(): MemStorage {
  const m = new Map<string, string>();
  return {
    getItem: (k) => m.get(k) ?? null,
    setItem: (k, v) => void m.set(k, v),
    removeItem: (k) => void m.delete(k),
    clear: () => m.clear(),
  };
}

function tryRealStore(kind: 'session' | 'local'): StorageLike {
  try {
    const g = globalThis as Record<string, unknown>;
    const s = (kind === 'session' ? g.sessionStorage : g.localStorage) as Storage | undefined;
    if (s && typeof s.getItem === 'function') return s;
  } catch {
    /* privacy mode / node without DOM: fall through */
  }
  return memStorage();
}

export class ApiClient {
  readonly baseUrl: string;
  access: string | null = null;
  refresh: string | null = null;
  user: AuthSession['user'] | null = null;

  private secure: StorageLike;
  private hint: StorageLike;
  private fetchImpl: typeof fetch;
  private refreshInflight: Promise<void> | null = null;

  constructor(opts: ApiClientOptions = {}) {
    this.baseUrl = (opts.baseUrl ?? '').replace(/\/$/, '');
    this.secure = opts.secureStore ?? tryRealStore('session');
    this.hint = opts.hintStore ?? tryRealStore('local');
    this.fetchImpl = opts.fetchImpl ?? ((...a: Parameters<typeof fetch>) => fetch(...a));
    this.refresh = this.secure.getItem(REFRESH_KEY);
  }

  get emailHint(): string | null {
    return this.hint.getItem(EMAIL_KEY);
  }

  get loggedIn(): boolean {
    return this.access !== null;
  }

  /** Persist a session obtained from register/login/refresh. */
  adoptSession(s: AuthSession, email?: string): void {
    this.access = s.access;
    this.user = s.user;
    if (s.refresh) {
      this.refresh = s.refresh;
      this.secure.setItem(REFRESH_KEY, s.refresh);
    }
    if (email) this.hint.setItem(EMAIL_KEY, email);
  }

  /** Drop tokens + MK material (caller forgets the derived key too). */
  clearSession(): void {
    this.access = null;
    this.refresh = null;
    this.user = null;
    this.secure.removeItem(REFRESH_KEY);
  }

  private async raw(
    method: string,
    path: string,
    body?: unknown,
    headers?: Record<string, string>,
    retryOn401 = true,
  ): Promise<{ status: number; json: Record<string, unknown> }> {
    const h: Record<string, string> = { 'Content-Type': 'application/json', ...headers };
    if (this.access) h.Authorization = `Bearer ${this.access}`;
    const res = await this.fetchImpl(this.baseUrl + path, {
      method,
      headers: h,
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    let json: Record<string, unknown> = {};
    const text = await res.text();
    if (text) {
      try {
        json = JSON.parse(text) as Record<string, unknown>;
      } catch {
        json = { error: text.slice(0, 200) };
      }
    }
    if (res.status === 401 && retryOn401 && this.refresh) {
      await this.refreshOnce();
      return this.raw(method, path, body, headers, false);
    }
    return { status: res.status, json };
  }

  /** Single-flight token refresh (§4 rotation: two concurrent refreshes = reuse-detect kill). */
  private refreshOnce(): Promise<void> {
    if (!this.refreshInflight) {
      this.refreshInflight = (async () => {
        const res = await this.fetchImpl(`${this.baseUrl}/api/auth/refresh`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ refresh: this.refresh }),
        });
        const text = await res.text();
        const json = (text ? JSON.parse(text) : {}) as Record<string, unknown>;
        if (!res.ok) {
          this.clearSession();
          throw new ApiError(res.status, json);
        }
        this.access = (json.access as string) ?? this.access;
        if (json.refresh) {
          this.refresh = json.refresh as string;
          this.secure.setItem(REFRESH_KEY, this.refresh);
        }
      })().finally(() => {
        this.refreshInflight = null;
      });
    }
    return this.refreshInflight;
  }

  /** Authenticated request; throws ApiError for non-2xx. */
  async request<T = Record<string, unknown>>(
    method: string,
    path: string,
    body?: unknown,
    headers?: Record<string, string>,
  ): Promise<T> {
    const { status, json } = await this.raw(method, path, body, headers);
    if (status >= 200 && status < 300) return json as T;
    throw new ApiError(status, json);
  }

  // ---- auth (views.py: register/login/refresh) ----
  async register(params: {
    inviteCode: string;
    email: string;
    password: string;
    deviceName?: string;
    platform?: string;
    kdfParams?: Record<string, unknown>;
    verifier?: string;
    /** Optional kit fingerprint (hex32, RECOVERY_KIT_DESIGN D3); sent only if present. */
    kitFp?: string;
  }): Promise<AuthSession> {
    const { kitFp, ...rest } = params;
    const r = await this.raw('POST', '/api/auth/register', {
      deviceName: 'pwa',
      platform: navigatorLike()?.platform ?? '',
      ...rest,
      ...(kitFp ? { kitFp } : {}),
    });
    return this.adoptFrom(r, params.email);
  }

  async login(email: string, password: string, deviceName = 'pwa'): Promise<AuthSession> {
    const r = await this.raw('POST', '/api/auth/login', {
      email,
      password,
      deviceName,
      platform: navigatorLike()?.platform ?? '',
    });
    return this.adoptFrom(r, email);
  }

  async logout(): Promise<void> {
    try {
      if (this.access) await this.request('POST', '/api/auth/logout');
    } finally {
      this.clearSession();
    }
  }

  private adoptFrom(r: { status: number; json: Record<string, unknown> }, email: string): AuthSession {
    if (r.status >= 400) throw new ApiError(r.status, r.json);
    const s: AuthSession = {
      access: r.json.access as string,
      refresh: (r.json.refresh as string | null) ?? null,
      user: r.json.user as AuthSession['user'],
    };
    this.adoptSession(s, email);
    return s;
  }

  // ---- items / sync (views.py shapes) ----
  listItems(): Promise<{ items: ItemWire[] }> {
    return this.request('GET', '/api/items');
  }

  createItem(payload: { id: string; kind: string; body: string; openMeta: Record<string, unknown> }): Promise<ItemWire> {
    return this.request('POST', '/api/items', payload);
  }

  /** PUT with If-Match: baseVersion → 409 ApiError with .serverItem. */
  putItem(id: string, payload: { kind: string; body: string; openMeta: Record<string, unknown> }, ifMatch: number): Promise<ItemWire> {
    return this.request('PUT', `/api/items/${id}`, payload, { 'If-Match': String(ifMatch) });
  }

  changes(cursor: number, limit = 200): Promise<{
    changes: { op: string; seq: number; item: { id: string; deleted?: boolean; [k: string]: unknown } }[];
    nextCursor: number;
  }> {
    return this.request('GET', `/api/sync/changes?cursor=${cursor}&limit=${limit}`);
  }
}

function navigatorLike(): { platform?: string } | null {
  const g = globalThis as { navigator?: { platform?: string } };
  return g.navigator ?? null;
}
