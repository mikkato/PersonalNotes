"""Read-инструменты поверх FakeDisk+кэша: pull, list, get, tags/folders,
search (рус/эмодзи), фильтры, includeTrashed."""
import pytest
from mcp.server.fastmcp.exceptions import ToolError

from pncore.crypto import mk_from_password, seal_note
from pncore.sync import ulid

from conftest import ACCOUNT, PW, MK, seal_tagfolder, seed_disk
from pnmcp import tools

NOTE_RU = "01READN0TE0000000000000A00"
NOTE_2 = "01READN0TE0000000000000B00"
NOTE_TR = "01READN0TE0000000000000C00"
TAG1 = "01READTAGX0000000000000100"
FOLDER1 = "01READF08DER00000000001000"

assert MK == mk_from_password(ACCOUNT, PW)


def _note_env(iid, text, tags=(), folderId=None, deleted=False, title=None):
    meta = {"title": title or text.split("\n")[0], "tags": list(tags),
            "pinned": False, "folderId": folderId, "markdown": True,
            "deleted": deleted, "trashedAt": None}
    return seal_note(iid, MK, text, meta)


def seed_read(disk):
    seed_disk(disk, [
        {"id": FOLDER1, "kind": "folder",
         "body": seal_tagfolder(FOLDER1, MK, "Рабочее 📁", 0)},
        {"id": TAG1, "kind": "tag",
         "body": seal_tagfolder(TAG1, MK, "важно", 1)},
        {"id": NOTE_RU, "kind": "note",
         "body": _note_env(NOTE_RU,
                           "Привет мир 🌍\nвторая строка про квантовые серверы",
                           tags=["важно"], folderId=FOLDER1),
         "openMeta": {"deleted": False, "folderOpenId": FOLDER1}},
        {"id": NOTE_2, "kind": "note", "body": _note_env(NOTE_2, "second note plain text")},
        {"id": NOTE_TR, "kind": "note",
         "body": _note_env(NOTE_TR, "coroutine internals", deleted=True),
         "openMeta": {"deleted": True}},
    ])


def test_first_pull_list_and_get(session, disk):
    seed_read(disk)
    items = tools.list_notes(session)
    ids = [i["id"] for i in items]
    assert NOTE_RU in ids and NOTE_2 in ids
    assert NOTE_TR not in ids                     # trashed excluded by default
    item = next(i for i in items if i["id"] == NOTE_RU)
    assert item["title"] == "Привет мир 🌍"
    assert item["tags"] == ["важно"] and item["folderId"] == FOLDER1
    assert item["version"] == 1 and item["deleted"] is False

    note = tools.get_note(session, NOTE_RU)
    assert "квантовые серверы" in note["text"]
    assert note["trashedAt"] is None
    assert set(note) >= {"id", "text", "title", "tags", "pinned", "folderId",
                         "markdown", "deleted", "trashedAt", "version",
                         "updatedAt"}


def test_get_note_bad_id_and_missing(session, disk):
    seed_read(disk)
    try:
        tools.get_note(session, "not-a-ulid")
        assert False, "ToolError expected"
    except ToolError as e:
        assert "bad id" in str(e)
    try:
        tools.get_note(session, ulid())
        assert False, "ToolError expected"
    except ToolError as e:
        assert "not found" in str(e)


def test_list_tags_folders(session, disk):
    seed_read(disk)
    tags = tools.list_tags(session)
    folders = tools.list_folders(session)
    t = next(x for x in tags if x["id"] == TAG1)
    assert t["name"] == "важно" and t["index"] == 1 and t["noteCount"] == 1
    f = next(x for x in folders if x["id"] == FOLDER1)
    assert f["name"] == "Рабочее 📁" and f["noteCount"] == 1


def test_search_russian_and_snippet(session, disk):
    seed_read(disk)
    hits = tools.search_notes(session, "квантовые")
    assert [h["id"] for h in hits] == [NOTE_RU]
    assert hits[0]["snippet"] and "квантовые" in hits[0]["snippet"]
    assert hits[0]["score"] > 0
    assert tools.search_notes(session, "coroutine") == []   # trashed excluded


def test_filters_and_trash(session, disk):
    seed_read(disk)
    by_folder = tools.list_notes(session, folderId=FOLDER1)
    assert [i["id"] for i in by_folder] == [NOTE_RU]
    by_tag = tools.list_notes(session, tag="важно")
    assert [i["id"] for i in by_tag] == [NOTE_RU]
    assert NOTE_TR not in [i["id"] for i in tools.list_notes(session)]
    with_tr = tools.list_notes(session, includeTrashed=True)
    assert NOTE_TR in [i["id"] for i in with_tr]
    sort_title = tools.list_notes(session, sort="title")
    assert sort_title[0]["title"] >= sort_title[-1]["title"]


# ---- MAJOR-2: FTS5-синтаксис в запросе не роняет search ----

MALFORMED = ['a"b', "AND", '"', "plain* OR *", 'не"вложенные"кавычки',
             "NEAR/a b", "^caret", "plain OR", "AND AND", "plain\"\"", 'plain"text"']


@pytest.mark.parametrize("q", MALFORMED)
def test_search_malformed_queries_never_crash(session, disk, q):
    seed_read(disk)
    res = tools.search_notes(session, q)     # без исключения; список или пусто
    assert isinstance(res, list)
    # когда все слова уродливого запроса есть в корпусе — он находится как литералы
    if q in ('plain""', 'plain"text"'):
        assert [h["id"] for h in res] == [NOTE_2]


def test_search_sanitizer_quote_literal():
    from pnmcp.cache import sanitize_fts_query
    assert sanitize_fts_query('a"b') == '"a" AND "b"'
    assert sanitize_fts_query('say "hi"') == '"say" AND "hi"'
    assert sanitize_fts_query("quant* OR *") == '"quant" AND "OR"'
    assert sanitize_fts_query('a"b"c') == '"a" AND "b" AND "c"'
    assert sanitize_fts_query("привет мир") == '"привет" AND "мир"'
    assert sanitize_fts_query('"*"') == ""       # только синтаксис -> пусто
