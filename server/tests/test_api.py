import base64
import time
import pytest
from django.utils import timezone
from core.models import User, Invite, DeviceSession, Item

pytestmark = pytest.mark.django_db

PW = "correct-horse-battery-staple"

@pytest.fixture
def owner(db):
    return User.objects.create_superuser("tolmachevme@yandex.ru", PW)

@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner, expires_at=timezone.now() + timezone.timedelta(days=1))

def register(client, invite, email="member@example.com", name="pixel12"):
    r = client.post("/api/auth/register", {
        "inviteCode": invite.code, "email": email, "password": PW,
        "deviceName": name, "platform": "android"}, content_type="application/json")
    assert r.status_code == 201, r.json()
    return r.json()

def auth(data):
    return {"HTTP_AUTHORIZATION": f"Bearer {data['access']}"}

def test_register_requires_invite(client, invite):
    r = client.post("/api/auth/register", {"inviteCode": "nope", "email": "a@b.co",
                     "password": PW}, content_type="application/json")
    assert r.status_code == 403

def test_invite_single_use(client, invite):
    register(client, invite)
    r = client.post("/api/auth/register", {"inviteCode": invite.code, "email": "x@example.com",
                     "password": PW}, content_type="application/json")
    assert r.status_code == 403

def test_expired_invite(client, invite):
    invite.expires_at = timezone.now() - timezone.timedelta(seconds=1)
    invite.save()
    r = client.post("/api/auth/register", {"inviteCode": invite.code, "email": "x@example.com",
                     "password": PW}, content_type="application/json")
    assert r.status_code == 403

def test_login_bad_password(client, owner):
    r = client.post("/api/auth/login", {"email": owner.email, "password": "wrong-password-1"},
                    content_type="application/json")
    assert r.status_code == 401

def test_refresh_rotation_and_revoke(client, invite):
    data = register(client, invite)
    r = client.post("/api/auth/refresh", {"refresh": data["refresh"]}, content_type="application/json")
    assert r.status_code == 200
    new_refresh = r.json()["refresh"]
    assert new_refresh != data["refresh"]
    # old token within grace window -> access issued, no rotation
    r2 = client.post("/api/auth/refresh", {"refresh": data["refresh"]}, content_type="application/json")
    assert r2.status_code == 200 and r2.json()["refresh"] is None
    # revoke device -> access dies
    sid = DeviceSession.objects.get(current_hash=DeviceSession.h(new_refresh))
    r = client.post(f"/api/devices/{sid.id}/revoke", {}, content_type="application/json", **auth(data))
    assert r.json()["ok"] is True

def test_device_list(client, invite):
    data = register(client, invite)
    r = client.get("/api/devices", **auth(data))
    assert r.status_code == 200
    assert r.json()["devices"][0]["name"] == "pixel12"

def test_item_crud_and_conflict(client, invite):
    data = register(client, invite)
    h = auth(data)
    hello = base64.b64encode(b"hello").decode()
    edited = base64.b64encode(b"edited").decode()
    r = client.post("/api/items", {"kind": "note", "body": hello, "openMeta": {"pinned": True}},
                    content_type="application/json", **h)
    assert r.status_code == 201
    it = r.json()
    assert it["version"] == 1 and it["openMeta"]["pinned"] is True
    # stale If-Match -> 409 with server state
    r = client.put(f"/api/items/{it['id']}", {"body": edited, "openMeta": {}},
                   content_type="application/json", HTTP_IF_MATCH="99", **h)
    assert r.status_code == 409 and r.json()["server"]["body"] == hello
    # correct If-Match
    r = client.put(f"/api/items/{it['id']}", {"body": edited, "openMeta": {}},
                   content_type="application/json", HTTP_IF_MATCH="1", **h)
    assert r.status_code == 200 and r.json()["version"] == 2

def test_changes_feed_cursor(client, invite):
    data = register(client, invite)
    h = auth(data)
    ids = []
    for i in range(3):
        r = client.post("/api/items", {"kind": "note", "body": base64.b64encode(f"n{i}".encode()).decode()},
                        content_type="application/json", **h)
        ids.append(r.json()["id"])
    r = client.get("/api/sync/changes?cursor=0", **h)
    feed = r.json()
    assert len(feed["changes"]) == 3
    assert [c["item"]["id"] for c in feed["changes"]] == ids
    assert feed["changes"][0]["seq"] < feed["nextCursor"]
    # incremental
    mid = feed["changes"][0]["seq"]
    r = client.get(f"/api/sync/changes?cursor={mid}", **h)
    assert len(r.json()["changes"]) == 2
    # user isolation
    other = register(client, Invite.objects.create(
        created_by=User.objects.first(), expires_at=timezone.now() + timezone.timedelta(days=1)),
        email="other@example.com")
    r = client.get("/api/sync/changes?cursor=0", **auth(other))
    assert r.json()["changes"] == []

def test_soft_delete_via_open_meta(client, invite):
    data = register(client, invite)
    h = auth(data)
    x = base64.b64encode(b"x").decode()
    r = client.post("/api/items", {"kind": "note", "body": x}, content_type="application/json", **h)
    it = r.json()
    r = client.put(f"/api/items/{it['id']}", {"body": x, "openMeta": {"deleted": True}},
                   content_type="application/json", HTTP_IF_MATCH=str(it["version"]), **h)
    assert r.json()["deleted"] is True

def test_no_auth_rejected(client):
    assert client.get("/api/sync/changes").status_code in (401, 403)
    assert client.post("/api/items", {"body": base64.b64encode(b"x").decode()}, content_type="application/json").status_code in (401, 403)
