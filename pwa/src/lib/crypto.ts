/**
 * E2EE envelope per PROTOCOL.md §1/§2/§7 — TypeScript port of pn-core/py/pncore/crypto.py
 * (the authoritative implementation; vectors verified in tests/crypto.test.ts).
 *
 *  - MK = HKDF-SHA256(ikm=Argon2id(pw, SHA256("pn/v1|"+lc(email)), m=64MiB,t=3,p=1,32B),
 *        salt="pn/mk", info="", 32B)
 *  - envelope = 0x01 || wrappedDEK(96) || sealedMeta || sealedBody
 *  - wrappedDEK = metaLen(24B BE) || nonce(24) || XChaCha20Poly1305(MK, DEK, AAD=id+"dek")(48)
 *  - sealedMeta/sealedBody = nonce(24) || ct||tag, key=DEK, AAD=id+"meta"/id+"body"
 *
 * Pure JS crypto (@noble/hashes argon2id + @noble/ciphers xchacha20poly1305): no wasm,
 * no WebCrypto for these primitives (browsers have neither Argon2id nor XChaCha).
 */
import { argon2id } from '@noble/hashes/argon2';
import { hkdf } from '@noble/hashes/hkdf';
import { sha256 } from '@noble/hashes/sha256';
import { xchacha20poly1305 } from '@noble/ciphers/chacha';

// ---- KDF constants (PROTOCOL §1) ----
export const KDF_PREFIX = 'pn/v1|';
export const ARGON2_M = 65536; // 64 MiB in KiB
export const ARGON2_T = 3;
export const ARGON2_P = 1;
export const ARGON2_LEN = 32;
export const HKDF_SALT = 'pn/mk';
export const HKDF_INFO = '';

export const VERSION_BYTE = 0x01;
export const NONCE_LEN = 24;
export const KEY_LEN = 32;
export const TAG_LEN = 16;
export const WRAPPED_DEK_LEN = 24 + NONCE_LEN + KEY_LEN + TAG_LEN; // 96 per §2 formula

export class SealError extends Error {
  constructor(msg: string) {
    super(msg);
    this.name = 'SealError';
  }
}

// ---- byte/hex/base64 helpers ----
export function bytesToHex(b: Uint8Array): string {
  let s = '';
  for (const x of b) s += x.toString(16).padStart(2, '0');
  return s;
}

export function hexToBytes(hex: string): Uint8Array {
  if (!/^([0-9a-fA-F]{2})*$/.test(hex)) throw new SealError('bad hex');
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}

/** Canonical base64 (RFC 4648, padded) — matches Python base64.b64encode. */
export function b64Encode(bytes: Uint8Array): string {
  let bin = '';
  for (const x of bytes) bin += String.fromCharCode(x);
  return btoa(bin);
}

/** Strict decode: rejects non-canonical (trailing-bits) or malformed base64. */
export function b64Decode(s: string): Uint8Array {
  if (s.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(s)) {
    throw new SealError('bad base64');
  }
  let bin: string;
  try {
    bin = atob(s);
  } catch (e) {
    throw new SealError(`bad base64: ${(e as Error).message}`);
  }
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  // canonical roundtrip check (rejects e.g. "AB==" garbage bits, like validate=True-ish)
  if (s.length > 0 && b64Encode(out) !== s) throw new SealError('non-canonical base64');
  return out;
}

