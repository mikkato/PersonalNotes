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
import types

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


def test_put_without_body_is_400_and_body_untouched(client, invite):
    """RE2026 H3: PUT с корректным If-Match, но без ключа 'body' ранее
    молча затирал cipher_body в пустоту (default=''). Теперь — 400,
    тело и версия не тронуты."""
    data = register(client, invite)
    it, h, x = _make_item(client, data)
    r = client.put(f"/api/items/{it['id']}", {"kind": "note", "openMeta": {"pinned": True}},
                   content_type="application/json", HTTP_IF_MATCH="1", **h)
    assert r.status_code == 400 and r.json()["error"] == "body is required on PUT"
    got = client.get("/api/items", **h).json()["items"][0]
    assert got["version"] == 1 and got["body"] == x
    # openMeta-only при явном текущем body — по-прежнему работает
    r = client.put(f"/api/items/{it['id']}", {"body": x, "openMeta": {"pinned": True}},
                   content_type="application/json", HTTP_IF_MATCH="1", **h)
    assert r.status_code == 200 and r.json()["version"] == 2


def test_item_wire_timestamps_are_utc_z(client, invite):
    """RE2026 H5: клиентский LWW сравнивает updatedAt строково; сервер обязан
    отдавать канонический UTC '...Z' (не '+03:00' от TIME_ZONE=Europe/Moscow)."""
    data = register(client, invite)
    it, h, x = _make_item(client, data)
    for payload in (it, client.get("/api/items", **h).json()["items"][0]):
        assert payload["createdAt"].endswith("Z") and "+03:00" not in payload["createdAt"]
        assert payload["updatedAt"].endswith("Z") and "+03:00" not in payload["updatedAt"]


def test_settings_require_secret_key(monkeypatch):
    """RE2026 H1: без PN_SECRET_KEY settings падает, а не поднимается с
    известным ключом; dev-фолбэк — только при явном PN_DEBUG=1."""
    import importlib

    import pnserver.settings as s
    monkeypatch.delenv("PN_SECRET_KEY", raising=False)
    monkeypatch.setenv("PN_DEBUG", "0")
    with pytest.raises(Exception, match="PN_SECRET_KEY"):
        importlib.reload(s)
    monkeypatch.setenv("PN_DEBUG", "1")
    importlib.reload(s)
    assert s.SECRET_KEY.startswith("dev-insecure")   # dev-ветка жива
    monkeypatch.setenv("PN_SECRET_KEY", "x" * 50)
    monkeypatch.setenv("PN_DEBUG", "0")
    importlib.reload(s)
    assert s.SECRET_KEY == "x" * 50 and s.DEBUG is False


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


def test_revert_without_if_match_is_428(client, invite):
    """MINOR (SECURITY): revert — mutate-операция, If-Match ОБЯЗАТЕЛЕН
    (как PUT): нет заголовка -> 428, тело/версия не тронуты (Flutter шлёт
    If-Match на revert, client.dart:125-128 — клиент менять не нужно)."""
    data = register(client, invite)
    it, h, x = _make_item(client, data)
    r = client.put(f"/api/items/{it['id']}", {"body": x},
                   content_type="application/json", HTTP_IF_MATCH="1", **h)
    assert r.status_code == 200   # версия 2, revision 1 доступна
    r = client.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
                    content_type="application/json", **h)
    assert r.status_code == 428
    assert r.json()["error"] == "If-Match required"
    assert client.get("/api/items", **h).json()["items"][0]["version"] == 2
    # stale If-Match -> 409, корректный -> 200
    r = client.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
                    content_type="application/json", HTTP_IF_MATCH="99", **h)
    assert r.status_code == 409 and "server" in r.json()
    r = client.post(f"/api/items/{it['id']}/revert", {"toVersion": 1},
                    content_type="application/json", HTTP_IF_MATCH="2", **h)
    assert r.status_code == 200 and r.json()["version"] == 3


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


def test_sse_busy_feed_rechecks_session_via_monotonic_gate(client, invite, monkeypatch):
    """MINOR (SECURITY): насыщенный change-фид не доходит до ветки
    TimeoutError — монотонный гейт (>25 c с прошлой проверки) обязан
    пере-проверить сессию на ЛЮБОЙ итерации и оборвать стрим (event: revoked).
    Если гейта нет — до TimeoutError дело не дойдёт никогда, и отзыв
    сессии не будет замечен."""
    import asgiref.sync as asy
    from core import views as V
    data = register(client, invite)
    resp = client.get(f"/api/events?access={data['access']}")
    assert resp.status_code == 200
    _sid_of(data["access"])

    monkeypatch.setenv("DJANGO_ALLOW_ASYNC_UNSAFE", "1")
    # сценарий живости сессии: 1-я проверка — жива, 2-я — отозвана.
    # Интерцептируем именно _session_alive (имя функции из events());
    # hello-запрос Change — это <lambda>, он идёт как есть.
    alive_script = [True, False]
    def fake_s2a(fn, *a, **kw):
        async def wrapper(*args, **kwargs):
            if getattr(fn, "__name__", "") == "_session_alive":
                return alive_script.pop(0)
            return fn(*args, **kwargs)
        return wrapper
    monkeypatch.setattr(asy, "sync_to_async", fake_s2a)

    # busy feed: wait_for мгновенно отдаёт seq — TimeoutError не наступит.
    async def fake_wait_for(coro, timeout):
        coro.close()
        return 1
    monkeypatch.setattr(asyncio, "wait_for", fake_wait_for)

    # часы прыгают на 26 c за итерацию -> монотонный гейт >25 c срабатывает
    # на каждой итерации, даже когда очередь занята.
    state = {"t": 1000.0}
    def jumping():
        state["t"] += 26.0
        return state["t"]
    monkeypatch.setattr(V, "time", types.SimpleNamespace(monotonic=jumping))

    async def consume():
        chunks = []
        it = resp.streaming_content.__aiter__()
        while len(chunks) < 10:          # лимит: без гейта цикл бесконечен
            try:
                chunks.append(await it.__anext__())
            except StopAsyncIteration:
                break
        return chunks

    chunks = asyncio.run(consume())
    assert b"event: hello" in chunks[0]
    assert b"event: change" in chunks[1]        # живая итерация гейт прошла
    assert b"event: revoked" in chunks[2]       # на отзыве — стоп, без пинга
    assert len(chunks) == 3
    assert not alive_script                     # обе проверки реально были


# ---------- 4. register: TOCTOU на инвайта + verifier hex ----------

def test_register_race_second_claimer_gets_403(client, invite, monkeypatch):
    """Симуляция гонки: параллельный register захватил инвайт между
    create_user и условным UPDATE. Условный UPDATE (used_by IS NULL) обязан
    дать единый 403 'invite used or expired' (как обычный использованный
    инвайт — нет oracle на гонку) и откатить созданного пользователя."""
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
    assert r.status_code == 403
    assert r.json()["error"] == "invite used or expired"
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
