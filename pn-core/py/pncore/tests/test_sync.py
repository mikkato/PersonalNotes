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


def test_push_409_loop_exhausts_leaves_dirty_and_continues(srv):
    """FLUTTER_M2_DESIGN §4 (409-петля): merge+re-PUT максимум 2 итерации;
    второй 409 — item остаётся dirty и попадает в conflicted, ЦИКЛ идёт
    дальше и следующий item пушится штатно (ничего не бросается)."""
    conflict_id = "01CONFLICT0000000000000A"
    later_id = "01LATERITEM000000000000B"

    # сервер держит конфликтный item и при КАЖДОМ PUT на него bumped-ит
    # версию -> If-Match вечно не совпадает -> merge+re-PUT гарантированно
    # упирается в 409 на обеих итерациях.
    other = make_client(srv)
    srv.items[conflict_id] = {
        "id": conflict_id, "kind": "note", "openMeta": {},
        "body": seal_note(conflict_id, other.mk, "server text", META),
        "version": 5, "updatedAt": "2026-01-01T00:00:00.000Z"}

    def bumping(request: httpx.Request) -> httpx.Response:
        if (request.method == "PUT"
                and request.url.path == f"/api/items/{conflict_id}"):
            cur = srv.items[conflict_id]
            cur = {**cur, "version": cur["version"] + 1}
            srv.items[conflict_id] = cur
            return httpx.Response(409, json={"error": "conflict",
                                             "server": cur})
        return srv.handle(request)

    c = SyncClient("http://test", EMAIL, password=PW, pat=PAT,
                   transport=httpx.MockTransport(bumping))
    c.new_note(conflict_id, "local edit", META)
    c.new_note(later_id, "later item", META)

    rep = c.push()                               # не бросает
    assert conflict_id in rep["conflicted"]
    assert conflict_id not in rep["pushed"] and conflict_id not in rep["merged"]
    assert c.items[conflict_id].dirty is True    # остался dirty
    assert rep.get("network_error") is False
    # ЛАЙТЕР в том же батче протолкнулся (цикл продолжился)
    assert rep["pushed"] == [later_id]
    assert c.items[later_id].dirty is False


def test_push_transport_error_stops_batch_returns_partial_acks(srv):
    """Транспортный сбой (не HTTP-статус) в середине батча: push НЕ бросает,
    возвращает накопленные ack'и и network_error=True; последующие items не
    пушатся."""
    first_id = "01FIRSTOKK000000000000A1"
    second_id = "01SECONDXX000000000000B2"
    third_id = "01THIRDDON000000000000C3"
    boom = {"fired": False}

    def flaky(request: httpx.Request) -> httpx.Response:
        # у нового item первая попытка — POST /api/items (id в теле, не в URL)
        if (second_id.encode() in (request.content or b"")
                and not boom["fired"]):
            boom["fired"] = True
            raise httpx.ConnectError("connection refused")
        return srv.handle(request)

    c = SyncClient("http://test", EMAIL, password=PW, pat=PAT,
                   transport=httpx.MockTransport(flaky))
    c.new_note(first_id, "first", META)
    c.new_note(second_id, "second", META)
    c.new_note(third_id, "third", META)

    rep = c.push()                               # не бросает
    assert rep["pushed"] == [first_id]           # частичные ack'и живы
    assert second_id not in rep["pushed"] and third_id not in rep["pushed"]
    assert rep["network_error"] is True
    assert c.items[first_id].dirty is False      # ack'нутый не стал dirty
    assert c.items[second_id].dirty is True
    assert c.items[third_id].dirty is True       # до него дело не дошло


def test_push_http_status_error_still_raises(srv):
    """Регресс семантики: HTTP-статус (не 409, не транспорт) — как раньше,
    летит вверх (network_error не про него)."""
    c = make_client(srv)
    c.new_note(ITEM, "x", META)
    c.items[ITEM].synced_version = 7   # PUT по несуществующему id -> 404
    with pytest.raises(httpx.HTTPStatusError):
        c.push()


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


def test_fresh_edited_note_pushes_via_post_not_put(srv):
    """РЕГРЕСС (v1.3.1): заметка, созданная офлайн и отредактированная до
    первой синхронизации, имеет synced_version=0 и version>0 (клиент бампит
    локальную версию на каждый сейв). Старое условие `synced==0 and version==0`
    отправляло её PUT'ом на несуществующий item -> вечный 404 и 'Не
    получилось, попробуйте ещё раз'. Теперь POST обязателен для не-ack'd."""
    c = make_client(srv)
    it = c.new_note(ITEM, "v1", META)
    c.set_note(ITEM, "v2", META)
    it.version = 1          # как делает flutter/drift-гидратация клиента
    rep = c.push()
    assert rep["pushed"] == [ITEM]
    assert not c.items[ITEM].dirty
    assert srv.items[ITEM]["body"] == it.body


def test_exists_fallback_enters_merge_loop(srv):
    """POST отдаёт 409 exists (item создало другое устройство) -> PUT
    If-Match=0 даёт 409 conflict с серверным item -> merge-цикл разрешает."""
    other = make_client(srv)
    srv.items[ITEM] = {
        "id": ITEM, "kind": "note", "openMeta": {},
        "body": seal_note(ITEM, other.mk, "server text", META),
        "version": 1, "updatedAt": "2026-01-01T00:00:00.000Z"}
    c = make_client(srv)
    it = c.new_note(ITEM, "local text", META)
    it.version = 2
    rep = c.push()
    # merge LWW: серверный ghost есть, локальная редакция новее timestamp'ом
    assert rep["pushed"] == [ITEM] or ITEM in rep["merged"]
    assert ITEM not in rep["conflicted"]
