"""9 чистых MCP-инструментов (PAT_MCP_DESIGN §5). Единая точка тестуемости: server.py
— тонкие @mcp.tool() обёртки над этими функциями. Все ошибки — ToolError(text).

Каждый инструмент перед работой вызывает session.sync_if_stale() (write — полный
sync() безусловно). scope-гейт (§5.4) — в Session.require(), ДО любого HTTP.
"""
from __future__ import annotations

import sqlite3
from contextlib import contextmanager
from typing import Any

import httpx
from mcp.server.fastmcp.exceptions import ToolError

from pncore.sync import ulid, now_iso
from .client import ScopeError, Session
from .render import render_snapshot, slugify

ULID_ALPHABET = set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")


@contextmanager
def _http_errors():
    """Серверные HTTP-ошибы (403 insufficient scope и т.п.) — в ToolError с текстом
    сервера, а не в голый httpx.HTTPStatusError (review MINOR-9)."""
    try:
        yield
    except httpx.HTTPStatusError as e:
        try:
            detail = e.response.json().get("error", "")
        except Exception:  # noqa: BLE001
            detail = ""
        raise ToolError(detail or f"http {e.response.status_code}") from None


def _valid_ulid(s: str) -> bool:
    return isinstance(s, str) and len(s) == 26 and set(s) <= ULID_ALPHABET


def _check_id(item_id: str) -> None:
    if not _valid_ulid(item_id):
        raise ToolError("bad id")


def _gate(session: Session, *scopes: str) -> None:
    try:
        session.require(*scopes)
    except ScopeError as e:
        raise ToolError(str(e)) from None


def _title_of(text: str) -> str:
    return text.split("\n", 1)[0] if text else ""


def _meta_of(cur: dict, **changes: Any) -> dict:
    """sealedMeta (PROTOCOL §2): ключи из changes применяются явно (включая None
    для folderId/trashedAt), остальные наследуются из cur."""
    meta = {"title": cur.get("title", ""), "tags": cur.get("tags", []),
            "pinned": cur.get("pinned", False), "folderId": cur.get("folderId"),
            "markdown": cur.get("markdown", True),
            "deleted": cur.get("deleted", False), "trashedAt": cur.get("trashedAt")}
    meta.update(changes)
    return meta


# ---------------- read (scope: read) ----------------

def list_notes(session: Session, limit: int = 50, offset: int = 0,
               folderId: str | None = None, tag: str | None = None,
               includeTrashed: bool = False, sort: str = "updated") -> list[dict]:
    _gate(session, "read")
    if sort not in ("updated", "created", "title"):
        raise ToolError("bad sort")
    with _http_errors():
        session.sync_if_stale()
    return session.cache.list_notes(limit=limit, offset=offset, folderId=folderId,
                                    tag=tag, includeTrashed=includeTrashed, sort=sort)


def search_notes(session: Session, query: str, limit: int = 20) -> list[dict]:
    _gate(session, "read")
    if not query or not query.strip():
        raise ToolError("empty query")
    with _http_errors():
        session.sync_if_stale()
    try:
        return session.cache.search(query, limit)
    except sqlite3.OperationalError:   # belt-and-braces (review MAJOR-2)
        raise ToolError("bad query") from None


def get_note(session: Session, id: str) -> dict:
    _gate(session, "read")
    _check_id(id)
    with _http_errors():
        session.sync_if_stale()
    note = session.cache.get_note(id)
    if note is None:
        raise ToolError("not found")
    return note


def list_tags(session: Session) -> list[dict]:
    _gate(session, "read")
    with _http_errors():
        session.sync_if_stale()
    return session.cache.list_kind("tag", session.client.mk)


def list_folders(session: Session) -> list[dict]:
    _gate(session, "read")
    with _http_errors():
        session.sync_if_stale()
    return session.cache.list_kind("folder", session.client.mk)


# ---------------- write (scope: write; read+write для update/trash/restore) ----------------

def create_note(session: Session, text: str, tags: list[str] | None = None,
                folderId: str | None = None, pinned: bool = False,
                markdown: bool = True) -> dict:
    _gate(session, "write")
    if folderId is not None:
        _check_id(folderId)
    tags = tags or []
    item_id = ulid()
    meta = _meta_of({}, title=_title_of(text), tags=tags, pinned=pinned,
                    folderId=folderId, markdown=markdown)
    open_meta = {"deleted": False, "sortKey": "0|" + ulid(),
                 "folderOpenId": folderId, "published": False}
    with _http_errors():
        session.full_sync()      # write — безусловно полный sync (§6)
        session.client.new_note(item_id, text, meta, open_meta=open_meta)
        session.client.push()
    session._apply_cache_from([item_id])
    it = session.client.items[item_id]
    return {"id": item_id, "title": meta["title"], "version": it.version}


