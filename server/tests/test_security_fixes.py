"""Security-находки ревью (Кодер-сервер-безопасность):

1. REFRESH_TTL мёртв — rotate после TTL должен 401 + kill семьи.
2. Blind PUT без If-Match — 428 Precondition Required.
3. SSE events() не проверял DeviceSession.revoked — стримы жили после
   recovery-reset/revocation.
4. register: TOCTOU на инвайта (atomic + условный UPDATE) и verifier-CharField
   шёл в bytes.fromhex без защиты (ValueError 500).
5. Парольная политика: register/recovery-reset принимали 'password1234'
   (min_length=12 без common-password).
"""
import asyncio
import base64
import datetime as dt

import jwt as pyjwt
import pytest
from django.conf import settings
from django.utils import timezone
from core.models import DeviceSession, Invite, User
from tests.test_api import PW, auth, register
from tests.test_recovery_kit import EMAIL, NEW_KDF, NEW_PW, NEW_VERIFIER_HEX, kit_user, keycheck

pytestmark = pytest.mark.django_db


@pytest.fixture
def owner(db):
    return User.objects.create_superuser("tolmachevme@yandex.ru", PW)


@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner,
                                 expires_at=timezone.now() + timezone.timedelta(days=1))


# ---------- 1. REFRESH_TTL ----------

def test_refresh_beyond_ttl_kills_family(client, invite):
    data = register(client, invite)
    sess = DeviceSession.objects.get(current_hash=DeviceSession.h(data["refresh"]))
    # перематываем возраст сессии за REFRESH_TTL (7 дней)
    DeviceSession.objects.filter(pk=sess.pk).update(
        created_at=timezone.now() - (settings.PN["REFRESH_TTL"] + dt.timedelta(days=1)))
    r = client.post("/api/auth/refresh", {"refresh": data["refresh"]},
                    content_type="application/json")
    assert r.status_code == 401
    assert "error" in r.json()
    sess.refresh_from_db()
    assert sess.revoked is True
    # повторный refresh мёртвой семьёй — тоже 401
    r2 = client.post("/api/auth/refresh", {"refresh": data["refresh"]},
                     content_type="application/json")
    assert r2.status_code == 401


def test_refresh_within_ttl_still_rotates(client, invite):
    """Сессия младше TTL ротируется как раньше (регрессия на TTL-проверку)."""
    data = register(client, invite)
    sess = DeviceSession.objects.get(current_hash=DeviceSession.h(data["refresh"]))
    DeviceSession.objects.filter(pk=sess.pk).update(
        created_at=timezone.now() - (settings.PN["REFRESH_TTL"] - dt.timedelta(days=1)))
    r = client.post("/api/auth/refresh", {"refresh": data["refresh"]},
                    content_type="application/json")
    assert r.status_code == 200 and r.json()["refresh"]


# ---------- 2. 428 на blind PUT ----------

def _make_item(client, data):
    h = auth(data)
    x = base64.b64encode(b"hello").decode()
    r = client.post("/api/items", {"kind": "note", "body": x},
                    content_type="application/json", **h)
    assert r.status_code == 201
    return r.json(), h, x


def test_put_without_if_match_is_428(client, invite):
    data = register(client, invite)
    it, h, x = _make_item(client, data)
    r = client.put(f"/api/items/{it['id']}", {"body": x},
                   content_type="application/json", **h)
    assert r.status_code == 428
    assert "error" in r.json()
    # тело не тронуто
    assert client.get("/api/items", **h).json()["items"][0]["version"] == 1


def test_put_bad_if_match_still_400_and_stale_409(client, invite):
    data = register(client, invite)
    it, h, x = _make_item(client, data)
    r = client.put(f"/api/items/{it['id']}", {"body": x},
                   content_type="application/json", HTTP_IF_MATCH="abc", **h)
    assert r.status_code == 400
    r = client.put(f"/api/items/{it['id']}", {"body": x},
                   content_type="application/json", HTTP_IF_MATCH="99", **h)
    assert r.status_code == 409 and "server" in r.json()
    r = client.put(f"/api/items/{it['id']}", {"body": x},
                   content_type="application/json", HTTP_IF_MATCH="1", **h)
    assert r.status_code == 200 and r.json()["version"] == 2


# ---------- 3. SSE: revoked-сессия не должна держать стрим ----------

def _sid_of(access: str) -> str:
    return pyjwt.decode(access, settings.SECRET_KEY,
                        algorithms=[settings.PN["JWT_ALG"]])["sid"]


def test_sse_rejects_revoked_session_at_connect(client, invite):
    data = register(client, invite)
    DeviceSession.objects.filter(pk=_sid_of(data["access"])).update(revoked=True)
    r = client.get(f"/api/events?access={data['access']}")
    assert r.status_code == 401


