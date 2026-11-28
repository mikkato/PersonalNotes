"""Generate cross-implementation fixtures for pncore-dart (design FLUTTER_M2_DESIGN T2/T3).

Run manually:  cd pn-core/py && uv run python gen_dart_fixtures.py
Output (committed):
  ../dart/test/fixtures/seal_py.json      py-sealed envelopes -> dart unseal
  ../dart/test/fixtures/xchacha_kat.json  libsodium XChaCha20-Poly1305 KATs
  ../dart/test/fixtures/opcodes_golden.json difflib get_opcodes golden pairs
"""
from __future__ import annotations

import json
import os
from pathlib import Path

from nacl.bindings import crypto_aead_xchacha20poly1305_ietf_encrypt

from pncore.crypto import mk_from_password, seal_note, unseal_tagfolder
from pncore.merge import tokenize

HERE = Path(__file__).resolve().parent
FIX = HERE.parent / "dart" / "test" / "fixtures"
FIX.mkdir(parents=True, exist_ok=True)


def _hex(b: bytes) -> str:
    return b.hex()


def gen_xchacha_kat() -> list[dict]:
    """libsodium KATs: fixed key/nonce/aad/pt -> ct||tag hex (via PyNaCl = libsodium)."""
    key = bytes(range(32))
    nonce = bytes([0xAA] * 24)
    cases = [
        ("empty", b"", b""),
        ("empty-pt-aad", b"", b"item-dek"),
        ("one-byte", b"\x00", b""),
        ("text", b"the quick brown fox", b"01SYNCITEM0000000000000Abody"),
        ("unicode-json", '{"text":"привет 🦊 world"}'.encode("utf-8"), b"iidmeta"),
        ("pad-boundary-15", b"A" * 15, b"aad"),
        ("pad-boundary-16", b"B" * 16, b"aad"),
        ("pad-boundary-17", b"C" * 17, b""),
        ("long-4097", os.urandom(4097), b"long-aad"),
    ]
    out = []
    for name, pt, aad in cases:
        ct = crypto_aead_xchacha20poly1305_ietf_encrypt(
            message=pt, aad=aad, nonce=nonce, key=key)
        out.append({"name": name, "key": _hex(key), "nonce": _hex(nonce),
                    "aad": aad.decode(), "ptHex": _hex(pt), "ctHex": _hex(ct)})
    return out


SEAL_CASES = [
    # (id, email, password, text, meta)
    ("01JHNOTE00000000000000AA", "a@example.com", "pw-one",
     "hello world", {
         "title": "hello world", "tags": [], "pinned": False, "folderId": None,
         "markdown": True, "deleted": False, "trashedAt": None}),
    ("01JHNOTE00000000000000BB", "b@example.com", "пароль♥",
     "привет 🦊 мир\nвторая строка", {
         "title": "привет 🦊 мир", "tags": ["работа", "важно"], "pinned": True,
         "folderId": "01JHFOLDER000000000000X", "markdown": True,
         "deleted": False, "trashedAt": None}),
    ("01JHNOTE00000000000000CC", "c@example.com", "",
     "", {
         "title": "", "tags": [], "pinned": False, "folderId": None,
         "markdown": False, "deleted": True,
         "trashedAt": "2026-02-03T04:05:06.007Z"}),
    ("01JHNOTE00000000000000DD", "d@example.com", "x" * 200,
     "quote\"back\\slash\x01tab\t", {
         "title": "quote", "tags": ["t"], "pinned": False, "folderId": None,
         "markdown": True, "deleted": False, "trashedAt": None}),
]

TAGFOLDER_CASES = [
    ("01JHTAG0000000000000000EE", "e@example.com", "pw-tag",
     {"name": "важно 🦊", "index": 3}),
    ("01JHFOLD00000000000000FF", "f@example.com", "pw-fold",
     {"name": "work", "index": 0}),
]


