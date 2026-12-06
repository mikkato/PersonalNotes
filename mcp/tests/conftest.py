"""FakeDisk (in-memory blob get/put/sha, паттерн pn-core test_disk) + Session-фикстуры.

Яндекс.Диск не трогаем: мок держает контракт транспорта pncore.disk
(get/put/sha), считает обращения для гейт-тестов и умеет симулировать сетевой
отказ (offline=True).
"""
from __future__ import annotations

import hashlib
import json

import pytest

from pncore.crypto import (KEY_LEN, NONCE_LEN, VERSION_BYTE, _rand, _x_encrypt,
                           mk_from_password)
from pncore.disk import DiskSyncClient
from pncore.disk import LocalItem

from pnmcp.cache import LocalCache
from pnmcp.client import Session
from pnmcp.config import Config

ACCOUNT = "mcp@example.com"      # MK-salt: стабильный аккаунтный id (PN_ACCOUNT)
PW = "s3cret-ключ-mcp"
MK = mk_from_password(ACCOUNT, PW)


def seal_tagfolder(item_id: str, mk: bytes, name: str, index: int,
                   meta: dict | None = None) -> str:
    """Тестовый seal для tag/folder конверта (в pncore seal_tagfolder не нужен)."""
    import base64
    meta = meta or {"title": name, "tags": [], "pinned": False, "folderId": None,
                    "markdown": False, "deleted": False, "trashedAt": None}
    body_bytes = json.dumps({"name": name, "index": index}, ensure_ascii=False,
                            separators=(",", ":")).encode("utf-8")
    meta_bytes = json.dumps(meta, ensure_ascii=False,
                            separators=(",", ":")).encode("utf-8")
    aad = item_id.encode("ascii")
    dek = _rand(KEY_LEN)
    wn, mn, bn = _rand(NONCE_LEN), _rand(NONCE_LEN), _rand(NONCE_LEN)
    sealed_meta = mn + _x_encrypt(dek, mn, meta_bytes, aad + b"meta")
    sealed_body = bn + _x_encrypt(dek, bn, body_bytes, aad + b"body")
    env = (bytes([VERSION_BYTE])
           + len(sealed_meta).to_bytes(24, "big") + wn + _x_encrypt(mk, wn, dek, aad + b"dek")
           + sealed_meta + sealed_body)
    return base64.b64encode(env).decode()


class FakeDisk:
    """Удалённый blob: get/put/sha (контракт pncore.disk) + счётчики операций;
    offline=True — OSError (TransportError-эквивалент) на любом обращении."""

    def __init__(self):
        self.data: bytes | None = None
        self.gets = 0
        self.puts = 0
        self.shas = 0
        self.offline = False

    def _check(self):
        if self.offline:
            raise ConnectionError("disk unreachable")

    def get(self):
        self._check()
        self.gets += 1
        return self.data

    def put(self, data):
        self._check()
        self.puts += 1
        self.data = data

    def sha(self):
        self._check()
        self.shas += 1
        return None if self.data is None else hashlib.sha256(self.data).hexdigest()

    @property
    def ops(self) -> int:
        return self.gets + self.puts + self.shas


def make_disk_client(disk: FakeDisk, device: str = "devA") -> DiskSyncClient:
    return DiskSyncClient(MK, device, disk, sleep=lambda s: None)


def make_session(disk: FakeDisk, cache_path, scopes=("read", "write"),
                 ttl: float = 5.0, device: str = "devA") -> Session:
    cfg = Config(token="yadisk-test-token", account=ACCOUNT, password=PW,
                 device=device, cache_path=cache_path, ttl=ttl,
                 scopes=scopes)
    client = make_disk_client(disk, device=device)
    cache = LocalCache(cache_path)
    return Session(cfg, client=client, cache=cache, scopes=scopes)


def seed_disk(disk: FakeDisk, items: list[dict]) -> None:
    """Записать набор {_id, kind, body(env b64), openMeta?, version?,
    updatedAt?} на FakeDisk одним контейнером (dirty-пуш отдельным клиентом)."""
    c = make_disk_client(disk, device="seed")
    for spec in items:
        c.items[spec["id"]] = LocalItem(
            spec["id"], spec.get("kind", "note"), spec["body"],
            spec.get("openMeta") or {}, spec.get("version", 1), 0,
            spec.get("updatedAt", "2026-01-01T00:00:00.000Z"), dirty=True)
    c.sync()


@pytest.fixture()
def disk(tmp_path):
    return FakeDisk()


@pytest.fixture()
def session(disk, tmp_path):
    s = make_session(disk, tmp_path / "cache.db")
    yield s
    s.cache.close()
