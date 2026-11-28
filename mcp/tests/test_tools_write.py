"""Write-инструменты (§5.2/§7.3): plaintext не уходит на сервер; create/update/
trash/restore; 409-merge без потери правок; scope-гейт до любого HTTP."""
import base64
import json

import pytest
from mcp.server.fastmcp.exceptions import ToolError

from pncore.crypto import mk_from_password, unseal_note

from conftest import EMAIL, PW, make_raw_client, make_session
from pnmcp import tools

ITEM = "01WR1TETEST0000000000000A0"


def _server_plaintext_leaks(srv, needle: str) -> bool:
    """Ни один сохранённый body/ack на сервере не содержит plaintext-иглу."""
    for it in srv.items.values():
        raw = base64.b64decode(it["body"])
        if needle.encode() in raw:
            return True
        if needle in json.dumps(it.get("openMeta", {}), ensure_ascii=False):
            return True
    return False


def test_create_note_encrypted_roundtrip(session, srv):
    res = tools.create_note(session, "заголовок 🔥\nтело заметки секретное",
                            tags=["тест"])
    assert res["version"] == 1 and len(res["id"]) == 26
    assert res["title"] == "заголовок 🔥"
    assert not _server_plaintext_leaks(srv, "секретное")
    assert not _server_plaintext_leaks(srv, "заголовок")
    note = tools.get_note(session, res["id"])
    assert "секретное" in note["text"]
    assert note["tags"] == ["тест"]


def test_update_text_append_tags_folder(session, srv):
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


def test_trash_restore_meta_and_openmeta(session, srv):
    iid = tools.create_note(session, "trash me")["id"]
    r = tools.trash_note(session, iid)
    assert r["deleted"] is True
    # sealedMeta.deleted/trashedAt + openMeta.deleted — обе (§5.2)
    text, meta = unseal_note(iid, session.client.mk, srv.items[iid]["body"])
    assert meta["deleted"] is True and meta["trashedAt"]
    assert srv.items[iid]["openMeta"]["deleted"] is True
    assert iid not in [i["id"] for i in tools.list_notes(session)]
    r = tools.restore_note(session, iid)
    assert r["deleted"] is False
    _, meta = unseal_note(iid, session.client.mk, srv.items[iid]["body"])
    assert meta["deleted"] is False and meta["trashedAt"] is None
    assert srv.items[iid]["openMeta"]["deleted"] is False
    assert iid in [i["id"] for i in tools.list_notes(session)]


def test_409_merge_keeps_both_edits(srv, tmp_path):
    """Две правки разных концов одной заметки: после 409-merge обе в тексте (§5.2/PROTOCOL §5)."""
    s1 = make_session(srv, tmp_path / "c1.db")
    iid = tools.create_note(s1, "the quick fox jumps")["id"]

    # s2 подтягивает заметку и правит КОНЕЦ офлайн (dirty, без push)
    s2 = make_session(srv, tmp_path / "c2.db")
    note = tools.get_note(s2, iid)                      # полный pull
    s2.client.set_note(iid, note["text"] + " lazy dog", {
        "title": note["title"], "tags": note["tags"], "pinned": note["pinned"],
        "folderId": note["folderId"], "markdown": note["markdown"],
        "deleted": False, "trashedAt": None})

    # s1 правит НАЧАЛО и пушится раньше
    tools.update_note(s1, iid, text="a quick fox jumps")

    # push s2 (внутри full_sync tools.update_note) -> 409 -> 3-way merge, обе правки живы
    tools.update_note(s2, iid, pinned=True)
    text, meta = unseal_note(iid, mk_from_password(EMAIL, PW), srv.items[iid]["body"])
    assert "lazy dog" in text, text
    assert "a quick fox" in text, text
    assert meta["pinned"] is True
    s1.cache.close(); s2.cache.close()


def test_scope_gate_blocks_before_http(srv, tmp_path):
    s = make_session(srv, tmp_path / "gate.db", scopes=("read",))
    n0 = srv.requests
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
    assert srv.requests == n0        # ни одного запроса к серверу


def test_server_403_surfaces_as_toolerror(srv, tmp_path):
    """MINOR-9: серверный 403 insufficient scope — в ToolError с текстом сервера,
    не в голый httpx.HTTPStatusError."""
    srv.deny_write = True
    s = make_session(srv, tmp_path / "srv403.db")
    with pytest.raises(ToolError) as ei:
        tools.create_note(s, "должна упёрнуться в серверный гейт")
    assert "insufficient scope" in str(ei.value)
    srv.deny_write = False           # после снятия — обычная запись работает
    assert tools.create_note(s, "проходит")["version"] == 1
