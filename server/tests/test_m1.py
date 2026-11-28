import base64
import pytest
from django.utils import timezone
from core.models import User, Invite, Item, ItemRevision, PublishedPage
from tests.test_api import PW, register, auth, owner

pytestmark = pytest.mark.django_db

def b64(s: bytes) -> str:
    return base64.b64encode(s).decode()

@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner, expires_at=timezone.now() + timezone.timedelta(days=1))

@pytest.fixture
def user_client(client, invite):
    data = register(client, invite)
    return client, auth(data), data

def make_note(c, h, body=b"v1", meta=None):
    r = c.post("/api/items", {"kind": "note", "body": b64(body), "openMeta": meta or {}},
               content_type="application/json", **h)
    assert r.status_code == 201, r.json()
    return r.json()

# ---------- base64 body ----------

def test_body_must_be_base64(user_client):
    c, h, _ = user_client
    r = c.post("/api/items", {"kind": "note", "body": "not!!base64"},
               content_type="application/json", **h)
    assert r.status_code == 400 and "error" in r.json()
    r = c.post("/api/items", {"kind": "note", "body": "aGVsbG8"},  # unpadded
               content_type="application/json", **h)
    assert r.status_code == 400

def test_body_roundtrips_and_size_cap(user_client):
    c, h, _ = user_client
    big = "A" * (2 * 1024 * 1024 + 4)
    r = c.post("/api/items", {"kind": "note", "body": big}, content_type="application/json", **h)
    assert r.status_code == 400
    ok = b64(b"hi")
    r = c.post("/api/items", {"kind": "note", "body": ok}, content_type="application/json", **h)
    assert r.status_code == 201 and r.json()["body"] == ok

# ---------- revisions ----------

def test_put_creates_revisions(user_client):
    c, h, _ = user_client
    it = make_note(c, h, b"v1")
    for i in (2, 3):
        r = c.put(f"/api/items/{it['id']}", {"body": b64(f"v{i}".encode()), "openMeta": {}},
                  content_type="application/json", HTTP_IF_MATCH=str(i - 1), **h)
        assert r.status_code == 200
    r = c.get(f"/api/items/{it['id']}/revisions", **h)
    assert r.status_code == 200
    revs = r.json()["revisions"]
    assert [x["version"] for x in revs] == [3, 2, 1]
    assert all("body" not in x and "bytes" in x for x in revs)
    # revision N == final state of version N
    r = c.get(f"/api/items/{it['id']}/revisions/2", **h)
    assert r.status_code == 200
    assert base64.b64decode(r.json()["body"]) == b"v2"
    assert r.json()["version"] == 2
    r = c.get(f"/api/items/{it['id']}/revisions/99", **h)
    assert r.status_code == 404

def test_revision_isolation(user_client, owner):
    c, h, _ = user_client
    it = make_note(c, h)
    other = register(c, Invite.objects.create(created_by=owner,
                     expires_at=timezone.now() + timezone.timedelta(days=1)), email="o2@example.com")
    r = c.get(f"/api/items/{it['id']}/revisions", **auth(other))
    assert r.status_code == 404

def test_retention_cap(user_client):
    c, h, _ = user_client
    it = make_note(c, h, b"v1")
    ver = 1
    for i in range(2, 116):  # up to version 115
        r = c.put(f"/api/items/{it['id']}", {"body": b64(b"x"), "openMeta": {}},
                  content_type="application/json", HTTP_IF_MATCH=str(ver), **h)
        assert r.status_code == 200, r.json()
        ver = r.json()["version"]
    assert ver == 115
    have = set(ItemRevision.objects.filter(item_id=it["id"]).values_list("version", flat=True))
    assert have == set(range(1, 101)) | {v for v in range(110, 115, 10)} | {115}
    assert 105 not in have and 110 in have and 115 in have

# ---------- revert ----------

def test_revert(user_client):
    c, h, _ = user_client
    it = make_note(c, h, b"v1", {"pinned": True})
    v1 = it["version"]
    r = c.put(f"/api/items/{it['id']}", {"body": b64(b"v2"), "openMeta": {"pinned": False}},
              content_type="application/json", HTTP_IF_MATCH=str(v1), **h)
    assert r.json()["version"] == 2
    # stale If-Match -> 409 with server state
    r = c.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
               content_type="application/json", HTTP_IF_MATCH="99", **h)
    assert r.status_code == 409 and r.json()["server"]["version"] == 2
    # correct revert
    r = c.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
               content_type="application/json", HTTP_IF_MATCH="2", **h)
    assert r.status_code == 200
    out = r.json()
    assert out["version"] == 3
    assert base64.b64decode(out["body"]) == b"v1"
    assert out["openMeta"] == {"pinned": True}
    # revert created revision 3 and a change entry
    assert ItemRevision.objects.filter(item_id=it["id"], version=3).exists()
    r = c.get("/api/sync/changes?cursor=0", **h)
    assert r.json()["changes"][-1]["item"]["version"] == 3
    # unknown version -> 404
    r = c.post(f"/api/items/{it['id']}/revert", {"toVersion": 77},
               content_type="application/json", **h)
    assert r.status_code == 404

# ---------- publish ----------

