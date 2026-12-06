"""Export/import round-trip тесты (SPEC §2.1) поверх M0 FakeServer (MockTransport).

Экспорт из live-клиента -> импорт в свежий клиент на отдельном FakeServer ->
слитное состояние (text/tags/folder-name/pinned/markdown) равно оригиналу.
JSON — lossless для полей заметки; golden ENEX сверяется с tests/data/.
"""
import json
import pathlib
import re

import httpx
import pytest

from pncore.crypto import mk_from_password, seal_note
from pncore.export import (export_user, import_data, parse_md_note)
from pncore.sync import SyncClient, ulid

EMAIL = "export@example.com"
PW = "s3cret-ключ-export"
MK = mk_from_password(EMAIL, PW)

NOTE1 = "01EXP0RTN1TE000000000000A1"
NOTE2 = "01EXP0RTN2TE000000000000B2"
NOTE3 = "01EXP0RTN3TE000000000000C3"
FOLDER = "01EXP0RTF01DER0000000000D4"

import base64
from pncore.crypto import KEY_LEN, NONCE_LEN, VERSION_BYTE, _rand, _x_encrypt


def _seal_tf(iid, name, index):
    meta = {"title": name, "tags": [], "pinned": False, "folderId": None,
            "markdown": False, "deleted": False, "trashedAt": None}
    bb = json.dumps({"name": name, "index": index}, ensure_ascii=False,
                    separators=(",", ":")).encode()
    mb = json.dumps(meta, ensure_ascii=False, separators=(",", ":")).encode()
    aad = iid.encode()
    dek = _rand(KEY_LEN)
    wn, mn, bn = _rand(NONCE_LEN), _rand(NONCE_LEN), _rand(NONCE_LEN)
    env = (bytes([VERSION_BYTE]) + len(mn + _x_encrypt(dek, mn, mb, aad + b"meta")).to_bytes(24, "big")
           + wn + _x_encrypt(MK, wn, dek, aad + b"dek")
           + mn + _x_encrypt(dek, mn, mb, aad + b"meta")
           + bn + _x_encrypt(dek, bn, bb, aad + b"body"))
    return base64.b64encode(env).decode()


class FakeServer:
    """M0 wire shape (как pn-core test_sync): POST/PUT items + changes."""

    def __init__(self):
        self.items = {}
        self.seq = 0
        self.changes = []

    def handle(self, request):
        p = request.url.path
        if p == "/api/items" and request.method == "POST":
            b = json.loads(request.content)
            iid = b["id"]
            if iid in self.items:
                return httpx.Response(409, json={"error": "exists",
                                                 "server": self.items[iid]})
            it = {"id": iid, "kind": b["kind"], "openMeta": b.get("openMeta", {}),
                  "body": b["body"], "version": 1,
                  "createdAt": "2026-02-01T00:00:00.000Z",
                  "updatedAt": "2026-02-01T00:00:00.000Z"}
            self.items[iid] = it
            self.seq += 1
            self.changes.append({"op": "upsert", "seq": self.seq, "item": it})
            return httpx.Response(201, json=it)
        if p.startswith("/api/items/") and request.method == "PUT":
            iid = p.split("/")[3]
            cur = self.items.get(iid)
            b = json.loads(request.content)
            it = {**cur, "body": b["body"],
                  "openMeta": b.get("openMeta", cur["openMeta"]),
                  "version": cur["version"] + 1,
                  "updatedAt": "2026-02-05T00:00:00.000Z"}
            self.items[iid] = it
            self.seq += 1
            self.changes.append({"op": "upsert", "seq": self.seq, "item": it})
            return httpx.Response(200, json=it)
        if p == "/api/sync/changes":
            cursor = int(request.url.params.get("cursor", "0"))
            out = [c for c in self.changes if c["seq"] > cursor][:200]
            nxt = out[-1]["seq"] if out else cursor
            return httpx.Response(200, json={"changes": out, "nextCursor": nxt})
        if p.startswith("/api/items/") and "/revisions" in p:
            return httpx.Response(404, json={"error": "no revisions"})
        raise AssertionError(f"unhandled {request.method} {p}")


