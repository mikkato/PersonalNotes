/**
 * Client sync protocol per PROTOCOL.md §6 + Rev 1.1 — TypeScript port of
 * pncore/py/pncore/sync.py (SyncClient), wired to ApiClient + SyncStore.
 *
 * Handshake identity with pncore:
 *  - MK derived client-side only (§1); never leaves the device.
 *  - register sends verifier = hex(Argon2id(pw, SHA256("pn/v1|"+email))) —
 *    the same raw-Argon2id pre-HKDF value the server stores (RECOVERY_KIT_DESIGN).
 *  - Recovery kit: per RECOVERY_KIT_DESIGN D1/D3 the legacy plaintext-MK
 *    .pnrecovery.json is BANNED («никогда не генерируется») — the PWA never
 *    mints or downloads a kit; kits are created only in the mobile app.
 *    register without kitFp leaves server kit_fp NULL (honest state).
 *
 * Push: dirty → POST /api/items (new) or PUT If-Match syncedVersion;
 * 409 → 3-way merge with the FULL server item (full_remote), re-PUT.
 * Pull: GET /api/sync/changes?cursor=; tombstones remove item+ghost (R1.1-1);
 * dirty+remote change → merge path; cursor advances only after apply (B3.3).
 */
import {
  mkFromPassword,
  argon2idRaw,
  kdfSalt,
  bytesToHex,
  sealNote,
  unsealNote,
  ulid,
  nowIso,
  SealError,
} from './crypto';
import { merge, mergeOpenMeta, type MergeResult } from './merge';
import { ApiClient, ApiError } from './api';
import { SyncStore, type SyncItem, type Ghost } from './store';
import type { ItemWire } from '../types';

/** openMeta on the wire is an opaque JSON object (§3 keys + future keys). */
type OpenMetaRec = Record<string, unknown>;

export interface SyncReport {
  pushed: string[];
  merged: string[];
  conflicted: string[];
  applied: string[];
  removed: string[];
  cursor: number;
}

interface Dec {
  text: string;
  meta: Record<string, unknown>;
  updatedAt: string;
}

export class SyncClient {
  readonly mk: Uint8Array;
  private decCache = new Map<string, Dec>();

  constructor(
    readonly api: ApiClient,
    readonly store: SyncStore,
    readonly email: string,
    passwordOrMk: string | Uint8Array,
  ) {
    this.mk =
      typeof passwordOrMk === 'string' ? mkFromPassword(email, passwordOrMk) : passwordOrMk;
    if (this.mk.length !== 32) throw new Error('master key must be 32 bytes');
  }

  // NOTE: no recoveryKit()/kit download here. Emitting {masterKeyHex: MK} as
  // .pnrecovery.json violated frozen contract D1 (plaintext MK on disk).

  // ---- local model ----
  private ghostOf(id: string, it: SyncItem): Ghost {
    return this.store.ghosts.get(id) ?? {
      body: it.body,
      openMeta: { ...it.openMeta },
      version: it.syncedVersion,
      updatedAt: it.updatedAt,
    };
  }

  private setGhost(id: string, env: string, om: Record<string, unknown>, ver: number, updated: string): void {
    this.store.ghosts.set(id, { body: env, openMeta: om, version: ver, updatedAt: updated });
  }

  newNote(text: string, meta: Record<string, unknown>, openMeta?: OpenMetaRec): SyncItem {
    const id = ulid();
    const now = nowIso();
    const body = sealNote(id, this.mk, text, meta);
    const it: SyncItem = {
      id,
      kind: 'note',
      body,
      openMeta: openMeta ?? ({ deleted: false, sortKey: `0|${id}`, folderOpenId: null, published: false }),
      version: 0,
      syncedVersion: 0,
      updatedAt: now,
      dirty: true,
    };
    this.store.items.set(id, it);
    this.decCache.set(id, { text, meta: { ...meta }, updatedAt: now });
    this.store.flush();
    return it;
  }

  setNote(id: string, text: string, meta: Record<string, unknown>, openMeta?: OpenMetaRec): SyncItem {
    const it = this.mustGet(id);
    it.body = sealNote(id, this.mk, text, meta);
    if (openMeta) it.openMeta = openMeta;
    it.updatedAt = nowIso();
    it.dirty = true;
    this.decCache.set(id, { text, meta: { ...meta }, updatedAt: it.updatedAt });
    this.store.flush();
    return it;
  }

  mustGet(id: string): SyncItem {
    const it = this.store.items.get(id);
    if (!it) throw new Error(`unknown item ${id}`);
    return it;
  }

  /** Decrypt (with cache). Marks the note as failed-decrypt rather than throwing app-wide. */
  getNote(id: string): Dec {
    const c = this.decCache.get(id);
    if (c) return c;
    const it = this.mustGet(id);
    try {
      const { text, meta } = unsealNote(id, this.mk, it.body);
      const d = { text, meta, updatedAt: it.updatedAt };
      this.decCache.set(id, d);
      this.store.failedDecrypts.delete(id);
      return d;
    } catch (e) {
      if (e instanceof SealError) {
        this.store.failedDecrypts.add(id);
        this.store.flush();
      }
      throw e;
    }
  }

