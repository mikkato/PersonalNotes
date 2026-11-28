"""Регресс-тесты на PERF_RELIABILITY.md (A1,A2,A3,A4/B2,B5,B6,B7,B8).

Каждая проверка привязана к находке аудита: N+1-запросы, битые query-параметры,
hard-delete tombstone, reuse-detect refresh-семьи, thread-safe SSE-bus.
"""
import base64
import threading

import pytest
from django.db import connection, OperationalError, transaction
from django.db.migrations.executor import MigrationExecutor
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from core import bus, views
from core.models import (Change, DeviceSession, Invite, Item, User,
                         write_change)
from tests.test_api import PW, register, auth, owner  # noqa: F401 — фикстура owner

pytestmark = pytest.mark.django_db


@pytest.fixture
def invite(owner):
    return Invite.objects.create(created_by=owner,
                                 expires_at=timezone.now() + timezone.timedelta(days=1))


def b64(s: bytes) -> str:
    return base64.b64encode(s).decode()


def make_note(c, h, body=b"x"):
    r = c.post("/api/items", {"kind": "note", "body": b64(body)},
               content_type="application/json", **h)
    assert r.status_code == 201, r.json()
    return r.json()


# ---------- A1: changes без N+1 ----------

def test_changes_feed_query_count_constant(client, invite):
    """A1: страница из 50 изменений — константное число запросов (было 203 на 200)."""
    data = register(client, invite)
    h = auth(data)
    for i in range(50):
        make_note(client, h, f"n{i}".encode())
    with CaptureQueriesContext(connection) as ctx:
        r = client.get("/api/sync/changes?cursor=0&limit=200", **h)
    assert r.status_code == 200
    body = r.json()
    assert len(body["changes"]) == 50
    # 2 запроса на auth (user+session) + 1 feed; допуск — небольшой константный запас
    assert len(ctx.captured_queries) <= 5, \
        [q["sql"] for q in ctx.captured_queries]
    # семантика seq не изменилась: каждый item.seq == seq его change-строки
    for ch in body["changes"]:
        assert ch["item"]["seq"] == ch["seq"]


# ---------- A2: GET /api/items без N+1 ----------

def test_items_list_query_count_constant(client, invite):
    """A2: список из 40 items — константное число запросов (было 204 на 200)."""
    data = register(client, invite)
    h = auth(data)
    for i in range(40):
        make_note(client, h, f"i{i}".encode())
    with CaptureQueriesContext(connection) as ctx:
        r = client.get("/api/items", **h)
    assert r.status_code == 200
    items = r.json()["items"]
    assert len(items) == 40
    assert len(ctx.captured_queries) <= 5, \
        [q["sql"] for q in ctx.captured_queries]
    # seq из annotate(Max) == последней change каждого item
    for it in items:
        assert it["seq"] == Change.objects.filter(item_id=it["id"],
                                                  op="upsert").order_by("-seq")\
            .values_list("seq", flat=True).first()


# ---------- B8: мусорные int-параметры -> 400 ----------

def test_bad_limit_cursor_return_400(client, invite):
    """B8: ?limit=abc / ?cursor=abc / limit(revisions)=abc -> 400, не 500."""
    data = register(client, invite)
    h = auth(data)
    it = make_note(client, h)
    for url in ("/api/sync/changes?cursor=0&limit=abc",
                "/api/sync/changes?cursor=abc",
                f"/api/items/{it['id']}/revisions?limit=abc",
                f"/api/items/{it['id']}/revisions?offset=xyz"):
        r = client.get(url, **h)
        assert r.status_code == 400, url
        assert "error" in r.json(), url
    # отрицательные — клампятся (как min/max раньше), не 500
    assert client.get("/api/sync/changes?cursor=0&limit=-5", **h).status_code == 200


# ---------- B5: hard-delete -> op=delete в change feed ----------

