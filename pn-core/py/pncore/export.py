"""Export/import пользователя (SPEC §2.1: JSON full / Markdown / ENEX; импорт JSON/MD/ENEX/TXT).

Экспорт берёт расшифрованные items из SyncClient (или из items-директории
JSON-дампа, как пишет pncore.cli) и отдаёт dict {filename: bytes} — caller сам
пишет на диск (единый путь для live-клиента и тестов на MockTransport).

Форматы:
* json  — один файл: все items (note — текст+meta; tag/folder — имя), revisions
          если доступны (SyncClient.list_revisions / revision_body), служебные
          поля с префиксом "_" при импорте отбрасываются -> lossless round-trip
          для полей заметки (text/tags/folder/pinned/markdown).
* md    — папка: <folder>/<ULID> <slug>.md на заметку, YAML front-matter
          (title/tags/folderId/pinned/created/updated); папки — подкаталоги.
* enex — Evernote ENEX (без ресурсов): title=первая строка текста, content —
          XHTML-escaped текст, created/updated ISO, tags.
Импорт: json (round-trip), md (front-matter), enex (title/content→text/tags),
txt (каждый файл — заметка, title=первая строка)."""
from __future__ import annotations

import datetime as _dt
import json
import re
import unicodedata
from pathlib import Path
from typing import Any
from xml.etree import ElementTree as ET
from xml.sax.saxutils import escape as _xesc, unescape as _xunesc

from .crypto import SealError
from .sync import SyncClient, ulid, now_iso

ENEX_VERSION = "1.0"
_ISO_RE = re.compile(r"(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})")


def _iso_compact(iso: str | None) -> str:
    """ISO-8601 -> компактный формат ENEX 'YYYYMMDDTHHMMSSZ' (без ms)."""
    if not iso:
        iso = now_iso()
    d = _dt.datetime.fromisoformat(iso.replace("Z", "+00:00"))
    return d.strftime("%Y%m%dT%H%M%SZ")


def _compact_to_iso(c: str | None) -> str | None:
    if not c:
        return None
    m = _ISO_RE.match(c)
    if not m:
        return None
    return f"{m.group(1)}-{m.group(2)}-{m.group(3)}T{m.group(4)}:{m.group(5)}:{m.group(6)}Z"


# ---------------- sources ----------------

def _items_from_client(client: SyncClient) -> list[dict[str, Any]]:
    """Все items из live-клиента; revisions — если сервер их отдаёт."""
    out: list[dict[str, Any]] = []
    for iid in sorted(client.items):
        it = client.items[iid]
        rec: dict[str, Any] = {"id": iid, "kind": it.kind,
                               "openMeta": dict(it.open_meta or {}),
                               "updatedAt": it.updated_at}
        try:
            if it.kind == "note":
                rec["text"], rec["meta"] = client.get_note(iid)
            else:
                from .crypto import unseal_tagfolder
                tf = unseal_tagfolder(iid, client.mk, it.body)
                rec["name"] = tf.get("name", "")
                rec["index"] = tf.get("index", 0)
        except (SealError, RuntimeError):
            rec["text"], rec["meta"] = None, None      # не наш ключ — помечаем
        rec["revisions"] = _revisions(client, iid)
        out.append(rec)
    return out


def _revisions(client: SyncClient, iid: str) -> list[dict]:
    """Ревизии через GET /revisions (best effort: 404/403 -> [])."""
    try:
        r = client._http.get(f"/api/items/{iid}/revisions",
                             params={"limit": 100},
                             headers=client._headers())
        if r.status_code != 200:
            return []
        versions = [v["version"] for v in r.json().get("revisions", [])]
    except Exception:  # noqa: BLE001
        return []
    out = []
    for v in versions:
        try:
            r = client._http.get(f"/api/items/{iid}/revisions/{v}",
                                 headers=client._headers())
            if r.status_code != 200:
                continue
            d = r.json()
            text, meta = None, None
            try:
                from .crypto import unseal_note
                text, meta = unseal_note(iid, client.mk, d["body"])
            except (SealError, RuntimeError):
                pass
            out.append({"version": d["version"], "createdAt": d.get("createdAt"),
                        "text": text, "meta": meta})
        except Exception:  # noqa: BLE001
            continue
    out.sort(key=lambda x: x["version"])
    return out


