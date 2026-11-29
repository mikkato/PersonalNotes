/**
 * Wire types for PersonalNotes protocol (docs/PROTOCOL.md §2/§3, §6).
 * Field names match the wire JSON exactly (camelCase).
 */

/** Item kinds (SPEC §4: kind ∈ {note, tag, folder}). */
export type ItemKind = 'note' | 'tag' | 'folder';

/**
 * sealedMeta — JSON inside the sealed (encrypted) envelope, PROTOCOL §2:
 * {"title":"...","tags":["a","b"],"pinned":false,"folderId":"ULID|null",
 *  "markdown":true,"deleted":false,"trashedAt":null}
 * Available only after client-side decryption.
 */
export interface SealedMeta {
  title: string;
  tags: string[];
  pinned: boolean;
  folderId: string | null;
  markdown: boolean;
  deleted: boolean;
  trashedAt: string | null;
}

/**
 * openMeta — visible to the server, PROTOCOL §3:
 * {"deleted":false,"sortKey":"0|hV...","folderOpenId":"ULID|null","published":false}
 */
export interface OpenMeta {
  deleted: boolean;
  sortKey: string;
  folderOpenId: string | null;
  published: boolean;
  /** The wire object is opaque JSON — clients pass future keys through (§R1.1-2). */
  [key: string]: unknown;
}

/** sealedBody JSON for note items: {"text":"...content..."} */
export interface SealedBody {
  text: string;
}

/** sealedBody JSON for tag/folder items: {"name":"...","index":0} */
export interface SealedNamedBody {
  name: string;
  index: number;
}

/**
 * Server-side wire item (API §4). `body` is base64 (canonical RFC 4648, padded)
 * of the item envelope: version_byte(0x01) || wrappedDEK || sealedMeta || sealedBody.
 */
export interface ItemWire {
  id: string; // ASCII ULID, 26 chars, Crockford base32 uppercase
  kind: ItemKind;
  body: string; // base64 envelope (opaque to server)
  openMeta: OpenMeta;
  version: number;
  updatedAt: string; // ISO8601 UTC with ms
  createdAt?: string;
}

/**
 * Local DB row shape (PROTOCOL §6): items(id, kind, body_envelope_b64, openMeta,
 * version, synced_version, updated_at, dirty).
 */
export interface LocalItem {
  id: string;
  kind: ItemKind;
  bodyEnvelopeB64: string;
  openMeta: OpenMeta;
  version: number;
  syncedVersion: number;
  updatedAt: string;
  dirty: boolean;
}

/** Envelope layout constants (PROTOCOL §2). */
export const ENVELOPE = {
  VERSION_BYTE: 0x01,
  NONCE_LEN: 24,
  POLY_TAG_LEN: 16,
  DEK_LEN: 32,
  /** wrappedDEK = nonce24 + ct(32) + tag(16) = 72 bytes. */
  WRAPPED_DEK_LEN: 24 + 24 + 32 + 16,
} as const;

/** AAD suffixes (PROTOCOL §2): item_id || suffix, ASCII, no null terminator. */
export const AAD_SUFFIX = {
  DEK: 'dek',
  META: 'meta',
  BODY: 'body',
} as const;

/** Error shape on API failures: {"error": msg, ...}; 409 carries `server` item. */
export interface ApiError {
  error: string;
  server?: ItemWire;
}