def test_hard_delete_emits_delete_change(client, invite):
    """B5: физическое удаление Item (admin/queryset) пишет tombstone op=delete,
    который переживает исчезновение строки item."""
    data = register(client, invite)
    h = auth(data)
    it = make_note(client, h)
    Item.objects.filter(id=it["id"]).delete()
    r = client.get("/api/sync/changes?cursor=0", **h)
    feed = r.json()["changes"]
    dels = [c for c in feed if c["op"] == "delete"]
    assert len(dels) == 1
    assert dels[0]["item"]["id"] == it["id"]
    # строка change жива без item (SET_NULL), id — из snapshot
    ch = Change.objects.get(seq=dels[0]["seq"])
    assert ch.item_id is None and ch.item_id_snapshot == it["id"]


# ---------- B6: reuse refresh-токента старше previous_hash ----------

def _rotate(client, refresh_token):
    r = client.post("/api/auth/refresh", {"refresh": refresh_token},
                    content_type="application/json")
    assert r.status_code == 200, r.json()
    return r.json()["refresh"]


def test_refresh_replay_older_token_kills_family(client, invite):
    """B6: replay токента на 2 ротации старше -> 401 reuse, СЕМЬЯ revoked
    (раньше — 'unknown refresh', семья выживала)."""
    data = register(client, invite)
    t0 = data["refresh"]
    t1 = _rotate(client, t0)
    t2 = _rotate(client, t1)          # t0 теперь старше previous_hash
    r = client.post("/api/auth/refresh", {"refresh": t0}, content_type="application/json")
    assert r.status_code == 401
    assert "reuse" in r.json()["error"]
    # вся семья мертва: и текущий токен больше не работает
    r = client.post("/api/auth/refresh", {"refresh": t2}, content_type="application/json")
    assert r.status_code == 401
    assert DeviceSession.objects.filter(current_hash=DeviceSession.h(t2),
                                        revoked=True).exists()


def test_refresh_grace_and_normal_flow_preserved(client, invite):
    """B6 regression: штатная ротация + grace-replay ведут себя как раньше."""
    data = register(client, invite)
    t1 = _rotate(client, data["refresh"])
    r = client.post("/api/auth/refresh", {"refresh": data["refresh"]},
                    content_type="application/json")      # replay в grace-окне
    assert r.status_code == 200 and r.json()["refresh"] is None
    t2 = _rotate(client, t1)                              # штатная ротация дальше
    assert t2 != t1
    # семья не убита
    assert not DeviceSession.objects.filter(revoked=True).exists()


# ---------- A4/B2: IMMEDIATE-режим + retry на locked ----------

@pytest.mark.django_db(transaction=True)
def test_sqlite_immediate_transaction_mode(settings):
    """A4: settings содержат transaction_mode=IMMEDIATE, busy_timeout >= 5,
    И Django реально шлёт 'BEGIN IMMEDIATE' при открытии транзакции
    (review MINOR: поведение подтверждено — тест теперь видит его в захвате
    запросов, а не только в конфиге). transaction=True обязателен: под
    внешним atomic() pytest-django внутренний atomic() дал бы SAVEPOINT,
    не BEGIN."""
    opts = settings.DATABASES["default"]["OPTIONS"]
    assert opts.get("transaction_mode") == "IMMEDIATE"
    assert opts.get("timeout", 0) >= 5
    with CaptureQueriesContext(connection) as ctx:
        with transaction.atomic():
            Item.objects.count()
    sqls = [q["sql"] for q in ctx.captured_queries]
    assert any("BEGIN IMMEDIATE" in s.upper() for s in sqls), sqls


def test_retry_on_locked_retries_then_succeeds():
    """A4/B2: retry_on_locked повторяет view на 'database is locked'
    и НЕ трогает другие OperationalError."""
    calls = {"n": 0}

    @views.retry_on_locked
    def flaky():
        calls["n"] += 1
        if calls["n"] < 3:
            raise OperationalError("database is locked")
        return "ok"
    assert flaky() == "ok"
    assert calls["n"] == 3

    @views.retry_on_locked
    def other():
        raise OperationalError("no such table: xyz")
    with pytest.raises(OperationalError):
        other()

    @views.retry_on_locked
    def always():
        raise OperationalError("database is locked")
    with pytest.raises(OperationalError):
        always()      # после 4 попыток исключение наружу