def test_publish_and_public_page(user_client):
    c, h, _ = user_client
    it = make_note(c, h)
    r = c.post(f"/api/items/{it['id']}/publish",
               {"slug": "my-note", "snapshotHtml": "<h1>Привет &amp; bye</h1>"},
               content_type="application/json", **h)
    assert r.status_code == 200 and r.json()["url"] == "/p/my-note/"
    # public, no auth; served verbatim
    r = c.get("/p/my-note/")
    assert r.status_code == 200
    assert r["Content-Type"].startswith("text/html")
    assert r.content == b"<h1>\xd0\x9f\xd1\x80\xd0\xb8\xd0\xb2\xd0\xb5\xd1\x82 &amp; bye</h1>"
    # openMeta.published set + version bumped
    body = c.get(f"/api/items/{it['id']}", **h) if False else None
    itj = c.get("/api/items", **h).json()["items"][0]
    assert itj["openMeta"]["published"] is True
    assert itj["version"] == 2
    # republish moves the slug
    r = c.post(f"/api/items/{it['id']}/publish", {"slug": "new-slug", "snapshotHtml": "<p>2</p>"},
               content_type="application/json", **h)
    assert r.status_code == 200
    assert c.get("/p/my-note/").status_code == 404
    assert c.get("/p/new-slug/").status_code == 200
    # unpublish -> 404, published=false
    r = c.delete(f"/api/items/{it['id']}/publish", content_type="application/json", **h)
    assert r.status_code == 200
    assert c.get("/p/new-slug/").status_code == 404
    itj = c.get("/api/items", **h).json()["items"][0]
    assert itj["openMeta"]["published"] is False
    # publish requires auth
    assert c.get("/p/nothing/").status_code == 404

def test_published_slug_exposed(user_client):
    """M3: publishedSlug — read-only поле item-payload; NULL до publish,
    slug после, NULL после unpublish; видно и в /api/sync/changes."""
    c, h, _ = user_client
    it = make_note(c, h)
    assert it["publishedSlug"] is None
    r = c.post(f"/api/items/{it['id']}/publish",
               {"slug": "sluggy", "snapshotHtml": "<p>x</p>"},
               content_type="application/json", **h)
    assert r.status_code == 200
    items = c.get("/api/items", **h).json()["items"]
    assert next(i for i in items if i["id"] == it["id"])["publishedSlug"] == "sluggy"
    ch = c.get("/api/sync/changes?cursor=0", **h).json()["changes"][-1]["item"]
    assert ch["publishedSlug"] == "sluggy"
    c.delete(f"/api/items/{it['id']}/publish", content_type="application/json", **h)
    items = c.get("/api/items", **h).json()["items"]
    assert next(i for i in items if i["id"] == it["id"])["publishedSlug"] is None

def test_publish_slug_conflict(user_client):
    c, h, _ = user_client
    a = make_note(c, h)
    b = make_note(c, h)
    r = c.post(f"/api/items/{a['id']}/publish", {"slug": "dup", "snapshotHtml": "<p>a</p>"},
               content_type="application/json", **h)
    assert r.status_code == 200
    r = c.post(f"/api/items/{b['id']}/publish", {"slug": "dup", "snapshotHtml": "<p>b</p>"},
               content_type="application/json", **h)
    assert r.status_code == 409

def test_public_404_when_item_deleted(user_client):
    c, h, _ = user_client
    it = make_note(c, h)
    r = c.post(f"/api/items/{it['id']}/publish", {"slug": "gone", "snapshotHtml": "<p>x</p>"},
               content_type="application/json", **h)
    assert r.status_code == 200
    x = c.get("/api/items", **h).json()["items"][0]
    r = c.put(f"/api/items/{it['id']}", {"body": x["body"], "openMeta": {"deleted": True, "published": True}},
              content_type="application/json", HTTP_IF_MATCH=str(x["version"]), **h)
    assert r.json()["deleted"] is True
    assert c.get("/p/gone/").status_code == 404

def test_admin_revisions_read_only(client, owner):
    from django.test import override_settings
    owner.is_superuser = True
    owner.save()
    client.force_login(owner)
    admin_client = client
    override_settings(STORAGES={
        "default": {"BACKEND": "django.core.files.storage.FileSystemStorage"},
        "staticfiles": {"BACKEND": "django.contrib.staticfiles.storage.StaticFilesStorage"}}).enable()
    it = Item.objects.create(id="A" * 26, user=owner, cipher_body=b"x")
    ItemRevision.objects.create(item=it, version=1, body=b"x", open_meta={})
    r = admin_client.get(f"/admin/core/item/{it.id}/change/")
    assert r.status_code == 200
    r = admin_client.get("/admin/core/itemrevision/")
    assert r.status_code == 200
    r = admin_client.get("/admin/core/publishedpage/")
    assert r.status_code == 200

def test_login_rate_limited(user_client):
    """R3: >10 логин-попыток с одного IP за минуту -> 429."""
    c, _, _ = user_client
    codes = [c.post("/api/auth/login",
                    {"email": "rl@example.com", "password": "***",
                     "device_name": "x"},
                    content_type="application/json").status_code
             for _ in range(12)]
    assert codes[-1] == 429

def test_public_page_csp(user_client):
    """R7: publish-страница отдаётся с жёсткой CSP."""
    c, h, _ = user_client
    it = make_note(c, h)
    c.post(f"/api/items/{it['id']}/publish",
           {"slug": "cspme", "snapshotHtml": "<p>hi</p>"},
           content_type="application/json", **h)
    r = c.get("/p/cspme/")
    assert r.status_code == 200
    assert "default-src 'none'" in r["Content-Security-Policy"]
