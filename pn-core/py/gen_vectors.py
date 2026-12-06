#!/usr/bin/env python3
"""Generate canonical test vectors into pn-core/vectors (repo-level shared dir).

Outputs:
  merge-NN-*.json  — §5 vector format: {name, base, local, remote, expected}
                     expected = {text, meta, flags}; generated FROM pncore and
                     manually reviewed — they are the cross-language contract.
  mk.json          — ≥3 MK vectors {email, password, masterKeyHex} + kdf params.

Run from pn-core/py:  uv run python gen_vectors.py
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pncore.crypto import mk_from_password, seal_note  # noqa: E402
from pncore.merge import merge  # noqa: E402
from pncore.disk import (LocalItem, build_container, parse_container)  # noqa: E402
from pncore.disk import merge_open_meta  # noqa: E402

VECTORS_DIR = Path(__file__).resolve().parents[1] / "vectors"
VECTORS_DIR.mkdir(parents=True, exist_ok=True)


def m(**kw):
    base = {"title": "", "tags": [], "pinned": False, "folderId": None,
            "markdown": True, "deleted": False, "trashedAt": None}
    base.update(kw)
    return base


CASES: list[dict] = [
    # 1. clean parallel insertions (disjoint regions)
    dict(name="clean-parallel-inserts",
         base={"text": "the quick fox jumps", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "the quick brown fox jumps", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "the quick fox jumps high", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 2. disjoint edits at both ends
    dict(name="disjoint-ends",
         base={"text": "alpha beta gamma delta", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "ALPHA beta gamma delta", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "alpha beta gamma DELTA", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 3. overlapping edits -> markers (remote-first per §5, local kept in block)
    dict(name="overlap-markers",
         base={"text": "one two three four", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "one TWO three four", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "one 2 3 four", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 4. same edit both sides -> no markers
    dict(name="same-edit-both",
         base={"text": "fix me later", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "fix me now", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "fix me now", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 5. local unchanged -> remote wins, no markers
    dict(name="local-unchanged",
         base={"text": "hello world", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "hello world", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         remote={"text": "hello big world", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 6. remote unchanged -> local wins
    dict(name="remote-unchanged",
         base={"text": "hello world", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "hello small world", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "hello world", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"}),
    # 7. tags: union, add in one branch only, sorted base-then-alpha
    dict(name="tags-union",
         base={"text": "t", "meta": m(tags=["work", "alpha"]), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(tags=["work", "alpha", "zeta"]), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "t", "meta": m(tags=["work", "alpha", "beta"]), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 8. tags: removed in one branch only -> survives; removed in both -> gone
    dict(name="tags-removal",
         base={"text": "t", "meta": m(tags=["x", "y", "z"]), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(tags=["x", "z"]), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "t", "meta": m(tags=["z"]), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 9. pinned LWW (local newer -> local wins), folderId LWW (local newer)
    dict(name="meta-lww",
         base={"text": "t", "meta": m(pinned=False, folderId=None), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(pinned=True, folderId="01LOCALFOLDER000000000000"), "updatedAt": "2026-01-05T00:00:00.000Z"},
         remote={"text": "t", "meta": m(pinned=False, folderId="01REMOTEFOLDER0000000000"), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 10. unicode: russian + emoji parallel edits
    dict(name="unicode-ru-emoji",
         base={"text": "Привет мир 🌍 как дела", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "Привет, мир 🌍 как дела?", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "Привет мир 🌍🚀 как дела", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 11. empty base -> both append different text
    dict(name="empty-base-both-insert",
         base={"text": "", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "local text", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "remote text", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 12. deleted in one side only -> false + conflict flag
    dict(name="deleted-one-side",
         base={"text": "keep me", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "keep me", "meta": m(deleted=True), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "keep me edited", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 13. deleted in both -> true
    dict(name="deleted-both",
         base={"text": "gone", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "gone", "meta": m(deleted=True), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "gone", "meta": m(deleted=True), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 14. insert vs delete of same word -> conflict markers
    dict(name="insert-vs-delete",
         base={"text": "remove this word please", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "remove this INSERTED word please", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "remove please", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 15. multiline conflict: marker lines land on their own lines
    dict(name="multiline-conflict",
         base={"text": "line one\nline two\nline three\n", "meta": m(), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "line one LOCAL\nline two\nline three\n", "meta": m(), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "line one REMOTE\nline two edited\nline three\n", "meta": m(), "updatedAt": "2026-01-03T00:00:00.000Z"}),
    # 16. §5.3 LWW all three fields, REMOTE newer -> remote values win
    dict(name="lww-remote-newer",
         base={"text": "t", "meta": m(pinned=False, folderId=None, markdown=True), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(pinned=False, folderId="01LOCALFOLDER000000000000", markdown=True), "updatedAt": "2026-01-02T00:00:00.000Z"},
         remote={"text": "t", "meta": m(pinned=True, folderId="01REMOTEFOLDER0000000000", markdown=False), "updatedAt": "2026-01-04T00:00:00.000Z"}),
    # 17. §5.3 LWW all three fields, updatedAt tie -> remote wins (contract)
    dict(name="lww-tie-remote",
         base={"text": "t", "meta": m(pinned=False, folderId=None, markdown=True), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(pinned=False, folderId="01LOCALFOLDER000000000000", markdown=True), "updatedAt": "2026-01-04T00:00:00.000Z"},
         remote={"text": "t", "meta": m(pinned=True, folderId="01REMOTEFOLDER0000000000", markdown=False), "updatedAt": "2026-01-04T00:00:00.000Z"}),
    # 18. §5.3 LWW all three fields, LOCAL newer -> local values win (incl. markdown)
    dict(name="lww-local-newer",
         base={"text": "t", "meta": m(pinned=False, folderId=None, markdown=True), "updatedAt": "2026-01-01T00:00:00.000Z"},
         local={"text": "t", "meta": m(pinned=True, folderId="01LOCALFOLDER000000000000", markdown=False), "updatedAt": "2026-01-06T00:00:00.000Z"},
         remote={"text": "t", "meta": m(pinned=False, folderId="01REMOTEFOLDER0000000000", markdown=True), "updatedAt": "2026-01-04T00:00:00.000Z"}),
]

# openMeta (§6 / B3.1 merge_open_meta, incl. Rev 1.1 R1.1-2 full_remote).
# Values include nested objects/arrays so ports MUST compare structurally.
OM_CASES: list[dict] = [
    # object value present on all sides, structurally equal -> keep local value
    dict(name="object-value-equal",
         base={"cfg": {"mode": "grid", "cols": 2, "hist": [1, 2]}},
         local={"cfg": {"mode": "grid", "cols": 2, "hist": [1, 2]}, "k": 1},
         server={"cfg": {"mode": "grid", "cols": 2, "hist": [1, 2]}},
         localTs="2026-01-02", serverTs="2026-01-05", fullRemote=False,
         expected=None),
    # one-sided LOCAL change of a nested object value, server value equals
    # base, local newer -> conflict branch LWW resolves to the local edit
    dict(name="object-value-local-one-sided-partial",
         base={"cfg": {"mode": "grid", "theme": {"fg": "black"}}},
         local={"cfg": {"mode": "list", "theme": {"fg": "black", "bg": "white"}}},
         server={"cfg": {"mode": "grid", "theme": {"fg": "black"}}},
         localTs="2026-01-05", serverTs="2026-01-02", fullRemote=False,
         expected=None),
    # local DELETES an object key; server value structurally equals base
    # (different instance) -> the local deletion survives
    dict(name="object-local-delete-server-unchanged",
         base={"cfg": {"mode": "grid"}, "k": 1},
         local={"k": 1},
         server={"cfg": {"mode": "grid"}, "k": 1},
         localTs="2026-01-02", serverTs="2026-01-05", fullRemote=False,
         expected=None),
    # full_remote: SERVER deletes an object key; local value structurally
    # equals base (different instance) -> server deletion survives
    dict(name="object-fullremote-server-delete-untouched",
         base={"cfg": {"mode": "grid", "hist": [1]}, "k": 1},
         local={"cfg": {"mode": "grid", "hist": [1]}, "k": 1},
         server={"k": 1},
         localTs="2026-01-02", serverTs="2026-01-05", fullRemote=True,
         expected=None),
    # differing object values on both sides -> LWW by ts, tie -> server
    dict(name="object-value-tie-server",
         base={"cfg": {"a": 1}},
         local={"cfg": {"a": 2}},
         server={"cfg": {"a": 3}},
         localTs="2026-01-04", serverTs="2026-01-04", fullRemote=False,
         expected=None),
]

MK_VECTORS = [
    {"email": "alice@example.com", "password": "correcТ-конь♥123"},
    {"email": "Bob@Example.COM", "password": ""},
    {"email": "user+tag@поддомен.рф", "password": "🔑пароль-🚀"},
]

# container-01: py-built E2EE container → dart parseContainer must decode it
# byte-identically. Deterministic except the random nonce inside
# each seal and the container itself → we ship the sealed ciphertext
# (base64) plus everything dart needs to reconstruct & verify the plaintext
# doc (header/items/tombstones) after parse.
def _container_vector(mk: bytes) -> dict:
    note_id = "01CONTAINER0NOTE0000000000"
    folder_id = "01CONTAINER0FOLDER000000000"
    env = seal_note(note_id, mk, "заметка 🌍\nline two",
                    {"title": "Заметка", "tags": ["работа", "zeta"],
                     "pinned": True, "folderId": folder_id,
                     "markdown": True, "deleted": False, "trashedAt": None})
    items = {
        note_id: LocalItem(id=note_id, kind="note", body=env,
                           open_meta={"tab": 1, "sel": {"a": 2, "b": [3, 4]}},
                           version=7, synced_version=7,
                           updated_at="2026-01-05T10:00:00.000Z"),
        folder_id: LocalItem(id=folder_id, kind="folder",
                             body=seal_note(folder_id, mk, "",
                                            {"name": "Папка /", "index": 2}),
                             open_meta={}, version=1, synced_version=1,
                             updated_at="2026-01-04T09:00:00.000Z"),
    }
    tombstones = {
        "01DEAD0000000000000000BEEF": {
            "id": "01DEAD0000000000000000BEEF", "deletedAt": "2026-01-01T00:00:00Z",
            "ttlExpiry": "2026-03-31T00:00:00Z", "kind": "note"},
    }
    blob = build_container(items, tombstones, mk, "gen-vectors", None, 42)
    doc = parse_container(blob, mk)
    return {"name": "container-py-built",
            "containerB64": __import__("base64").b64encode(blob).decode(),
            "expected": doc}


def main() -> None:
    for old in list(VECTORS_DIR.glob("merge-*.json")) + list(VECTORS_DIR.glob("openmeta-*.json")):
        old.unlink()
    for i, case in enumerate(CASES, 1):
        exp = merge(case["base"], case["local"], case["remote"])
        vec = {"name": case["name"],
               "base": case["base"], "local": case["local"],
               "remote": case["remote"],
               "expected": {"text": exp["text"], "meta": exp["meta"],
                            "updatedAt": exp["updatedAt"], "flags": exp["flags"]}}
        path = VECTORS_DIR / f"merge-{i:02d}-{case['name']}.json"
        path.write_text(json.dumps(vec, ensure_ascii=False, indent=1) + "\n",
                        encoding="utf-8")
        print("wrote", path.name)

    for i, case in enumerate(OM_CASES, 1):
        exp = merge_open_meta(case["base"], case["local"], case["server"],
                              case["localTs"], case["serverTs"],
                              full_remote=case["fullRemote"])
        vec = {"name": case["name"],
               "base": case["base"], "local": case["local"],
               "server": case["server"],
               "localTs": case["localTs"], "serverTs": case["serverTs"],
               "fullRemote": case["fullRemote"],
               "expected": exp}
        path = VECTORS_DIR / f"openmeta-{i:02d}-{case['name']}.json"
        path.write_text(json.dumps(vec, ensure_ascii=False, indent=1) + "\n",
                        encoding="utf-8")
        print("wrote", path.name)

    mk = {"kdf": {"alg": "argon2id", "m": 65536, "t": 3, "p": 1,
                  "saltScheme": 'SHA256("pn/v1|"+lowercase(email))',
                  "hkdf": {"alg": "HKDF-SHA256", "salt": "pn/mk", "info": "",
                           "len": 32}},
          "vectors": []}
    for v in MK_VECTORS:
        key = mk_from_password(v["email"], v["password"])
        mk["vectors"].append({**v, "masterKeyHex": key.hex()})
    path = VECTORS_DIR / "mk.json"
    path.write_text(json.dumps(mk, ensure_ascii=False, indent=1) + "\n",
                    encoding="utf-8")
    print("wrote", path.name)

    vec = _container_vector(mk_from_password(MK_VECTORS[0]["email"],
                                             MK_VECTORS[0]["password"]))
    path = VECTORS_DIR / "container-01-py-built.json"
    path.write_text(json.dumps(vec, ensure_ascii=False, indent=1) + "\n",
                    encoding="utf-8")
    print("wrote", path.name)


if __name__ == "__main__":
    main()