def test_sse_stream_ends_when_session_revoked(client, invite, monkeypatch):
    """Стрим отдаёт hello, потом сессию отзывают — на первом же пинг-такте
    стрим обязан закончиться (event: revoked), а не жить вечно."""
    import asgiref.sync as asy
    data = register(client, invite)
    resp = client.get(f"/api/events?access={data['access']}")
    assert resp.status_code == 200
    sid = _sid_of(data["access"])

    # sync_to_async -> inline (+ ALLOW_ASYNC_UNSAFE): тест-тред и генератор
    # идут на одном SQLite соединении (иначе pytest-транзакция блокирует
    # читателя из пула, а Django рвётся SynchronousOnlyOperation).
    monkeypatch.setenv("DJANGO_ALLOW_ASYNC_UNSAFE", "1")
    def fake_s2a(fn, *a, **kw):
        async def wrapper(*args, **kwargs):
            return fn(*args, **kwargs)
        return wrapper
    monkeypatch.setattr(asy, "sync_to_async", fake_s2a)

    async def fake_wait_for(coro, timeout):
        coro.close()
        raise asyncio.TimeoutError   # мгновенный «пинг-такт» без 25-секундной паузы
    monkeypatch.setattr(asyncio, "wait_for", fake_wait_for)

    it = resp.streaming_content.__aiter__()
    first = asyncio.run(it.__anext__())
    assert b"event: hello" in first

    DeviceSession.objects.filter(pk=sid).update(revoked=True)

    with pytest.raises(StopAsyncIteration):
        while True:
            chunk = asyncio.run(it.__anext__())
            assert b"event: revoked" in chunk


# ---------- 4. register: TOCTOU на инвайта + verifier hex ----------

def test_register_race_second_claimer_gets_409(client, invite, monkeypatch):
    """Симуляция гонки: параллельный register захватил инвайт между
    create_user и условным UPDATE. Условный UPDATE (used_by IS NULL) обязан
    дать 409 и откатить созданного пользователя."""
    from core.models import UserManager
    orig = UserManager.create_user

    def racing(self, *a, **kw):
        u = orig(self, *a, **kw)
        # «победитель гонки» успел захватить инвайт в том же окне
        winner = orig(self, email="winner@example.com", password=PW)
        Invite.objects.filter(pk=invite.pk).update(used_by=winner)
        return u

    monkeypatch.setattr(UserManager, "create_user", racing)
    r = client.post("/api/auth/register", {
        "inviteCode": invite.code, "email": "race@example.com",
        "password": PW, "deviceName": "n", "platform": ""},
        content_type="application/json")
    assert r.status_code == 409
    assert "error" in r.json()
    # транзакция откачена — пользователь не создан
    assert not User.objects.filter(email="race@example.com").exists()


def test_register_bad_verifier_hex_is_400(client, invite):
    for bad in ("zz" * 24, "abc", "ab" * 23 + "g1"):
        r = client.post("/api/auth/register", {
            "inviteCode": invite.code, "email": "vh@example.com",
            "password": PW, "verifier": bad}, content_type="application/json")
        assert r.status_code == 400, (bad, r.json())
        assert "error" in r.json()
    assert not User.objects.filter(email="vh@example.com").exists()


def test_register_good_verifier_hex_ok(client, invite):
    r = client.post("/api/auth/register", {
        "inviteCode": invite.code, "email": "vg@example.com",
        "password": PW, "verifier": "ab" * 24}, content_type="application/json")
    assert r.status_code == 201
    assert bytes(User.objects.get(email="vg@example.com").verifier) == bytes.fromhex("ab" * 24)


# ---------- 5. password policy ----------

WEAK = "password1234"   # 12 символов, но common — проходил мимо min_length=12

def test_register_rejects_common_password(client, invite):
    r = client.post("/api/auth/register", {
        "inviteCode": invite.code, "email": "weak@example.com",
        "password": WEAK}, content_type="application/json")
    assert r.status_code == 400
    assert "error" in r.json()
    assert not User.objects.filter(email="weak@example.com").exists()


def test_recovery_reset_rejects_common_password(client, invite):
    kit_user(client, invite)
    r = client.post("/api/auth/recovery-reset", {
        "email": EMAIL, "keycheck": keycheck(EMAIL),
        "password": WEAK, "kdfParams": NEW_KDF, "verifier": NEW_VERIFIER_HEX},
        content_type="application/json")
    assert r.status_code == 400
    assert "error" in r.json()
    # пароль не изменён
    assert User.objects.get(email=EMAIL).check_password(PW)
    # сильный пароль по-прежнему проходит
    r = client.post("/api/auth/recovery-reset", {
        "email": EMAIL, "keycheck": keycheck(EMAIL),
        "password": NEW_PW, "kdfParams": NEW_KDF, "verifier": NEW_VERIFIER_HEX},
        content_type="application/json")
    assert r.status_code == 200
