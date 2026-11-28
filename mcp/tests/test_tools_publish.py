"""Publish/unpublish-инструменты поверх FakeServer (M3, PAT_MCP_DESIGN §5.3):
scope-гейт, md-рендер снапшота (basic md, ru, pn://-конвертация, экранирование
raw HTML), очистка при unpublish, published/publishedSlug в list/get."""
import pytest
from mcp.server.fastmcp.exceptions import ToolError

from pncore.crypto import mk_from_password, seal_note

from conftest import EMAIL, PW, make_session
from pnmcp import tools
from pnmcp.render import render_snapshot, slugify

MK = mk_from_password(EMAIL, PW)

ID1 = f"01PBN1{'0' * 18}A1"      # 26-символьные Crockford-ULID'ы
ID2 = f"01PBN2{'0' * 18}A2"
ID_TGT = f"01TGT0{'0' * 18}A3"
ID_UNK = f"01NKW0{'0' * 18}B7"   # «несуществующая» цель pn://

assert len(ID1) == len(ID2) == len(ID_TGT) == len(ID_UNK) == 26


def _note_env(iid, text, tags=(), deleted=False, title=None):
    meta = {"title": title or text.split("\n")[0], "tags": list(tags),
            "pinned": False, "folderId": None, "markdown": True,
            "deleted": deleted, "trashedAt": None}
    return seal_note(iid, MK, text, meta)


def _pub_session(srv, tmp_path, scopes=("read", "write", "publish")):
    return make_session(srv, tmp_path / "pub.db", scopes=scopes)


def _seed(srv, iid, text, **kw):
    srv.seed(iid, "note", _note_env(iid, text, **kw))


def _srv_published_html(srv, slug):
    return srv.published[slug]["html"]


# ---------------- scope-гейт ----------------

def test_publish_scope_gate_local_no_http(session, srv):
    # дефолтный session: read+write без publish — гейт ДО любого HTTP
    with pytest.raises(ToolError, match="insufficient scope: publish"):
        tools.publish_note(session, ID1)
    with pytest.raises(ToolError, match="insufficient scope: publish"):
        tools.unpublish_note(session, ID1)
    assert srv.requests == 0


def test_publish_server_403_surfaces_error(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "hello")
    srv.deny_publish = True
    with pytest.raises(ToolError, match="insufficient scope"):
        tools.publish_note(session, ID1, slug="x")


def test_publish_bad_id(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    with pytest.raises(ToolError, match="bad id"):
        tools.publish_note(session, "nope")


def test_publish_not_found_and_trashed(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    with pytest.raises(ToolError, match="not found"):
        tools.publish_note(session, ID1)
    _seed(srv, ID2, "in trash", deleted=True)
    with pytest.raises(ToolError, match="trashed"):
        tools.publish_note(session, ID2)


# ---------------- рендер снапшота ----------------

def test_publish_md_basics_and_russian(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "# Привет\n\n**жирный** и `код`\n\n- раз\n- два")
    res = tools.publish_note(session, ID1, slug="ru-note")
    assert res == {"id": ID1, "slug": "ru-note", "url": "/p/ru-note/",
                   "publishedSlug": "ru-note"}
    html = _srv_published_html(srv, "ru-note")
    assert "<h1>Привет</h1>" in html
    assert "<strong>жирный</strong>" in html
    assert "<code>код</code>" in html
    assert "<li>раз</li>" in html and "<li>два</li>" in html


def test_publish_escapes_raw_html(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "<script>alert(1)</script>\n\n<b>не html</b>")
    tools.publish_note(session, ID1, slug="safe")
    html = _srv_published_html(srv, "safe")
    assert "&lt;script&gt;alert(1)&lt;/script&gt;" in html
    assert "<script>" not in html and "<b>" not in html


def test_publish_pn_links_converted_or_stripped(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID_TGT, "target note")
    _seed(srv, ID1, f"Ссылки: [open](pn://{ID_TGT}) и [ghost](pn://{ID_UNK}).")
    # цель опубликована заранее (имитация уже существующей PublishedPage)
    srv.published["tgt-slug"] = {"item": ID_TGT, "html": "<p>t</p>"}
    srv._publish_state(ID_TGT, published=True, slug="tgt-slug")
    tools.publish_note(session, ID1, slug="src")
    html = _srv_published_html(srv, "src")
    assert '<a href="/p/tgt-slug/">open</a>' in html
    assert "ghost" in html
    assert "pn://" not in html          # неопубликованная цель — plain text


def test_publish_default_slug(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "My Great Note!\nbody")
    res = tools.publish_note(session, ID1)
    assert res["slug"] == "my-great-note"
    # кириллический заголовок -> slug пустой -> fallback на id.lower()
    _seed(srv, ID2, "Привет мир\nтело")
    res2 = tools.publish_note(session, ID2)
    assert res2["slug"] == ID2.lower()


def test_publish_slug_clash(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "one")
    _seed(srv, ID2, "two")
    tools.publish_note(session, ID1, slug="dup")
    with pytest.raises(ToolError, match="slug taken"):
        tools.publish_note(session, ID2, slug="dup")


# ---------------- published-состояние и unpublish ----------------

def test_publish_state_in_get_and_list(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "state check")
    assert tools.get_note(session, ID1)["published"] is False
    assert tools.get_note(session, ID1)["publishedSlug"] is None
    tools.publish_note(session, ID1, slug="state")
    note = tools.get_note(session, ID1)
    assert note["published"] is True and note["publishedSlug"] == "state"
    row = next(i for i in tools.list_notes(session) if i["id"] == ID1)
    assert row["published"] is True and row["publishedSlug"] == "state"


def test_unpublish_clears_state(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "to publish")
    tools.publish_note(session, ID1, slug="temp")
    v_pub = session.cache.get_note(ID1)["version"]
    res = tools.unpublish_note(session, ID1)
    assert res == {"id": ID1, "published": False}
    assert srv.published == {}
    note = tools.get_note(session, ID1)
    assert note["published"] is False and note["publishedSlug"] is None
    assert note["version"] == v_pub + 1


def test_republish_moves_slug(srv, tmp_path):
    session = _pub_session(srv, tmp_path)
    _seed(srv, ID1, "moving")
    tools.publish_note(session, ID1, slug="old")
    tools.publish_note(session, ID1, slug="new")
    assert set(srv.published) == {"new"}
    assert tools.get_note(session, ID1)["publishedSlug"] == "new"


# ---------------- render/slugify unit ----------------

def test_render_snapshot_pure():
    html = render_snapshot("[x](pn://" + ID_TGT + ")", {ID_TGT: "s"})
    assert html == '<p><a href="/p/s/">x</a></p>\n'
    html = render_snapshot("[x](pn://" + ID_TGT + ")", {})
    assert html == "<p>x</p>\n"
    assert render_snapshot("<i>&</i>", {}) == "<p>&lt;i&gt;&amp;&lt;/i&gt;</p>\n"


@pytest.mark.parametrize("raw,want", [
    ("My Great Note!", "my-great-note"),
    ("  Hello, World!  ", "hello-world"),
    ("Привет мир", ""),
    ("ünïcode—note", "unicode-note"),
    ("a" * 100, "a" * 64),
    ("---", ""),
    ("", ""),
])
def test_slugify(raw, want):
    assert slugify(raw) == want
