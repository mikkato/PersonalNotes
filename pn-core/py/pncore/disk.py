"""Server-less sync: one E2EE vault container on Yandex Disk (disk-sync-revision.md).

File: app:PersonalNotes/PersonalNotes.pnote — bytes are ONE outer
XChaCha20-Poly1305 envelope (MK, AAD="pnvault/v1") over a JSON document:

    {"header": {"schema": 1, "snapshotId": ULID, "prevSnapshotId": str|None,
                "device": str, "counter": int, "itemsCount": int,
                "builtAt": iso},
     "items": [{"id","kind","openMeta","version","updatedAt","body"}],
     "tombstones": [{"id","deletedAt","deletedBy","ttlExpiry"}]}

The ciphertext sha256 is the version marker (we do not trust Yandex ETag).
Yandex REST API has no CAS, so the write contract is read-before-write plus a
post-condition hash check with bounded retries (see DiskSyncClient.sync).
"""
from __future__ import annotations

import hashlib
import json
import time
from dataclasses import dataclass, field
from typing import Any, Callable

from .crypto import _rand, _x_decrypt, _x_encrypt, seal_note, unseal_note
from .sync import LocalItem, _is_network_error, merge_open_meta, now_iso, ulid

CONTAINER_AAD = b"pnvault/v1"
MAGIC = b"PNV1"
SCHEMA = 1
TOMBSTONE_TTL_DAYS = 90
MAX_FILE_RETRIES = 2          # mirror of MAX_PUSH_RETRIES (file-level gacha)


class ContainerError(Exception):
    """Container malformed / AEAD failed / unknown schema."""


def _sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def build_container(items: dict[str, LocalItem], tombstones: dict[str, dict],
                    mk: bytes, device: str, prev_snapshot_id: str | None,
                    counter: int, ttl_days: int = TOMBSTONE_TTL_DAYS) -> bytes:
    doc_items = []
    for item_id in sorted(items):
        it = items[item_id]
        doc_items.append({"id": item_id, "kind": it.kind,
                          "openMeta": it.open_meta, "version": it.version,
                          "updatedAt": it.updated_at, "body": it.body})
    doc = {"header": {"schema": SCHEMA, "snapshotId": ulid(),
                      "prevSnapshotId": prev_snapshot_id, "device": device,
                      "counter": counter, "itemsCount": len(doc_items),
                      "builtAt": now_iso()},
           "items": doc_items,
           "tombstones": [tombstones[k] for k in sorted(tombstones)]}
    pt = json.dumps(doc, ensure_ascii=False,
                    separators=(",", ":"), sort_keys=True).encode("utf-8")
    nonce = _rand(24)
    return MAGIC + nonce + _x_encrypt(mk, nonce, pt, CONTAINER_AAD)


def parse_container(data: bytes, mk: bytes) -> dict:
    if not data.startswith(MAGIC):
        raise ContainerError("bad magic")
    blob = data[len(MAGIC):]
    if len(blob) < 24 + 16:
        raise ContainerError("truncated container")
    try:
        pt = _x_decrypt(mk, blob[:24], blob[24:], CONTAINER_AAD)
    except Exception as exc:  # noqa: BLE001
        raise ContainerError("container auth failed") from exc
    try:
        doc = json.loads(pt.decode("utf-8"))
        header = doc["header"]
        if int(header["schema"]) != SCHEMA:
            # fail-safe: никогда не пишем в незнакомый контейнер
            raise ContainerError(f"unsupported schema {header['schema']}")
        return doc
    except ContainerError:
        raise
    except Exception as exc:  # noqa: BLE001
        raise ContainerError(f"bad container json: {exc}") from exc


def _ttl_iso(deleted_at: str, ttl_days: int) -> str:
    # deletedAt is "...T..Z"; ttlExpiry = deletedAt + ttl (секундная точность)
    import calendar
    import time as _t
    try:
        t = _t.strptime(deleted_at[:19], "%Y-%m-%dT%H:%M:%S")
        exp = calendar.timegm(t) + ttl_days * 86400
    except Exception:  # noqa: BLE001
        exp = _t.time() + ttl_days * 86400
    return _t.strftime("%Y-%m-%dT%H:%M:%S", _t.gmtime(exp)) + "Z"


