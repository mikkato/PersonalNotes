/**
 * Client sync state per PROTOCOL §6 — local model + ghosts + cursor, persisted
 * through an injectable KV store (localStorage in the browser, memory in tests).
 *
 * Tables analogue (§6):
 *   items(id, kind, body_envelope_b64, openMeta, version, synced_version, updated_at, dirty)
 *   ghosts(id, base_envelope_b64, base_openMeta, base_version)
 *   cursor(int)
 * The offline queue is not a separate structure: it is exactly the set of
 * dirty items (§6 "не трогать dirty-local без push-ответа"). Offline edits are
 * sealed with the MK held in memory and persisted as opaque envelopes; the
 * queue drains on the next successful sync.
 */
import type { ItemKind } from '../types';

export interface SyncItem {
  id: string;
  kind: ItemKind;
  body: string; // envelope b64
  /** OpenMeta fields plus any future keys (opaque record on the wire). */
  openMeta: Record<string, unknown>;
  version: number;
  syncedVersion: number;
  updatedAt: string;
  dirty: boolean;
  publishedSlug?: string | null;
}

export interface Ghost {
  body: string;
  openMeta: Record<string, unknown>;
  version: number;
  updatedAt: string;
}

export interface PersistedState {
  v: 1;
  items: SyncItem[];
  ghosts: [string, Ghost][];
  cursor: number;
  /** GAP-5: per-note decrypt failures survive reload; optional for back-compat. */
  failedDecrypts?: string[];
}

export interface KVStore {
  getItem(k: string): string | null;
  setItem(k: string, v: string): void;
  removeItem(k: string): void;
}

export const STATE_KEY = '***';

export function memStore(): KVStore & { dump(): Record<string, string> } {
  const m = new Map<string, string>();
  return {
    getItem: (k) => m.get(k) ?? null,
    setItem: (k, v) => void m.set(k, v),
    removeItem: (k) => void m.delete(k),
    dump: () => Object.fromEntries(m),
  };
}

/**
 * In-memory mirror of the §6 schema with durable snapshots. `load()` restores
 * after reload; every mutation batch ends with `flush()` (callers: sync loop,
 * editor save).
 */
export class SyncStore {
  items = new Map<string, SyncItem>();
  ghosts = new Map<string, Ghost>();
  cursor = 0;
  /** Per-note decrypt failures (bit-rot / key change) — UI shows 🔒 (brief §7.4). */
  failedDecrypts = new Set<string>();

  constructor(private kv: KVStore) {}

  load(): void {
    const raw = this.kv.getItem(STATE_KEY);
    if (!raw) return;
    try {
      const s = JSON.parse(raw) as PersistedState;
      if (s.v !== 1) return;
      this.items = new Map(s.items.map((i) => [i.id, i]));
      this.ghosts = new Map(s.ghosts);
      this.cursor = s.cursor;
      // v:1 snapshots written before GAP-5 lack the field — treat as empty.
      this.failedDecrypts = new Set(s.failedDecrypts ?? []);
    } catch {
      /* corrupt snapshot: start clean rather than crash the app */
    }
  }

  flush(): void {
    const s: PersistedState = {
      v: 1,
      items: [...this.items.values()],
      ghosts: [...this.ghosts.entries()],
      cursor: this.cursor,
      failedDecrypts: [...this.failedDecrypts],
    };
    this.kv.setItem(STATE_KEY, JSON.stringify(s));
  }

  wipe(): void {
    this.items.clear();
    this.ghosts.clear();
    this.cursor = 0;
    this.failedDecrypts.clear();
    this.kv.removeItem(STATE_KEY);
  }

  dirtyCount(): number {
    let n = 0;
    for (const it of this.items.values()) if (it.dirty) n++;
    return n;
  }
}
