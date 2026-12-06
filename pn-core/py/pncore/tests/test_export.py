"""Export/import round-trip тесты (SPEC §2.1) поверх FakeDisk (disk-режим).

Экспорт из live disk-клиента -> импорт в свежий клиент на отдельном FakeDisk ->
слитное состояние (text/tags/folder-name/pinned/markdown) равно оригиналу.
JSON — lossless для полей заметки; golden ENEX сверяется с tests/data/.
"""
import base64
import json
import pathlib
import re

import pytest

from pncore.crypto import (KEY_LEN, NONCE_LEN, VERSION_BYTE, _rand,
                           _x_encrypt, mk_from_password)
from pncore.disk import DiskSyncClient, LocalItem, now_iso
from pncore.export import export_user, import_data, parse_md_note

EMAIL = "export@example.com"
PW = "s3cret-ключ-export"
MK = mk_from_password(EMAIL, PW)

NOTE1 = "01EXP0RTN1TE000000000000A1"
NOTE2 = "01EXP0RTN2TE000000000000B2"
NOTE3 = "01EXP0RTN3TE000000000000C3"
FOLDER = "01EXP0RTF01DER0000000000D4"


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


class FakeDisk:
    """In-memory blob (get/put/sha) — тот же контракт, что YandexDiskTransport."""

    def __init__(self):
        self.data: bytes | None = None

    def get(self):
        return self.data

    def put(self, data):
        self.data = data

    def sha(self):
        import hashlib
        return None if self.data is None else hashlib.sha256(self.data).hexdigest()


def _client(disk: FakeDisk) -> DiskSyncClient:
    return DiskSyncClient(MK, "devA", disk, sleep=lambda s: None)


def seed_source(disk):
    """1 папка + 3 заметки (ru, теги, pinned, markdown-off, pn://-ссылка)."""
    c = _client(disk)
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
    c.snapshot_push()
    return c


def _dirty_folder(iid, name, index):
    return LocalItem(iid, "folder", _seal_tf(iid, name, index), {}, 0, 0,
                     now_iso(), dirty=True)


def _state(client: DiskSyncClient) -> dict:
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
    disk = FakeDisk()
    c = seed_source(disk)
    return disk, c


def test_json_roundtrip_lossless(source, tmp_path):
    disk, c = source
    files = export_user(c, "json")
    (tmp_path / "export.json").write_bytes(files["export.json"])
    data = json.loads(files["export.json"].decode("utf-8"))
    assert {i["id"] for i in data["items"]} == {NOTE1, NOTE2, NOTE3, FOLDER}

    disk2 = FakeDisk()
    c2 = _client(disk2)
    rep = import_data(c2, tmp_path / "export.json", "json")
    c2.snapshot_pull()
    assert rep["ack"]["pushed"] or rep["ack"].get("lost_update") is False
    assert not rep["ack"].get("lost_update")
    assert _state(c2) == _state(c)
    # id сохраняются: ULID из экспорта переезжают 1-в-1
    assert set(c2.items) == set(c.items)


def test_md_roundtrip(source, tmp_path):
    disk, c = source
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

    disk2 = FakeDisk()
    c2 = _client(disk2)
    import_data(c2, md_dir, "md")
    c2.snapshot_pull()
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
    disk, c = source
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

    disk2 = FakeDisk()
    c2 = _client(disk2)
    import_data(c2, imported, "enex")
    c2.snapshot_pull()
    texts = set(_state(c2))
    orig = _state(c)
    # ENEX без папок/pinned: сверяем тексты и теги
    assert set(orig) == texts
    st2 = _state(c2)
    assert st2["Заметка одна\nтекст с [вн. ссылкой](https://x.dev) и ru-словом"]["tags"] == ["важно", "идеи"]  # sorted()


def test_txt_import(tmp_path):
    (tmp_path / "a.txt").write_text("Первый файл\ntxt-заметка", encoding="utf-8")
    (tmp_path / "b.txt").write_text("Second file\nbody", encoding="utf-8")
    disk2 = FakeDisk()
    c2 = _client(disk2)
    import_data(c2, tmp_path, "txt")
    c2.snapshot_pull()
    texts = set(_state(c2))
    assert "Первый файл\ntxt-заметка" in texts and "Second file\nbody" in texts


def test_export_from_items_dir(source, tmp_path):
    """export_user принимает items-dir/export.json (CLI state-путь)."""
    disk, c = source
    files = export_user(c, "json")
    d = tmp_path / "itemsdir"
    d.mkdir()
    (d / "export.json").write_bytes(files["export.json"])
    out = export_user(d, "json")
    assert json.loads(out["export.json"].decode())["items"]


def test_cli_export_roundtrip(source, tmp_path, capsys):
    """pn export --fmt md --source … --out … : арг-парсер и файловые пути
    без сети (--source); сеть CLI (YADISK_TOKEN) здесь не поднимаем."""
    from pncore.cli import main
    disk, c = source
    src_json = tmp_path / "src.json"
    src_json.write_bytes(export_user(c, "json")["export.json"])
    out_dir = tmp_path / "cli-out"
    rc = main(["export", "--fmt", "md", "--source", str(src_json),
               "--out", str(out_dir)])
    assert rc == 0
    assert any(f.suffix == ".md" for f in out_dir.rglob("*.md"))
    printed = json.loads(capsys.readouterr().out.strip())
    assert printed["files"] >= 3
    assert any((out_dir / "рабочее").rglob("*.md"))
