"""E2EE envelope per PROTOCOL.md §1, §2, §7.

Canonical decisions (documented, since the protocol leaves two points open):

* Argon2id via argon2-cffi ``Type.ID`` low-level raw hash — source of truth for
  MK derivation (libsodium ``crypto_pwhash`` is explicitly forbidden by §7).
* HKDF-SHA256 domain separation: ``salt=b"pn/mk"``, ``info=b""``, 32B output.
* XChaCha20-Poly1305 via libsodium through PyNaCl bindings
  (``crypto_aead_xchacha20poly1305_ietf_encrypt/decrypt``).
* ``wrappedDEK`` is 96 bytes exactly, matching the protocol formula
  ``24+24+32+16``: ``metaLen(24B BE, zero-padded) || nonce(24) || DEK_ct(32) || tag(16)``.
  The 24-byte length field makes the envelope self-describing (sealedMeta vs
  sealedBody boundary) and fills the first 24 bytes of the protocol's byte-count
  formula, which the prose otherwise leaves unaccounted for.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
from typing import Any

from argon2.low_level import Type, hash_secret_raw
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from nacl.bindings import (
    crypto_aead_xchacha20poly1305_ietf_decrypt,
    crypto_aead_xchacha20poly1305_ietf_encrypt,
)

# ---- KDF constants (PROTOCOL §1) ----
KDF_PREFIX = "pn/v1|"
ARGON2_M = 65536  # 64 MiB in KiB
ARGON2_T = 3
ARGON2_P = 1
ARGON2_LEN = 32
HKDF_SALT = b"pn/mk"
HKDF_INFO = b""

VERSION_BYTE = 0x01
NONCE_LEN = 24
KEY_LEN = 32
TAG_LEN = 16
WRAPPED_DEK_LEN = 24 + NONCE_LEN + KEY_LEN + TAG_LEN  # 96 per §2 formula


class SealError(Exception):
    """Envelope malformed or AEAD authentication failed."""


def kdf_salt(email: str) -> bytes:
    """KDF_SALT = SHA256("pn/v1|" + lowercase(email)) — 32 bytes."""
    return hashlib.sha256((KDF_PREFIX + email.lower()).encode("utf-8")).digest()


def argon2id_raw(password: str | bytes, salt: bytes) -> bytes:
    pw = password.encode("utf-8") if isinstance(password, str) else password
    return hash_secret_raw(
        secret=pw,
        salt=salt,
        time_cost=ARGON2_T,
        memory_cost=ARGON2_M,
        parallelism=ARGON2_P,
        hash_len=ARGON2_LEN,
        type=Type.ID,
    )


def mk_from_password(email: str, password: str | bytes) -> bytes:
    """Master key per §1: HKDF-SHA256(ikm=Argon2id(pw, KDF_SALT), salt='pn/mk')."""
    ikm = argon2id_raw(password, kdf_salt(email))
    return HKDF(algorithm=SHA256(), length=ARGON2_LEN, salt=HKDF_SALT,
                info=HKDF_INFO).derive(ikm)


# ---- AEAD helpers ----

def _x_encrypt(key: bytes, nonce: bytes, plaintext: bytes, aad: bytes) -> bytes:
    return crypto_aead_xchacha20poly1305_ietf_encrypt(
        message=plaintext, aad=aad, nonce=nonce, key=key)


def _x_decrypt(key: bytes, nonce: bytes, ct_and_tag: bytes, aad: bytes) -> bytes:
    return crypto_aead_xchacha20poly1305_ietf_decrypt(
        ciphertext=ct_and_tag, aad=aad, nonce=nonce, key=key)


def _rand(n: int) -> bytes:
    return os.urandom(n)


# ---- envelope ----

def seal_note(item_id: str, mk: bytes, text: str, meta_json: dict[str, Any] | str) -> str:
    """Encrypt a note into the §2 envelope; returns canonical base64 (with padding).

    meta_json: sealedMeta dict (title/tags/pinned/folderId/markdown/deleted/trashedAt)
    or its JSON string; body sealed as {"text": ...}.
    """
    if len(mk) != KEY_LEN:
        raise SealError("master key must be 32 bytes")
    aad_base = item_id.encode("ascii")
    meta_bytes = (meta_json if isinstance(meta_json, str)
                  else json.dumps(meta_json, ensure_ascii=False,
                                  separators=(",", ":"), sort_keys=True)).encode("utf-8")
    body_bytes = json.dumps({"text": text}, ensure_ascii=False,
                            separators=(",", ":")).encode("utf-8")

    dek = _rand(KEY_LEN)
    w_nonce = _rand(NONCE_LEN)
    dek_ct = _x_encrypt(mk, w_nonce, dek, aad_base + b"dek")
    m_nonce = _rand(NONCE_LEN)
    sealed_meta = m_nonce + _x_encrypt(dek, m_nonce, meta_bytes, aad_base + b"meta")
    b_nonce = _rand(NONCE_LEN)
    sealed_body = b_nonce + _x_encrypt(dek, b_nonce, body_bytes, aad_base + b"body")

    wrapped_dek = (len(sealed_meta).to_bytes(24, "big") + w_nonce + dek_ct)
    assert len(wrapped_dek) == WRAPPED_DEK_LEN
    envelope = bytes([VERSION_BYTE]) + wrapped_dek + sealed_meta + sealed_body
    return base64.b64encode(envelope).decode("ascii")


def unseal_note(item_id: str, mk: bytes, envelope_b64: str) -> tuple[str, dict[str, Any]]:
    """Decrypt a §2 envelope → (text, meta dict). Raises SealError on any tamper."""
    try:
        env = base64.b64decode(envelope_b64.encode("ascii"), validate=True)
    except Exception as exc:  # noqa: BLE001
        raise SealError(f"bad base64: {exc}") from exc
    if len(env) < 1 + WRAPPED_DEK_LEN + 2 * (NONCE_LEN + TAG_LEN) or env[0] != VERSION_BYTE:
        raise SealError("bad envelope header")
    aad_base = item_id.encode("ascii")
    wrapped = env[1:1 + WRAPPED_DEK_LEN]
    meta_len = int.from_bytes(wrapped[:24], "big")
    w_nonce = wrapped[24:24 + NONCE_LEN]
    try:
        dek = _x_decrypt(mk, w_nonce, wrapped[24 + NONCE_LEN:], aad_base + b"dek")
    except Exception as exc:  # noqa: BLE001
        raise SealError("wrappedDEK auth failed") from exc
    rest = env[1 + WRAPPED_DEK_LEN:]
    if len(rest) < meta_len:
        raise SealError("truncated envelope")
    sealed_meta, sealed_body = rest[:meta_len], rest[meta_len:]
    if len(sealed_meta) < NONCE_LEN + TAG_LEN or len(sealed_body) < NONCE_LEN + TAG_LEN:
        raise SealError("segment too short")
    try:
        meta_bytes = _x_decrypt(dek, sealed_meta[:NONCE_LEN], sealed_meta[NONCE_LEN:],
                                aad_base + b"meta")
        body_bytes = _x_decrypt(dek, sealed_body[:NONCE_LEN], sealed_body[NONCE_LEN:],
                                aad_base + b"body")
    except Exception as exc:  # noqa: BLE001
        raise SealError("meta/body auth failed") from exc
    meta = json.loads(meta_bytes.decode("utf-8"))
    body = json.loads(body_bytes.decode("utf-8"))
    if not isinstance(body, dict) or "text" not in body:
        raise SealError("bad body json")
    return body["text"], meta


def _unseal_segments(item_id: str, mk: bytes, envelope_b64: str) -> tuple[dict, dict]:
    """Shared §2 envelope decode → (meta dict, body dict); SealError on any tamper."""
    try:
        env = base64.b64decode(envelope_b64.encode("ascii"), validate=True)
    except Exception as exc:  # noqa: BLE001
        raise SealError(f"bad base64: {exc}") from exc
    if len(env) < 1 + WRAPPED_DEK_LEN + 2 * (NONCE_LEN + TAG_LEN) or env[0] != VERSION_BYTE:
        raise SealError("bad envelope header")
    aad_base = item_id.encode("ascii")
    wrapped = env[1:1 + WRAPPED_DEK_LEN]
    meta_len = int.from_bytes(wrapped[:24], "big")
    w_nonce = wrapped[24:24 + NONCE_LEN]
    try:
        dek = _x_decrypt(mk, w_nonce, wrapped[24 + NONCE_LEN:], aad_base + b"dek")
    except Exception as exc:  # noqa: BLE001
        raise SealError("wrappedDEK auth failed") from exc
    rest = env[1 + WRAPPED_DEK_LEN:]
    if len(rest) < meta_len:
        raise SealError("truncated envelope")
    sealed_meta, sealed_body = rest[:meta_len], rest[meta_len:]
    if len(sealed_meta) < NONCE_LEN + TAG_LEN or len(sealed_body) < NONCE_LEN + TAG_LEN:
        raise SealError("segment too short")
    try:
        meta_bytes = _x_decrypt(dek, sealed_meta[:NONCE_LEN], sealed_meta[NONCE_LEN:],
                                aad_base + b"meta")
        body_bytes = _x_decrypt(dek, sealed_body[:NONCE_LEN], sealed_body[NONCE_LEN:],
                                aad_base + b"body")
    except Exception as exc:  # noqa: BLE001
        raise SealError("meta/body auth failed") from exc
    meta = json.loads(meta_bytes.decode("utf-8"))
    body = json.loads(body_bytes.decode("utf-8"))
    if not isinstance(body, dict):
        raise SealError("bad body json")
    return meta, body


def unseal_tagfolder(item_id: str, mk: bytes, envelope_b64: str) -> dict:
    """Тот же §2-конверт, тело {"name":...,"index":int} → dict (PAT_MCP_DESIGN §5.1)."""
    meta, body = _unseal_segments(item_id, mk, envelope_b64)
    if "name" not in body:
        raise SealError("bad tagfolder body json")
    return body