def test_item_detail_wrapped_by_retry():
    """PUT-путь и refresh обёрнуты retry_on_locked (functools.wraps переносит
    __name__/__dict__ api_view: csrf_exempt, cls — маршрут работает как раньше)."""
    for f in (views.item_detail, views.refresh):
        assert getattr(f, "__wrapped__", None) is not None
        assert f.__name__ == getattr(f.__wrapped__, "__name__", f.__name__)
        assert getattr(f, "csrf_exempt", False) is True   # перенесён __dict__ api_view


# ---------- B7: bus.publish из чужого потока будит event loop ----------

def test_bus_publish_from_worker_thread_delivers():
    import asyncio

    async def scenario():
        q = bus.subscribe(424242)
        t = threading.Thread(target=lambda: bus.publish(424242, 7))
        t.start()
        seq = await asyncio.wait_for(q.get(), timeout=2.0)
        t.join()
        bus.unsubscribe(424242, q)
        return seq

    loop = asyncio.new_event_loop()
    try:
        assert loop.run_until_complete(scenario()) == 7
    finally:
        loop.close()


def test_bus_publish_same_loop_still_works():
    import asyncio

    async def scenario():
        q = bus.subscribe(424243)
        bus.publish(424243, 1)
        v = await asyncio.wait_for(q.get(), timeout=1.0)
        bus.unsubscribe(424243, q)
        return v

    loop = asyncio.new_event_loop()
    try:
        assert loop.run_until_complete(scenario()) == 1
    finally:
        loop.close()


# ---------- миграция 0004: reverse безопасен при живых tombstones ----------

@pytest.mark.django_db(transaction=True)
def test_migration_0004_backward_drops_tombstones(settings):
    """Review MINOR: downgrade 0004 на БД с tombstone-строками (item IS NULL)
    обязан пройти: reverse-путь миграции удаляет tombstones ДО возврата
    Change.item к NOT NULL (иначе sqlite-ребилд таблицы падает на NULL).
    Forward-поведение идентично прежнему (RunPython вперёд — noop): после
    повторного forward tombstone-механизм работает как раньше."""
    user = User.objects.create_user(email="mig0004@example.com")
    doomed = Item.objects.create(id="01MIGRATION000000000000A1",
                                 user=user, kind="note", cipher_body=b"x")
    keeper = Item.objects.create(id="01MIGRATION000000000000A2",
                                 user=user, kind="note", cipher_body=b"y")
    write_change(keeper, op="upsert")            # normal row (item NOT NULL)
    doomed_pk = doomed.pk
    doomed.delete()                              # hook -> tombstone
    assert Change.objects.filter(item__isnull=True,
                                 item_id_snapshot=doomed_pk).count() == 1
    keeper_seq = Change.objects.get(item=keeper).seq

    old = [("core", "0003_pat")]
    new = [("core", "0004_perf_reliability")]
    try:
        executor = MigrationExecutor(connection)
        executor.loader.build_graph()
        executor.migrate(old)                    # reverse 0004 при живом tombstone
        # tombstone съеден reverse-хуком, обычная row (item NOT NULL) цела
        assert Change.objects.filter(item__isnull=True).count() == 0
        assert Change.objects.filter(pk=keeper_seq, item=keeper).exists()
        cols = {c.name: c for c in connection.introspection
                .get_table_description(connection.cursor(), "core_change")}
        assert cols["item_id"].null_ok is False  # NOT NULL восстановлен
    finally:
        executor = MigrationExecutor(connection)
        executor.loader.build_graph()
        executor.migrate(new)                    # forward обратно
        executor.loader.build_graph()
    # forward восстановлен: tombstone-путь снова пишет op='delete'
    it2 = Item.objects.create(id="01MIGRATION000000000000A3",
                              user=user, kind="note", cipher_body=b"z")
    it2_pk = it2.pk
    it2.delete()
    assert Change.objects.filter(item__isnull=True, op="delete",
                                 item_id_snapshot=it2_pk).exists()
