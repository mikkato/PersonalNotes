"""Recovery Kit tests (RECOVERY_KIT_DESIGN test-plan, pncore-py +~20).

Units: seal/open round-trip, wrong FK, header tamper per field, AAD-email
mismatch, Shamir any-4/3-codes/dup-x, Fletcher reject, code normalization,
keycheck, legacy-migrate, shared vectors (dart fixture, D5).
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from pncore.kit import (
    HEADER_LEN,
    KitError,
    decode_code,
    encode_code,
    fletcher8,
    format_code,
    generate_codes,
    generate_kit,
    gf_inv,
    kit_argon_salt,
    kit_fk,
    kit_keycheck,
    kit_key_from_codes,
    normalize_code,
    open_kit_file,
    parse_legacy_recovery,
    read_kit_file,
    restore_mk,
    seal_kit_file,
    shamir_recover,
    shamir_split,
    write_kit_file,
)
from pncore.wordlist256 import WORDS, key_to_words, words_to_key

FIXTURE = (Path(__file__).resolve().parents[3] / "dart"
           / "test" / "fixtures" / "kit_vectors.json")

EMAIL = "A@Example.com"


@pytest.fixture(scope="module")
def kit_material():
    mk = os.urandom(32)
    kit_key = os.urandom(32)
    file_bytes = seal_kit_file(EMAIL, kit_key, mk, nonce=b"\x02" * 24,
                               created_at="2026-11-29T00:00:00.000Z")
    return mk, kit_key, file_bytes


# ---- KDF / seal / open ----

def test_argon_salt_deterministic_and_email_bound():
    assert kit_argon_salt("A@Example.com") == kit_argon_salt("a@example.com")
    assert kit_argon_salt("a@example.com") != kit_argon_salt("b@example.com")
    import hashlib
    assert kit_argon_salt("a@example.com") == hashlib.sha256(
        b"pn/v1|kit|a@example.com").digest()


def test_fk_uses_raw_kitkey_bytes(kit_material):
    mk, kk, _ = kit_material
    fk = kit_fk(kk, EMAIL)
    assert len(fk) == 32
    assert kit_fk(kk, EMAIL) == fk
    # only raw 32-byte keys are accepted (hex form of the key is 64 bytes -> rejected)
    with pytest.raises(KitError):
        kit_fk(kk.hex().encode(), EMAIL)
    assert kit_fk(kk, EMAIL, kit_argon_salt("other@example.com")) != fk


def test_seal_open_roundtrip(kit_material):
    mk, kk, file_bytes = kit_material
    mk2, payload = open_kit_file(file_bytes, EMAIL, kk)
    assert mk2 == mk
    assert payload["v"] == 1 and payload["email"] == "a@example.com"
    assert payload["masterKeyHex"] == mk.hex()
    assert payload["createdAt"] == "2026-11-29T00:00:00.000Z"


def test_header_layout(kit_material):
    _, _, f = kit_material
    assert f[:5] == b"PNRK1" and f[5] == 1
    assert f[6:38] == kit_argon_salt("a@example.com")
    assert int.from_bytes(f[38:42], "big") == 65536
    assert f[42] == 3 and f[43] == 1
    assert len(f) >= HEADER_LEN + 24 + 16


def test_wrong_kitkey_fails(kit_material):
    mk, kk, f = kit_material
    with pytest.raises(KitError):
        open_kit_file(f, EMAIL, os.urandom(32))


def test_aad_email_mismatch(kit_material):
    mk, kk, f = kit_material
    with pytest.raises(KitError):
        open_kit_file(f, "other@example.com", kk)


@pytest.mark.parametrize("off", [0, 5, 6, 38, 42, 43, 44, 70])
def test_tamper_every_header_field(off, kit_material):
    mk, kk, f = kit_material
    bad = bytearray(f)
    bad[off] ^= 0x01
    with pytest.raises(KitError):
        open_kit_file(bytes(bad), EMAIL, kk)


def test_trailing_bytes_rejected(kit_material):
    mk, kk, f = kit_material
    with pytest.raises(KitError):
        open_kit_file(f + b"\x00", EMAIL, kk)
    with pytest.raises(KitError):
        open_kit_file(f[:60], EMAIL, kk)


# ---- Shamir ----

def test_shamir_any4_recover():
    secret = os.urandom(32)
    shares = shamir_split(secret)
    assert len(shares) == 12
    assert [x for x, _ in shares] == list(range(1, 13))
    import itertools
    for combo in itertools.islice(itertools.combinations(shares, 4), 20):
        assert shamir_recover(list(combo)) == secret


def test_shamir_three_codes_insufficient():
    secret = os.urandom(32)
    shares = shamir_split(secret)
    with pytest.raises(KitError):
        shamir_recover(list(shares[:3]))


def test_shamir_duplicate_x_rejected():
    secret = os.urandom(32)
    shares = shamir_split(secret)
    pts = list(shares[:3]) + [(shares[0][0], shares[0][1])]
    with pytest.raises(KitError):
        shamir_recover(pts)


def test_gf256_field_invariants():
    for a in range(1, 256):
        assert a * 0 == 0
        inv = gf_inv(a)
        prod = __import__("pncore.kit", fromlist=["_gf_mul"])._gf_mul(a, inv)
        assert prod == 1, f"{a:#x}^-1 wrong"
    from pncore.kit import gf_eval
    assert gf_eval([0x57], 0xABCD & 0xFF) == 0x57  # constant poly


# ---- codes ----

def test_code_shape_and_alphabet():
    kk = os.urandom(32)
    codes = generate_codes(kk)
    assert len(codes) == 12
    alphabet = set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    for c in codes:
        assert len(c) == 56
        assert set(c) <= alphabet
        assert not set(c) & set("ILOU")
    assert format_code(codes[0]).count("-") == 3
    assert [len(g) for g in format_code(codes[0]).split("-")] == [14] * 4


def test_code_decodes_to_index_and_share():
    kk = os.urandom(32)
    for x, share in shamir_split(kk):
        got_x, got_share = decode_code(encode_code(x, share))
        assert (got_x, got_share) == (x, share)


def test_code_normalization_case_dashes():
    kk = os.urandom(32)
    codes = generate_codes(kk)
    code = codes[5]
    messy = "  " + format_code(code.lower()).replace("-", " ") + "\n"
    assert normalize_code(messy) == code
    assert kit_key_from_codes([messy] + codes[7:10]) == kk


def test_code_fletcher_reject():
    kk = os.urandom(32)
    code = list(generate_codes(kk)[0])
    code[10], code[11] = code[11], code[10]  # adjacent transposition
    with pytest.raises(KitError):
        decode_code("".join(code))
    bad = code[:]
    bad[55] = "Z" if bad[55] != "Z" else "Y"
    with pytest.raises(KitError):
        decode_code("".join(bad))


def test_code_length_and_dup_index_rejected():
    kk = os.urandom(32)
    codes = generate_codes(kk)
    with pytest.raises(KitError):
        decode_code(codes[0][:55])
    with pytest.raises(KitError):
        kit_key_from_codes([codes[0], codes[0], codes[1], codes[2]])


def test_fletcher8_known():
    assert fletcher8(b"") == 0
    # hand-computed: bytes 01 02 -> s1=1,s2=1; s1=3,s2=4
    assert fletcher8(bytes([1, 2])) == 4


# ---- words ----

def test_wordlist_256_unique_and_bip39_prefix():
    assert len(WORDS) == 256 and len(set(WORDS)) == 256
    assert list(WORDS) == sorted(WORDS)
    assert WORDS[0] == "abandon" and WORDS[255] == "cable"


def test_words_roundtrip_and_errors():
    kk = os.urandom(32)
    w = key_to_words(kk)
    assert len(w) == 32 and words_to_key(w) == kk
    assert words_to_key([" ".join(w)]) == kk  # one blob also accepted
    with pytest.raises(ValueError):
        words_to_key(w + ["zoo"])
    with pytest.raises(ValueError):
        words_to_key([x if i != 3 else "notaword" for i, x in enumerate(w)])


# ---- keycheck / restore / legacy ----

def test_keycheck_vector_style():
    import hashlib
    import hmac
    mk = b"\x09" * 32
    want = hmac.new(mk, b"pn/v1|kit|kcheck|a@example.com",
                    hashlib.sha256).digest()[:16]
    assert kit_keycheck(mk, "A@Example.com") == want
    assert len(kit_keycheck(mk, "a@example.com")) == 16


def test_restore_via_words_and_codes(kit_material):
    mk, kk, f = kit_material
    mk2, _ = restore_mk(f, EMAIL, words=key_to_words(kk))
    assert mk2 == mk
    mk3, _ = restore_mk(f, EMAIL, codes=generate_codes(kk)[:4])
    assert mk3 == mk
    with pytest.raises(KitError):
        restore_mk(f, EMAIL)  # neither
    with pytest.raises(KitError):
        restore_mk(f, EMAIL, words=key_to_words(kk),
                   codes=generate_codes(kk)[:4])  # both


def test_generate_kit_shape():
    kit = generate_kit("gen@example.com", os.urandom(32))
    assert len(kit["codes"]) == 12 and len(kit["words"]) == 32
    assert len(kit["keycheckHex"]) == 32
    assert kit["file"][:5] == b"PNRK1"
    mk2, payload = restore_mk(kit["file"], "gen@example.com",
                              codes=kit["codes"])
    assert len(mk2) == 32
    assert payload["masterKeyHex"] == mk2.hex()


def test_write_kit_file_atomic(tmp_path, kit_material):
    mk, kk, f = kit_material
    p = tmp_path / "x.pnkit"
    write_kit_file(p, f)
    assert read_kit_file(p) == f
    assert not (tmp_path / "x.pnkit.tmp").exists()


def test_legacy_migrate(tmp_path):
    mk = os.urandom(32)
    legacy = tmp_path / "pnrecovery.json"
    legacy.write_text(json.dumps(
        {"v": 1, "email": "old@example.com",
         "kdf": {"alg": "argon2id", "m": 65536, "t": 3, "p": 1},
         "masterKeyHex": mk.hex(), "createdAt": "2026-01-01T00:00:00Z"}))
    email, mk2 = parse_legacy_recovery(legacy)
    assert email == "old@example.com" and mk2 == mk
    kit = generate_kit(email, mk2)
    mk3, payload = restore_mk(kit["file"], email, codes=kit["codes"][:4])
    assert mk3 == mk and payload["email"] == email
    legacy.write_text('{"email": "x"}')
    with pytest.raises(KitError):
        parse_legacy_recovery(legacy)


# ---- shared interop vectors (D5) ----

@pytest.fixture(scope="module")
def vectors():
    if not FIXTURE.exists():
        pytest.skip("kit_vectors.json not generated")
    return json.loads(FIXTURE.read_text(encoding="utf-8"))


def test_vectors_document_shape(vectors):
    assert vectors["v"] == 1 and len(vectors["vectors"]) >= 1


@pytest.mark.parametrize("idx", [0, 1, 2])
def test_vectors_full_chain(vectors, idx):
    v = vectors["vectors"][idx]
    kk = bytes.fromhex(v["kitKeyHex"])
    # Argon2 salt + FK
    assert kit_argon_salt(v["email"]) == bytes.fromhex(v["argonSaltHex"])
    fk = kit_fk(kk, v["email"])
    assert fk == bytes.fromhex(v["fkHex"])
    # seal with fixed nonce reproduces sealedHex exactly
    from nacl.bindings import crypto_aead_xchacha20poly1305_ietf_encrypt
    sealed = crypto_aead_xchacha20poly1305_ietf_encrypt(
        message=v["payloadJson"].encode("utf-8"),
        aad=b"PNRK1" + v["aadEmail"].encode("utf-8"),
        nonce=bytes.fromhex(v["nonceHex"]), key=fk)
    assert sealed == bytes.fromhex(v["sealedHex"])
    # each code decodes to its (index, share)
    shares = {int(xy[0], 16): bytes.fromhex(xy[1])
              for xy in v["shareXYHex"]}
    assert len(shares) == 12
    for code in v["codes"]:
        x, share = decode_code(code)
        assert shares[x] == share
    # any-4 recovery
    assert kit_key_from_codes(v["codes"][:4]) == kk
    assert bytes.fromhex(v["recoveredFromCodes4Hex"]) == kk
    # words
    assert key_to_words(kk) == v["words"]
    assert words_to_key(v["words"]) == kk
    # MK + keycheck
    mk = bytes.fromhex(v["mkHex"])
    assert kit_keycheck(mk, v["email"]) == bytes.fromhex(v["keycheckHex"])
