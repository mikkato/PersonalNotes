"""Регресс-тесты PERF_RELIABILITY.md для MCP-кэша:
A6 (одна транзакция на пачку upsert; SQL-side ORDER BY/LIMIT в list_notes),
B5 (dirty-строки не пишутся в кэш; hard-delete tombstone из настоящего сервера).
"""
import sqlite3

import pytest
from pncore.crypto import mk_from_password, seal_note

from conftest import EMAIL, PW, make_raw_client, make_session
from pnmcp import tools
from pnmcp.cache import LocalCache

META = {"title": "t", "tags": [], "pinned": False, "folderId": None,
        "markdown": True, "deleted": False, "trashedAt": None}

MK = mk_from_password(EMAIL, PW)


def _env(iid, text, **mc):
    return seal_note(iid, MK, text, {**META, "title": text.split("\n")[0], **mc})


# ---------- A6: batch upsert = один commit ----------

class _CountingConn:
    """Прокси поверх sqlite3.Connection (атрибуты на сам Connection навесить
    нельзя): считаем РЕАЛЬНЫЕ коммиты вместо таймингов (review NIT-7:
    timing-ассерты flaky на Windows WAL). Всё остальное — delegate."""

    def __init__(self, real):
        self._real = real
        self.commits = 0

    def commit(self):
        self.commits += 1
        return self._real.commit()

    def __getattr__(self, name):
        return getattr(self._real, name)


def _counting_conn(c):
    proxy = _CountingConn(c._conn)
    c._conn = proxy
    return proxy


def test_batch_single_commit(tmp_path):
    """Коммит обязан быть РОВНО один на пачку: 60 upsert вне batch() — 60
    коммитов; те же 60 внутри batch() — ровно 1 (счётчик вызовов conn.commit,
    не время)."""
    db = tmp_path / "batch.db"
    c = LocalCache(db)
    counter = _counting_conn(c)
    n = 60
    for i in range(n):
        c.upsert({"id": f"01BATCH00000000000000{i:02d}", "kind": "note",
                  "body": "", "openMeta": {}, "version": 1,
                  "updatedAt": f"2026-01-{(i % 28) + 1:02d}T00:00:00.000Z"})
    assert counter.commits == n              # каждый одиночный upsert коммитит

    counter.commits = 0
    with c.batch():
        for i in range(100, 100 + n):
            c.upsert({"id": f"01BATCH0000000000000{i:03d}", "kind": "note",
                      "body": "", "openMeta": {}, "version": 1,
                      "updatedAt": f"2026-02-{(i % 28) + 1:02d}T00:00:00.000Z"},
                     None)
    assert counter.commits == 1              # пачка = ровно один commit
    c.close()


def test_batch_exception_rolls_back_entire_batch(tmp_path):
    """Review MAJOR: исключение в середине пачки НЕ должен персистить уже
    внесённые items — откатывается вся транзакция."""
    db = tmp_path / "abort.db"
    c = LocalCache(db)
    c.upsert({"id": "01KEEP00000000000000000A0", "kind": "note", "body": "",
              "openMeta": {}, "version": 1,
              "updatedAt": "2026-01-01T00:00:00.000Z"})   # закоммичено до пачки
    with pytest.raises(RuntimeError):
        with c.batch():
            for i in range(5):
                c.upsert({"id": f"01ABORT{i:019d}"[:26], "kind": "note",
                          "body": "", "openMeta": {}, "version": 1,
                          "updatedAt": "2026-01-02T00:00:00.000Z"})
            raise RuntimeError("mid-batch boom")
    assert c.version_of("01ABORT0000000000000000A0") is None  # откатано
    c2 = LocalCache(db)                      # другое соединение — так же
    assert [r["id"] for r in c2.list_notes(limit=50)] == \
        ["01KEEP00000000000000000A0"]
    c.close(); c2.close()


def test_batch_sql_error_rolls_back_entire_batch(tmp_path):
    """SQL-ошибка в середине пачки (не Python-исключение) — тот же полный откат."""
    db = tmp_path / "sqlabort.db"
    c = LocalCache(db)
    with pytest.raises(sqlite3.OperationalError):
        with c.batch():
            c.upsert({"id": "01GOOD00000000000000000A0", "kind": "note",
                      "body": "", "openMeta": {}, "version": 1,
                      "updatedAt": "2026-01-01T00:00:00.000Z"})
            c._conn.execute("INSERT INTO no_such_table VALUES (1)")
    assert c.version_of("01GOOD00000000000000000A0") is None
    c2 = LocalCache(db)
    assert c2.list_notes(limit=10) == []     # персистится пустота, не половина
    # соединение живо: следующая хорошая пачка работает как раньше
    with c.batch():
        c.upsert({"id": "01AFTER0000000000000000A0", "kind": "note", "body": "",
                  "openMeta": {}, "version": 2,
                  "updatedAt": "2026-01-03T00:00:00.000Z"})
    assert LocalCache(db).version_of("01AFTER0000000000000000A0") == 2
    c.close(); c2.close()