def gen_seal_py() -> dict:
    vecs = []
    for item_id, email, pw, text, meta in SEAL_CASES:
        mk = mk_from_password(email, pw)
        env = seal_note(item_id, mk, text, meta)
        # sanity: py roundtrip byte-exact
        from pncore.crypto import unseal_note
        t2, m2 = unseal_note(item_id, mk, env)
        assert t2 == text and m2 == meta
        vecs.append({"id": item_id, "email": email, "password": pw,
                     "mkHex": _hex(mk), "envelope": env,
                     "text": text, "meta": meta})
    tf = []
    for item_id, email, pw, body in TAGFOLDER_CASES:
        mk = mk_from_password(email, pw)
        meta = {"title": body["name"], "tags": [], "pinned": False,
                "folderId": None, "markdown": False, "deleted": False,
                "trashedAt": None}
        env = seal_note(item_id, mk, "", meta)
        # re-seal with tagfolder body via private helper path:
        # seal_note seals body {"text": ...}; tagfolder body differs, so seal
        # manually the same envelope but with body = {"name","index"}.
        import base64
        from pncore.crypto import (_x_encrypt, _rand, KEY_LEN, NONCE_LEN,
                                   VERSION_BYTE, WRAPPED_DEK_LEN)
        dek = _rand(KEY_LEN)
        w_nonce = _rand(NONCE_LEN)
        aad_base = item_id.encode("ascii")
        dek_ct = _x_encrypt(mk, w_nonce, dek, aad_base + b"dek")
        meta_bytes = json.dumps(meta, ensure_ascii=False,
                                separators=(",", ":"), sort_keys=True).encode()
        body_bytes = json.dumps(body, ensure_ascii=False,
                                separators=(",", ":")).encode()
        m_nonce = _rand(NONCE_LEN)
        sealed_meta = m_nonce + _x_encrypt(dek, m_nonce, meta_bytes, aad_base + b"meta")
        b_nonce = _rand(NONCE_LEN)
        sealed_body = b_nonce + _x_encrypt(dek, b_nonce, body_bytes, aad_base + b"body")
        wrapped = len(sealed_meta).to_bytes(24, "big") + w_nonce + dek_ct
        assert len(wrapped) == WRAPPED_DEK_LEN
        env = base64.b64encode(bytes([VERSION_BYTE]) + wrapped + sealed_meta + sealed_body).decode()
        assert unseal_tagfolder(item_id, mk, env) == body
        tf.append({"id": item_id, "email": email, "password": pw,
                   "mkHex": _hex(mk), "envelope": env, "body": body})
    return {"vectors": vecs, "tagfolders": tf}


OPCODE_PAIRS = [
    ("", ""),
    ("a", "a"),
    ("a b", "a b"),
    ("a b c", "a c"),
    ("a b c", "x b y"),
    ("the quick fox jumps", "the quick brown fox jumps"),
    ("the quick fox jumps", "the quick fox jumps high"),
    ("one two three four five", "five four three two one"),
    ("a a a a b", "a b b b b"),
    ("", "new stuff here"),
    ("old stuff here", ""),
    ("привет мир солнце", "привет 🦊 солнце мир"),
    ("😀 😁 😂", "😀 😂 😁"),
    ("x 1 2 3 y", "x 3 2 1 y"),
    ("a b", "a b c d e"),
    ("a b c d e", "a b"),
    ("foo bar baz foo bar", "foo baz foo bar bar"),
    ("  spaced   out  ", "spaced out"),
    ("a-b.c,d", "a b c d"),
    ("keep change-me end", "keep changed end"),
]


def gen_opcodes() -> list[dict]:
    import difflib
    out = []
    for a_s, b_s in OPCODE_PAIRS:
        a, b = tokenize(a_s), tokenize(b_s)
        ops = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
        out.append({"a": a, "b": b,
                    "opcodes": [[t, i1, i2, j1, j2] for t, i1, i2, j1, j2 in ops]})
    return out


def main() -> None:
    (FIX / "seal_py.json").write_text(
        json.dumps(gen_seal_py(), ensure_ascii=False, indent=1), encoding="utf-8")
    (FIX / "xchacha_kat.json").write_text(
        json.dumps(gen_xchacha_kat(), indent=1), encoding="utf-8")
    (FIX / "opcodes_golden.json").write_text(
        json.dumps(gen_opcodes(), indent=1), encoding="utf-8")
    print("wrote", *[str(p) for p in sorted(FIX.glob("*.json"))])


if __name__ == "__main__":
    main()
