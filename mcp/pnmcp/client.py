"""Session: SyncClient(PAT + MK) + LocalCache + TTL-sync + scope-гейт (§4.3, §5.4, §6).

MCP — единственный писатель своего процесса; outbox между запусками нет:
write-инструменты делают полный sync() безусловно, read — sync_if_stale() по TTL.
"""
from __future__ import annotations

import time
from typing import Any

from pncore.sync import SyncClient
from .cache import LocalCache
from .config import Config

from pncore.crypto import SealError  # noqa: F401  (re-export convenience)


class _OpRecorder:
    """Thin proxy over SyncClient._http: records op=... / createdAt from
    /api/sync/changes responses so the cache can honour remote hard-deletes and
    created_at without touching pncore."""

    def __init__(self, inner):
        self._inner = inner
        self.ops: dict[str, dict] = {}

    def get(self, url, **kw):
        r = self._inner.get(url, **kw)
        if isinstance(url, str) and url.startswith("/api/sync/changes"):
            try:
                for ch in r.json().get("changes", []):
                    it = ch["item"]
                    self.ops[it["id"]] = {"op": ch.get("op", "upsert"),
                                          "createdAt": it.get("createdAt")}
            except Exception:  # noqa: BLE001
                pass
        return r

    def __getattr__(self, name):
        return getattr(self._inner, name)


class ScopeError(Exception):
    """Недостаточно scope (локальный гейт §5.4 — ДО любого HTTP)."""


class Session:
    def __init__(self, cfg: Config, client: SyncClient | None = None,
                 cache: LocalCache | None = None,
                 scopes: tuple[str, ...] | None = None):
        self.cfg = cfg
        self.scopes = tuple(scopes) if scopes is not None else tuple(cfg.scopes)
        self.client = client or SyncClient(
            cfg.url, email=cfg.email,
            password=cfg.password, pat=cfg.pat)  # noqa: S106 — MK-only, not sent
        self.cache = cache or LocalCache(cfg.cache_path)
        # рестарт без перекачки всей истории (review MINOR-4)
        self.client.cursor = self.cache.cursor
        self._recorder = _OpRecorder(self.client._http)
        self.client._http = self._recorder
        self._created: dict[str, str] = {}   # id -> createdAt из pull (MINOR-3)

    # ---- scope gate (§5.4): проверка ДО любого HTTP ----
    def require(self, *scopes: str) -> None:
        for s in scopes:
            if s not in self.scopes:
                raise ScopeError(f"insufficient scope: {s}")

    # ---- sync ----
    def sync_if_stale(self) -> None:
        if time.time() - self.cache.last_sync > self.cfg.ttl:
            self.full_sync()

    def full_sync(self) -> None:
        rep = self.client.sync()
        for iid, meta in self._recorder.ops.items():
            if meta["op"] == "delete":
                self.cache.delete(iid)
                self.client.items.pop(iid, None)
                self.client.ghosts.pop(iid, None)
            elif meta.get("createdAt"):
                self._created[iid] = meta["createdAt"]
        self._recorder.ops.clear()
        self._apply_cache(rep)
        self.cache.set_cursor(self.client.cursor)
        self.cache.touch_sync()

    def _apply_cache_from(self, item_ids: list[str]) -> None:
        """После push — обновить кэш из ack-ответов (никогда «оптимистично»):
        не-ack'нутые dirty-строки в кэш не пишутся."""
        mk = self.client.mk
        for iid in item_ids:
            it = self.client.items.get(iid)
            if it is None or it.dirty:
                continue
            self.cache.upsert({"id": iid, "kind": it.kind, "body": it.body,
                               "openMeta": it.open_meta, "version": it.version,
                               "updatedAt": it.updated_at,
                               "publishedSlug": it.published_slug}, mk)

    def _apply_cache(self, rep: dict[str, Any]) -> None:
        """Прогон изменённых id из client.items через diff с кэшем по version (§6).

        A6 (PERF_RELIABILITY): вся пачка — в одной SQLite-транзакции (batch()):
        раньше каждый upsert = commit+fsync (2678 ms на 200 items, Windows WAL).
        B5-minor: dirty-строки в кэш НЕ пишутся — кэш показывает только
        серверно-подтверждённый plaintext (окно «локальная версия под серверным
        version» закрыто)."""
        mk = self.client.mk
        with self.cache.batch():
            for iid, it in self.client.items.items():
                if it.dirty:
                    continue
                if self.cache.version_of(iid) != it.version:
                    payload = {"id": iid, "kind": it.kind, "body": it.body,
                               "openMeta": it.open_meta, "version": it.version,
                               "updatedAt": it.updated_at,
                               "createdAt": self._created.get(iid),
                               "publishedSlug": it.published_slug}
                    self.cache.upsert(payload, mk)