def test_batch_commits_at_outermost_exit(tmp_path):
    """Видимость данных — после выхода из внешнего batch(); вложенные не коммитят."""
    db = tmp_path / "nest.db"
    c = LocalCache(db)
    with c.batch():
        with c.batch():
            c.upsert({"id": "01NEST00000000000000000A0", "kind": "note",
                      "body": "", "openMeta": {}, "version": 1,
                      "updatedAt": "2026-01-01T00:00:00.000Z"})
        # внешний уровень ещё не закрыт — читаем из того же соединения: ок
        assert c.version_of("01NEST00000000000000000A0") == 1
    c2 = LocalCache(db)      # отдельное соединение: данные закоммичены
    assert c2.version_of("01NEST00000000000000000A0") == 1
    c.close(); c2.close()


# ---------- A6/rank9: SQL-side сортировка (семантика прежняя) ----------

def _seed_many(srv, n):
    for i in range(n):
        iid = f"01SORT{i:020d}"[:26]
        srv.seed(iid, "note", _env(iid, f"note {i:03d} body"))
        srv.items[iid] = {**srv.items[iid],
                          "updatedAt": f"2026-01-01T00:{i // 60:02d}:{i % 60:02d}.000Z"}
        srv.add_change("upsert", srv.items[iid])


def test_list_notes_sql_order_pagination(tmp_path, srv):
    """LIMIT/OFFSET в SQL: страница 2 не пересекает страницу 1; порядок
    updated DESC сохранён на всей выборке."""
    _seed_many(srv, 30)
    s = make_session(srv, tmp_path / "sort.db")
    s.full_sync()
    p1 = s.cache.list_notes(limit=10, offset=0)
    p2 = s.cache.list_notes(limit=10, offset=10)
    p3 = s.cache.list_notes(limit=10, offset=20)
    ids = [r["id"] for r in p1 + p2 + p3]
    assert len(set(ids)) == 30
    ups = [r["updatedAt"] for r in p1 + p2 + p3]
    assert ups == sorted(ups, reverse=True)
    assert p1[0]["updatedAt"] > p2[0]["updatedAt"] > p3[0]["updatedAt"]
    s.cache.close()


def test_list_notes_pinned_first_sql(tmp_path, srv):
    """pinned из sealedMeta участвует в SQL-сортировке: закреплённая старуха —
    первой, несмотря на LIMIT=1."""
    a = "01PINOLD000000000000000A0"
    b = "01PINNEW000000000000000B0"
    srv.seed(a, "note", _env(a, "pinned but old", pinned=True),
             )
    srv.items[a] = {**srv.items[a], "updatedAt": "2025-01-01T00:00:00.000Z"}
    srv.add_change("upsert", srv.items[a])
    srv.seed(b, "note", _env(b, "fresh unpinned"))
    s = make_session(srv, tmp_path / "pin1.db")
    s.full_sync()
    top = s.cache.list_notes(limit=1)
    assert [r["id"] for r in top] == [a]
    s.cache.close()


def test_list_notes_tag_filter_in_sql(tmp_path, srv):
    a = "01TAGFILT0000000000000A0"
    b = "01TAGFILT0000000000000B0"
    srv.seed(a, "note", _env(a, "with tag", tags=["важно"]))
    srv.seed(b, "note", _env(b, "without tag"))
    s = make_session(srv, tmp_path / "tagf.db")
    s.full_sync()
    rows = s.cache.list_notes(tag="важно")
    assert [r["id"] for r in rows] == [a]
    s.cache.close()


# ---------- B5-minor: dirty не попадает в кэш; tombstone чистит ----------

def test_dirty_not_written_to_cache(tmp_path, srv):
    """Кэш показывает только серверно-подтверждённое: dirty-заметка (создана
    локально, но push ещё не аканут) в кэше отсутствует до ack."""
    s = make_session(srv, tmp_path / "dirty.db")
    iid = "01DIRTYTEST00000000000A0"
    s.client.new_note(iid, "офлайн секрет",
                      {**META, "title": "офлайн секрет"},
                      open_meta={"deleted": False})
    assert s.client.items[iid].dirty
    s._apply_cache({})
    assert s.cache.get_note(iid) is None       # не-ack'нутый plaintext не светит
    s.client.push()
    assert not s.client.items[iid].dirty
    s._apply_cache({})
    assert s.cache.get_note(iid)["text"] == "офлайн секрет"
    s.cache.close()


def test_full_sync_multi_page(srv, tmp_path):
    """Связка pncore.pull(все страницы) x MCP: 450 заметок за один full_sync —
    все в кэше, cursor = tail, FTS ищет последнюю."""
    for i in range(450):
        iid = f"01MULTI{i:019d}"          # ровно 26 символов, без усечения
        srv.seed(iid, "note", _env(iid, f"batch note {i}"))
    s = make_session(srv, tmp_path / "multi.db")
    n0 = srv.requests
    s.full_sync()
    assert srv.requests > n0 + 1               # >1 GET /api/sync/changes
    assert s.cache.cursor == srv.seq
    rows = s.cache.list_notes(limit=500)
    assert len(rows) == 450
    hits = s.cache.search("449", limit=5)
    assert hits and any("batch note 449" in h["snippet"] or "449" in (h["title"] + h["snippet"]) for h in hits)
    s.cache.close()