function concat(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

export function randomBytes(n: number): Uint8Array {
  const b = new Uint8Array(n);
  // jsdom/node test envs and browsers all expose webcrypto today; fail loudly otherwise.
  const g = globalThis as { crypto?: Crypto };
  if (g.crypto?.getRandomValues) g.crypto.getRandomValues(b);
  else throw new SealError('no CSPRNG available (crypto.getRandomValues missing)');
  return b;
}

// ---- KDF (PROTOCOL §1) ----
const enc = new TextEncoder();
const dec = new TextDecoder();

/** KDF_SALT = SHA256("pn/v1|" + lowercase(email)) — 32 bytes, deterministic. */
export function kdfSalt(email: string): Uint8Array {
  return sha256(enc.encode(KDF_PREFIX + email.toLowerCase()));
}

/** Raw Argon2id (pre-HKDF). Also the server `verifier` payload at register
 *  (RECOVERY_KIT_DESIGN §: verifier = hex Argon2id(pw, SHA256("pn/v1|"+email))). */
export function argon2idRaw(password: string, salt: Uint8Array): Uint8Array {
  return argon2id(enc.encode(password), salt, {
    t: ARGON2_T,
    m: ARGON2_M,
    p: ARGON2_P,
    dkLen: ARGON2_LEN,
  });
}

/** Master key per §1: HKDF-SHA256(ikm=Argon2id(pw, KDF_SALT), salt="pn/mk"). */
export function mkFromPassword(email: string, password: string): Uint8Array {
  const ikm = argon2idRaw(password, kdfSalt(email));
  return hkdf(sha256, ikm, HKDF_SALT, HKDF_INFO, ARGON2_LEN);
}

// ---- AEAD helpers ----
function xEncrypt(key: Uint8Array, nonce: Uint8Array, plaintext: Uint8Array, aad: Uint8Array): Uint8Array {
  return xchacha20poly1305(key, nonce, aad).encrypt(plaintext);
}

function xDecrypt(key: Uint8Array, nonce: Uint8Array, ctAndTag: Uint8Array, aad: Uint8Array): Uint8Array {
  return xchacha20poly1305(key, nonce, aad).decrypt(ctAndTag);
}

// ---- canonical JSON (matches pncore: separators (",",":"), ensure_ascii=False) ----
function sortDeep(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(sortDeep);
  if (v && typeof v === 'object') {
    const out: Record<string, unknown> = {};
    for (const k of Object.keys(v as Record<string, unknown>).sort()) {
      out[k] = sortDeep((v as Record<string, unknown>)[k]);
    }
    return out;
  }
  return v;
}

/** Python json.dumps(obj, ensure_ascii=False, separators=(",",":"), sort_keys=True) */
export function canonicalJson(obj: unknown): string {
  return JSON.stringify(sortDeep(obj));
}

// ---- envelope (PROTOCOL §2) ----
export interface SealedNote {
  text: string;
  meta: Record<string, unknown>;
}

/** Encrypt a note into the §2 envelope; returns canonical base64 (padded). */
export function sealNote(
  itemId: string,
  mk: Uint8Array,
  text: string,
  meta: Record<string, unknown> | string,
): string {
  if (mk.length !== KEY_LEN) throw new SealError('master key must be 32 bytes');
  const aadBase = enc.encode(itemId); // ASCII ULID — item_id as AAD, no terminator
  const metaBytes = enc.encode(typeof meta === 'string' ? meta : canonicalJson(meta));
  const bodyBytes = enc.encode(JSON.stringify({ text }));

  const dek = randomBytes(KEY_LEN);
  const wNonce = randomBytes(NONCE_LEN);
  const dekCt = xEncrypt(mk, wNonce, dek, concat(aadBase, enc.encode('dek')));
  const mNonce = randomBytes(NONCE_LEN);
  const sealedMeta = concat(mNonce, xEncrypt(dek, mNonce, metaBytes, concat(aadBase, enc.encode('meta'))));
  const bNonce = randomBytes(NONCE_LEN);
  const sealedBody = concat(bNonce, xEncrypt(dek, bNonce, bodyBytes, concat(aadBase, enc.encode('body'))));

  const metaLenBytes = new Uint8Array(24);
  // big-endian 24-byte length of sealedMeta (self-describing segment boundary)
  let ml = sealedMeta.length;
  for (let i = 23; i >= 0; i--) {
    metaLenBytes[i] = ml % 256;
    ml = Math.floor(ml / 256);
  }
  const wrappedDek = concat(metaLenBytes, wNonce, dekCt);
  if (wrappedDek.length !== WRAPPED_DEK_LEN) throw new SealError('internal: wrappedDEK length');
  return b64Encode(concat(new Uint8Array([VERSION_BYTE]), wrappedDek, sealedMeta, sealedBody));
}

function unsealSegments(itemId: string, mk: Uint8Array, envelopeB64: string): { meta: Record<string, unknown>; body: Record<string, unknown> } {
  const env = b64Decode(envelopeB64);
  const minLen = 1 + WRAPPED_DEK_LEN + 2 * (NONCE_LEN + TAG_LEN);
  if (env.length < minLen || env[0] !== VERSION_BYTE) throw new SealError('bad envelope header');
  const aadBase = enc.encode(itemId);
  const wrapped = env.subarray(1, 1 + WRAPPED_DEK_LEN);
  let metaLen = 0;
  for (let i = 0; i < 24; i++) metaLen = metaLen * 256 + wrapped[i]!;
  const wNonce = wrapped.subarray(24, 24 + NONCE_LEN);
  let dek: Uint8Array;
  try {
    dek = xDecrypt(mk, wNonce, wrapped.subarray(24 + NONCE_LEN), concat(aadBase, enc.encode('dek')));
  } catch (e) {
    throw new SealError(`wrappedDEK auth failed: ${(e as Error).message}`);
  }
  const rest = env.subarray(1 + WRAPPED_DEK_LEN);
  if (rest.length < metaLen) throw new SealError('truncated envelope');
  const sealedMeta = rest.subarray(0, metaLen);
  const sealedBody = rest.subarray(metaLen);
  if (sealedMeta.length < NONCE_LEN + TAG_LEN || sealedBody.length < NONCE_LEN + TAG_LEN) {
    throw new SealError('segment too short');
  }
  let metaBytes: Uint8Array;
  let bodyBytes: Uint8Array;
  try {
    metaBytes = xDecrypt(dek, sealedMeta.subarray(0, NONCE_LEN), sealedMeta.subarray(NONCE_LEN), concat(aadBase, enc.encode('meta')));
    bodyBytes = xDecrypt(dek, sealedBody.subarray(0, NONCE_LEN), sealedBody.subarray(NONCE_LEN), concat(aadBase, enc.encode('body')));
  } catch (e) {
    throw new SealError(`meta/body auth failed: ${(e as Error).message}`);
  }
  let meta: unknown;
  let body: unknown;
  try {
    meta = JSON.parse(dec.decode(metaBytes));
    body = JSON.parse(dec.decode(bodyBytes));
  } catch (e) {
    throw new SealError(`bad sealed json: ${(e as Error).message}`);
  }
  if (typeof body !== 'object' || body === null) throw new SealError('bad body json');
  return { meta: meta as Record<string, unknown>, body: body as Record<string, unknown> };
}

/** Decrypt a §2 envelope → {text, meta}. Throws SealError on any tamper. */
export function unsealNote(itemId: string, mk: Uint8Array, envelopeB64: string): SealedNote {
  const { meta, body } = unsealSegments(itemId, mk, envelopeB64);
  if (typeof body.text !== 'string') throw new SealError('bad body json');
  return { text: body.text, meta };
}

/** Same §2 envelope for tag/folder items: body {"name": ..., "index": int}. */
export function unsealTagfolder(itemId: string, mk: Uint8Array, envelopeB64: string): { name: string; index: number } {
  const { body } = unsealSegments(itemId, mk, envelopeB64);
  if (typeof body.name !== 'string') throw new SealError('bad tagfolder body json');
  return { name: body.name, index: typeof body.index === 'number' ? body.index : 0 };
}

// ---- ULID (PROTOCOL §8) ----
const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

/** Crockford base32 ULID, 26 chars uppercase; 48-bit ms timestamp + 80-bit CSPRNG. */
export function ulid(tsMs: number = Date.now()): string {
  const hi = Math.floor(tsMs / 0x100000000); // top 16 bits of the 48-bit time
  const lo = tsMs % 0x100000000; // low 32 bits
  const rnd = randomBytes(10);
  // 26 chars * 5 bits = 130 bits: [16 hi-time][padding 4 bits? no] -> build 5-bit stream:
  // value = time(48) || rand(80) = 128 bits, left-aligned into 130 bits.
  const out: string[] = new Array<string>(26);
  // bits 0..47 = time, bits 48..127 = rand, read 5 bits at a time from bit 2 (130-128 offset)
  const getBit = (idx: number): number => {
    // idx 0..129; data occupies idx 2..129
    const d = idx - 2;
    if (d < 0) return 0;
    if (d < 48) return (d < 16 ? (hi >> (15 - d)) & 1 : (lo >> (31 - (d - 16))) & 1);
    const r = d - 48; // 0..79
    return (rnd[Math.floor(r / 8)]! >> (7 - (r % 8))) & 1;
  };
  for (let c = 0; c < 26; c++) {
    let v = 0;
    for (let b = 0; b < 5; b++) v = (v << 1) | getBit(c * 5 + b);
    out[c] = CROCKFORD[v]!;
  }
  return out.join('');
}

/** ISO8601 UTC with ms (§8), matching pncore now_iso(). */
export function nowIso(): string {
  return new Date().toISOString();
}