def _items_from_dir(dirpath: str | Path) -> list[dict[str, Any]]:
    """Items из items-dir (CLI state) или одного JSON-файла экспорта."""
    p = Path(dirpath)
    if p.is_file():
        data = json.loads(p.read_text(encoding="utf-8"))
    else:
        f = p / "export.json"
        if not f.exists():
            raise ValueError(f"no export.json in {p}")
        data = json.loads(f.read_text(encoding="utf-8"))
    if isinstance(data, dict):          # экспорт-обёртка {version, items:[...]}
        data = data.get("items", [])
    return [dict(r) for r in data]


def _items_from_md_dir(dirpath: str | Path) -> list[dict[str, Any]]:
    out = []
    for f in sorted(Path(dirpath).rglob("*.md")):
        out.append(parse_md_note(f.read_text(encoding="utf-8"),
                                 fallback_created=None))
    return out


_EN_NOTE_RE = re.compile(r"<en-note>(.*)</en-note>", re.DOTALL)


def _items_from_enex(path: str | Path) -> list[dict[str, Any]]:
    root = ET.fromstring(Path(path).read_text(encoding="utf-8"))
    out = []
    for note_el in root.findall("note"):
        raw = note_el.findtext("content") or ""
        # content — XHTML-документ (enml) внутри CDATA; текст — внутри <en-note>.
        # CDATA ET отдаёт как есть, поэтому снимает экранирование _xesc сам.
        m = _EN_NOTE_RE.search(raw)
        text = _xunesc((m.group(1) if m else raw).strip())
        title = note_el.findtext("title") or (text.split("\n", 1)[0] if text else "")
        meta = {"title": title, "tags": [t.text or "" for t in note_el.findall("tag")
                                         if t.text],
                "pinned": False, "folderId": None, "markdown": True,
                "deleted": False, "trashedAt": None}
        out.append({"id": ulid(), "kind": "note", "text": text, "meta": meta,
                    "openMeta": {},
                    "createdAt": _compact_to_iso(note_el.findtext("created")),
                    "updatedAt": _compact_to_iso(note_el.findtext("updated"))})
    return out


# ---------------- exporters ----------------

def _slug(name: str) -> str:
    """Имя файла/подкаталога: unicode-safe (кириллица остаётся),
    whitespace -> '-', не-\\w вырезается, кап 40 симв."""
    s = re.sub(r"\s+", "-", (name or "").strip().lower())
    s = re.sub(r"[^\w\-]", "", s)[:40].strip("-_")
    return s or "note"


def _folder_name(rec: dict, folders: dict[str, str]) -> str:
    fid = (rec.get("meta") or {}).get("folderId") or \
        (rec.get("openMeta") or {}).get("folderOpenId")
    return folders.get(fid, "") if fid else ""


def export_user(source, fmt: str = "json") -> dict[str, bytes]:
    """source — SyncClient | путь к items-dir/export.json.
    Возвращает {имя_файла(с относительным путём): bytes}."""
    if fmt not in ("json", "md", "enex"):
        raise ValueError(f"unknown fmt {fmt!r}")
    if isinstance(source, (str, Path)):
        items = _items_from_dir(source)
    else:
        items = _items_from_client(source)
    if fmt == "json":
        return {"export.json": json.dumps(
            {"version": 1, "exportedAt": now_iso(), "items": items},
            ensure_ascii=False, indent=1).encode("utf-8")}
    if fmt == "md":
        return _export_md(items)
    return {"export.enex": _export_enex(items)}


def _export_md(items: list[dict]) -> dict[str, bytes]:
    folders = {r["id"]: r.get("name", "") for r in items if r["kind"] == "folder"}
    out: dict[str, bytes] = {}
    for rec in items:
        if rec["kind"] != "note" or rec.get("text") is None:
            continue
        meta = rec.get("meta") or {}
        title = meta.get("title") or (rec["text"].split("\n", 1)[0]
                                      if rec["text"] else "")
        fname = f"{rec['id']} {_slug(title)}.md"
        sub = _folder_name(rec, folders)
        rel = f"{_slug(sub)}/{fname}" if sub else fname
        fm = ["---", f"title: {json.dumps(title, ensure_ascii=False)}",
              f"tags: {json.dumps(meta.get('tags') or [], ensure_ascii=False)}",
              f"folderId: {json.dumps(meta.get('folderId'))}",
              f"pinned: {str(bool(meta.get('pinned'))).lower()}",
              f"markdown: {str(bool(meta.get('markdown', True))).lower()}",
              f"created: {rec.get('createdAt') or rec.get('updatedAt') or ''}",
              f"updated: {rec.get('updatedAt') or ''}",
              f"source-id: {rec['id']}", "---", ""]
        out[rel] = ("\n".join(fm) + rec["text"] + "\n").encode("utf-8")
    return out