def update_note(session: Session, id: str, text: str | None = None,
                append: str | None = None, tags: list[str] | None = None,
                pinned: bool | None = None, folderId: str | None = None,
                clearFolder: bool = False) -> dict:
    _gate(session, "read", "write")
    _check_id(id)
    if text is not None and append is not None:
        raise ToolError("text and append are exclusive")
    meta_changes = {"tags": tags, "pinned": pinned}
    has_meta = any(v is not None for v in meta_changes.values()) \
        or folderId is not None or clearFolder
    if text is None and append is None and not has_meta:
        raise ToolError("nothing to change")
    if folderId is not None and clearFolder:
        raise ToolError("folderId and clearFolder are exclusive")
    if folderId is not None:
        _check_id(folderId)
    with _http_errors():
        session.full_sync()
    cur = session.cache.get_note(id)
    if cur is None:
        raise ToolError("not found")
    new_text = cur["text"]
    if text is not None:
        new_text = text
    elif append is not None:
        new_text = cur["text"] + "\n" + append
    new_folder = None if clearFolder else (folderId if folderId is not None
                                           else cur["folderId"])
    meta = _meta_of(cur,
                    title=_title_of(new_text) if (text is not None or append is not None)
                    else cur["title"],
                    tags=tags if tags is not None else cur["tags"],
                    pinned=pinned if pinned is not None else cur["pinned"],
                    folderId=new_folder)
    it = session.client.items[id]
    open_meta = dict(it.open_meta or {})
    open_meta["folderOpenId"] = new_folder
    # openMeta.deleted при update не трогаем (§5.2)
    with _http_errors():
        session.client.set_note(id, new_text, meta, open_meta=open_meta)
        session.client.push()
    session._apply_cache_from([id])
    return {"id": id, "version": session.client.items[id].version}


def _set_trashed(session: Session, id: str, deleted: bool) -> dict:
    _gate(session, "read", "write")
    _check_id(id)
    with _http_errors():
        session.full_sync()
    cur = session.cache.get_note(id)
    if cur is None:
        raise ToolError("not found")
    meta = _meta_of(cur, deleted=deleted,
                    trashedAt=now_iso() if deleted else None)
    it = session.client.items[id]
    open_meta = dict(it.open_meta or {})
    open_meta["deleted"] = deleted
    with _http_errors():
        session.client.set_note(id, cur["text"], meta, open_meta=open_meta)
        session.client.push()
    session._apply_cache_from([id])
    return {"id": id, "version": session.client.items[id].version,
            "deleted": deleted}


def trash_note(session: Session, id: str) -> dict:
    return _set_trashed(session, id, True)


def restore_note(session: Session, id: str) -> dict:
    return _set_trashed(session, id, False)


# ---------------- publish (scope: publish; PAT_MCP_DESIGN §5.3, M3) ----------------

def publish_note(session: Session, id: str, slug: str | None = None) -> dict:
    """Опубликовать read-only HTML-снапшот (SPEC §2.1 /p/<slug>/).

    Текст расшифровывается локально, markdown рендерится клиентски
    (raw HTML экранируется, pn://<id> -> /p/<slug>/ для опубликованных целей,
    иначе — plain text), снимок POST'ится на сервер (scope publish)."""
    _gate(session, "publish")
    _check_id(id)
    with _http_errors():
        session.full_sync()          # publish-подобная запись — полный sync (§6)
    note = session.cache.get_note(id)
    if note is None:
        raise ToolError("not found")
    if note["deleted"]:
        raise ToolError("note is trashed")
    html = render_snapshot(note["text"], session.cache.published_slugs())
    slug = slug or slugify(note["title"] or "", fallback=id.lower())
    http = session.client._http
    with _http_errors():
        r = http.post(f"/api/items/{id}/publish",
                      json={"slug": slug, "snapshotHtml": html},
                      headers=session.client._headers())
        r.raise_for_status()
        url = r.json().get("url", f"/p/{slug}/")
        session.full_sync()          # сервер поднял version/openMeta.published
    return {"id": id, "slug": slug, "url": url,
            "publishedSlug": session.client.items[id].published_slug}


def unpublish_note(session: Session, id: str) -> dict:
    """Снять публикацию (DELETE /api/items/<id>/publish, scope publish)."""
    _gate(session, "publish")
    _check_id(id)
    with _http_errors():
        session.full_sync()
    if session.cache.get_note(id) is None:
        raise ToolError("not found")
    http = session.client._http
    with _http_errors():
        r = http.request("DELETE", f"/api/items/{id}/publish",
                         headers=session.client._headers())
        r.raise_for_status()
        session.full_sync()
    return {"id": id, "published": False}
