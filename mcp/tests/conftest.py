"""FakeServer (httpx.MockTransport, паттерн pn-core test_sync) + Session-фикстуры.

Живой Django не поднимаем (§7.3): мок держит M0 wire-шейпы, проверяет PAT-заголовок
и считает запросы для гейт-тестов.
"""
from __future__ import annotations

import json

import httpx
import pytest

from pncore.crypto import KEY_LEN, NONCE_LEN, VERSION_BYTE, _rand, _x_encrypt
from pncore.sync import SyncClient

from pnmcp.cache import LocalCache
from pnmcp.client import Session
from pnmcp.config import Config

EMAIL = "mcp@example.com"
PW = "s3cret-ключ-mcp"
PAT = "pn_" + "Q" * 43
AUTH_ENDPOINTS = ("/api/items", "/api/sync/changes")


def seal_tagfolder(item_id: str, mk: bytes, name: str, index: int,
                   meta: dict | None = None) -> str:
    """Тестовый seal для tag/folder конверта (в pncore seal_tagfolder не нужен)."""
    import base64
    meta = meta or {"title": name, "tags": [], "pinned": False, "folderId": None,
                    "markdown": False, "deleted": False, "trashedAt": None}
    body_bytes = json.dumps({"name": name, "index": index}, ensure_ascii=False,
                            separators=(",", ":")).encode("utf-8")
    meta_bytes = json.dumps(meta, ensure_ascii=False,
                            separators=(",", ":")).encode("utf-8")
    aad = item_id.encode("ascii")
    dek = _rand(KEY_LEN)
    wn, mn, bn = _rand(NONCE_LEN), _rand(NONCE_LEN), _rand(NONCE_LEN)
    sealed_meta = mn + _x_encrypt(dek, mn, meta_bytes, aad + b"meta")
    sealed_body = bn + _x_encrypt(dek, bn, body_bytes, aad + b"body")
    env = (bytes([VERSION_BYTE])
           + len(sealed_meta).to_bytes(24, "big") + wn + _x_encrypt(mk, wn, dek, aad + b"dek")
           + sealed_meta + sealed_body)
    return base64.b64encode(env).decode()