def _export_enex(items: list[dict]) -> bytes:
    parts = ['<?xml version="1.0" encoding="UTF-8"?>',
             f'<!DOCTYPE en-export SYSTEM "http://xml.evernote.com/pub/evernote-export{ENEX_VERSION}.dtd">',
             f'<en-export export-date="{_iso_compact(None)}" application="PersonalNotes" version="0.1.0">']
    for rec in items:
        if rec["kind"] != "note" or rec.get("text") is None:
            continue
        text = rec["text"]
        title = (text.split("\n", 1)[0] if text else "") or rec["id"]
        meta = rec.get("meta") or {}
        tags = "".join(f"<tag>{_xesc(t)}</tag>" for t in meta.get("tags") or [])
        parts.append(
            "<note><title>" + _xesc(title) + "</title>"
            "<content><![CDATA[<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            "<!DOCTYPE en-note SYSTEM \"http://xml.evernote.com/pub/enml2.dtd\">"
            "<en-note>" + _xesc(text) + "</en-note>]]></content>"
            "<created>" + _iso_compact(rec.get("createdAt") or rec.get("updatedAt")) + "</created>"
            "<updated>" + _iso_compact(rec.get("updatedAt")) + "</updated>"
            + tags + "</note>")
    parts.append("</en-export>")
    return "\n".join(parts).encode("utf-8")


# ---------------- importers ----------------

_FM_RE = re.compile(r"^---\n(?P<fm>.*?\n)---\n?(?P<body>.*)$", re.DOTALL)


def parse_md_note(text: str, fallback_created: str | None = None) -> dict:
    """MD-файл -> item-запись (front-matter key: value, JSON-значения)."""
    fm: dict[str, str] = {}
    body = text
    m = _FM_RE.match(text)
    if m:
        body = m.group("body")
        for line in m.group("fm").splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                fm[k.strip()] = v.strip()

    def _j(key: str, default: Any) -> Any:
        raw = fm.get(key)
        if raw is None or raw == "":
            return default
        try:
            return json.loads(raw)
        except ValueError:
            return raw

    tags = _j("tags", [])
    return {"id": fm.get("source-id") or ulid(), "kind": "note",
            "text": body.rstrip("\n"),
            "meta": {"title": _j("title", body.split("\n", 1)[0] if body else ""),
                     "tags": tags if isinstance(tags, list) else [],
                     "folderId": _j("folderId", None),
                     "pinned": bool(_j("pinned", False)),
                     "markdown": bool(_j("markdown", True)),
                     "deleted": False, "trashedAt": None},
            "openMeta": {},
            "createdAt": fm.get("created") or fallback_created,
            "updatedAt": fm.get("updated") or now_iso()}


def _import_items(items: list[dict], keep_ids: bool = False
                  ) -> tuple[list[dict], dict[str, str], dict[str, str]]:
    """Нормализация записей для импорта; возвращает (notes, old_id->new_id,
    old_id->kind для remap folderId). keep_ids=True (JSON): id переезжают 1-в-1.
    Иначе папки/теги пересоздаются под новыми id (ULID уникальны)."""
    notes: list[dict] = []
    folder_map: dict[str, str] = {}
    kind_map: dict[str, str] = {}
    for rec in items:
        if rec.get("kind", "note") == "note":
            if rec.get("text") is None:
                continue
            notes.append(rec)
        else:
            new = (rec["id"] if keep_ids and _valid_id(rec.get("id"))
                   else ulid())
            folder_map[rec["id"]] = new
            kind_map[rec["id"]] = rec.get("kind", "folder")
    for rec in notes:
        meta = rec.setdefault("meta", {})
        fid = meta.get("folderId")
        if fid in folder_map:
            meta["folderId"] = folder_map[fid]
        om = rec.get("openMeta") or {}
        if om.get("folderOpenId") in folder_map:
            om["folderOpenId"] = folder_map[om["folderOpenId"]]
    return notes, folder_map, kind_map


