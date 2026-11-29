"""Recovery Kit per docs/RECOVERY_KIT_DESIGN.md (frozen 2026-11-29).

KitKey (32 random bytes) seals the master key inside a `.pnkit` file:

* ``FK = HKDF-SHA256(ikm=Argon2id(KitKey_raw_bytes, salt=SHA256("pn/v1|kit|"+email_lc),
  m=65536, t=3, p=1, 32B), salt=b"pn/kit", info=b"", 32B)`` — D1. Argon2 secret
  is the *raw* KitKey bytes (not hex, not words).
* ``.pnkit`` = magic ``PNRK1`` | ver 0x01 | salt(32) | m(4 BE) | t(1) | p(1) |
  nonce(24) | sealed (XChaCha20-Poly1305, AAD = ``b"PNRK1" || email_lc``) — Part B.
* 12 recovery codes: Shamir over GF(2^8) (AES poly 0x11B), k=4/n=12, share =
  32 bytes; code payload = ver|index|share(32)|fletcher8 -> 35 bytes ->
  Crockford base32 without I/L/O/U, exactly 56 chars, shown 14-14-14-14 (Part C).
* keycheck / kit_fp = HMAC-SHA256(MK, "pn/v1|kit|kcheck|" + email_lc)[:16] (Part D).

All decode failures collapse into a single ``KitError`` (no error oracle, D4).
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import time
from typing import Any, Sequence

from argon2.low_level import Type, hash_secret_raw
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from nacl.bindings import (
    crypto_aead_xchacha20poly1305_ietf_decrypt,
    crypto_aead_xchacha20poly1305_ietf_encrypt,
)

from .wordlist256 import key_to_words, words_to_key  # re-exported for convenience

# ---- constants (design D1/D2/B) ----
KIT_MAGIC = b"PNRK1"
KIT_VERSION = 0x01
KIT_PREFIX = "pn/v1|kit|"
HKDF_KIT_SALT = b"pn/kit"
HKDF_INFO = b""
KEY_LEN = 32
NONCE_LEN = 24
TAG_LEN = 16
ARGON2_M = 65536
ARGON2_T = 3
ARGON2_P = 1
ARGON2_LEN = 32
HEADER_LEN = 5 + 1 + 32 + 4 + 1 + 1 + 24  # 68 per Part B
SHAMIR_K = 4
SHAMIR_N = 12
CODE_LEN = 56  # 35 bytes * 8 / 5, exact (no padding bits)

# Crockford base32 without I L O U (design C3)
ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
_ALPHABET_SET = set(ALPHABET)
_ALPHA_INDEX = {c: i for i, c in enumerate(ALPHABET)}
# Crockford input fold: I/i/L/l -> 1, O/o -> 0; U and everything else dropped.
_FOLD = {"I": "1", "i": "1", "L": "1", "l": "1", "O": "0", "o": "0"}


class KitError(Exception):
    """Kit file malformed, AEAD failed, or code invalid — one opaque class."""


# ---- KDF (D1) ----

def kit_argon_salt(email: str) -> bytes:
    """Argon2 file salt = SHA256("pn/v1|kit|" + lowercase(email)) — 32 bytes."""
    return hashlib.sha256((KIT_PREFIX + email.lower()).encode("utf-8")).digest()


def kit_fk(kit_key: bytes, email: str, salt: bytes | None = None) -> bytes:
    """FK = HKDF-SHA256(Argon2id(KitKey_raw, salt), salt=b"pn/kit"), 32B."""
    if len(kit_key) != KEY_LEN:
        raise KitError("kit key must be 32 bytes")
    if salt is None:
        salt = kit_argon_salt(email)
    ikm = hash_secret_raw(
        secret=kit_key, salt=salt,
        time_cost=ARGON2_T, memory_cost=ARGON2_M, parallelism=ARGON2_P,
        hash_len=ARGON2_LEN, type=Type.ID,
    )
    return HKDF(algorithm=SHA256(), length=ARGON2_LEN, salt=HKDF_KIT_SALT,
                info=HKDF_INFO).derive(ikm)


def _aad(email: str) -> bytes:
    return KIT_MAGIC + email.lower().encode("utf-8")


def _now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + \
        ".%03dZ" % (int(time.time() * 1000) % 1000)


def kit_payload_json(email: str, mk: bytes, created_at: str | None = None) -> bytes:
    """Inner payload JSON (compact, sorted — same style as seal_note)."""
    if len(mk) != KEY_LEN:
        raise KitError("master key must be 32 bytes")
    payload = {"v": 1, "email": email.lower(), "masterKeyHex": mk.hex(),
               "createdAt": created_at or _now_iso()}
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":"),
                      sort_keys=True).encode("utf-8")


# ---- .pnkit file (Part B) ----

def seal_kit_file(email: str, kit_key: bytes, mk: bytes, *,
                  nonce: bytes | None = None,
                  created_at: str | None = None) -> bytes:
    """Build the whole `.pnkit` file bytes (header + sealed payload)."""
    email = email.lower()
    if len(kit_key) != KEY_LEN:
        raise KitError("kit key must be 32 bytes")
    salt = kit_argon_salt(email)
    nonce = os.urandom(NONCE_LEN) if nonce is None else nonce
    if len(nonce) != NONCE_LEN:
        raise KitError("bad nonce length")
    fk = kit_fk(kit_key, email, salt)
    sealed = crypto_aead_xchacha20poly1305_ietf_encrypt(
        message=kit_payload_json(email, mk, created_at), aad=_aad(email),
        nonce=nonce, key=fk)
    header = (KIT_MAGIC + bytes([KIT_VERSION]) + salt
              + ARGON2_M.to_bytes(4, "big") + bytes([ARGON2_T, ARGON2_P]) + nonce)
    assert len(header) == HEADER_LEN
    return header + sealed


def open_kit_file(file_bytes: bytes, email: str, kit_key: bytes) -> tuple[bytes, dict[str, Any]]:
    """Open a `.pnkit` with KitKey -> (masterKey bytes, payload dict).

    Any failure (trailing bytes, header mismatch, AEAD tag, payload email
    mismatch) raises the same opaque KitError class.
    """
    email = email.lower()
    b = bytes(file_bytes)
    if len(b) < HEADER_LEN + NONCE_LEN + TAG_LEN or len(b) < 68 + 24 + 16:
        raise KitError("truncated kit file")
    if b[:5] != KIT_MAGIC or b[5] != KIT_VERSION:
        raise KitError("bad magic/version")
    salt = b[6:38]
    m = int.from_bytes(b[38:42], "big")
    t, p = b[42], b[43]
    if (m, t, p) != (ARGON2_M, ARGON2_T, ARGON2_P):
        raise KitError("bad kdf params")
    nonce = b[44:68]
    sealed = b[68:]
    if salt != kit_argon_salt(email):
        raise KitError("bad salt")  # file not for this account
    fk = kit_fk(kit_key, email, salt)
    try:
        plain = crypto_aead_xchacha20poly1305_ietf_decrypt(
            ciphertext=sealed, aad=_aad(email), nonce=nonce, key=fk)
    except Exception as exc:  # noqa: BLE001
        raise KitError("kit file did not open") from exc
    try:
        payload = json.loads(plain.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        raise KitError("kit file did not open") from exc
    if not isinstance(payload, dict) or payload.get("v") != 1:
        raise KitError("bad payload")
    mk_hex = payload.get("masterKeyHex", "")
    if not isinstance(mk_hex, str) or len(mk_hex) != 64:
        raise KitError("bad payload")
    try:
        mk = bytes.fromhex(mk_hex)
    except ValueError as exc:
        raise KitError("bad payload") from exc
    if payload.get("email") != email:
        raise KitError("bad payload")
    return mk, payload


def read_kit_file(path) -> bytes:
    return open(path, "rb").read()


def write_kit_file(path, file_bytes: bytes) -> None:
    """Atomic write (tmp + os.replace), 0600."""
    path = os.fspath(path)
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(file_bytes)
        os.chmod(tmp, 0o600)
    os.replace(tmp, path)


# ---- GF(2^8), poly 0x11B (C1) ----

def _gf_mul(a: int, b: int) -> int:
    """Multiply in GF(2^8) with reduction poly 0x11B (carryless shift/xor)."""
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        hi = a & 0x80
        a = (a << 1) & 0xFF
        if hi:
            a ^= 0x1B
        b >>= 1
    return p


def gf_inv(a: int) -> int:
    """Multiplicative inverse in GF(2^8); gf_inv(0) undefined (raises)."""
    if a == 0:
        raise ZeroDivisionError("no inverse for 0 in GF(2^8)")
    # a^254 = a^-1 (Fermat), via square-and-multiply
    r = 1
    e = 254
    base = a
    while e:
        if e & 1:
            r = _gf_mul(r, base)
        base = _gf_mul(base, base)
        e >>= 1
    return r


def gf_eval(coeffs: Sequence[int], x: int) -> int:
    """P(x) = coeffs[0] ^ coeffs[1]*x ^ ... (Horner) in GF(2^8)."""
    acc = 0
    for c in reversed(coeffs):
        acc = _gf_mul(acc, x) ^ c
    return acc


def shamir_split(secret: bytes, n: int = SHAMIR_N, k: int = SHAMIR_K,
                 ) -> list[tuple[int, bytes]]:
    """Split 32-byte secret into n shares of 32 bytes, x = 1..n (C1).

    One random degree-(k-1) polynomial per byte-coordinate; P_j(0)=secret[j].
    """
    if len(secret) != KEY_LEN:
        raise KitError("secret must be 32 bytes")
    if not 2 <= k <= n <= 255:
        raise KitError("bad k/n")
    shares = [bytearray(KEY_LEN) for _ in range(n)]
    for j, s in enumerate(secret):
        coeffs = [s] + list(os.urandom(k - 1))
        for i in range(n):
            shares[i][j] = gf_eval(coeffs, i + 1)
    return [(i + 1, bytes(shares[i])) for i in range(n)]


def shamir_recover(pairs: Sequence[tuple[int, bytes]]) -> bytes:
    """Lagrange-interpolate at x=0 per coordinate (C2). KitError on dup/short."""
    pts = list(pairs)
    if len(pts) < SHAMIR_K:
        raise KitError("need at least 4 codes")
    xs = [x for x, _ in pts]
    if len(set(xs)) != len(xs):
        raise KitError("duplicate code index")
    for x, share in pts:
        if not 1 <= x <= 255 or len(share) != KEY_LEN:
            raise KitError("bad code")
    out = bytearray(KEY_LEN)
    for j in range(KEY_LEN):
        acc = 0
        for xi, si in pts:
            lam = 1
            for xm, _ in pts:
                if xm == xi:
                    continue
                lam = _gf_mul(lam, _gf_mul(xm, gf_inv(xi ^ xm)))
            acc ^= _gf_mul(lam, si[j])
        out[j] = acc
    return bytes(out)


# ---- code encoding (C3) ----

def fletcher8(data: bytes) -> int:
    """Fletcher-8 over bytes (detects adjacent transpositions)."""
    s1, s2 = 0, 0
    for b in data:
        s1 = (s1 + b) & 0xFF
        s2 = (s2 + s1) & 0xFF
    return s2


def _b32_encode(data: bytes) -> str:
    """Canonical Crockford base32, no I/L/O/U; 35 bytes -> exactly 56 chars."""
    val = int.from_bytes(data, "big")
    nchars = (len(data) * 8 + 4) // 5
    pad = nchars * 5 - len(data) * 8  # 0 for the 35-byte code payload
    out = [ALPHABET[(val >> (5 * (nchars - 1 - i))) & 31] for i in range(nchars)]
    if pad:  # canonical big-endian left-align (never hit for 35-byte codes)
        rem = (val << pad) & ((1 << pad) - 1)
        out.append(ALPHABET[rem << (5 - pad)])
    return "".join(out)


def _b32_decode(s: str) -> bytes:
    val = 0
    for ch in s:
        val = (val << 5) | _ALPHA_INDEX[ch]
    total = len(s) * 5
    if total % 8:
        raise KitError("bad code")
    return val.to_bytes(total // 8, "big")


def encode_code(index: int, share: bytes) -> str:
    """(index, 32-byte share) -> 56-char code (display grouping left to UI)."""
    if not 1 <= index <= SHAMIR_N or len(share) != KEY_LEN:
        raise KitError("bad code input")
    body = bytes([KIT_VERSION, index]) + share
    payload = body + bytes([fletcher8(body)])
    assert len(payload) == 35
    return _b32_encode(payload)


def format_code(code: str) -> str:
    """Display form 14-14-14-14."""
    return "-".join(code[i:i + 14] for i in range(0, 56, 14))


def normalize_code(raw: str) -> str:
    """Upper, fold I/L->1, O->0, drop anything outside the alphabet, require 56."""
    folded = "".join(_FOLD.get(ch, ch) for ch in raw)
    return "".join(ch for ch in folded.upper() if ch in _ALPHABET_SET)


def decode_code(raw: str) -> tuple[int, bytes]:
    """Code (any case/dashes) -> (index, share). Bad checksum/index -> KitError."""
    s = normalize_code(raw)
    if len(s) != CODE_LEN:
        raise KitError("bad code")
    try:
        payload = _b32_decode(s)
    except (ValueError, KeyError) as exc:
        raise KitError("bad code") from exc
    if payload[0] != KIT_VERSION or not 1 <= payload[1] <= SHAMIR_N:
        raise KitError("bad code")
    if fletcher8(payload[:34]) != payload[34]:
        raise KitError("bad code")
    return payload[1], payload[2:34]


def generate_codes(kit_key: bytes) -> list[str]:
    """12 codes (index 1..12) for a KitKey."""
    return [encode_code(x, share) for x, share in shamir_split(kit_key)]


def kit_key_from_codes(codes: Sequence[str]) -> bytes:
    """≥4 raw codes -> KitKey (dedup-by-index enforced, C2)."""
    seen: dict[int, bytes] = {}
    for raw in codes:
        x, share = decode_code(raw)
        if x in seen:
            raise KitError("bad code")  # duplicate index
        seen[x] = share
    return shamir_recover(list(seen.items()))


# ---- keycheck (Part D) ----

def kit_keycheck(mk: bytes, email: str) -> bytes:
    """16-byte kit fingerprint: HMAC-SHA256(MK, "pn/v1|kit|kcheck|"+email_lc)[:16]."""
    return hmac.new(mk, (KIT_PREFIX + "kcheck|" + email.lower()).encode("utf-8"),
                    hashlib.sha256).digest()[:16]


# ---- kit generation / restore ----

def generate_kit(email: str, mk: bytes, *, kit_key: bytes | None = None,
                 nonce: bytes | None = None,
                 created_at: str | None = None) -> dict[str, Any]:
    """Full kit: {kitKeyHex, words, codes (formatted 14-14-14-14), file, keycheckHex}.

    `file` is raw .pnkit bytes; codes shown once (D6), never stored anywhere.
    """
    email = email.lower()
    kit_key = os.urandom(KEY_LEN) if kit_key is None else kit_key
    file_bytes = seal_kit_file(email, kit_key, mk, nonce=nonce,
                               created_at=created_at)
    return {
        "email": email,
        "kitKeyHex": kit_key.hex(),
        "words": key_to_words(kit_key),
        "codes": [format_code(c) for c in generate_codes(kit_key)],
        "keycheckHex": kit_keycheck(mk, email).hex(),
        "file": file_bytes,
    }


def restore_mk(file_bytes: bytes, email: str, *,
               words: Sequence[str] | None = None,
               codes: Sequence[str] | None = None) -> tuple[bytes, dict]:
    """Kit file + (words | ≥4 codes) -> (MK, payload). Exactly one secret path."""
    if (words is None) == (codes is None):
        raise KitError("provide exactly one of words/codes")
    if words is not None:
        try:
            kit_key = words_to_key(list(words))
        except ValueError as exc:
            raise KitError(str(exc)) from exc
    else:
        kit_key = kit_key_from_codes(list(codes))
    return open_kit_file(file_bytes, email, kit_key)


# ---- legacy .pnrecovery.json (D3 kit-migrate) ----

def parse_legacy_recovery(path) -> tuple[str, bytes]:
    """Read legacy PROTOCOL §1 plaintext kit -> (email, MK bytes)."""
    with open(path, "r", encoding="utf-8") as f:
        d = json.load(f)
    if not isinstance(d, dict):
        raise KitError("bad legacy file")
    email = d.get("email")
    mk_hex = d.get("masterKeyHex", "")
    if not isinstance(email, str) or "@" not in email:
        raise KitError("bad legacy file")
    if not isinstance(mk_hex, str) or len(mk_hex) != 64:
        raise KitError("bad legacy file")
    try:
        mk = bytes.fromhex(mk_hex)
    except ValueError as exc:
        raise KitError("bad legacy file") from exc
    return email.lower(), mk


# ---- interop vectors (D5) — generator lives HERE; dart test reads the fixture ----

def vectors_gen_kit(vectors_path) -> None:
    """Write the canonical cross-implementation fixture kit_vectors.json (D5).

    Fixed kitKey/nonce/salt per vector (CSPRNG in prod). Dart/py tests must get
    byte-identical results for: Argon2 salt, FK, seal->sealedHex, per-code
    decode, any-4-codes->KitKey, MK, keycheck.
    """
    vectors = []
    specs = [
        ("kit-01", "a@example.com", "00" * 32, "01" * 24),
        ("kit-02", "Zed.Tester@Example.COM", "a5" * 32, "7f" * 24),
        ("kit-03", "user+tag@sub.example.io",
         "c8fed96043b1c1b2f3e4d5c6b7a8990817263544536271809aaabbccddee01ab",
         "3b" * 24),
    ]
    for vid, email, kit_hex, nonce_hex in specs:
        email_lc = email.lower()
        kit_key = bytes.fromhex(kit_hex)
        mk = bytes(((i * 7 + 3) ^ len(email_lc)) & 0xFF for i in range(32))
        salt = kit_argon_salt(email_lc)
        fk = kit_fk(kit_key, email_lc, salt)
        nonce = bytes.fromhex(nonce_hex)
        payload_json = kit_payload_json(email_lc, mk,
                                        created_at="2026-11-29T00:00:00.000Z")
        sealed = crypto_aead_xchacha20poly1305_ietf_encrypt(
            message=payload_json, aad=_aad(email_lc), nonce=nonce, key=fk)
        shares = shamir_split(kit_key)
        codes = [encode_code(x, share) for x, share in shares]
        # deterministic "any 4" subset: indices {1,4,7,10}
        sub = [(x, s) for x, s in shares if x in (1, 4, 7, 10)]
        recovered = shamir_recover(sub)
        assert recovered == kit_key
        vectors.append({
            "id": vid,
            "email": email_lc,
            "kitKeyHex": kit_key.hex(),
            "words": key_to_words(kit_key),
            "argonSaltHex": salt.hex(),
            "fkHex": fk.hex(),
            "nonceHex": nonce.hex(),
            "aadEmail": email_lc,
            "payloadJson": payload_json.decode("utf-8"),
            "sealedHex": sealed.hex(),
            "codes": codes,
            "shareXYHex": [[f"{x:02x}", s.hex()] for x, s in shares],
            "recoveredFromCodes4Hex": recovered.hex(),
            "mkHex": mk.hex(),
            "keycheckHex": kit_keycheck(mk, email_lc).hex(),
        })
    doc = {"v": 1, "vectors": vectors}
    with open(vectors_path, "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