@dataclass
class DiskSyncClient:
    """Snapshot sync over an opaque byte blob (transport injected).

    transport must provide: get() -> bytes | None; put(data: bytes) -> None;
    sha() -> str — current remote sha256 (cheap meta check; may re-download).
    """
    mk: bytes
    device: str
    transport: Any
    items: dict[str, LocalItem] = field(default_factory=dict)
    ghosts: dict[str, tuple[str, dict, int]] = field(default_factory=dict)
    tombstones: dict[str, dict] = field(default_factory=dict)
    _ghost_updated: dict[str, str] = field(default_factory=dict, repr=False)
    _dec_cache: dict[str, tuple[str, dict, str]] = field(
        default_factory=dict, repr=False)
    remote_base_hash: str | None = None
    remote_snapshot_id: str | None = None
    counter: int = 0
    meta_dirty: bool = False               # tombstone-изменения без dirty-items
    pending_put: dict | None = None       # {snapshotId, sha, itemIds}
    ttl_days: int = TOMBSTONE_TTL_DAYS
    sleep: Callable[[float], None] = time.sleep
    ghost_persister: Callable[[str, tuple | None, str], None] | None = None

    # ---- local model (parity with SyncClient) ----
    def new_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        now = now_iso()
        body = seal_note(item_id, self.mk, text, meta)
        self.tombstones.pop(item_id, None)
        it = LocalItem(item_id, "note", body, open_meta or {}, 0, 0, now,
                       dirty=True)
        self.items[item_id] = it
        self._dec_cache[item_id] = (text, dict(meta), now)
        return it

    def set_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        it = self.items[item_id]
        it.body = seal_note(item_id, self.mk, text, meta)
        if open_meta is not None:
            it.open_meta = open_meta
        it.updated_at = now_iso()
        it.dirty = True
        self._dec_cache[item_id] = (text, dict(meta), it.updated_at)
        self.tombstones.pop(item_id, None)
        return it

    def get_note(self, item_id: str) -> tuple[str, dict]:
        if item_id in self._dec_cache:
            t, m, _ = self._dec_cache[item_id]
            return t, m
        it = self.items[item_id]
        t, m = unseal_note(item_id, self.mk, it.body)
        self._dec_cache[item_id] = (t, m, it.updated_at)
        return t, m

    def delete_note(self, item_id: str) -> None:
        """Soft delete -> tombstone inside the container (no journal)."""
        now = now_iso()
        self._drop_item(item_id)
        self.tombstones[item_id] = {"id": item_id, "deletedAt": now,
                                    "deletedBy": self.device,
                                    "ttlExpiry": _ttl_iso(now, self.ttl_days)}
        self.meta_dirty = True

    def _drop_item(self, item_id: str, updated: str = "") -> None:
        self.items.pop(item_id, None)
        was_ghost = self.ghosts.pop(item_id, None) is not None
        self._ghost_updated.pop(item_id, None)
        self._dec_cache.pop(item_id, None)
        if (was_ghost or item_id in self.items) and self.ghost_persister:
            self.ghost_persister(item_id, None, updated)

    def _set_ghost(self, item_id: str, env: str, om: dict, ver: int,
                   updated: str) -> None:
        self.ghosts[item_id] = (env, om, ver)
        self._ghost_updated[item_id] = updated
        if self.ghost_persister is not None:
            self.ghost_persister(item_id, (env, om, ver), updated)

    # ---- merge one full remote item over a dirty local (== 409 path) ----
    def _merge_with_server(self, item_id: str, server: dict) -> dict:
        it = self.items[item_id]
        g_env, g_om, g_ver = self.ghosts.get(
            item_id, (it.body, it.open_meta, it.synced_version))
        g_u = self._ghost_updated.get(item_id, it.updated_at)
        b_text, b_meta = unseal_note(item_id, self.mk, g_env)
        l_text, l_meta = self.get_note(item_id)
        l_u = self._dec_cache[item_id][2] if item_id in self._dec_cache else ""
        r_text, r_meta = unseal_note(item_id, self.mk, server["body"])
        from .merge import merge
        m = merge({"text": b_text, "meta": b_meta, "updatedAt": g_u},
                  {"text": l_text, "meta": l_meta,
                   "updatedAt": l_u or it.updated_at},
                  {"text": r_text, "meta": r_meta,
                   "updatedAt": server.get("updatedAt", "")})
        om = merge_open_meta(g_om, it.open_meta, server.get("openMeta") or {},
                             it.updated_at, server.get("updatedAt", ""),
                             full_remote=True)
        self.set_note(item_id, m["text"], m["meta"], open_meta=om)
        return m

    # ---- snapshot pull ----
    def _apply_remote(self, doc: dict, report: dict) -> None:
        remote_ids = set()
        for s in doc.get("items") or []:
            item_id = s["id"]
            remote_ids.add(item_id)
            tomb = self.tombstones.get(item_id)
            if tomb is not None:
                # tombstone vs remote item: ТОЛЬКО строго более свежий remote
                # edit воскрешает (tie -> tombstone wins). Tie-случай «локальная
                # неаканутная правка поверх чужого удаления» живёт в ветке
                # remote-tombstone ниже (порт H4: dirty + >=).
                if s.get("updatedAt", "") > tomb["deletedAt"]:
                    self.tombstones.pop(item_id, None)
                    report["conflicted"].append(item_id)
                else:
                    # удаление не старше item-версии на remote: tombstone
                    # побеждает явно, item не живёт.
                    self.tombstones[item_id] = tomb
                    self._drop_item(item_id, tomb["deletedAt"])
                    continue
            it = self.items.get(item_id)
            if it is not None and it.dirty:
                m = self._merge_with_server(item_id, s)
                (report["conflicted"] if m["flags"].get("textConflict")
                 else report["merged"]).append(item_id)
            elif it is None:
                nit = LocalItem(item_id, s.get("kind", "note"), s["body"],
                                s.get("openMeta") or {}, s.get("version", 0),
                                0, s.get("updatedAt", ""))
                self.items[item_id] = nit
                self._set_ghost(item_id, nit.body, nit.open_meta,
                                nit.version, s.get("updatedAt", ""))
                self._dec_cache.pop(item_id, None)
                report["applied"].append(item_id)
            else:
                it.body = s["body"]
                it.open_meta = s.get("openMeta") or {}
                it.version = s.get("version", it.version)
                it.updated_at = s.get("updatedAt", it.updated_at)
                self._set_ghost(item_id, it.body, it.open_meta, it.version,
                                s.get("updatedAt", ""))
                self._dec_cache.pop(item_id, None)
                report["applied"].append(item_id)
        # remote tombstones; истёкшие (TTL) не применяем и не resurrection'им —
        # они вычищаются из контейнеров всеми узлами best-effort.
        now = now_iso()
        for t in doc.get("tombstones") or []:
            if t.get("ttlExpiry", "9999") < now:
                self.tombstones.pop(t["id"], None)
                continue
            item_id = t["id"]
            if item_id in remote_ids:
                continue                          # resurrected upstream
            cur = self.tombstones.get(item_id)
            if cur is not None and cur["deletedAt"] >= t["deletedAt"]:
                continue                          # локальный tombstone свежее
            it = self.items.get(item_id)
            if it is not None and it.dirty and \
                    it.updated_at >= t["deletedAt"]:
                # правка поверх удаления (порт RE2026 H4): правка живёт,
                # tombstone снимаем — при build item уйдёт как resurrection.
                # tie по мс трактуем в пользу локальной неаканутной правки.
                report["conflicted"].append(item_id)
                continue
            self.tombstones[item_id] = t
            self._drop_item(item_id, t["deletedAt"])
        # purge TTL
        now = now_iso()
        for k in [k for k, t in self.tombstones.items()
                  if t.get("ttlExpiry", "9999") < now]:
            self.tombstones.pop(k, None)

    def _safe_pull(self) -> dict:
        """RE2026-урок: нечитаемый remote (чужая запись/битый контейнер) не
        должен блокировать цикл — фиксируем ошибку, push сам упрётся в
        sha-рассогласование и честно вернёт lost_update."""
        try:
            return self.snapshot_pull()
        except ContainerError as exc:
            return {"applied": [], "merged": [], "conflicted": [],
                    "container_error": str(exc)}

    def snapshot_pull(self) -> dict:
        report: dict[str, Any] = {"applied": [], "merged": [],
                                  "conflicted": []}
        data = self.transport.get()
        if data is None:
            self.remote_base_hash = None
            self.remote_snapshot_id = None
            return report
        doc = parse_container(data, self.mk)
        self._apply_remote(doc, report)
        self.remote_base_hash = _sha(data)
        self.remote_snapshot_id = doc["header"]["snapshotId"]
        return report

    def _purge_expired(self) -> bool:
        now = now_iso()
        expired = [k for k, t in self.tombstones.items()
                   if t.get("ttlExpiry", "9999") < now]
        for k in expired:
            self.tombstones.pop(k, None)
            self.meta_dirty = True
        return bool(expired)

    # ---- snapshot push ----
    def snapshot_build(self) -> bytes:
        self._purge_expired()
        return build_container(self.items, self.tombstones, self.mk,
                               self.device, self.remote_snapshot_id,
                               self.counter + 1, self.ttl_days)

    def _ack(self, item_ids: list[str]) -> None:
        for item_id in item_ids:
            it = self.items.get(item_id)
            if it is None:
                continue
            it.dirty = False
            it.synced_version = 0      # мёртвое поле wire-совместимости
            self._set_ghost(item_id, it.body, it.open_meta, it.version,
                            it.updated_at)
        self.pending_put = None

    def snapshot_push(self) -> dict:
        report: dict[str, Any] = {"pushed": [], "merged": [],
                                  "conflicted": [], "network_error": False,
                                  "lost_update": False}
        dirty = [i for i in sorted(self.items) if self.items[i].dirty]
        if not dirty and not self.meta_dirty and self.pending_put is None:
            return report
        if self.remote_base_hash is not None:
            # read-before-write: не пишем вслепую поверх чужой записи
            cur = self.transport.sha()
            if cur != self.remote_base_hash:
                report["lost_update"] = True
                return report
        snap = self.snapshot_build()
        snap_sha = _sha(snap)
        snap_id = parse_container(snap, self.mk)["header"]["snapshotId"]
        self.pending_put = {"snapshotId": snap_id, "sha": snap_sha,
                            "itemIds": dirty}
        self.transport.put(snap)
        # post-condition: нас не перезаписали между GET и PUT
        if self.transport.sha() != snap_sha:
            report["lost_update"] = True
            return report
        self._ack(dirty)
        self.meta_dirty = False
        self.counter += 1
        self.remote_base_hash = snap_sha
        self.remote_snapshot_id = snap_id
        report["pushed"] = dirty
        return report

    def sync(self) -> dict[str, Any]:
        """One file-level cycle with bounded conflict retries."""
        # crash recovery: pending PUT дожил на Диске -> просто доаквитить
        if self.pending_put is not None:
            try:
                cur = self.transport.sha()
            except Exception:  # noqa: BLE001
                cur = None
            if cur == self.pending_put["sha"]:
                ids = self.pending_put["itemIds"]
                self._ack(ids)
                self.counter += 1
                self.remote_base_hash = cur
                return {"recovered": ids, "pull": None, "push": None}
            self.pending_put = None      # нас перезаписали — обычный цикл

        report: dict[str, Any] = {}
        delay = 1.0
        for attempt in range(MAX_FILE_RETRIES + 1):
            try:
                remote_sha = self.transport.sha()
            except Exception as exc:
                if _is_network_error(exc):
                    return {"network_error": True}
                raise
            if (remote_sha == self.remote_base_hash and
                    not any(it.dirty for it in self.items.values()) and
                    not self.meta_dirty and remote_sha is not None):
                return {"idle": True}
            if (remote_sha is None and not self.items
                    and not self.tombstones):
                return {"idle": True}       # пустой диск, пустой клиент
            report["pull"] = self._safe_pull()
            report["push"] = self.snapshot_push()
            if not report["push"].get("lost_update"):
                report["attempts"] = attempt + 1
                return report
            if attempt < MAX_FILE_RETRIES:
                self.sleep(delay)
                delay = min(delay * 2, 60.0)
        report["attempts"] = MAX_FILE_RETRIES + 1
        return report