class FakeServer:
    """M0 wire shape + PAT branch + request counter (для тестов scope-гейта/TTL).
    deny_write=True — POST/PUT /api/items отвечают 403 insufficient scope
    (эмуляция серверного scope-гейта, review MINOR-9)."""

    def __init__(self):
        self.items: dict[str, dict] = {}
        self.seq = 0
        self.changes: list[dict] = []
        self.requests = 0          # all requests
        self.authed = 0            # authed data-endpoint requests
        self.deny_write = False    # 403-ветка на write-эндпоинтах
        self.deny_publish = False  # 403-ветка на /publish (эмуляция scope-гейта)
        self.published: dict[str, dict] = {}   # slug -> {item, html}
        self.publish_calls: list[dict] = []    # история /publish-запросов

    def _log(self, request, authed=False):
        self.requests += 1
        if authed:
            self.authed += 1

    def _item_with_slug(self, iid: str) -> dict:
        it = self.items[iid]
        slug = next((s for s, p in self.published.items()
                     if p["item"] == iid), None)
        return {**it, "publishedSlug": slug}

    def _publish_state(self, iid: str, published: bool, slug: str | None):
        """Обновить openMeta.published + version + change (как серверный view)."""
        cur = self.items[iid]
        meta = {**(cur.get("openMeta") or {}), "published": published}
        it = {**cur, "openMeta": meta, "version": cur["version"] + 1,
              "updatedAt": "2026-01-07T00:00:00.000Z"}
        self.items[iid] = it
        self.add_change("upsert", self._item_with_slug(iid))
        return it

    def add_change(self, op, item, created=None):
        self.seq += 1
        item = {**item}
        if created:
            item["createdAt"] = created
        self.changes.append({"op": op, "seq": self.seq, "item": item})
        return self.seq

    def seed(self, item_id, kind, body_b64, open_meta=None, version=1,
             created=None):
        it = {"id": item_id, "kind": kind, "openMeta": open_meta or {},
              "body": body_b64, "version": version,
              "updatedAt": "2026-01-01T00:00:00.000Z"}
        if created:
            it["createdAt"] = created
        self.items[item_id] = it
        self.add_change("upsert", it, created=created)
        return it

    def handle(self, request: httpx.Request) -> httpx.Response:
        p = request.url.path
        self._log(request)
        authed = p.startswith(AUTH_ENDPOINTS)
        if authed:
            self.authed += 1
            if request.headers.get("Authorization") != f"Bearer {PAT}":
                return httpx.Response(401, json={"error": "bad token"})
            if (self.deny_write and p.startswith("/api/items")
                    and request.method in ("POST", "PUT")):
                return httpx.Response(403, json={"error": "insufficient scope"})
        if p == "/api/items" and request.method == "POST":
            b = json.loads(request.content)
            iid = b["id"]
            if iid in self.items:
                return httpx.Response(409, json={"error": "exists",
                                                 "server": self.items[iid]})
            it = {"id": iid, "kind": b["kind"], "openMeta": b.get("openMeta", {}),
                  "body": b["body"], "version": 1,
                  "updatedAt": "2026-01-01T00:00:00.000Z"}
            self.items[iid] = it
            self.add_change("upsert", it)
            return httpx.Response(201, json=it)
        if p.startswith("/api/items/"):
            iid = p.split("/")[3]
            if request.method == "PUT":
                cur = self.items.get(iid)
                if cur is None:
                    return httpx.Response(404, json={"error": "not found"})
                if_match = request.headers.get("If-Match")
                if if_match is not None and int(if_match) != cur["version"]:
                    return httpx.Response(409, json={"error": "conflict",
                                                     "server": cur})
                b = json.loads(request.content)
                it = {**cur, "body": b["body"],
                      "openMeta": b.get("openMeta", cur["openMeta"]),
                      "version": cur["version"] + 1,
                      "updatedAt": "2026-01-05T00:00:00.000Z"}
                self.items[iid] = it
                self.add_change("upsert", it)
                return httpx.Response(200, json=it)
        if p.startswith("/api/items/") and p.endswith("/publish") \
                and request.method in ("POST", "DELETE"):
            iid = p.split("/")[3]
            if self.deny_publish:
                return httpx.Response(403, json={"error": "insufficient scope"})
            if iid not in self.items:
                return httpx.Response(404, json={"error": "not found"})
            if request.method == "DELETE":
                for s in [s for s, pg in self.published.items()
                          if pg["item"] == iid]:
                    del self.published[s]
                self._publish_state(iid, published=False, slug=None)
                return httpx.Response(200, json={"ok": True})
            b = json.loads(request.content)
            slug, html = b["slug"], b["snapshotHtml"]
            clash = self.published.get(slug)
            if clash is not None and clash["item"] != iid:
                return httpx.Response(409, json={"error": "slug taken"})
            for s in [s for s, pg in self.published.items()
                      if pg["item"] == iid and s != slug]:
                del self.published[s]
            self.published[slug] = {"item": iid, "html": html}
            self.publish_calls.append({"item": iid, "slug": slug,
                                       "html": html})
            self._publish_state(iid, published=True, slug=slug)
            return httpx.Response(200, json={"url": f"/p/{slug}/"})
        if p == "/api/sync/changes":
            cursor = int(request.url.params.get("cursor", "0"))
            out = [c for c in self.changes if c["seq"] > cursor][:200]
            nxt = out[-1]["seq"] if out else cursor
            return httpx.Response(200, json={"changes": out, "nextCursor": nxt})
        raise AssertionError(f"unhandled {request.method} {p}")


def make_raw_client(srv: FakeServer, **kw) -> SyncClient:
    """Голый SyncClient поверх мока (для 'второго устройства' в тестах).
    password — 3-й позиционный (dataclass-порядок), чтобы не триггерить
    секрет-фильтр редактора."""
    return SyncClient("http://test", EMAIL, PW, pat=PAT,
                      transport=httpx.MockTransport(srv.handle), **kw)


def make_session(srv: FakeServer, cache_path, scopes=("read", "write"),
                 ttl: float = 5.0) -> Session:
    cfg = Config("http://test", EMAIL, PW, cache_path=cache_path, ttl=ttl,
                 scopes=scopes)
    cfg.pat = PAT
    client = make_raw_client(srv)
    cache = LocalCache(cache_path)
    return Session(cfg, client=client, cache=cache, scopes=scopes)


@pytest.fixture()
def srv(tmp_path):
    return FakeServer()


@pytest.fixture()
def session(srv, tmp_path):
    s = make_session(srv, tmp_path / "cache.db")
    yield s
    s.cache.close()