  // ---- push (§6) ----
  /**
   * Per-item bounded push (GAP-4). A 409 (with full server item) triggers at
   * most MAX_MERGE_RETRIES merge+re-PUT iterations; if the fight is still not
   * won, the item stays dirty and is recorded in report.conflicted, and the
   * batch CONTINUES with the remaining items. A transport-class failure
   * (network error, non-409, or 409 without server item) ends the batch —
   * remaining items stay queued for the next cycle. In every case the store
   * is flushed in finally, so acks earned earlier in the batch persist and
   * push() never throws on per-item conflicts.
   */
  async push(): Promise<Pick<SyncReport, 'pushed' | 'merged' | 'conflicted'>> {
    const MAX_MERGE_RETRIES = 2;
    const report = { pushed: [] as string[], merged: [] as string[], conflicted: [] as string[] };
    const ids = [...this.store.items.keys()].sort();
    try {
      for (const id of ids) {
        const it = this.store.items.get(id)!;
        if (!it.dirty) continue;
        const payload = { kind: it.kind, openMeta: it.openMeta, body: it.body };
        let done = false;
        let stop = false;
        let hadConflict = false;
        let textConflict = false;
        let conflict: ApiError | null = null;
        try {
          let server: ItemWire;
          if (it.syncedVersion === 0) {
            // never acknowledged -> POST (version may be >0 after offline
            // edits; the old `version === 0` conjunct sent those via PUT ->
            // eternal 404). putItem(…, 0) on 'exists' mismatches the server
            // version and throws 409-with-server -> handled by merge below.
            try {
              server = (await this.api.createItem({ id, ...payload })) as ItemWire;
            } catch (e) {
              if (e instanceof ApiError && e.status === 409 && e.body.error === 'exists') {
                server = await this.api.putItem(id, payload, 0);
              } else throw e;
            }
          } else {
            server = await this.api.putItem(id, payload, it.syncedVersion);
          }
          this.ack(id, server);
          report.pushed.push(id);
          done = true;
        } catch (e) {
          if (e instanceof ApiError && e.status === 409 && e.serverItem) {
            // 409 carries the FULL server item → deletion-aware openMeta merge
            hadConflict = true;
            conflict = e;
          } else {
            stop = true; // transport-class failure: end the batch, keep the queue
          }
        }
        // Bounded merge+re-PUT loop: max MAX_MERGE_RETRIES iterations.
        for (let i = 0; conflict !== null && i < MAX_MERGE_RETRIES; i++) {
          const m = this.mergeWithServer(id, conflict.serverItem!, true);
          textConflict = textConflict || Boolean(m.flags.textConflict);
          const it2 = this.mustGet(id);
          try {
            const server2 = await this.api.putItem(
              id,
              { kind: it2.kind, openMeta: it2.openMeta, body: it2.body },
              it2.syncedVersion,
            );
            this.ack(id, server2);
            done = true;
            conflict = null;
          } catch (e) {
            if (e instanceof ApiError && e.status === 409 && e.serverItem) {
              conflict = e; // another 409 mid-fight: merge again if budget allows
            } else {
              conflict = null;
              stop = true;
            }
          }
        }
        if (hadConflict && done) {
          (textConflict ? report.conflicted : report.merged).push(id);
        } else if (hadConflict && !stop) {
          // retries exhausted (second 409): leave dirty in queue, report honestly
          report.conflicted.push(id);
        }
        if (stop) break;
      }
    } finally {
      this.store.flush(); // acks from earlier items always persist (GAP-4)
    }
    return report;
  }

  private mergeWithServer(id: string, server: ItemWire, fullRemote: boolean): MergeResult {
    const it = this.mustGet(id);
    const g = this.ghostOf(id, it);
    let b: Dec;
    try {
      const u = unsealNote(id, this.mk, g.body);
      b = { text: u.text, meta: u.meta, updatedAt: g.updatedAt };
    } catch {
      b = { text: '', meta: {}, updatedAt: g.updatedAt };
    }
    const l = this.getNote(id);
    const rU = unsealNote(id, this.mk, server.body);
    const r: Dec = { text: rU.text, meta: rU.meta, updatedAt: server.updatedAt };
    const m = merge(
      { text: b.text, meta: b.meta, updatedAt: b.updatedAt },
      { text: l.text, meta: l.meta, updatedAt: l.updatedAt || it.updatedAt },
      { text: r.text, meta: r.meta, updatedAt: r.updatedAt },
    );
    const om = mergeOpenMeta(
      g.openMeta,
      it.openMeta,
      (server.openMeta ?? {}) as OpenMetaRec,
      it.updatedAt,
      server.updatedAt ?? '',
      fullRemote,
    );
    it.body = sealNote(id, this.mk, m.text, m.meta);
    it.openMeta = om;
    it.updatedAt = m.updatedAt;
    it.dirty = true;
    it.syncedVersion = server.version; // re-PUT If-Match on server version
    this.decCache.set(id, { text: m.text, meta: m.meta, updatedAt: m.updatedAt });
    return m;
  }

