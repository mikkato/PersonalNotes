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
from pncore.crypto import mk_from_password  # noqa: E402
from pncore.merge import merge  # noqa: E402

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
    # 9. pinned LWW (local newer), folderId LWW remote newer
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
]

MK_VECTORS = [
    {"email": "alice@example.com", "password": "correcТ-конь♥123"},
    {"email": "Bob@Example.COM", "password": ""},
    {"email": "user+tag@поддомен.рф", "password": "🔑пароль-🚀"},
]


def main() -> None:
    for old in VECTORS_DIR.glob("merge-*.json"):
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


if __name__ == "__main__":
    main()
