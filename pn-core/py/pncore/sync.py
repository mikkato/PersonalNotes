"""Client-side sync per PROTOCOL.md §6 (over httpx, M0 API shapes confirmed).

In-memory store mirroring the required SQLite schema
(items / ghosts / cursor); dirty-local rows are never overwritten by pull
without a push answer; dirty + remote change -> merge path.
"""
from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from typing import Any

import httpx

from .crypto import mk_from_password, seal_note, unseal_note
from .merge import merge


def ulid(ts_ms: int | None = None) -> str:
    """Crockford base32 ULID, 26 chars uppercase (§8); monotonic within call."""
    AL = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    t = int(time.time() * 1000) if ts_ms is None else ts_ms
    rand = int.from_bytes(__import__("os").urandom(10), "big")
    val = (t << 80) | rand
    return "".join(AL[(val >> (125 - 5 * k)) & 31] for k in range(26))


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + \
        ".%03dZ" % (int(time.time() * 1000) % 1000)


@dataclass
class LocalItem:
    id: str
    kind: str
    body: str               # envelope b64
    open_meta: dict
    version: int            # local shadow version
    synced_version: int     # version on server last acknowledged
    updated_at: str
    dirty: bool = False


@dataclass
class SyncClient:
    base_url: str
    email: str
    password: str | None = None
    access_token: str | None = None
    refresh_token: str | None = None
    pat: str | None = None           # PAT mode (PAT_MCP_DESIGN §4.1): no sessions, no login
    device_name: str = "pncore-py"
    items: dict[str, LocalItem] = field(default_factory=dict)
    ghosts: dict[str, tuple[str, dict, int]] = field(default_factory=dict)
    _ghost_updated: dict[str, str] = field(default_factory=dict, repr=False)
    cursor: int = 0
    transport: Any = None      # optional httpx transport (tests / custom)
    _mk: bytes | None = None

    def __post_init__(self) -> None:
        if self.password is not None:
            self._mk = mk_from_password(self.email, self.password)
        self._http = httpx.Client(base_url=self.base_url, timeout=30.0,
                                  transport=self.transport)

    # ---- auth / transport ----
    @property
    def mk(self) -> bytes:
        if self._mk is None:
            raise RuntimeError("no password: master key unavailable")
        return self._mk

    def _headers(self) -> dict[str, str]:
        h = {}
        tok = self.access_token or self.pat
        if tok:
            h["Authorization"] = f"Bearer {tok}"
        return h

    def login(self) -> None:
        if self.pat:                 # PAT: no sessions, no login needed
            return
        if not self.password:
            raise RuntimeError("login requires password or pat")
        r = self._http.post("/api/auth/login", json={
            "email": self.email, "password": self.password,
            "device_name": self.device_name})
        r.raise_for_status()
        d = r.json()
        self.access_token = d["access"]
        self.refresh_token = d.get("refresh", self.refresh_token)

    def refresh(self) -> None:
        r = self._http.post("/api/auth/refresh",
                            json={"refresh": self.refresh_token})
        r.raise_for_status()
        d = r.json()
        self.access_token = d["access"]
        if d.get("refresh"):
            self.refresh_token = d["refresh"]

    # ---- local model ----
    def new_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        now = now_iso()
        body = seal_note(item_id, self.mk, text, meta)
        it = LocalItem(item_id, "note", body, open_meta or {}, 0, 0, now,
                       dirty=True)
        self.items[item_id] = it
        self._dec_cache[item_id] = (text, dict(meta), now)
        return it

    _dec_cache: dict[str, tuple[str, dict, str]] = field(
        default_factory=dict, repr=False)

    def set_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        it = self.items[item_id]
        body = seal_note(item_id, self.mk, text, meta)
        it.body = body
        if open_meta is not None:
            it.open_meta = open_meta
        it.updated_at = now_iso()
        it.dirty = True
        self._dec_cache[item_id] = (text, dict(meta), it.updated_at)
        return it

    def get_note(self, item_id: str) -> tuple[str, dict]:
        if item_id in self._dec_cache:
            t, m, _ = self._dec_cache[item_id]
            return t, m
        it = self.items[item_id]
        t, m = unseal_note(item_id, self.mk, it.body)
        self._dec_cache[item_id] = (t, m, it.updated_at)
        return t, m

    # ---- push (§6) ----
    def push(self) -> dict[str, Any]:
        """Push every dirty item; 409 -> 3-way merge with server item, re-PUT."""
        report = {"pushed": [], "merged": [], "conflicted": []}
        for item_id in sorted(self.items):
            it = self.items[item_id]
            if not it.dirty:
                continue
            payload = {"kind": it.kind, "openMeta": it.open_meta,
                       "body": it.body}
            if it.synced_version == 0 and it.version == 0:
                r = self._http.post("/api/items",
                                    json={**payload, "id": item_id},
                                    headers=self._headers())
                if r.status_code == 409 and r.json().get("error") == "exists":
                    r = self._http.put(f"/api/items/{item_id}", json=payload,
                                       headers={**self._headers(),
                                                "If-Match": "0"})
            else:
                r = self._http.put(f"/api/items/{item_id}", json=payload,
                                   headers={**self._headers(),
                                            "If-Match": str(it.synced_version)})
            if r.status_code == 200 or r.status_code == 201:
                self._ack(item_id, r.json())
                report["pushed"].append(item_id)
                continue
            if r.status_code == 409:
                server = r.json()["server"]
                merged = self._merge_with_server(item_id, server)
                if merged["flags"].get("textConflict"):
                    report["conflicted"].append(item_id)
                else:
                    report["merged"].append(item_id)
                payload = {"kind": it.kind, "openMeta": it.open_meta,
                           "body": it.body}
                r2 = self._http.put(f"/api/items/{item_id}", json=payload,
                                    headers={**self._headers(),
                                             "If-Match": str(it.synced_version)})
                r2.raise_for_status()
                self._ack(item_id, r2.json())
                continue
            r.raise_for_status()
        return report

    def _merge_with_server(self, item_id: str, server: dict) -> dict:
        it = self.items[item_id]
        g_env, g_om, g_ver = self.ghosts.get(
            item_id, (it.body, it.open_meta, it.synced_version))
        g_u = self._ghost_updated.get(item_id, it.updated_at)
        b_text, b_meta = unseal_note(item_id, self.mk, g_env)
        l_text, l_meta = self.get_note(item_id)
        l_u = self._dec_cache[item_id][2] if item_id in self._dec_cache else ""
        r_text, r_meta = unseal_note(item_id, self.mk, server["body"])
        m = merge({"text": b_text, "meta": b_meta, "updatedAt": g_u},
                  {"text": l_text, "meta": l_meta, "updatedAt": l_u or it.updated_at},
                  {"text": r_text, "meta": r_meta,
                   "updatedAt": server.get("updatedAt", "")})
        om = dict(server.get("openMeta") or {})
        self.set_note(item_id, m["text"], m["meta"], open_meta=om)
        it.synced_version = server["version"]  # re-PUT If-Match on server version
        return m

    def _ack(self, item_id: str, server: dict) -> None:
        it = self.items[item_id]
        it.version = server["version"]
        it.synced_version = server["version"]
        it.dirty = False
        it.open_meta = server.get("openMeta", it.open_meta)
        env, om, ver = it.body, it.open_meta, it.version
        self.ghosts[item_id] = (env, om, ver)
        self._ghost_updated[item_id] = server.get("updatedAt", "")

    # ---- pull (§6) ----
    def pull(self) -> dict[str, Any]:
        report = {"applied": [], "merged": [], "conflicted": []}
        while True:
            r = self._http.get("/api/sync/changes",
                               params={"cursor": self.cursor, "limit": 200},
                               headers=self._headers())
            r.raise_for_status()
            d = r.json()
            for ch in d["changes"]:
                self.cursor = ch["seq"]
                s = ch["item"]
                item_id = s["id"]
                it = self.items.get(item_id)
                if it is not None and it.dirty:
                    merged = self._merge_with_server(item_id, s)
                    it2 = self.items[item_id]
                    it2.synced_version = it2.synced_version  # stays dirty
                    (report["conflicted"] if merged["flags"].get("textConflict")
                     else report["merged"]).append(item_id)
                    continue
                if it is None:
                    it = LocalItem(item_id, s.get("kind", "note"), s["body"],
                                   s.get("openMeta") or {}, s["version"],
                                   s["version"], s.get("updatedAt", ""))
                    self.items[item_id] = it
                else:
                    it.body, it.open_meta = s["body"], s.get("openMeta") or {}
                    it.version = it.synced_version = s["version"]
                    it.updated_at = s.get("updatedAt", it.updated_at)
                self.ghosts[item_id] = (it.body, it.open_meta, it.version)
                self._ghost_updated[item_id] = s.get("updatedAt", "")
                self._dec_cache.pop(item_id, None)
                report["applied"].append(item_id)
            if d["nextCursor"] == self.cursor or not d["changes"]:
                self.cursor = d["nextCursor"]
                break
            self.cursor = d["nextCursor"]
        return report

    def sync(self) -> dict[str, Any]:
        p = self.push()
        q = self.pull()
        p2 = self.push() if any(self.items[i].dirty for i in self.items) else \
            {"pushed": [], "merged": [], "conflicted": []}
        return {"push": p, "push2": p2, "pull": q, "cursor": self.cursor}

    # ---- export ----
    def export_json(self) -> str:
        out = []
        for item_id in sorted(self.items):
            it = self.items[item_id]
            try:
                text, meta = self.get_note(item_id)
            except Exception:  # noqa: BLE001
                text, meta = None, None
            out.append({"id": item_id, "kind": it.kind, "text": text,
                        "meta": meta, "openMeta": it.open_meta,
                        "version": it.version, "dirty": it.dirty,
                        "updatedAt": it.updated_at})
        return json.dumps(out, ensure_ascii=False, indent=1)
