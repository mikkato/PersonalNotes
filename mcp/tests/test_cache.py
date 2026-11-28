"""LocalCache/Session-кэш: инкрементальный pull, op=delete, TTL, пере-открытие (§7.3)."""
from pncore.crypto import mk_from_password, seal_note

from pnmcp.cache import LocalCache

from conftest import EMAIL, PW, make_raw_client, make_session

ITEM1 = "01CACHE00000000000000A1000"
ITEM2 = "01CACHE00000000000000A2000"
META = {"title": "t", "tags": [], "pinned": False, "folderId": None,
        "markdown": True, "deleted": False, "trashedAt": None}


def _env(item_id, text):
    return seal_note(item_id, mk_from_password(EMAIL, PW), text,
                     {**META, "title": text.split("\n")[0]})


def test_incremental_pull_updates_fts_and_removes_deleted(srv, tmp_path):
    srv.seed(ITEM1, "note", _env(ITEM1, "первая строка content"))
    s = make_session(srv, tmp_path / "cache.db")
    s.full_sync()
    assert s.cache.get_note(ITEM1)["text"] == "первая строка content"
    assert s.cache.cursor == srv.seq
    # remote edit -> incremental pull -> cache+FTS updated
    body2 = _env(ITEM1, "обновлённая text строка")
    srv.items[ITEM1] = {**srv.items[ITEM1], "body": body2, "version": 2}
    srv.add_change("upsert", srv.items[ITEM1])
    s.full_sync()
    assert s.cache.get_note(ITEM1)["text"] == "обновлённая text строка"
    hits = s.cache.search("обновлённая")
    assert [h["id"] for h in hits] == [ITEM1]
    assert s.cache.search("первая") == []
    # remote hard-delete (op=delete) -> item removed from cache
    srv.add_change("delete", srv.items[ITEM1])
    s.full_sync()
    assert s.cache.get_note(ITEM1) is None


def test_ttl_second_call_hits_no_network(srv, tmp_path):
    srv.seed(ITEM1, "note", _env(ITEM1, "ttl note"))
    s = make_session(srv, tmp_path / "cache.db", ttl=3600.0)
    s.sync_if_stale()               # first: stale -> pulls
    n = srv.requests
    s.sync_if_stale()               # within TTL: no HTTP
    assert srv.requests == n
    # TTL=0: always stale -> network again
    s.cfg.ttl = 0.0
    s.sync_if_stale()
    assert srv.requests > n


def test_cache_survives_reopen(tmp_path):
    mk = mk_from_password(EMAIL, PW)
    db = tmp_path / "c2.db"
    c = LocalCache(db)
    payload = {"id": ITEM2, "kind": "note", "body": _env(ITEM2, "persist text"),
               "openMeta": {"deleted": False}, "version": 3,
               "updatedAt": "2026-02-02T00:00:00.000Z"}
    c.upsert(payload, mk)
    c.set_cursor(42)
    c.close()
    c2 = LocalCache(db)
    note = c2.get_note(ITEM2)
    assert note["text"] == "persist text" and note["version"] == 3
    assert c2.cursor == 42
    assert [h["id"] for h in c2.search("persist")] == [ITEM2]


# ---- review round 2 ----

ITEM3 = "01CACHE00000000000000A3000"


def _env_meta(item_id, text, **meta_changes):
    return seal_note(item_id, mk_from_password(EMAIL, PW), text,
                     {**META, "title": text.split("\n")[0], **meta_changes})


def test_list_notes_returns_sealed_pinned_and_markdown(srv, tmp_path):
    """MAJOR-1: pinned/markdown живут в sealedMeta — list_notes обязан их читать
    оттуда (не из openMeta) и сортировать pinned-first."""
    srv.seed(ITEM1, "note", _env_meta(ITEM1, "plain older", pinned=False))
    srv.seed(ITEM3, "note", _env_meta(ITEM3, "pinned newer", pinned=True,
                                      markdown=False))
    # закреплённая — МОЛОЖЕ по updatedAt: без pinned-first она была бы первой и
    # проверка порядка не отличалась бы; сделаем закреплённую СТАРШЕЙ по updated
    srv.items[ITEM3] = {**srv.items[ITEM3],
                        "updatedAt": "2025-01-01T00:00:00.000Z"}
    srv.add_change("upsert", srv.items[ITEM3])
    s = make_session(srv, tmp_path / "pin.db")
    s.full_sync()
    # get_note видит pinned/markdown из sealedMeta
    n = s.cache.get_note(ITEM3)
    assert n["pinned"] is True and n["markdown"] is False
    rows = s.cache.list_notes()
    by_id = {r["id"]: r for r in rows}
    assert by_id[ITEM3]["pinned"] is True          # не om.get → False
    assert by_id[ITEM3]["markdown"] is False
    assert by_id[ITEM1]["pinned"] is False
    # pinned-first: закреплённая — первой, несмотря на более старый updatedAt
    assert [r["id"] for r in rows] == [ITEM3, ITEM1]


def test_list_notes_sort_created(srv, tmp_path):
    """MINOR-3: sort='created' сортирует по createdAt сервера, а не по updated."""
    srv.seed(ITEM1, "note", _env(ITEM1, "created later"),
             created="2026-06-01T00:00:00.000Z")
    srv.seed(ITEM3, "note", _env(ITEM3, "created earlier"),
             created="2026-01-01T00:00:00.000Z")
    # updatedAt наоборот: ITEM3 новее — sort='updated' дал бы другой порядок
    srv.items[ITEM3] = {**srv.items[ITEM3],
                        "updatedAt": "2026-12-01T00:00:00.000Z"}
    srv.add_change("upsert", srv.items[ITEM3])
    s = make_session(srv, tmp_path / "created.db")
    s.full_sync()
    by_created = s.cache.list_notes(sort="created")
    assert [r["id"] for r in by_created] == [ITEM1, ITEM3]
    assert by_created[0]["createdAt"] == "2026-06-01T00:00:00.000Z"
    by_updated = s.cache.list_notes(sort="updated")
    assert [r["id"] for r in by_updated] == [ITEM3, ITEM1]


def test_session_restores_cursor_from_cache(srv, tmp_path):
    """MINOR-4: новый Session стартует с cursor из кэша — без перекачки истории."""
    srv.seed(ITEM1, "note", _env(ITEM1, "history note"))
    db = tmp_path / "cur.db"
    s1 = make_session(srv, db)
    s1.full_sync()
    saved = s1.cache.cursor
    assert saved == srv.seq > 0
    s1.cache.close()
    # restart: тот же кэш -> новый Session обязан поднять cursor из meta
    s2 = make_session(srv, db)
    assert s2.client.cursor == saved
    n0 = srv.requests
    s2.full_sync()
    # пустая лента с сохранённого cursor: курсор не откатился, кэш цел
    assert s2.cache.cursor == saved
    assert s2.cache.get_note(ITEM1)["text"] == "history note"
    assert srv.requests > n0  # сам запрос был, но пустой (без полной истории)
    s2.cache.close()
