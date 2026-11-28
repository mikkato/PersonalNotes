"""Локальный SQLite-кэш pnmcp (PAT_MCP_DESIGN §6).

Plaintext живёт только здесь (SPEC 2.3). Схема ближе к PROTOCOL §6, чем 1-в-1:
ghost/synced_version/dirty живут в памяти SyncClient; кэш — проекция pull/ack.
"""
from __future__ import annotations

import contextlib
import json
import os
import re
import sqlite3
import time
from pathlib import Path
from typing import Any

from pncore.crypto import SealError, unseal_note, unseal_tagfolder

_SCHEMA = """
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS items(
  id TEXT PRIMARY KEY, kind TEXT NOT NULL,
  envelope TEXT NOT NULL,
  open_meta TEXT NOT NULL,
  version INTEGER NOT NULL, updated_at TEXT NOT NULL,
  title TEXT, text TEXT,
  tags TEXT,
  folder_id TEXT, deleted INTEGER NOT NULL DEFAULT 0,
  meta TEXT, created_at TEXT, published_slug TEXT);
CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(id UNINDEXED, title, text);
CREATE INDEX IF NOT EXISTS items_folder ON items(folder_id);
"""

_TOKEN_RE = re.compile(r"\w+", re.UNICODE)


def sanitize_fts_query(query: str) -> str:
    """FTS5-безопасная строка MATCH: только слова, каждое — строковый литерал
    (кавычки удваиваются), склейка AND. Синтаксические символы FTS5 ("*, OR, AND,
    кавычки) теряют спец-силу; пусто — ''. (review MAJOR-2)"""
    tokens = _TOKEN_RE.findall(query or "")
    return " AND ".join('"' + t.replace('"', '""') + '"' for t in tokens)


def _now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + \
        ".%03dZ" % (int(time.time() * 1000) % 1000)