  private ack(id: string, server: ItemWire): void {
    const it = this.mustGet(id);
    it.version = server.version;
    it.syncedVersion = server.version;
    it.dirty = false;
    if (server.openMeta) it.openMeta = server.openMeta as OpenMetaRec;
    if ('publishedSlug' in server) it.publishedSlug = (server as unknown as Record<string, unknown>).publishedSlug as string | null;
    this.setGhost(id, it.body, { ...it.openMeta }, it.version, server.updatedAt ?? '');
  }

  // ---- pull (§6, R1.1-1 tombstones) ----
  async pull(): Promise<Pick<SyncReport, 'applied' | 'merged' | 'conflicted' | 'removed' | 'cursor'>> {
    const report = { applied: [] as string[], merged: [] as string[], conflicted: [] as string[], removed: [] as string[], cursor: this.store.cursor };
    for (;;) {
      const d = await this.api.changes(this.store.cursor, 200);
      const changes = d.changes ?? [];
      if (!changes.length) break;
      for (const ch of changes) {
        const s = ch.item as unknown as ItemWire & { id: string };
        const id = s.id;
        if (ch.op === 'delete') {
          const stale = this.store.items.get(id);
          // RE2026 H4 (паритет с dart v1.7.9 C4): tombstone поверх не-аканутых
          // локальных правок — правка переживает tombstone как новый dirty-item
          // (syncedVersion=0 → при push создастся заново). Ранее PWA теряла её.
          if (stale?.dirty) {
            report.conflicted.push(id);
            stale.syncedVersion = 0;
            this.store.cursor = ch.seq;
            continue;
          }
          this.store.items.delete(id);
          this.store.ghosts.delete(id);
          this.decCache.delete(id);
          this.store.failedDecrypts.delete(id);
          report.removed.push(id);
          this.store.cursor = ch.seq; // B3.3: cursor moves AFTER apply
          continue;
        }
        const wire = s;
        const it = this.store.items.get(id);
        if (it !== undefined && it.dirty) {
          const m = this.mergeWithServer(id, wire, false);
          (m.flags.textConflict ? report.conflicted : report.merged).push(id);
        } else if (it === undefined) {
          const nit: SyncItem = {
            id,
            kind: (wire.kind ?? 'note') as SyncItem['kind'],
            body: wire.body,
            openMeta: (wire.openMeta ?? {}) as OpenMetaRec,
            version: wire.version,
            syncedVersion: wire.version,
            updatedAt: wire.updatedAt ?? '',
            dirty: false,
            publishedSlug: (wire as unknown as Record<string, unknown>).publishedSlug as string | null | undefined,
          };
          this.store.items.set(id, nit);
          this.setGhost(id, nit.body, { ...nit.openMeta }, nit.version, nit.updatedAt);
          this.decCache.delete(id);
          report.applied.push(id);
        } else {
          it.body = wire.body;
          it.openMeta = (wire.openMeta ?? {}) as OpenMetaRec;
          it.version = it.syncedVersion = wire.version;
          it.updatedAt = wire.updatedAt ?? it.updatedAt;
          if ('publishedSlug' in wire) it.publishedSlug = (wire as unknown as Record<string, unknown>).publishedSlug as string | null;
          this.setGhost(id, it.body, { ...it.openMeta }, it.version, it.updatedAt);
          this.decCache.delete(id);
          report.applied.push(id);
        }
        this.store.cursor = ch.seq;
      }
      this.store.flush(); // apply + cursor atomic per page (B3.3)
      report.cursor = this.store.cursor;
      if (changes.length < 200) break;
    }
    return report;
  }

  /** Full cycle: push → pull → push (merge results may have re-dirtied items). */
  async sync(): Promise<SyncReport> {
    const p = await this.push();
    const q = await this.pull();
    const anyDirty = [...this.store.items.values()].some((i) => i.dirty);
    const p2 = anyDirty ? await this.push() : { pushed: [], merged: [], conflicted: [] };
    return {
      pushed: [...p.pushed, ...p2.pushed],
      merged: [...p.merged, ...p2.merged],
      conflicted: [...p.conflicted, ...q.conflicted, ...p2.conflicted],
      applied: q.applied,
      removed: q.removed,
      cursor: this.store.cursor,
    };
  }
}

// ---- auth helpers (E2EE handshake) ----
/** Server `verifier` at register: hex(Argon2id(pw, SHA256("pn/v1|"+email))). */
export function verifierHex(email: string, password: string): string {
  return bytesToHex(argon2idRaw(password, kdfSalt(email)));
}

export const KDF_PARAMS = { alg: 'argon2id', m: 65536, t: 3, p: 1 } as const;
