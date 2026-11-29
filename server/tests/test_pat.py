"""PAT tests per PAT_MCP_DESIGN §7.1 (create/list/scope matrix/revoke/expiry/isolation)."""
import base64
import re
import pytest
from django.utils import timezone
from core.models import User, Invite, Item, Pat
from tests.test_api import PW, register, auth, owner

pytestmark = pytest.mark.django_db

PAT_RE = re.compile(r"^pn_[A-Za-z0-9_-]{43}$")

@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner, expires_at=timezone.now() + timezone.timedelta(days=1))

@pytest.fixture
def jwt(client, invite):
    data = register(client, invite)
    return client, auth(data), data

def pat_http(token):
    return {"HTTP_AUTHORIZATION": f"Bearer {token}"}

def make_pat(client, h, name="t", scopes=("read",), expiresInDays=None):
    body = {"name": name, "scopes": list(scopes)}
    if expiresInDays is not None:
        body["expiresInDays"] = expiresInDays
    r = client.post("/api/pat", body, content_type="application/json", **h)
    assert r.status_code == 201, r.json()
    return r.json()

def b64(s: bytes) -> str:
    return base64.b64encode(s).decode()

# 1 — create via POST /api/pat: token format, DB stores only the hash
def test_pat_create_format_and_hash_only(client, jwt):
    c, h, _ = jwt
    out = make_pat(c, h, name="claude-desktop", scopes=["read", "write"])
    tok = out["token"]
    assert PAT_RE.match(tok)
    assert out["pat"]["prefix"] == tok[:11]
    assert out["pat"]["scopes"] == ["read", "write"]
    pat = Pat.objects.get(id=out["pat"]["id"])
    assert pat.token_hash == Pat.h(tok) and len(pat.token_hash) == 64
    assert tok not in str(pat.__dict__)   # сырой токен не светится нигде в атрибутах

# 2 — list own PATs, prefix visible, no other users' PATs
def test_pat_list_own_only(client, jwt, invite):
    c, h, _ = jwt
    out = make_pat(c, h, name="mine", scopes=["read"])
    other = register(c, Invite.objects.create(
        created_by=User.objects.first(),
        expires_at=timezone.now() + timezone.timedelta(days=1)), email="pat-other@example.com")
    make_pat(c, auth(other), name="theirs", scopes=["read"])
    r = c.get("/api/pat", **h)
    assert r.status_code == 200
    names = [p["name"] for p in r.json()["pats"]]
    assert "mine" in names and "theirs" not in names
    mine = [p for p in r.json()["pats"] if p["name"] == "mine"][0]
    assert mine["prefix"] == out["token"][:11]
    assert "token" not in mine and "tokenHash" not in mine

# 3 — bad scopes
@pytest.mark.parametrize("scopes", [["admin"], [], ["read", "admin"]])
def test_pat_bad_scopes(client, jwt, scopes):
    c, h, _ = jwt
    r = c.post("/api/pat", {"name": "x", "scopes": scopes},
               content_type="application/json", **h)
    assert r.status_code == 400

# 4 — PAT read: GET items, GET changes
def test_pat_read_endpoints(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["read"])["token"]
    ph = pat_http(tok)
    assert c.get("/api/items", **ph).status_code == 200
    assert c.get("/api/sync/changes?cursor=0", **ph).status_code == 200

# 5 — PAT read: POST items → 403 insufficient scope
def test_pat_read_cannot_post(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["read"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"x")},
               content_type="application/json", **pat_http(tok))
    assert r.status_code == 403 and r.json()["error"] == "insufficient scope"

# 6 — PAT write: POST/PUT item
def test_pat_write_item(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["read", "write"])["token"]
    ph = pat_http(tok)
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **ph)
    assert r.status_code == 201
    it = r.json()
    r = c.put(f"/api/items/{it['id']}", {"body": b64(b"v2"), "openMeta": {}},
              content_type="application/json", HTTP_IF_MATCH="1", **ph)
    assert r.status_code == 200 and r.json()["version"] == 2

