"""Crypto tests: envelope roundtrip, AAD binding, tamper rejection, MK vectors."""
import base64
import json
from pathlib import Path

import pytest

from pncore.crypto import (
    SealError,
    kdf_salt,
    mk_from_password,
    seal_note,
    unseal_note,
)

VECTORS_DIR = Path(__file__).resolve().parents[3] / "vectors"
ITEM = "01HZXAMPLE000000000000AA"
ITEM2 = "01HZXAMPLE000000000000BB"
META = {"title": "T", "tags": ["a", "б"], "pinned": True, "folderId": None,
        "markdown": True, "deleted": False, "trashedAt": None}


@pytest.fixture(scope="module")
def mk() -> bytes:
    return mk_from_password("test@example.com", "hunter2-проверка")


def test_roundtrip(mk):
    text = "Привет 🌍 hello — mixed!\nsecond line"
    env = seal_note(ITEM, mk, text, META)
    t, m = unseal_note(ITEM, mk, env)
    assert t == text
    assert m == META


def test_canonical_b64(mk):
    env = seal_note(ITEM, mk, "x", META)
    raw = base64.b64decode(env, validate=True)
    assert base64.b64encode(raw).decode() == env  # canonical padded RFC4648
    assert raw[0] == 0x01
    assert len(raw) >= 1 + 96 + 2 * 40


def test_wrong_item_id_fails(mk):
    env = seal_note(ITEM, mk, "secret", META)
    with pytest.raises(SealError):
        unseal_note(ITEM2, mk, env)  # AAD = item_id||tag binding


def test_wrong_mk_fails(mk):
    env = seal_note(ITEM, mk, "secret", META)
    with pytest.raises(SealError):
        unseal_note(ITEM, mk_from_password("other@example.com", "hunter2-проверка"), env)


def _flip(env_b64: str, min_off: int, off_from_end: int | None = None) -> str:
    raw = bytearray(base64.b64decode(env_b64))
    idx = (len(raw) - 1 - off_from_end) if off_from_end is not None else min_off
    raw[idx] ^= 0x01
    return base64.b64encode(bytes(raw)).decode()


def test_aad_tamper_wrappeddek(mk):
    env = seal_note(ITEM, mk, "text", META)
    with pytest.raises(SealError):
        unseal_note(ITEM, mk, _flip(env, 1 + 30))  # nonce/ct of wrappedDEK


def test_aad_tamper_meta(mk):
    env = seal_note(ITEM, mk, "text", META)
    with pytest.raises(SealError):
        unseal_note(ITEM, mk, _flip(env, None, 60))  # inside sealedMeta


def test_aad_tamper_body(mk):
    env = seal_note(ITEM, mk, "text", META)
    with pytest.raises(SealError):
        unseal_note(ITEM, mk, _flip(env, None, 5))  # body ciphertext/tag


def test_aad_segment_roles_not_interchangeable(mk):
    """Swapping sealedMeta/sealedBody segments must fail (different AAD)."""
    env_b = base64.b64decode(seal_note(ITEM, mk, "text", META))
    meta_len = int.from_bytes(env_b[1:25], "big")
    wrapped, seg1, seg2 = env_b[1:97], env_b[97:97 + meta_len], env_b[97 + meta_len:]
    swapped = bytes([1]) + (len(seg2).to_bytes(24, "big") + wrapped[24:]) + seg2 + seg1
    with pytest.raises(SealError):
        unseal_note(ITEM, mk, base64.b64encode(swapped).decode())


def test_meta_as_json_string(mk):
    env = seal_note(ITEM, mk, "t", json.dumps(META, ensure_ascii=False))
    assert unseal_note(ITEM, mk, env)[1] == META


def test_kdf_salt_lowercase(mk):
    assert kdf_salt("Test@Example.COM") == kdf_salt("test@example.com")


@pytest.mark.parametrize("v", json.loads(
    (VECTORS_DIR / "mk.json").read_text())["vectors"],
    ids=lambda v: v["email"])
def test_mk_vectors(v):
    assert mk_from_password(v["email"], v["password"]).hex() == v["masterKeyHex"]