def _client(srv) -> SyncClient:
    c = SyncClient("http://test", EMAIL, PW,
                   transport=httpx.MockTransport(srv.handle))
    c.access_token = "tok"
    return c


def seed_source(srv):
    """1 папка + 3 заметки (ru, теги, pinned, markdown-off, pn://-ссылка)."""
    c = _client(srv)
    c.items[FOLDER] = _dirty_folder(FOLDER, "Рабочее", 0)
    m1 = {"title": "Заметка одна", "tags": ["важно", "идеи"], "pinned": True,
          "folderId": FOLDER, "markdown": True, "deleted": False, "trashedAt": None}
    c.new_note(NOTE1, "Заметка одна\nтекст с [вн. ссылкой](https://x.dev) и ru-словом",
               m1, open_meta={"deleted": False, "sortKey": "0|A",
                              "folderOpenId": FOLDER, "published": False})
    m2 = {"title": "Second note", "tags": ["todo"], "pinned": False,
          "folderId": None, "markdown": False, "deleted": False, "trashedAt": None}
    c.new_note(NOTE2, "Second note\nplain <b>text</b> here", m2,
               open_meta={"deleted": False, "sortKey": "0|B",
                          "folderOpenId": None, "published": False})
    m3 = {"title": "Связанная", "tags": [], "pinned": False, "folderId": FOLDER,
          "markdown": True, "deleted": False, "trashedAt": None}
    c.new_note(NOTE3, f"Связанная\nсм. pn://{NOTE1}", m3,
               open_meta={"deleted": False, "sortKey": "0|C",
                          "folderOpenId": FOLDER, "published": False})
    c.push()
    return c


def _dirty_folder(iid, name, index):
    from pncore.sync import LocalItem, now_iso
    return LocalItem(iid, "folder", _seal_tf(iid, name, index), {}, 0, 0,
                     now_iso(), dirty=True)


def _state(client: SyncClient) -> dict:
    """text + ключевые meta + имя папки (folder-id при импорте remap'ится)."""
    names = {}
    for iid, it in client.items.items():
        if it.kind == "folder":
            from pncore.crypto import unseal_tagfolder
            names[iid] = unseal_tagfolder(iid, client.mk, it.body)["name"]
    state = {}
    for iid in sorted(client.items):
        it = client.items[iid]
        if it.kind != "note":
            continue
        text, meta = client.get_note(iid)
        state[text] = {"tags": sorted(meta["tags"]), "pinned": meta["pinned"],
                       "markdown": meta["markdown"],
                       "folder": names.get(meta.get("folderId")),
                       "title": meta["title"]}
    return state


@pytest.fixture()
def source():
    srv = FakeServer()
    c = seed_source(srv)
    return srv, c


def test_json_roundtrip_lossless(source, tmp_path):
    srv, c = source
    files = export_user(c, "json")
    (tmp_path / "export.json").write_bytes(files["export.json"])
    data = json.loads(files["export.json"].decode("utf-8"))
    assert {i["id"] for i in data["items"]} == {NOTE1, NOTE2, NOTE3, FOLDER}

    srv2 = FakeServer()
    c2 = _client(srv2)
    rep = import_data(c2, tmp_path / "export.json", "json")
    c2.pull()
    assert rep["ack"]["pushed"] and not rep["ack"]["conflicted"]
    assert _state(c2) == _state(c)
    # id сохраняются: ULID из экспорта переезжают 1-в-1
    assert set(c2.items) == set(c.items)


def test_md_roundtrip(source, tmp_path):
    srv, c = source
    files = export_user(c, "md")
    # имена: ULID + slug заголовка; заметки в папке — в подкаталоге папки
    names = set(files)
    assert any(n.endswith(f"{NOTE1} заметка-одна.md") for n in names)
    assert any(n.startswith("рабочее/") for n in names)   # folder tree -> subdir
    md_dir = tmp_path / "mdout"
    for rel, blob in files.items():
        f = md_dir / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_bytes(blob)
    assert (md_dir / "рабочее").is_dir()
    assert all("source-id" in b.decode() for b in files.values())

    srv2 = FakeServer()
    c2 = _client(srv2)
    import_data(c2, md_dir, "md")
    c2.pull()
    orig = _state(c)
    got = _state(c2)
    assert set(got) == set(orig)
    for text, md in orig.items():
        gotm = got[text]
        assert gotm["tags"] == md["tags"] and gotm["pinned"] == md["pinned"]
        assert gotm["markdown"] == md["markdown"]