class LocalCache:
    def __init__(self, path: str | Path):
        p = Path(path)
        p.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(str(p))
        self._conn.row_factory = sqlite3.Row
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.executescript(_SCHEMA)
        try:  # миграция для кэшей, созданных до колонки created_at (review MINOR-3)
            self._conn.execute("ALTER TABLE items ADD COLUMN created_at TEXT")
        except sqlite3.OperationalError:
            pass
        try:  # M3: publishedSlug (read-only проекция серверного PublishedPage)
            self._conn.execute("ALTER TABLE items ADD COLUMN published_slug TEXT")
        except sqlite3.OperationalError:
            pass
        try:
            os.chmod(p, 0o600)      # plaintext lives here; POSIX-only
        except OSError:
            pass
        self._depth = 0             # A6: вложенные batch() транзакции сворачиваются в одну

    @contextlib.contextmanager
    def batch(self):
        """A6 (PERF_RELIABILITY): одна SQLite-транзакция на пачку upsert/delete.

        `with conn:` делает commit на КАЖДЫЙ вызов — pull 200 items стоил
        200×fsync (~13 мс/commit на Windows WAL, 2678 ms замер). Внутри batch()
        все upsert/replace_fts_row/delete накапливаются и коммитятся один раз.

        Исключение внутри пачки (review MAJOR: раньше finally коммитил и при
        exception — полуприменённая пачка персистилась) -> на внешнем уровне
        делается rollback: ни один item пачки не переживает ошибку."""
        self._depth += 1
        ok = False
        try:
            yield self
            ok = True
        finally:
            self._depth -= 1
            if self._depth == 0:
                if ok:
                    self._conn.commit()
                else:
                    self._conn.rollback()

    @contextlib.contextmanager
    def _write(self):
        """with-self-idiom, дружащий с batch(): commit только на внешнем уровне,
        rollback на внешнем уровне при исключении (см. batch())."""
        self._depth += 1
        ok = False
        try:
            yield self._conn
            ok = True
        finally:
            self._depth -= 1
            if self._depth == 0:
                if ok:
                    self._conn.commit()
                else:
                    self._conn.rollback()

    def close(self) -> None:
        self._conn.close()

    # ---- meta ----
    @property
    def cursor(self) -> int:
        row = self._conn.execute(
            "SELECT value FROM meta WHERE key='cursor'").fetchone()
        return int(row["value"]) if row else 0

    def set_cursor(self, v: int) -> None:
        self._conn.execute(
            "INSERT INTO meta(key,value) VALUES('cursor',?) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(v),))
        self._conn.commit()

    @property
    def last_sync(self) -> float:
        row = self._conn.execute(
            "SELECT value FROM meta WHERE key='lastSyncAt'").fetchone()
        return float(row["value"]) if row else 0.0

    def touch_sync(self) -> None:
        self._conn.execute(
            "INSERT INTO meta(key,value) VALUES('lastSyncAt',?) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (str(time.time()),))
        self._conn.commit()

    # ---- writes (only from ack/pull, never optimistically) ----
    def upsert(self, item: dict, mk: bytes | None = None) -> None:
        """item — wire-payload {id,kind,body,openMeta,version,updatedAt[,deleted]}.
        Для note/tag/folder дешифруем локально; SealError → строка без plaintext."""
        iid, kind = item["id"], item.get("kind", "note")
        env = item.get("body", "")
        om = item.get("openMeta") or {}
        title = text = None
        meta_json = None
        tags: list[str] = []
        folder_id = om.get("folderOpenId")
        deleted = bool(om.get("deleted", item.get("deleted", False)))
        if mk is not None and env:
            try:
                if kind == "note":
                    text, meta = unseal_note(iid, mk, env)
                    meta_json = json.dumps(meta, ensure_ascii=False)
                    title = meta.get("title") or (text.split("\n", 1)[0] if text else "")
                    tags = meta.get("tags") or []
                    if meta.get("folderId"):
                        folder_id = meta["folderId"]
                    deleted = bool(meta.get("deleted", deleted))
                else:
                    body = unseal_tagfolder(iid, mk, env)
                    title = body.get("name") or ""
            except SealError:
                pass
        with self._write():
            self._conn.execute(
                """INSERT INTO items(id,kind,envelope,open_meta,version,updated_at,
                     title,text,tags,folder_id,deleted,meta,created_at,published_slug)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                   ON CONFLICT(id) DO UPDATE SET
                     kind=excluded.kind, envelope=excluded.envelope,
                     open_meta=excluded.open_meta, version=excluded.version,
                     updated_at=excluded.updated_at, title=excluded.title,
                     text=excluded.text, tags=excluded.tags,
                     folder_id=excluded.folder_id, deleted=excluded.deleted,
                     meta=excluded.meta,
                     published_slug=excluded.published_slug,
                     created_at=COALESCE(excluded.created_at, items.created_at,
                                         excluded.updated_at)""",
                (iid, kind, env, json.dumps(om), int(item.get("version", 0)),
                 item.get("updatedAt", ""), title, text, json.dumps(tags),
                 folder_id, int(deleted), meta_json, item.get("createdAt"),
                 item.get("publishedSlug")))
            if kind == "note":
                self.replace_fts_row(iid, title or "", text or "")

    def delete(self, item_id: str) -> None:
        with self._write():
            self._conn.execute("DELETE FROM items WHERE id=?", (item_id,))
            self._conn.execute("DELETE FROM items_fts WHERE id=?", (item_id,))

    def replace_fts_row(self, item_id: str, title: str, text: str) -> None:
        with self._write():
            self._conn.execute("DELETE FROM items_fts WHERE id=?", (item_id,))
            self._conn.execute(
                "INSERT INTO items_fts(id,title,text) VALUES(?,?,?)",
                (item_id, title, text))

    def version_of(self, item_id: str) -> int | None:
        row = self._conn.execute(
            "SELECT version FROM items WHERE id=?", (item_id,)).fetchone()
        return row["version"] if row else None

    # ---- reads ----
    def get_note(self, item_id: str) -> dict[str, Any] | None:
        row = self._conn.execute(
            "SELECT * FROM items WHERE id=? AND kind='note'", (item_id,)).fetchone()
        if row is None:
            return None
        om = json.loads(row["open_meta"])
        keys = row.keys()
        meta = json.loads(row["meta"]) if ("meta" in keys and row["meta"]) else {}
        return {"id": row["id"], "text": row["text"] or "",
                "title": row["title"] or "",
                "tags": json.loads(row["tags"] or "[]"),
                "pinned": bool(meta.get("pinned", False)),
                "folderId": row["folder_id"],
                "markdown": bool(meta.get("markdown", True)),
                "deleted": bool(row["deleted"]),
                "trashedAt": meta.get("trashedAt"),
                "version": row["version"],
                "updatedAt": row["updated_at"],
                "published": bool(om.get("published", False)),
                "publishedSlug": row["published_slug"] if "published_slug" in keys
                else None}

    def list_notes(self, limit: int = 50, offset: int = 0,
                   folderId: str | None = None, tag: str | None = None,
                   includeTrashed: bool = False,
                   sort: str = "updated") -> list[dict[str, Any]]:
        """A6 (PERF_RELIABILITY): pinned-first + sort-key + LIMIT — в SQL
        (ORDER BY ... LIMIT = 8.4 ms против 178 ms на 20k при Python-сортировке
        всей таблицы). pinned читается из sealedMeta (json_extract), tag — через
        json_each(tags); семантика (pinned-first, DESC по ключу, created=
        COALESCE(created_at, updated_at)) сохранена."""
        sort_col = {"updated": "updated_at", "created": "createdAt",
                    "title": "title"}[sort]
        q = ("SELECT *, COALESCE(created_at, updated_at) AS createdAt, "
             "COALESCE(json_extract(meta, '$.pinned'), 0) AS pinned_sql "
             "FROM items WHERE kind='note'")
        args: list[Any] = []
        if not includeTrashed:
            q += " AND deleted=0"
        if folderId:
            q += " AND folder_id=?"
            args.append(folderId)
        if tag:
            q += " AND EXISTS (SELECT 1 FROM json_each(items.tags) WHERE value=?)"
            args.append(tag)
        q += (f" ORDER BY pinned_sql DESC, COALESCE({sort_col},'') DESC,"
              " id ASC LIMIT ? OFFSET ?")
        args.extend([int(limit), int(offset)])
        rows = self._conn.execute(q, args).fetchall()
        out = []
        for row in rows:
            tags = json.loads(row["tags"] or "[]")
            keys = row.keys()
            meta = json.loads(row["meta"]) if ("meta" in keys and row["meta"]) else {}
            out.append({"id": row["id"],
                        "title": row["title"] or (row["text"] or "").split("\n", 1)[0],
                        "tags": tags, "folderId": row["folder_id"],
                        "pinned": bool(meta.get("pinned", False)),
                        "markdown": bool(meta.get("markdown", True)),
                        "deleted": bool(row["deleted"]),
                        "updatedAt": row["updated_at"],
                        "createdAt": row["createdAt"],
                        "published": bool(json.loads(row["open_meta"] or "{}")
                                         .get("published", False)),
                        "publishedSlug": (row["published_slug"]
                                          if "published_slug" in row.keys()
                                          else None),
                        "version": row["version"]})
        return out

    def search(self, query: str, limit: int = 20) -> list[dict[str, Any]]:
        match = sanitize_fts_query(query)
        if not match:
            return []
        rows = self._conn.execute(
            """SELECT f.id AS id, bm25(items_fts) AS score,
                      snippet(items_fts, 2, '[', ']', '…', 24) AS snippet,
                      i.title AS title
               FROM items_fts f JOIN items i ON i.id = f.id
               WHERE items_fts MATCH ? AND i.deleted=0
               ORDER BY score LIMIT ?""", (match, limit)).fetchall()
        return [{"id": r["id"], "title": r["title"] or "",
                 "score": -r["score"], "snippet": r["snippet"]} for r in rows]

    def published_slugs(self) -> dict[str, str]:
        """id -> slug для всех опубликованных заметок (резолв pn://-ссылок)."""
        rows = self._conn.execute(
            "SELECT id, published_slug FROM items "
            "WHERE published_slug IS NOT NULL").fetchall()
        return {r["id"]: r["published_slug"] for r in rows}

    def list_kind(self, kind: str, mk: bytes | None = None) -> list[dict[str, Any]]:
        """tag/folder items: имя из тела-конверта; noteCount — из кэша."""
        rows = self._conn.execute(
            "SELECT * FROM items WHERE kind=? AND deleted=0", (kind,)).fetchall()
        counts: dict[str, int] = {}
        if kind == "tag":
            for r in self._conn.execute(
                    "SELECT tags FROM items WHERE kind='note' AND deleted=0"):
                for t in json.loads(r["tags"] or "[]"):
                    counts[t] = counts.get(t, 0) + 1
        out = []
        for row in rows:
            name, index = "", 0
            if mk is not None and row["envelope"]:
                try:
                    body = unseal_tagfolder(row["id"], mk, row["envelope"])
                    name, index = body.get("name", ""), body.get("index", 0)
                except SealError:
                    pass
            if kind == "tag":
                count = counts.get(name, 0)
            else:
                count = self._conn.execute(
                    "SELECT COUNT(*) c FROM items WHERE kind='note' AND deleted=0 "
                    "AND folder_id=?", (row["id"],)).fetchone()["c"]
            out.append({"id": row["id"], "name": name, "index": index,
                        "noteCount": count})
        out.sort(key=lambda d: (d["index"], d["name"]))
        return out
