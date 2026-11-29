"""Recovery Kit server tests (RECOVERY_KIT_DESIGN §H, server rows).

keycheck/kit_fp считаются вручную через hmac/hashlib (формула D/D3:
HMAC-SHA256(MK, "pn/v1|kit|kcheck|" + lowercase(email))[:16]) — pncore НЕ
импортируется (параллельная работа другого агента).
"""
import base64
import hashlib
import hmac

import pytest
from django.utils import timezone
from core.models import User, Invite, DeviceSession
from tests.test_api import PW, auth

pytestmark = pytest.mark.django_db

EMAIL = "kit@example.com"
MK = bytes(range(32))  # handcrafted master key for tests

NEW_PW = "new-passphrase-42"
NEW_VERIFIER_HEX = "ab" * 24
NEW_KDF = {"m": 65536, "t": 3, "p": 1}


def keycheck(email: str = EMAIL, mk: bytes = MK) -> str:
    msg = ("pn/v1|kit|kcheck|" + email.lower()).encode()
    return hmac.new(mk, msg, hashlib.sha256).digest()[:16].hex()


@pytest.fixture
def owner(db):
    return User.objects.create_superuser("tolmachevme@yandex.ru", PW)


@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner,
                                 expires_at=timezone.now() + timezone.timedelta(days=1))


def reg(client, invite, email=EMAIL, kit_fp_hex=None, password=PW):
    body = {"inviteCode": invite.code, "email": email, "password": password,
            "deviceName": "pixel12", "platform": "android"}
    if kit_fp_hex is not None:
        body["kitFp"] = kit_fp_hex
    return client.post("/api/auth/register", body, content_type="application/json")


def recovery_reset(client, email=EMAIL, keycheck_hex=None, password=NEW_PW,
                   verifier=NEW_VERIFIER_HEX, kdf=None):
    return client.post("/api/auth/recovery-reset", {
        "email": email,
        "keycheck": keycheck_hex if keycheck_hex is not None else keycheck(email),
        "password": password,
        "kdfParams": kdf if kdf is not None else NEW_KDF,
        "verifier": verifier,
    }, content_type="application/json")


def kit_user(client, invite, email=EMAIL):
    """Register with a valid kit fingerprint; returns (response_json, user)."""
    r = reg(client, invite, email=email, kit_fp_hex=keycheck(email))
    assert r.status_code == 201, r.json()
    return r.json(), User.objects.get(email=email)


# ---------- register + kitFp ----------

def test_register_with_and_without_kit_fp(client, invite):
    data, user = kit_user(client, invite)
    assert user.kit_fp == bytes.fromhex(keycheck(EMAIL))
    assert user.kit_created_at is not None and user.kit_updated_at is not None
    # без kitFp — регистрация не ломается, kit_fp остаётся NULL
    r = reg(client, Invite.objects.create(
        created_by=invite.created_by,
        expires_at=timezone.now() + timezone.timedelta(days=1)),
        email="nokits@example.com")
    assert r.status_code == 201
    assert User.objects.get(email="nokits@example.com").kit_fp is None


def test_register_bad_kit_fp_hex_is_400(client, invite):
    for bad in ("deadbeef", "zz" * 16, "ab" * 15 + "g1"):
        r = reg(client, invite, kit_fp_hex=bad)
        assert r.status_code == 400, (bad, r.json())
        assert "error" in r.json()
    assert not User.objects.filter(email=EMAIL).exists()


# ---------- kit-status ----------

def test_kit_status_created(client, invite):
    kit_user(client, invite)
    r = client.get(f"/api/auth/kit-status?email={EMAIL}")
    assert r.status_code == 200
    j = r.json()
    assert j["created"] is True and j["createdAt"]  # ISO-дата
    # case-insensitive email lookup (клиент может прислать любой регистр)
    r2 = client.get(f"/api/auth/kit-status?email={EMAIL.upper()}")
    assert r2.json()["created"] is True


def test_kit_status_false_is_identical(client, invite):
    """User без kit и unknown email дают побайтово равный ответ (no enumeration)."""
    r = reg(client, invite)  # без kitFp -> kit_fp null
    assert r.status_code == 201
    a = client.get(f"/api/auth/kit-status?email={EMAIL}")
    b = client.get("/api/auth/kit-status?email=ghost@nowhere.test")
    assert a.status_code == b.status_code == 200
    assert a.json() == b.json() == {"created": False, "createdAt": None}


# ---------- recovery-reset ----------

