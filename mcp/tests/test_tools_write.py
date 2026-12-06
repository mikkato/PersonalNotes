"""Write-инструменты поверх FakeDisk: plaintext не уходит на диск в открытом
виде; create/update/trash/restore; конкурентная правка двух узлов мержится без
потери правок; scope-гейт до любого обращения к Диску."""
import pytest
from mcp.server.fastmcp.exceptions import ToolError

from pncore.crypto import mk_from_password, unseal_note
from pncore.disk import parse_container

from conftest import MK, FakeDisk, make_disk_client, make_session
from pnmcp import tools

ITEM = "01WR1TETEST0000000000000A0"


def _disk_plaintext_leaks(disk: FakeDisk, needle: str) -> bool:
    """В контейнере на Диске нет открытого plaintext (ни в ciphertext, ни в
    openMeta JSON контейнера)."""
    if disk.data is None:
        return False
    if needle.encode() in disk.data:
        return True
    import json
    try:
        doc = parse_container(disk.data, MK)
    except Exception:  # noqa: BLE001
        return False
    return needle in json.dumps([i.get("openMeta", {}) for i in doc["items"]],
                                ensure_ascii=False)


def _disk_items(disk: FakeDisk) -> dict:
    return {i["id"]: i for i in parse_container(disk.data, MK)["items"]}


def test_create_note_encrypted_roundtrip(session, disk):
    res = tools.create_note(session, "заголовок 🔥\nтело заметки секретное",
                            tags=["тест"])
    assert res["version"] == 1 and len(res["id"]) == 26
    assert res["title"] == "заголовок 🔥"
    assert not _disk_plaintext_leaks(disk, "секретное")
    assert not _disk_plaintext_leaks(disk, "заголовок")
    note = tools.get_note(session, res["id"])
    assert "секретное" in note["text"]
    assert note["tags"] == ["тест"]


def test_update_text_append_tags_folder(session, disk):
    res = tools.create_note(session, "первая\nвторая", folderId=None)
    iid = res["id"]
    r = tools.update_note(session, iid, text="новая первая\nконец")
    assert r["version"] == 2
    assert tools.get_note(session, iid)["text"] == "новая первая\nконец"
    tools.update_note(session, iid, append="дописано")
    assert tools.get_note(session, iid)["text"].endswith("дописано")
    tools.update_note(session, iid, tags=["a", "b"], pinned=True)
    n = tools.get_note(session, iid)
    assert n["tags"] == ["a", "b"] and n["pinned"] is True
    try:
        tools.update_note(session, iid)   # ничего не меняем
        assert False
    except ToolError as e:
        assert "nothing to change" in str(e)
    try:
        tools.update_note(session, iid, text="x", append="y")
        assert False
    except ToolError as e:
        assert "exclusive" in str(e)


def test_trash_restore_meta_and_openmeta(session, disk):
    iid = tools.create_note(session, "trash me")["id"]
    r = tools.trash_note(session, iid)
    assert r["deleted"] is True
    # sealedMeta.deleted/trashedAt + openMeta.deleted — обе (§5.2)
    on_disk = _disk_items(disk)[iid]
    text, meta = unseal_note(iid, MK, on_disk["body"])
    assert meta["deleted"] is True and meta["trashedAt"]
    assert on_disk["openMeta"]["deleted"] is True
    assert iid not in [i["id"] for i in tools.list_notes(session)]
    r = tools.restore_note(session, iid)
    assert r["deleted"] is False
    on_disk = _disk_items(disk)[iid]
    _, meta = unseal_note(iid, MK, on_disk["body"])
    assert meta["deleted"] is False and meta["trashedAt"] is None
    assert on_disk["openMeta"]["deleted"] is False
    assert iid in [i["id"] for i in tools.list_notes(session)]


def test_concurrent_edits_merge_both_sides(disk, tmp_path):
    """Две правки разных концов одной заметки с разных устройств: pull-merge
    сохраняет обе (disk-режим: 409-петля заменена read-before-write + merge)."""
    s1 = make_session(disk, tmp_path / "c1.db", device="devA")
    iid = tools.create_note(s1, "the quick fox jumps")["id"]

    # s2 подтягивает заметку и правит КОНЕЦ (dirty, без push)
    s2 = make_session(disk, tmp_path / "c2.db", device="devB")
    note = tools.get_note(s2, iid)                      # полный pull
    s2.client.set_note(iid, note["text"] + " lazy dog", {
        "title": note["title"], "tags": note["tags"], "pinned": note["pinned"],
        "folderId": note["folderId"], "markdown": note["markdown"],
        "deleted": False, "trashedAt": None})

    # s1 правит НАЧАЛО и пушится раньше
    tools.update_note(s1, iid, text="a quick fox jumps")

    # push s2 (внутри full_sync tools.update_note) -> merge, обе правки живы
    tools.update_note(s2, iid, pinned=True)
    text, meta = unseal_note(iid, MK, _disk_items(disk)[iid]["body"])
    assert "lazy dog" in text, text
    assert "a quick fox" in text, text
    assert meta["pinned"] is True
    s1.cache.close(); s2.cache.close()


def test_hard_delete_on_other_device_removes_from_cache(disk, tmp_path):
    """Tombstone (delete_note) с другого устройства чистит локальный кэш."""
    s1 = make_session(disk, tmp_path / "h1.db", device="devA")
    iid = tools.create_note(s1, "doomed note")["id"]
    s2 = make_session(disk, tmp_path / "h2.db", device="devB")
    assert tools.get_note(s2, iid)["text"] == "doomed note"
    s2.client.delete_note(iid)                            # tombstone
    s2.push()                                             # hard push
    s1.cfg.ttl = 0.0                                      # форсируем pull
    items = tools.list_notes(s1, includeTrashed=True)
    assert iid not in [i["id"] for i in items]
    assert s1.cache.get_note(iid) is None
    s1.cache.close(); s2.cache.close()


def test_scope_gate_blocks_before_disk(disk, tmp_path):
    s = make_session(disk, tmp_path / "gate.db", scopes=("read",))
    n0 = disk.ops
    try:
        tools.create_note(s, "не должна уйти")
        assert False
    except ToolError as e:
        assert "insufficient scope: write" in str(e)
    try:
        tools.update_note(s, ITEM, text="x")
        assert False
    except ToolError as e:
        assert "insufficient scope" in str(e)
    try:
        tools.trash_note(s, ITEM)
        assert False
    except ToolError as e:
        assert "insufficient scope" in str(e)
    assert disk.ops == n0        # ни одного обращения к Диску


def test_disk_offline_surfaces_as_toolerror(session, disk):
    """Сетевой отказ транспорта — в ToolError, не в голый OSError/httpx."""
    disk.offline = True
    with pytest.raises(ToolError) as ei:
        tools.list_notes(session)
    assert "unreachable" in str(ei.value)
    disk.offline = False
    assert tools.list_notes(session) == []


def test_foreign_container_is_toolerror_not_crash(tmp_path):
    """Контейнер под чужим MK: read — ToolError 'vault unreadable', не падение."""
    disk = FakeDisk()
    alien_mk = mk_from_password("someone-else", "pw")  # noqa: S106
    alien = FakeDisk()
    a = make_disk_client(alien, device="alien")
    a.mk = alien_mk
    a.new_note("01FOREIGN00000000000000A0", "чужое", {"title": "чужое"})
    a.sync()
    disk.data = alien.data                    # чужая запись на нашем пути
    s = make_session(disk, tmp_path / "alien.db")
    with pytest.raises(ToolError) as ei:
        tools.list_notes(s)
    assert "vault unreadable" in str(ei.value)
    s.cache.close()