# 7 — PAT read: PUT → 403
def test_pat_read_cannot_put(client, jwt):
    c, h, _ = jwt
    tok_w = make_pat(c, h, name="w", scopes=["write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **pat_http(tok_w))
    it = r.json()
    tok_r = make_pat(c, h, name="r", scopes=["read"])["token"]
    r = c.put(f"/api/items/{it['id']}", {"body": b64(b"v2")},
              content_type="application/json", HTTP_IF_MATCH="1", **pat_http(tok_r))
    assert r.status_code == 403 and r.json()["error"] == "insufficient scope"

# 8 — PAT write without publish → 403 on publish
def test_pat_write_cannot_publish(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **pat_http(tok))
    it = r.json()
    r = c.post(f"/api/items/{it['id']}/publish", {"slug": "s1", "snapshotHtml": "<p>x</p>"},
               content_type="application/json", **pat_http(tok))
    assert r.status_code == 403 and r.json()["error"] == "insufficient scope"

# 9 — PAT publish: publish + unpublish
def test_pat_publish(client, jwt):
    c, h, _ = jwt
    tok_w = make_pat(c, h, name="w", scopes=["write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **pat_http(tok_w))
    it = r.json()
    tok_p = make_pat(c, h, name="p", scopes=["publish"])["token"]
    ph = pat_http(tok_p)
    r = c.post(f"/api/items/{it['id']}/publish", {"slug": "pp", "snapshotHtml": "<p>hi</p>"},
               content_type="application/json", **ph)
    assert r.status_code == 200 and r.json()["url"] == "/p/pp/"
    r = c.delete(f"/api/items/{it['id']}/publish", content_type="application/json", **ph)
    assert r.status_code == 200

# 10 — revoke kills the token
def test_pat_revoke_flow(client, jwt):
    c, h, _ = jwt
    out = make_pat(c, h, scopes=["read"])
    tok, pid = out["token"], out["pat"]["id"]
    assert c.get("/api/items", **pat_http(tok)).status_code == 200
    r = c.post(f"/api/pat/{pid}/revoke", {}, content_type="application/json", **h)
    assert r.status_code == 200 and r.json()["ok"] is True
    r = c.get("/api/items", **pat_http(tok))
    assert r.status_code == 401 and r.json()["error"] == "token revoked or expired"
    # чужой/несуществующий id → 404
    r = c.post("/api/pat/00000000-0000-0000-0000-000000000000/revoke",
               {}, content_type="application/json", **h)
    assert r.status_code == 404

# 11 — expired PAT → 401
def test_pat_expired(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["read"])["token"]
    pat = Pat.objects.get(token_hash=Pat.h(tok))
    pat.expires_at = timezone.now() - timezone.timedelta(seconds=1)
    pat.save(update_fields=["expires_at"])
    r = c.get("/api/items", **pat_http(tok))
    assert r.status_code == 401 and r.json()["error"] == "token revoked or expired"

# 12 — garbage token, JWT in PAT slot, PAT-ish but unknown
def test_pat_bad_tokens(client, jwt):
    c, h, data = jwt
    r = c.get("/api/items", **pat_http("pn_short"))
    assert r.status_code == 401 and r.json()["error"] == "bad token"
    r = c.get("/api/items", **pat_http("pn_" + "!" * 43))
    assert r.status_code == 401
    # well-formed but unknown token
    r = c.get("/api/items", **pat_http("pn_" + "A" * 43))
    assert r.status_code == 401 and r.json()["error"] == "bad token"
    # JWT access token still works on default endpoints (mixed list sanity)
    assert c.get("/api/items", **h).status_code == 200

# 13 — isolation: PAT of user A cannot see user B's item
def test_pat_user_isolation(client, jwt, invite):
    c, h, _ = jwt
    other = register(c, Invite.objects.create(
        created_by=User.objects.first(),
        expires_at=timezone.now() + timezone.timedelta(days=1)), email="pat-iso@example.com")
    tok_b = make_pat(c, auth(other), scopes=["read", "write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"B-only")},
               content_type="application/json", **pat_http(tok_b))
    item_b = r.json()["id"]
    tok_a = make_pat(c, h, scopes=["read"])["token"]
    assert c.get("/api/items", **pat_http(tok_a)).json()["items"] == []
    r = c.get(f"/api/items/{item_b}/revisions", **pat_http(tok_a))
    assert r.status_code == 404

# 14 — PAT on JWT-only endpoints → 401 (JWTAuthentication-only, §9.4: PAT-заголовок
# не проходит JWT-декод → AuthenticationFailed → 401 "bad token")
def test_pat_rejected_on_jwt_only(client, jwt):
    c, h, data = jwt
    tok = make_pat(c, h, scopes=["read", "write", "publish"])["token"]
    ph = pat_http(tok)
    r = c.post("/api/auth/refresh", {"refresh": data["refresh"]},
               content_type="application/json", **ph)
    assert r.status_code == 403 and r.json()["error"] == "pat not allowed"
    r = c.post("/api/auth/logout", {}, content_type="application/json", **ph)
    assert r.status_code == 401 and r.json()["error"] == "bad token"
    r = c.get("/api/devices", **ph)
    assert r.status_code == 401 and r.json()["error"] == "bad token"
    r = c.post("/api/devices/00000000-0000-0000-0000-000000000000/revoke", {},
               content_type="application/json", **ph)
    assert r.status_code == 401 and r.json()["error"] == "bad token"
    r = c.get("/api/events", **ph)
    assert r.status_code == 401  # SSE: только JWT через ?access= (§2.3)

# 15 — PAT cannot manage PATs → 401
def test_pat_cannot_manage_pats(client, jwt):
    c, h, _ = jwt
    tok = make_pat(c, h, scopes=["read", "write", "publish"])["token"]
    ph = pat_http(tok)
    assert c.get("/api/pat", **ph).status_code == 401
    r = c.post("/api/pat", {"name": "evil", "scopes": ["read"]},
               content_type="application/json", **ph)
    assert r.status_code == 401

# 16 — last_used_at stamped after first use
def test_pat_last_used_at(client, jwt):
    c, h, _ = jwt
    out = make_pat(c, h, scopes=["read"])
    tok, pid = out["token"], out["pat"]["id"]
    assert Pat.objects.get(id=pid).last_used_at is None
    assert c.get("/api/items", **pat_http(tok)).status_code == 200
    assert Pat.objects.get(id=pid).last_used_at is not None

# 17 — read-PAT может читать ревизии (GET revisions/revisions/<v> — scope read)
def test_pat_read_revisions_ok(client, jwt):
    c, h, _ = jwt
    tok_w = make_pat(c, h, name="w", scopes=["read", "write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **pat_http(tok_w))
    it = r.json()
    c.put(f"/api/items/{it['id']}", {"body": b64(b"v2")},
          content_type="application/json", HTTP_IF_MATCH="1", **pat_http(tok_w))
    tok_r = make_pat(c, h, name="r", scopes=["read"])["token"]
    ph = pat_http(tok_r)
    r = c.get(f"/api/items/{it['id']}/revisions", **ph)
    assert r.status_code == 200
    versions = [x["version"] for x in r.json()["revisions"]]
    assert 1 in versions
    r = c.get(f"/api/items/{it['id']}/revisions/1", **ph)
    assert r.status_code == 200 and r.json()["version"] == 1

# 18 — revert требует write: read-PAT получает 403 insufficient scope
def test_pat_read_cannot_revert(client, jwt):
    c, h, _ = jwt
    tok_w = make_pat(c, h, name="w", scopes=["read", "write"])["token"]
    r = c.post("/api/items", {"kind": "note", "body": b64(b"v1")},
               content_type="application/json", **pat_http(tok_w))
    it = r.json()
    c.put(f"/api/items/{it['id']}", {"body": b64(b"v2")},
          content_type="application/json", HTTP_IF_MATCH="1", **pat_http(tok_w))
    tok_r = make_pat(c, h, name="r", scopes=["read"])["token"]
    r = c.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
               content_type="application/json", **pat_http(tok_r))
    assert r.status_code == 403 and r.json()["error"] == "insufficient scope"
    # write-PAT revert проходит (If-Match обязателен: mutate-операции, 428)
    r = c.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
               content_type="application/json", HTTP_IF_MATCH="2",
               **pat_http(tok_w))
    assert r.status_code == 200 and r.json()["version"] == 3