def test_recovery_reset_success(client, invite):
    data, user = kit_user(client, invite)
    old_fp = bytes(user.kit_fp)
    # ещё одна сессия, чтобы отозвать не одну
    r = client.post("/api/auth/login", {"email": EMAIL, "password": PW},
                    content_type="application/json")
    assert r.status_code == 200
    r = recovery_reset(client)
    assert r.status_code == 200 and r.json()["ok"] is True
    user.refresh_from_db()
    # пароль заменён (проверка Django-hasher'ом), verifier/kdf_params — из запроса
    assert user.check_password(NEW_PW) and not user.check_password(PW)
    assert bytes(user.verifier) == bytes.fromhex(NEW_VERIFIER_HEX)
    assert user.kdf_params == NEW_KDF
    # ВСЕ DeviceSession отозваны
    assert not DeviceSession.objects.filter(user=user, revoked=False).exists()
    # kit_fp при reset не меняется (D4)
    assert bytes(user.kit_fp) == old_fp
    # старый access-токен мёртв (сессия отозвана)
    assert client.get("/api/items", **auth(data)).status_code in (401, 403)
    # вход новым паролем работает, старым — нет
    r = client.post("/api/auth/login", {"email": EMAIL, "password": NEW_PW},
                    content_type="application/json")
    assert r.status_code == 200
    r = client.post("/api/auth/login", {"email": EMAIL, "password": PW},
                    content_type="application/json")
    assert r.status_code == 401


def test_recovery_reset_wrong_keycheck(client, invite):
    data, user = kit_user(client, invite)
    # ещё одна сессия через login, чтобы было что не отозвать
    assert client.post("/api/auth/login", {"email": EMAIL, "password": PW},
                       content_type="application/json").status_code == 200
    r = recovery_reset(client, keycheck_hex="00" * 16)
    assert r.status_code == 403
    assert r.json() == {"error": "recovery failed"}  # без деталей
    assert DeviceSession.objects.filter(user=user, revoked=False).count() == 2
    # пароль не тронут
    assert User.objects.get(email=EMAIL).check_password(PW)


def test_recovery_reset_unknown_email_identical_403(client, invite):
    kit_user(client, invite)
    mismatch = recovery_reset(client).status_code  # нет — тут верный; берём неверный
    assert mismatch == 200  # sanity: верный keycheck проходит
    # заново: unknown email с произвольным keycheck vs неверный keycheck — один ответ
    fail_unknown = client.post("/api/auth/recovery-reset", {
        "email": "ghost@nowhere.test", "keycheck": "11" * 16,
        "password": NEW_PW, "kdfParams": NEW_KDF, "verifier": NEW_VERIFIER_HEX,
    }, content_type="application/json")
    fail_wrong = client.post("/api/auth/recovery-reset", {
        "email": EMAIL, "keycheck": "22" * 16,
        "password": NEW_PW, "kdfParams": NEW_KDF, "verifier": NEW_VERIFIER_HEX,
    }, content_type="application/json")
    assert fail_unknown.status_code == fail_wrong.status_code == 403
    assert fail_unknown.json() == fail_wrong.json() == {"error": "recovery failed"}


def test_recovery_reset_kit_fp_null(client, invite):
    r = reg(client, invite)  # без kitFp
    assert r.status_code == 201
    r = recovery_reset(client)  # keycheck криптографически «правильный», но kit_fp null
    assert r.status_code == 403
    assert r.json() == {"error": "recovery failed"}


def test_recovery_reset_bad_keycheck_shape(client, invite):
    kit_user(client, invite)
    for bad in ("00" * 15, "zz" * 16):
        r = recovery_reset(client, keycheck_hex=bad)
        assert r.status_code == 403
        assert r.json() == {"error": "recovery failed"}


def test_recovery_reset_wrong_password_too_short(client, invite):
    kit_user(client, invite)
    r = recovery_reset(client, password="short")
    assert r.status_code == 400  # валидация формы — до единого 403


def test_recovery_reset_rate_limited(client, invite):
    """5/час/IP: 6-я попытка -> 429 (попытка считается до проверки keycheck)."""
    kit_user(client, invite)
    codes = [recovery_reset(client, keycheck_hex="%02x" % i + "0" * 30).status_code
             for i in range(6)]
    assert codes[:5] == [403] * 5
    assert codes[5] == 429


# ---------- PUT /api/auth/kit (ротация fingerprint, D6) ----------

def test_kit_rotation(client, invite):
    data, user = kit_user(client, invite)
    old_updated = user.kit_updated_at
    new_fp = keycheck(EMAIL, mk=bytes(reversed(range(32))))
    r = client.put("/api/auth/kit", {"kitFp": new_fp},
                   content_type="application/json", **auth(data))
    assert r.status_code == 200
    user.refresh_from_db()
    assert bytes(user.kit_fp) == bytes.fromhex(new_fp)
    assert user.kit_updated_at >= old_updated
    # recovery теперь ходит новым keycheck, старый больше не валиден
    assert recovery_reset(client, keycheck_hex=keycheck(EMAIL)).status_code == 403
    assert recovery_reset(client, keycheck_hex=new_fp).status_code == 200


def test_kit_rotation_requires_auth_and_strict_hex(client, invite):
    data, _ = kit_user(client, invite)
    assert client.put("/api/auth/kit", {"kitFp": "aa" * 16},
                      content_type="application/json").status_code in (401, 403)
    r = client.put("/api/auth/kit", {"kitFp": "nothex"},
                   content_type="application/json", **auth(data))
    assert r.status_code == 400
