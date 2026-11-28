"""Точка входа MCP-сервера (PAT_MCP_DESIGN §4.3): stdio-обёртка FastMCP.

Чистые инструменты — в pnmcp/tools.py; здесь только @mcp.tool()-обёртки и Session.
"""
from __future__ import annotations

import sys

from mcp.server.fastmcp import FastMCP

from .client import Session
from .config import Config, ConfigError
from . import tools

mcp = FastMCP("personalnotes")

_session: Session | None = None


def _sess() -> Session:
    global _session
    if _session is None:
        raise RuntimeError("session not initialised")
    return _session


@mcp.tool()
def list_notes(limit: int = 50, offset: int = 0, folderId: str | None = None,
               tag: str | None = None, includeTrashed: bool = False,
               sort: str = "updated") -> list[dict]:
    """Список заметок (plaintext из локального кэша): id, title, tags, folderId,
    pinned, markdown, deleted, updatedAt, version."""
    return tools.list_notes(_sess(), limit=limit, offset=offset, folderId=folderId,
                            tag=tag, includeTrashed=includeTrashed, sort=sort)


@mcp.tool()
def search_notes(query: str, limit: int = 20) -> list[dict]:
    """Полнотекстовый поиск (локальный FTS5): id, title, score, snippet."""
    return tools.search_notes(_sess(), query, limit=limit)


@mcp.tool()
def get_note(id: str) -> dict:  # noqa: A002 — имя параметра по контракту §5.1
    """Заметка целиком: text, title, tags, pinned, folderId, markdown, deleted,
    trashedAt, version, updatedAt, published."""
    return tools.get_note(_sess(), id)


@mcp.tool()
def list_tags() -> list[dict]:
    """Теги: id, name, index, noteCount."""
    return tools.list_tags(_sess())


@mcp.tool()
def list_folders() -> list[dict]:
    """Папки: id, name, index, noteCount."""
    return tools.list_folders(_sess())


@mcp.tool()
def create_note(text: str, tags: list[str] | None = None,
                folderId: str | None = None, pinned: bool = False,
                markdown: bool = True) -> dict:
    """Создать заметку (нужен scope write): {id, title, version}."""
    return tools.create_note(_sess(), text, tags=tags, folderId=folderId,
                             pinned=pinned, markdown=markdown)


@mcp.tool()
def update_note(id: str, text: str | None = None,  # noqa: A002
                append: str | None = None, tags: list[str] | None = None,
                pinned: bool | None = None, folderId: str | None = None,
                clearFolder: bool = False) -> dict:
    """Изменить заметку (scopes read+write): {id, version}."""
    return tools.update_note(_sess(), id, text=text, append=append, tags=tags,
                             pinned=pinned, folderId=folderId, clearFolder=clearFolder)


@mcp.tool()
def trash_note(id: str) -> dict:  # noqa: A002
    """Мягко удалить в корзину (scopes read+write): {id, version, deleted:true}."""
    return tools.trash_note(_sess(), id)


@mcp.tool()
def restore_note(id: str) -> dict:  # noqa: A002
    """Восстановить из корзины (scopes read+write): {id, version, deleted:false}."""
    return tools.restore_note(_sess(), id)


@mcp.tool()
def publish_note(id: str, slug: str | None = None) -> dict:  # noqa: A002
    """Опубликовать HTML-снапшот заметки (scope publish):
    {id, slug, url, publishedSlug}. Markdown рендерится клиентски, pn://-ссылки
    на опубликованные заметки конвертируются в /p/<slug>/."""
    return tools.publish_note(_sess(), id, slug=slug)


@mcp.tool()
def unpublish_note(id: str) -> dict:  # noqa: A002
    """Снять публикацию (scope publish): {id, published:false}."""
    return tools.unpublish_note(_sess(), id)


def main() -> None:
    global _session
    try:
        cfg = Config.from_env()
    except ConfigError as e:
        print(f"pnmcp: {e}", file=sys.stderr)   # внятное сообщение (§4.3)
        sys.exit(2)                              # код выхода 2 (§4.3, review NIT-2)
    _session = Session(cfg)
    mcp.run(transport="stdio")


if __name__ == "__main__":
    main()
