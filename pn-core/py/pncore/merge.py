"""3-way merge per PROTOCOL.md §5. Deterministic, word-level, Unicode-safe.

Tokenization: regex ``\\s+|\\w+|[^\\w\\s]`` (whitespace runs / word runs incl.
Unicode letters+digits / single punctuation char). Concatenation of tokens ==
original string exactly.

Diff: difflib.SequenceMatcher(autojunk=False) on token sequences, opcodes
``(tag, i1, i2, j1, j2)`` in base coords.

Three-way walk (diff3-style):
* intervals of local and remote change that do NOT interact -> both applied;
* a pure insert at position p gets effective width [p, p+1) for interaction
  tests, so insert-at-p vs delete-covering-p is a conflict;
* interacting intervals are chained into one conflict zone; the side texts are
  the full side slices spanning the zone (including that side's own unchanged
  interior tokens, like git diff3);
* if both side slices are string-equal -> no markers (shared edit);
* conflict block occupies its own lines:
      <<<<<<< PersonalNotes local
      ...
      =======
      ...
      >>>>>>> PersonalNotes remote
  with a single preceding ``\\n`` when prior output is non-empty and does not
  end in ``\\n``, and a single trailing ``\\n`` when remaining base text is
  non-empty and does not start with ``\\n``.
* deterministic tie-break: when two disjoint changes start at the same base
  position (only reachable via zero-width edits) local is emitted first.

Meta merge (§5.2–5.4): tags union where a tag survives unless deleted in BOTH
branches; surviving base tags keep base order, new tags appended sorted by
Unicode code point. pinned/folderId/markdown/trashedAt are LWW by updatedAt
(tie -> remote). deleted: true iff true in both; true in exactly one ->
false + ``conflict.deleted = true`` in merged meta. title is re-derived as the
first line of merged text (cache, §2). updatedAt of the result = max of the
two sides (tie -> remote's value; equal strings, so identical).
"""
from __future__ import annotations

import difflib
import re
from typing import Any

TOKEN_RE = re.compile(r"\s+|\w+|[^\w\s]")
LOCAL_MARKER = "<<<<<<< PersonalNotes local"
SEPARATOR = "======="
REMOTE_MARKER = ">>>>>>> PersonalNotes remote"

_LWW_FIELDS = ("pinned", "folderId", "markdown", "trashedAt")


def tokenize(s: str) -> list[str]:
    return TOKEN_RE.findall(s)


def _diff_ops(base: list[str], other: list[str]) -> list[tuple[str, int, int, int, int]]:
    sm = difflib.SequenceMatcher(None, base, other, autojunk=False)
    return [op for op in sm.get_opcodes() if op[0] != "equal"]


def _eff_width(op) -> tuple[int, int]:
    return op[1], max(op[2], op[1] + 1)


def _interacts(a, b) -> bool:
    a1, a2 = _eff_width(a)
    b1, b2 = _eff_width(b)
    return a1 < b2 and b1 < a2


