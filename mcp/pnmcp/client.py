"""Session: DiskSyncClient(Яндекс.Диск) + LocalCache + TTL-sync + scope-гейт.

MCP — единственный писатель своего процесса; outbox между запусками нет:
write-инструменты делают полный sync()/snapshot_push() безусловно, read —
sync_if_stale() по TTL.

MK-контракт (ВАЖНО, паритет с Flutter-клиентом):
    mk = mk_from_password(account, password)
pncore.mk_from_password(salt, password) использует ПЕРВЫЙ аргумент как Argon2
salt (исторически это был email). В disk-режиме сервера нет, поэтому salt =
стабильный аккаунтный id: config.PN_ACCOUNT (default "default"). Любое другое
приложение (Flutter-клиент, pn CLI) ОБЯЗАНО использовать тот же account id и
тот же пароль, иначе MK не совпадёт и контейнер не расшифруется
(ContainerError). Смена account = смена MK = недоступность существующего
контейнера.
"""
from __future__ import annotations

import time
from typing import Any

from pncore.crypto import mk_from_password
from pncore.disk import DiskSyncClient
from pncore.yadisk import YandexDiskTransport

from .cache import LocalCache
from .config import Config

from pncore.crypto import SealError  # noqa: F401  (re-export convenience)


class ScopeError(Exception):
    """Недостаточно scope (локальный гейт — ДО любого обращения к Диску)."""


class LostUpdateError(Exception):
    """Файл на Диске изменил другой узел между read-before-write и PUT
    (post-condition sha не совпал либо sha() разошёлся с baseline)."""


class NetworkError(Exception):
    """Транспорт не ответил (DiskSyncClient.sync -> network_error)."""


class VaultError(Exception):
    """Контейнер на Диске не читается нашим MK (чужая запись/битый файл)."""


def _cache_rows(cache: LocalCache) -> dict[str, tuple]:
    """id -> (version, updated_at, envelope) всех строк кэша (только чтение)."""
    rows = cache._conn.execute(
        "SELECT id, version, updated_at, envelope FROM items").fetchall()
    return {r[0]: (r[1], r[2], r[3]) for r in rows}


def build_disk_client(cfg: Config) -> DiskSyncClient:
    """MK из (account, password); транспорт — Яндекс.Диск (token, path)."""
    mk = mk_from_password(cfg.account, cfg.password or "")  # noqa: S106
    transport = YandexDiskTransport(cfg.token or "", path=cfg.path)
    return DiskSyncClient(mk, cfg.device, transport)


class Session:
    def __init__(self, cfg: Config, client: DiskSyncClient | None = None,
                 cache: LocalCache | None = None,
                 scopes: tuple[str, ...] | None = None,
                 transport: Any = None):
        self.cfg = cfg
        self.scopes = tuple(scopes) if scopes is not None else tuple(cfg.scopes)
        if client is not None:
            self.client = client
        else:
            mk = mk_from_password(cfg.account, cfg.password or "")  # noqa: S106
            tr = transport or YandexDiskTransport(cfg.token or "",
                                                  path=cfg.path)
            self.client = DiskSyncClient(mk, cfg.device, tr)
        self.cache = cache or LocalCache(cfg.cache_path)

    # ---- scope gate: проверка ДО любого обращения к Диску ----
    def require(self, *scopes: str) -> None:
        for s in scopes:
            if s not in self.scopes:
                raise ScopeError(f"insufficient scope: {s}")

    # ---- sync ----
    def sync_if_stale(self) -> None:
        if time.time() - self.cache.last_sync > self.cfg.ttl:
            self.full_sync()

    def full_sync(self) -> dict[str, Any]:
        rep = self.client.sync()
        if rep.get("network_error"):
            raise NetworkError("yandex disk unreachable")
        pull = rep.get("pull")
        if pull is not None and pull.get("container_error"):
            # чужой/битый контейнер: НЕ трогаем кэш (sweep стёр бы всё)
            raise VaultError(pull["container_error"])
        self._apply_cache(rep)
        if pull is not None:
            # hard-delete: удалённые на других узлах (tombstone) исчезли из
            # локальной модели — чистим кэш (cursor-журнала в disk-режиме нет)
            live = set(self.client.items)
            with self.cache.batch():
                for iid in _cache_rows(self.cache):
                    if iid not in live:
                        self.cache.delete(iid)
        self.cache.touch_sync()
        return rep

    def push(self) -> dict[str, Any]:
        """snapshot_push с явной сигнализацией гонки/сети.

        version-контракт: в disk-режиме серверной нумерации нет, pncore хранит
        LocalItem.version shadow'ом. После ack'нутого push каждое изменённое
        устройство поднимает version на 1 — локально-монотонный счётчик правок
        (информационный; merge опирается на updatedAt, не на version)."""
        rep = self.client.snapshot_push()
        if rep.get("network_error"):
            raise NetworkError("yandex disk unreachable")
        if rep.get("lost_update"):
            raise LostUpdateError("lost update: disk changed under us")
        for iid in rep.get("pushed", []):
            it = self.client.items.get(iid)
            if it is not None:
                it.version += 1
        return rep

    def _apply_cache_from(self, item_ids: list[str]) -> None:
        """После push — обновить кэш из ack'нутых состояний (никогда
        «оптимистично»: не-ack'нутые dirty-строки в кэш не пишутся)."""
        mk = self.client.mk
        with self.cache.batch():
            for iid in item_ids:
                it = self.client.items.get(iid)
                if it is None or it.dirty:
                    continue
                self.cache.upsert({"id": iid, "kind": it.kind, "body": it.body,
                                   "openMeta": it.open_meta, "version": it.version,
                                   "updatedAt": it.updated_at,
                                   "publishedSlug": it.published_slug}, mk)

    def _apply_cache(self, rep: dict[str, Any]) -> None:
        """Прогон client.items через diff кэша по (version, updated_at, envelope).

        Вся пачка — в одной SQLite-транзакции (batch()); dirty-строки в кэш
        НЕ пишутся — кэш показывает только подтверждённый записью plaintext
        (порт B5). version в disk-режиме — shadow из контейнера; envelope —
        окончательный аргумент: изменился ciphertext → пере-шифровываем."""
        mk = self.client.mk
        rows = _cache_rows(self.cache)
        with self.cache.batch():
            for iid, it in self.client.items.items():
                if it.dirty:
                    continue
                if rows.get(iid) != (it.version, it.updated_at, it.body):
                    payload = {"id": iid, "kind": it.kind, "body": it.body,
                               "openMeta": it.open_meta, "version": it.version,
                               "updatedAt": it.updated_at,
                               "publishedSlug": it.published_slug}
                    self.cache.upsert(payload, mk)