def test_md_frontmatter_parse():
    rec = parse_md_note('---\ntitle: "T\\n"\ntags: ["a", "b"]\nfolderId: null\n'
                        'pinned: true\nmarkdown: false\ncreated: 2026-01-01\n'
                        'updated: 2026-01-02\nsource-id: X\n---\nbody here\n')
    assert rec["text"] == "body here"
    assert rec["meta"]["tags"] == ["a", "b"]
    assert rec["meta"]["pinned"] is True and rec["meta"]["markdown"] is False


def test_enex_roundtrip_and_golden(source, tmp_path):
    srv, c = source
    files = export_user(c, "enex")
    blob = files["export.enex"]
    assert b"<en-export" in blob and b"</en-export>" in blob
    assert "Заметка одна".encode() in blob       # title = первая строка

    # golden: сверка с tests/data/golden.enex после нормализации таймстемпов
    # (now_iso недетерминирован; структура/title/tags/text/порядок — фиксированы)
    def norm(b: bytes) -> bytes:
        # windows-checkout golden.enex приходит с CRLF (core.autocrlf)
        b = b.replace(b"\r\n", b"\n")
        b = re.sub(rb'export-date="[^"]*"', b'export-date="X"', b)
        b = re.sub(rb"<created>[^<]*</created>", b"<created>X</created>", b)
        return re.sub(rb"<updated>[^<]*</updated>", b"<updated>X</updated>", b)

    golden = pathlib.Path(__file__).parent / "data" / "golden.enex"
    assert norm(blob) == norm(golden.read_bytes())
    imported = tmp_path / "golden-copy.enex"
    imported.write_bytes(blob)

    srv2 = FakeServer()
    c2 = _client(srv2)
    import_data(c2, imported, "enex")
    c2.pull()
    texts = set(_state(c2))
    orig = _state(c)
    # ENEX без папок/pinned: сверяем тексты и теги
    assert set(orig) == texts
    st2 = _state(c2)
    assert st2["Заметка одна\nтекст с [вн. ссылкой](https://x.dev) и ru-словом"]["tags"] == ["важно", "идеи"]  # sorted()


def test_txt_import(tmp_path):
    (tmp_path / "a.txt").write_text("Первый файл\ntxt-заметка", encoding="utf-8")
    (tmp_path / "b.txt").write_text("Second file\nbody", encoding="utf-8")
    srv2 = FakeServer()
    c2 = _client(srv2)
    import_data(c2, tmp_path, "txt")
    c2.pull()
    texts = set(_state(c2))
    assert "Первый файл\ntxt-заметка" in texts and "Second file\nbody" in texts


def test_export_from_items_dir(source, tmp_path):
    """export_user принимает items-dir/export.json (CLI state-путь)."""
    srv, c = source
    files = export_user(c, "json")
    d = tmp_path / "itemsdir"
    d.mkdir()
    (d / "export.json").write_bytes(files["export.json"])
    out = export_user(d, "json")
    assert json.loads(out["export.json"].decode())["items"]


def test_cli_export_import_roundtrip(source, tmp_path, monkeypatch, capsys):
    """pn export --fmt md --source … --out … и pn import --fmt … : арг-парсер
    и файловые пути без сети (--source); import живёт на MockTransport-клиенте
    отдельно (сеть CLI здесь не поднимаем)."""
    from pncore.cli import main
    srv, c = source
    src_json = tmp_path / "src.json"
    src_json.write_bytes(export_user(c, "json")["export.json"])
    out_dir = tmp_path / "cli-out"
    rc = main(["export", "--fmt", "md", "--source", str(src_json),
               "--out", str(out_dir)])
    assert rc == 0
    assert any(f.suffix == ".md" for f in out_dir.rglob("*.md"))
    printed = json.loads(capsys.readouterr().out.strip())
    assert printed["files"] >= 3
    # CLI import без сервера не гоняем; файловую часть паркинга — через fmt=md:
    assert any((out_dir / "рабочее").rglob("*.md"))