def merge_text(base: str, local: str, remote: str) -> tuple[str, int]:
    """Return (merged_text, conflict_count)."""
    bt, lt, rt = tokenize(base), tokenize(local), tokenize(remote)
    lc, rc = _diff_ops(bt, lt), _diff_ops(bt, rt)
    out: list[str] = []
    conflicts = 0
    i = li = ri = 0
    nb = len(bt)
    while i < nb or li < len(lc) or ri < len(rc):
        ln = lc[li] if li < len(lc) else None
        rn = rc[ri] if ri < len(rc) else None
        if ln is None and rn is None:
            if i < nb:
                out.append("".join(bt[i:]))
            break
        if ln is not None and rn is not None and _interacts(ln, rn):
            zl, zr = [ln], [rn]
            z0 = min(ln[1], rn[1])
            z1 = max(ln[2], rn[2])
            grew = True
            while grew:
                grew = False
                while li + 1 < len(lc) and lc[li + 1][1] < z1:
                    li += 1
                    zl.append(lc[li])
                    z1 = max(z1, lc[li][2])
                    grew = True
                while ri + 1 < len(rc) and rc[ri + 1][1] < z1:
                    ri += 1
                    zr.append(rc[ri])
                    z1 = max(z1, rc[ri][2])
                    grew = True
            out.append("".join(bt[i:z0]))
            ltxt = "".join(lt[zl[0][3]:zl[-1][4]])
            rtxt = "".join(rt[zr[0][3]:zr[-1][4]])
            if ltxt == rtxt:
                out.append(ltxt)
            else:
                conflicts += 1
                so_far = "".join(out)
                pre = "\n" if so_far and not so_far.endswith("\n") else ""
                rest = "".join(bt[z1:])
                post = "\n" if rest and not rest.startswith("\n") else ""
                out.append(pre + LOCAL_MARKER + "\n" + ltxt + "\n"
                           + SEPARATOR + "\n" + rtxt + "\n" + REMOTE_MARKER + post)
            i = z1
            li += 1
            ri += 1
            continue
        take_local = rn is None or (ln is not None and ln[1] <= rn[1])
        ch, src = (ln, lt) if take_local else (rn, rt)
        out.append("".join(bt[i:ch[1]]))
        out.append("".join(src[ch[3]:ch[4]]))
        i = ch[2]
        if take_local:
            li += 1
        else:
            ri += 1
    return "".join(out), conflicts


def merge_tags(base: list[str], local: list[str], remote: list[str]) -> list[str]:
    lset, rset, bset = set(local), set(remote), set(base)
    out: list[str] = []
    seen: set[str] = set()
    for t in base:  # base order, tag survives unless deleted in BOTH branches
        if t not in seen and (t in lset or t in rset):
            out.append(t)
            seen.add(t)
    new = sorted({t for t in (lset | rset) if t not in bset})
    out.extend(t for t in new if t not in seen)
    return out


def _lww(local: dict, remote: dict, field: str, default: Any,
         local_updated: str, remote_updated: str) -> Any:
    """§5.3 LWW by the SIDE updatedAt stamps (not meta dicts, which never
    carry one). Tie -> remote."""
    src = local if local_updated > remote_updated else remote  # equality -> remote
    return src.get(field, default)


def merge(base: dict[str, Any], local: dict[str, Any],
          remote: dict[str, Any]) -> dict[str, Any]:
    """merge(base, local, remote) -> {text, meta, updatedAt, flags}.

    Each input is ``{"text": str, "meta": {...}, "updatedAt": iso-str}``.
    """
    bmeta = base.get("meta") or {}
    lmeta = local.get("meta") or {}
    rmeta = remote.get("meta") or {}

    text, nconf = merge_text(base.get("text", ""), local.get("text", ""),
                             remote.get("text", ""))
    flags: dict[str, Any] = {}
    if nconf:
        flags["textConflict"] = True

    lu = local.get("updatedAt") or ""
    ru = remote.get("updatedAt") or ""

    meta: dict[str, Any] = {}
    meta["title"] = text.split("\n", 1)[0]
    meta["tags"] = merge_tags(bmeta.get("tags") or [], lmeta.get("tags") or [],
                              rmeta.get("tags") or [])
    for f in _LWW_FIELDS:
        meta[f] = _lww(lmeta, rmeta, f,
                       {"pinned": False, "folderId": None, "markdown": True,
                        "trashedAt": None}[f], lu, ru)

    ld, rd = bool(lmeta.get("deleted")), bool(rmeta.get("deleted"))
    if ld and rd:
        meta["deleted"] = True
        flags["deletedConflict"] = "both"
    elif ld or rd:
        meta["deleted"] = False
        meta["conflict"] = {"deleted": True}
        flags["deletedConflict"] = True
    else:
        meta["deleted"] = False

    updated_at = lu if lu > ru else ru  # tie -> identical strings anyway

    return {"text": text, "meta": meta, "updatedAt": updated_at, "flags": flags}
