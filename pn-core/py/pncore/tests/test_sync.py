"""SyncClient tests against an in-memory M0-API simulator (httpx.MockTransport):
login, push (create), 409 -> 3-way merge path, pull, idempotence."""
import json

import httpx
import pytest

from pncore.crypto import seal_note, unseal_note
from pncore.sync import SyncClient, ulid

EMAIL = "sync@example.com"
PW = "s3cret-ключ"
ITEM = "01SYNCITEM0000000000000A"
META = {"title": "hi", "tags": [], "pinned": False, "folderId": None,
        "markdown": True, "deleted": False, "trashedAt": None}


PAT = "pn_" + "Q" * 43  # well-formed PAT (PAT_MCP_DESIGN §1)


class FakeServer:
    """M0 wire shape: POST /api/items, PUT If-Match, /api/sync/changes."""

    def __init__(self):
        self.items = {}          # id -> payload dict
        self.seq = 0
        self.changes = []
        self.pat_seen = []       # Authorization headers on authed endpoints

    def handle(self, request: httpx.Request) -> httpx.Response:
        p = request.url.path
        if p == "/api/auth/login":
            b = json.loads(request.content)
            if b["email"] == EMAIL and b["password"] == PW:
                return httpx.Response(200, json={"access": "tok", "refresh": "r1"})
            return httpx.Response(401, json={"error": "bad"})
        # PAT branch: on authed endpoints a `Bearer pn_...` header must be present
        # and is accepted as-is; anything else is 401 (mirrors server PATAuthentication).
        if p == "/api/items" or p.startswith("/api/items/") or p == "/api/sync/changes":
            auth_hdr = request.headers.get("Authorization", "")
            self.pat_seen.append(auth_hdr)
            if auth_hdr != f"Bearer {PAT}":
                return httpx.Response(401, json={"error": "bad token"})
        if p == "/api/items":
            b = json.loads(request.content)
            iid = b["id"]
            if iid in self.items:
                return httpx.Response(409, json={"error": "exists",
                                                 "server": self.items[iid]})
            it = {"id": iid, "kind": b["kind"], "openMeta": b.get("openMeta", {}),
                  "body": b["body"], "version": 1, "updatedAt": "2026-01-01T00:00:00.000Z"}
            self.items[iid] = it
            self.seq += 1
            self.changes.append({"op": "create", "seq": self.seq, "item": it})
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
                self.seq += 1
                self.changes.append({"op": "update", "seq": self.seq, "item": it})
                return httpx.Response(200, json=it)
        if p == "/api/sync/changes":
            cursor = int(request.url.params.get("cursor", "0"))
            out = [c for c in self.changes if c["seq"] > cursor][:200]
            nxt = out[-1]["seq"] if out else cursor
            return httpx.Response(200, json={"changes": out, "nextCursor": nxt})
        raise AssertionError(f"unhandled {request.method} {p}")


@pytest.fixture()
def srv():
    return FakeServer()


def make_client(srv, **kw) -> SyncClient:
    kw.setdefault("pat", PAT)     # authed mode for FakeServer's PAT branch
    c = SyncClient("http://test", EMAIL, password=PW,
                   transport=httpx.MockTransport(srv.handle), **kw)
    return c


def test_pat_header_sent_and_login_noop(srv):
    c = make_client(srv)
    c.login()                        # PAT mode: no-op, no /api/auth/login call
    assert c.access_token is None
    c.new_note(ITEM, "hi", META)
    rep = c.push()
    assert rep["pushed"] == [ITEM]
    assert all(h == f"Bearer {PAT}" for h in srv.pat_seen)
    assert srv.pat_seen              # at least one authed request went out


def test_pat_pull_works_without_login(srv):
    c1 = make_client(srv)
    c1.new_note(ITEM, "via pat", META)
    c1.push()
    c2 = make_client(srv)
    rep = c2.pull()
    assert ITEM in rep["applied"]
    text, _ = c2.get_note(ITEM)
    assert text == "via pat"


def test_login_without_password_or_pat_raises(srv):
    c = SyncClient("http://test", EMAIL,
                   transport=httpx.MockTransport(srv.handle))
    with pytest.raises(RuntimeError):
        c.login()


def test_login_ok(srv):
    c = make_client(srv, pat=None)   # JWT-режим: login реально вызывается
    c.login()
    assert c.access_token == "tok"


def test_push_pull_roundtrip(srv):
    c1 = make_client(srv)
    c1.new_note(ITEM, "hello world", META)
    rep = c1.push()
    assert rep["pushed"] == [ITEM]
    assert not c1.items[ITEM].dirty

    c2 = make_client(srv)
    rep2 = c2.pull()
    assert ITEM in rep2["applied"]
    text, meta = c2.get_note(ITEM)
    assert text == "hello world"
    assert meta["tags"] == []


def test_pull_idempotent(srv):
    c1 = make_client(srv)
    c1.new_note(ITEM, "x", META)
    c1.push()
    c2 = make_client(srv)
    c2.pull()
    cur = c2.cursor
    rep = c2.pull()
    assert rep["applied"] == []
    assert c2.cursor == cur


def test_conflict_409_three_way_merge(srv):
    # client A creates note "the quick fox"
    cA = make_client(srv)
    cA.new_note(ITEM, "the quick fox", META)
    cA.push()

    # client B pulls it, edits disjointly (append 'lazy')
    cB = make_client(srv)
    cB.pull()
    cB._dec_cache[ITEM] = ("the quick fox", dict(META), "2026-01-02T00:00:00.000Z")
    cB.set_note(ITEM, "the quick fox lazy", META)

    # client A edits other end ("the" -> "a") and pushes first
    cA._dec_cache[ITEM] = ("the quick fox", dict(META), "2026-01-02T00:00:00.000Z")
    cA.set_note(ITEM, "a quick fox", META)
    cA.push()

    # client B pushes -> 409, library merges with ghost, clean merge expected
    rep = cB.push()
    assert ITEM in rep["merged"] or ITEM in rep["pushed"]
    text, _ = cB.get_note(ITEM)
    assert "lazy" in text and text.startswith("a quick fox"), text
    # server now holds the merged text
    srv_text, _ = unseal_note(ITEM, cA.mk, srv.items[ITEM]["body"])
    assert srv_text == text


def test_push_then_status_shape(srv):
    c = make_client(srv)
    c.new_note(ITEM, "note one", META)
    c.push()
    data = json.loads(c.export_json())
    assert data[0]["id"] == ITEM and data[0]["dirty"] is False
    assert data[0]["text"] == "note one"


def test_ulid_shape():
    u = ulid()
    assert len(u) == 26 and u == u.upper()
    assert set(u) <= set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
