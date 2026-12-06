"""LocalCache/Session-кэш поверх FakeDisk: pull-обновления, FTS, tombstones с
чужого устройства, TTL, пере-открытие."""
from pncore.crypto import mk_from_password, seal_note

from pnmcp.cache import LocalCache

from conftest import ACCOUNT, MK, PW, make_disk_client, make_session, seed_disk

ITEM1 = "01CACHE00000000000000A1000"
ITEM2 = "01CACHE00000000000000A2000"
ITEM3 = "01CACHE00000000000000A3000"
META = {"title": "t", "tags": [], "pinned": False, "folderId": None,
        "markdown": True, "deleted": False, "trashedAt": None}

assert MK == mk_from_password(ACCOUNT, PW)


def _env(item_id, text):
    return seal_note(item_id, MK, text, {**META, "title": text.split("\n")[0]})


def _env_meta(item_id, text, **meta_changes):
    return seal_note(item_id, MK, text,
                     {**META, "title": text.split("\n")[0], **meta_changes})


def _remote_edit(disk, item_id, body, version=None, updated=None):
    """Правка «с другого устройства»: читаем контейнер, меняем item, пишем обратно."""
    other = make_disk_client(disk, device="remote")
    other.sync()
    it = other.items[item_id]
    it.body = body
    if updated:
        it.updated_at = updated
    it.dirty = True
    other.snapshot_push()


def test_pull_update_and_remote_hard_delete(disk, tmp_path):
    seed_disk(disk, [{"id": ITEM1, "body": _env(ITEM1, "первая строка content")}])
    s = make_session(disk, tmp_path / "cache.db")
    s.full_sync()
    assert s.cache.get_note(ITEM1)["text"] == "первая строка content"
    # remote edit -> pull -> cache+FTS updated
    _remote_edit(disk, ITEM1, _env(ITEM1, "обновлённая text строка"),
                 updated="2026-01-02T00:00:00.000Z")
    s.cfg.ttl = 0.0
    s.full_sync()
    assert s.cache.get_note(ITEM1)["text"] == "обновлённая text строка"
    hits = s.cache.search("обновлённая")
    assert [h["id"] for h in hits] == [ITEM1]
    assert s.cache.search("первая") == []
    # remote hard-delete (tombstone) -> item removed from cache
    other = make_disk_client(disk, device="remote2")
    other.sync()
    other.delete_note(ITEM1)
    other.snapshot_push()
    s.full_sync()
    assert s.cache.get_note(ITEM1) is None
    s.cache.close()


def test_ttl_second_call_hits_no_network(disk, tmp_path):
    seed_disk(disk, [{"id": ITEM1, "body": _env(ITEM1, "ttl note")}])
    s = make_session(disk, tmp_path / "cache.db", ttl=3600.0)
    s.sync_if_stale()               # first: stale -> pulls
    n = disk.ops
    s.sync_if_stale()               # within TTL: no Disk I/O
    assert disk.ops == n
    # TTL=0: always stale -> disk again
    s.cfg.ttl = 0.0
    s.sync_if_stale()
    assert disk.ops > n
    s.cache.close()


def test_cache_survives_reopen(tmp_path):
    db = tmp_path / "c2.db"
    c = LocalCache(db)
    payload = {"id": ITEM2, "kind": "note", "body": _env(ITEM2, "persist text"),
               "openMeta": {"deleted": False}, "version": 3,
               "updatedAt": "2026-02-02T00:00:00.000Z"}
    c.upsert(payload, MK)
    c.set_cursor(42)
    c.close()
    c2 = LocalCache(db)
    note = c2.get_note(ITEM2)
    assert note["text"] == "persist text" and note["version"] == 3
    assert c2.cursor == 42
    assert [h["id"] for h in c2.search("persist")] == [ITEM2]
    c2.close()


def test_list_notes_returns_sealed_pinned_and_markdown(disk, tmp_path):
    """MAJOR-1: pinned/markdown живут в sealedMeta — list_notes обязан их читать
    оттуда (не из openMeta) и сортировать pinned-first."""
    seed_disk(disk, [
        {"id": ITEM1, "body": _env_meta(ITEM1, "plain older", pinned=False)},
        {"id": ITEM3, "body": _env_meta(ITEM3, "pinned newer", pinned=True,
                                        markdown=False),
         # закреплённая — СТАРШЕ по updatedAt: без pinned-first проверка
         # порядка ничего бы не отличила
         "updatedAt": "2025-01-01T00:00:00.000Z"},
    ])
    s = make_session(disk, tmp_path / "pin.db")
    s.full_sync()
    n = s.cache.get_note(ITEM3)
    assert n["pinned"] is True and n["markdown"] is False
    rows = s.cache.list_notes()
    by_id = {r["id"]: r for r in rows}
    assert by_id[ITEM3]["pinned"] is True          # не om.get → False
    assert by_id[ITEM3]["markdown"] is False
    assert by_id[ITEM1]["pinned"] is False
    # pinned-first: закреплённая — первой, несмотря на более старый updatedAt
    assert [r["id"] for r in rows] == [ITEM3, ITEM1]
    s.cache.close()


def test_list_notes_sort_created(disk, tmp_path):
    """sort='created' сортирует по COALESCE(created_at, updated_at) (в
    disk-режиме created_at сервером не заводится, fallback — updated_at)."""
    seed_disk(disk, [
        {"id": ITEM1, "body": _env(ITEM1, "created later"),
         "updatedAt": "2026-06-01T00:00:00.000Z"},
        {"id": ITEM3, "body": _env(ITEM3, "created earlier"),
         "updatedAt": "2026-01-01T00:00:00.000Z"},
    ])
    s = make_session(disk, tmp_path / "created.db")
    s.full_sync()
    by_created = s.cache.list_notes(sort="created")
    assert [r["id"] for r in by_created] == [ITEM1, ITEM3]
    assert by_created[0]["createdAt"] == "2026-06-01T00:00:00.000Z"
    by_updated = s.cache.list_notes(sort="updated")
    assert [r["id"] for r in by_updated] == [ITEM1, ITEM3]
    s.cache.close()