def import_data(sync_client: SyncClient, source, fmt: str) -> dict:
    """source — путь (файл/директория) или готовые items (list[dict]).
    Создаёт items через sync_client и пушит. Возвращает отчёт push."""
    if isinstance(source, list):
        items = [dict(r) for r in source]
    elif fmt == "md":
        items = _items_from_md_dir(source)
    elif fmt == "enex":
        items = _items_from_enex(source)
    elif fmt == "json":
        items = _items_from_dir(source)
    elif fmt == "txt":
        p = Path(source)
        files = sorted(p.glob("*.txt")) if p.is_dir() else [p]
        items = []
        for f in files:
            text = f.read_text(encoding="utf-8").rstrip("\n")
            items.append({"id": ulid(), "kind": "note", "text": text,
                          "meta": {"title": text.split("\n", 1)[0] if text else "",
                                   "tags": [], "pinned": False, "folderId": None,
                                   "markdown": True, "deleted": False,
                                   "trashedAt": None},
                          "openMeta": {}, "createdAt": None,
                          "updatedAt": now_iso()})
    else:
        raise ValueError(f"unknown fmt {fmt!r}")

    notes, folder_map, kind_map = _import_items(items, keep_ids=(fmt == "json"))
    # сначала папки — (remap'нутые или сохранённые) id
    for rec in items:
        if rec.get("kind") in ("folder", "tag"):
            new_id = folder_map[rec["id"]]
            sync_client.items[new_id] = _new_tagfolder(
                sync_client, new_id, rec.get("name", ""),
                rec.get("index", 0), kind=kind_map.get(rec["id"], "folder"))
    report = {"pushed": [], "merged": [], "conflicted": [], "folders": folder_map}
    for rec in notes:
        meta = dict(rec.get("meta") or {})
        meta.setdefault("title", rec["text"].split("\n", 1)[0] if rec["text"] else "")
        meta.setdefault("tags", [])
        meta.setdefault("pinned", False)
        meta.setdefault("folderId", None)
        meta.setdefault("markdown", True)
        meta.setdefault("deleted", False)
        meta.setdefault("trashedAt", None)
        iid = rec["id"] if _valid_id(rec.get("id")) else ulid()
        om = {"deleted": bool(meta.get("deleted")), "sortKey": "0|" + ulid(),
              "folderOpenId": meta.get("folderId"), "published": False}
        sync_client.new_note(iid, rec["text"], meta, open_meta=om)
        report["pushed"].append(iid)
    rep = sync_client.push()
    report["ack"] = rep
    return report


def _valid_id(x) -> bool:
    AL = set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    return isinstance(x, str) and len(x) == 26 and set(x) <= AL


def _new_tagfolder(client: SyncClient, item_id: str, name: str, index: int,
                   kind: str = "folder"):
    """Собрать tag/folder item (envelope как в PROTOCOL §2) и зарегистрировать
    в модели клиента dirty-строкой (pncore не имеет такого билдера)."""
    import base64
    from .crypto import (KEY_LEN, NONCE_LEN, VERSION_BYTE, _rand, _x_encrypt)
    meta = {"title": name, "tags": [], "pinned": False, "folderId": None,
            "markdown": False, "deleted": False, "trashedAt": None}
    body_bytes = json.dumps({"name": name, "index": index},
                            ensure_ascii=False, separators=(",", ":")).encode()
    meta_bytes = json.dumps(meta, ensure_ascii=False,
                            separators=(",", ":")).encode()
    aad = item_id.encode("ascii")
    dek = _rand(KEY_LEN)
    wn, mn, bn = _rand(NONCE_LEN), _rand(NONCE_LEN), _rand(NONCE_LEN)
    sealed_meta = mn + _x_encrypt(dek, mn, meta_bytes, aad + b"meta")
    sealed_body = bn + _x_encrypt(dek, bn, body_bytes, aad + b"body")
    env = (bytes([VERSION_BYTE]) + len(sealed_meta).to_bytes(24, "big")
           + wn + _x_encrypt(client.mk, wn, dek, aad + b"dek")
           + sealed_meta + sealed_body)
    from .sync import LocalItem
    return LocalItem(item_id, kind, base64.b64encode(env).decode(),
                     {}, 0, 0, now_iso(), dirty=True)
