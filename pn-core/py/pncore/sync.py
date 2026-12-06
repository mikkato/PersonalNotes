"""Client-side sync per PROTOCOL.md §6 (over httpx, M0 API shapes confirmed).

In-memory store mirroring the required SQLite schema
(items / ghosts / cursor); dirty-local rows are never overwritten by pull
without a push answer; dirty + remote change -> merge path.
"""
from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from typing import Any, Callable

import httpx

from .crypto import mk_from_password, seal_note, unseal_note
from .merge import merge

# FLUTTER_M2_DESIGN §4 (409-петля): максимум 2 итерации merge+re-PUT на item
# за цикл push; после — оставить dirty, записать в conflicted, продолжить.
MAX_PUSH_RETRIES = 2


def _is_network_error(exc: BaseException) -> bool:
    """Транспортная ошибка (connection refused / timeout / обрыв сокета), НЕ
    HTTP-статус. HTTPStatusError — это ответ сервера, а не TransportError;
    OSError — страховка для сырых транспортов (тот же смысл, что
    «DioException-эквивалент» в dart-порте)."""
    if isinstance(exc, httpx.HTTPStatusError):
        return False
    return isinstance(exc, (httpx.TransportError, OSError))


def merge_open_meta(base: dict, local: dict, server: dict,
                    local_ts: str, server_ts: str,
                    full_remote: bool = False) -> dict:
    """B3.1 (PERF_RELIABILITY): поключевой LWW-мердж openMeta вместо
    `om = dict(server.openMeta)`, который тиранил локальные правки
    (sortKey/pinned/folderId) в конфликтном окне.

    Ключ есть только на одной стороне -> берём его. На обеих и значения
    совпадают -> любое. Конфликт значения -> сторона с большим updatedAt
    (tie -> server, как merge._lww). Ключ, удалённый ЛОКАЛЬНО и не тронутый
    сервером (сравнительно с base), остаётся удалённым. Отсутствие ключа на
    сервере НЕ считается удалением: сервер отражает полный openMeta только на
    PUT, а null-значения из wire-merge приходят свёрнутыми; серверные же
    изменения/удаления существующих ключей разрешаются общим LWW ниже.

    full_remote=True (review MINOR: путь 409, где сервер шлёт ПОЛНЫЙ item):
    remote — канонический снимок, поэтому ключ, присутствующий в base и
    ОТСУТСТВУЮЩИЙ в remote, — серверное удаление, симметричное локальному:
    не тронутый локально (b[k] == lv) — удаляется; изменённый локально — лока
    wins (конфликт «изменение vs удаление»). Ключи, добавленные локально и
    отсутствующие в remote, остаются (их сервер просто не видел)."""
    out = dict(base or {})
    b, l, s = base or {}, local or {}, server or {}
    keys = set(l) | set(s)
    if full_remote:
        keys |= set(b)
    for k in keys:
        lv, sv = l.get(k), s.get(k)
        if k not in l and k not in s:
            # full_remote: нет ни локально, ни на сервере (полный снимок) ->
            # удаление с обеих сторон, не переживает base.
            out.pop(k, None)
        elif k not in l:
            # локально ключа нет: если сервер его не менял (== base) — это
            # локальное удаление, оно переживает; иначе сервер правит.
            if k in b and b[k] == sv:
                out.pop(k, None)
            else:
                out[k] = sv
        elif k not in s:
            if full_remote and k in b:
                # сервер (полный снимок) удалил ключ: нетронутое локально
                # удаление переживает; локальная правка поверх — лока wins.
                if lv == b[k]:
                    out.pop(k, None)
                else:
                    out[k] = lv
            else:
                out[k] = lv    # сервер не прислал ключ = no-change, локальный живёт
        elif lv == sv:
            out[k] = lv
        else:
            out[k] = lv if (local_ts or "") > (server_ts or "") else sv
    return out


def ulid(ts_ms: int | None = None) -> str:
    """Crockford base32 ULID, 26 chars uppercase (§8); monotonic within call."""
    AL = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    t = int(time.time() * 1000) if ts_ms is None else ts_ms
    rand = int.from_bytes(__import__("os").urandom(10), "big")
    val = (t << 80) | rand
    return "".join(AL[(val >> (125 - 5 * k)) & 31] for k in range(26))


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + \
        ".%03dZ" % (int(time.time() * 1000) % 1000)


@dataclass
class LocalItem:
    id: str
    kind: str
    body: str               # envelope b64
    open_meta: dict
    version: int            # local shadow version
    synced_version: int     # version on server last acknowledged
    updated_at: str
    dirty: bool = False
    published_slug: str | None = None   # M3: read-only slug PublishedPage


@dataclass
class SyncClient:
    base_url: str
    email: str
    password: str | None = None
    access_token: str | None = None
    refresh_token: str | None = None
    pat: str | None = None           # PAT mode (PAT_MCP_DESIGN §4.1): no sessions, no login
    device_name: str = "pncore-py"
    items: dict[str, LocalItem] = field(default_factory=dict)
    ghosts: dict[str, tuple[str, dict, int]] = field(default_factory=dict)
    _ghost_updated: dict[str, str] = field(default_factory=dict, repr=False)
    cursor: int = 0
    transport: Any = None      # optional httpx transport (tests / custom)
    _mk: bytes | None = None
    # B3.2 (PERF_RELIABILITY): crash-safe ghosts. SyncClient — in-memory;
    # ghost_persister (если задан) вызывается при КАЖДОМ изменении ghost'а
    # (item_id, (envelope, openMeta, version), updatedAt); при удалении item
    # tombstone'ом — (item_id, None, updatedAt): caller обязан стереть строку
    # ghost'а из своей БД (M2 Flutter: SQLite, PRAGMA synchronous=FULL для outbox).
    # on_page_committed (если задан) вызывается с новым cursor после того, как
    # СТРАНИЦА изменений полностью применена — caller пишет cursor в тот же
    # SQLite-txn, что и items: «apply + cursor» атомарны (B3.3).
    ghost_persister: Callable[[str, tuple | None, str], None] | None = None
    on_page_committed: Callable[[int], None] | None = None

    def __post_init__(self) -> None:
        if self.password is not None:
            self._mk = mk_from_password(self.email, self.password)
        self._http = httpx.Client(base_url=self.base_url, timeout=30.0,
                                  transport=self.transport)

    # ---- auth / transport ----
    @property
    def mk(self) -> bytes:
        if self._mk is None:
            raise RuntimeError("no password: master key unavailable")
        return self._mk

    def _headers(self) -> dict[str, str]:
        h = {}
        tok = self.access_token or self.pat
        if tok:
            h["Authorization"] = f"Bearer {tok}"
        return h

    def login(self) -> None:
        if self.pat:                 # PAT: no sessions, no login needed
            return
        if not self.password:
            raise RuntimeError("login requires password or pat")
        r = self._http.post("/api/auth/login", json={
            "email": self.email, "password": self.password,
            "device_name": self.device_name})
        r.raise_for_status()
        d = r.json()
        self.access_token = d["access"]
        self.refresh_token = d.get("refresh", self.refresh_token)

    def refresh(self) -> None:
        r = self._http.post("/api/auth/refresh",
                            json={"refresh": self.refresh_token})
        r.raise_for_status()
        d = r.json()
        self.access_token = d["access"]
        if d.get("refresh"):
            self.refresh_token = d["refresh"]

    # ---- local model ----
    def new_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        now = now_iso()
        body = seal_note(item_id, self.mk, text, meta)
        it = LocalItem(item_id, "note", body, open_meta or {}, 0, 0, now,
                       dirty=True)
        self.items[item_id] = it
        self._dec_cache[item_id] = (text, dict(meta), now)
        return it

    _dec_cache: dict[str, tuple[str, dict, str]] = field(
        default_factory=dict, repr=False)

    def set_note(self, item_id: str, text: str, meta: dict,
                 open_meta: dict | None = None) -> LocalItem:
        it = self.items[item_id]
        body = seal_note(item_id, self.mk, text, meta)
        it.body = body
        if open_meta is not None:
            it.open_meta = open_meta
        it.updated_at = now_iso()
        it.dirty = True
        self._dec_cache[item_id] = (text, dict(meta), it.updated_at)
        return it

    def get_note(self, item_id: str) -> tuple[str, dict]:
        if item_id in self._dec_cache:
            t, m, _ = self._dec_cache[item_id]
            return t, m
        it = self.items[item_id]
        t, m = unseal_note(item_id, self.mk, it.body)
        self._dec_cache[item_id] = (t, m, it.updated_at)
        return t, m

    # ---- ghost storage (B3.2) ----
    def _set_ghost(self, item_id: str, env: str, om: dict, ver: int,
                   updated: str) -> None:
        self.ghosts[item_id] = (env, om, ver)
        self._ghost_updated[item_id] = updated
        if self.ghost_persister is not None:
            self.ghost_persister(item_id, (env, om, ver), updated)

    # ---- push (§6) ----
    def push(self) -> dict[str, Any]:
        """Push every dirty item; 409 -> 3-way merge with server item, re-PUT.

        FLUTTER_M2_DESIGN §4 (409-петля): merge+re-PUT — максимум
        MAX_PUSH_RETRIES итерации на item; если 409 всё ещё — item остаётся
        dirty, попадает в report['conflicted'], цикл ИДЁТ ДАЛЬШЕ (не бросает).
        Транспортная ошибка (не HTTP-статус) — цикл останавливается, push
        штатно возвращает накопленные ack'и с report['network_error']=True."""
        report: dict[str, Any] = {"pushed": [], "merged": [],
                                  "conflicted": [], "network_error": False}
        for item_id in sorted(self.items):
            it = self.items[item_id]
            if not it.dirty:
                continue
            try:
                payload = {"kind": it.kind, "openMeta": it.open_meta,
                           "body": it.body}
                if it.synced_version == 0:
                    # never acknowledged by server -> create via POST.
                    # (version may be >0: clients bump local version on edit;
                    # the old `version == 0` conjunct sent fresh-and-edited
                    # items via PUT -> eternal 404.)
                    r = self._http.post("/api/items",
                                        json={**payload, "id": item_id},
                                        headers=self._headers())
                    if r.status_code == 409 and r.json().get("error") == "exists":
                        # server already has it (other device created it):
                        # If-Match=0 mismatches its version -> 409 conflict
                        # with the server item -> handled by the merge loop.
                        r = self._http.put(f"/api/items/{item_id}",
                                           json=payload,
                                           headers={**self._headers(),
                                                    "If-Match": "0"})
                else:
                    r = self._http.put(f"/api/items/{item_id}", json=payload,
                                       headers={**self._headers(),
                                                "If-Match":
                                                    str(it.synced_version)})
                if r.status_code == 200 or r.status_code == 201:
                    self._ack(item_id, r.json())
                    report["pushed"].append(item_id)
                    continue
                if r.status_code != 409:
                    r.raise_for_status()
                # 409-петля: merge+re-PUT, не более MAX_PUSH_RETRIES итераций
                resolved = False
                conflict = False
                for _ in range(MAX_PUSH_RETRIES):
                    server = r.json()["server"]
                    # 409 answer carries the FULL server item -> deletion-aware
                    # merge
                    merged = self._merge_with_server(item_id, server,
                                                     full_remote=True)
                    conflict = bool(merged["flags"].get("textConflict"))
                    payload = {"kind": it.kind, "openMeta": it.open_meta,
                               "body": it.body}
                    r = self._http.put(f"/api/items/{item_id}", json=payload,
                                       headers={**self._headers(),
                                                "If-Match":
                                                    str(it.synced_version)})
                    if r.status_code == 200 or r.status_code == 201:
                        self._ack(item_id, r.json())
                        resolved = True
                        break
                    if r.status_code != 409:
                        r.raise_for_status()
                if not resolved:
                    # ретраи исчерпаны: оставить dirty, запомнить конфликт,
                    # продолжить со следующим item (контракт §4).
                    it.dirty = True
                    report["conflicted"].append(item_id)
                    continue
                (report["conflicted"] if conflict
                 else report["merged"]).append(item_id)
            except Exception as exc:
                if _is_network_error(exc):
                    report["network_error"] = True
                    break
                raise
        return report

    def _merge_with_server(self, item_id: str, server: dict,
                           full_remote: bool = False) -> dict:
        it = self.items[item_id]
        g_env, g_om, g_ver = self.ghosts.get(
            item_id, (it.body, it.open_meta, it.synced_version))
        g_u = self._ghost_updated.get(item_id, it.updated_at)
        b_text, b_meta = unseal_note(item_id, self.mk, g_env)
        l_text, l_meta = self.get_note(item_id)
        l_u = self._dec_cache[item_id][2] if item_id in self._dec_cache else ""
        r_text, r_meta = unseal_note(item_id, self.mk, server["body"])
        m = merge({"text": b_text, "meta": b_meta, "updatedAt": g_u},
                  {"text": l_text, "meta": l_meta, "updatedAt": l_u or it.updated_at},
                  {"text": r_text, "meta": r_meta,
                   "updatedAt": server.get("updatedAt", "")})
        # B3.1: поключевой LWW вместо `om = dict(server.openMeta)` (тиранил
        # локальные sortKey/pinned/folderId в конфликтном окне).
        # full_remote: на 409 сервер шлёт ПОЛНЫЙ item (PROTOCOL §4), поэтому
        # отсутствие ключа в remote = серверное удаление (review MINOR).
        om = merge_open_meta(g_om, it.open_meta,
                             server.get("openMeta") or {},
                             it.updated_at, server.get("updatedAt", ""),
                             full_remote=full_remote)
        self.set_note(item_id, m["text"], m["meta"], open_meta=om)
        it.synced_version = server["version"]  # re-PUT If-Match on server version
        return m

    def _ack(self, item_id: str, server: dict) -> None:
        it = self.items[item_id]
        it.version = server["version"]
        it.synced_version = server["version"]
        it.dirty = False
        it.open_meta = server.get("openMeta", it.open_meta)
        if "publishedSlug" in server:      # M3: slug живёт только на сервере
            it.published_slug = server["publishedSlug"]
        self._set_ghost(item_id, it.body, it.open_meta, it.version,
                        server.get("updatedAt", ""))

    # ---- pull (§6) ----
    def pull(self) -> dict[str, Any]:
        report = {"applied": [], "merged": [], "conflicted": []}
        while True:
            r = self._http.get("/api/sync/changes",
                               params={"cursor": self.cursor, "limit": 200},
                               headers=self._headers())
            r.raise_for_status()
            d = r.json()
            changes = d.get("changes") or []
            if not changes:
                break
            for ch in changes:
                s = ch["item"]
                item_id = s["id"]
                if ch.get("op") == "delete":
                    # B5-контракт: tombstone hard-delete — убираем item из модели.
                    stale = self.items.get(item_id)
                    # RE2026 H4 (паритет с dart v1.7.9 C4): tombstone поверх
                    # не-аканутых локальных правок — правка переживает tombstone
                    # как новый dirty-item (synced_version=0 → при push создастся
                    # заново; серверный 409-merge отработает). Ранее py терял её.
                    if stale is not None and stale.dirty:
                        report["conflicted"].append(item_id)
                        stale.synced_version = 0
                        self.cursor = ch["seq"]
                        continue
                    self.items.pop(item_id, None)
                    was_ghost = self.ghosts.pop(item_id, None) is not None
                    self._ghost_updated.pop(item_id, None)
                    self._dec_cache.pop(item_id, None)
                    # Review MINOR (3): ghost удалён — persister обязан узнать
                    # об удалении (сигнал None вместо ghost-кортежа), иначе
                    # перезапуск resurrect'ит призрака из своей БД.
                    if (was_ghost or stale is not None) and \
                            self.ghost_persister is not None:
                        self.ghost_persister(item_id, None,
                                             s.get("updatedAt", ""))
                    self.cursor = ch["seq"]
                    continue
                it = self.items.get(item_id)
                if it is not None and it.dirty:
                    merged = self._merge_with_server(item_id, s)
                    it2 = self.items[item_id]
                    it2.synced_version = it2.synced_version  # stays dirty
                    (report["conflicted"] if merged["flags"].get("textConflict")
                     else report["merged"]).append(item_id)
                elif it is None:
                    it = LocalItem(item_id, s.get("kind", "note"), s["body"],
                                   s.get("openMeta") or {}, s["version"],
                                   s["version"], s.get("updatedAt", ""),
                                   published_slug=s.get("publishedSlug"))
                    self.items[item_id] = it
                    self._set_ghost(item_id, it.body, it.open_meta, it.version,
                                    s.get("updatedAt", ""))
                    self._dec_cache.pop(item_id, None)
                    report["applied"].append(item_id)
                else:
                    it.body, it.open_meta = s["body"], s.get("openMeta") or {}
                    it.version = it.synced_version = s["version"]
                    it.updated_at = s.get("updatedAt", it.updated_at)
                    if "publishedSlug" in s:    # M3
                        it.published_slug = s["publishedSlug"]
                    self._set_ghost(item_id, it.body, it.open_meta, it.version,
                                    s.get("updatedAt", ""))
                    self._dec_cache.pop(item_id, None)
                    report["applied"].append(item_id)
                # B3.3: cursor ДВИГАЕТСЯ ПОСЛЕ применения item, не до.
                self.cursor = ch["seq"]
            # B4: consume ALL pages — уходим только когда страница пуста.
            # (старое условие `nextCursor == self.cursor` было истинно всегда,
            #  и while-цикл был недостижим: одна страница за вызов.)
            nxt = d.get("nextCursor", self.cursor)
            if nxt > self.cursor:
                self.cursor = nxt
            if self.on_page_committed is not None:
                # страница целиком применена — caller фиксирует cursor в своей
                # БД атомарно с items.
                self.on_page_committed(self.cursor)
            if len(changes) < 200:
                break
        return report

    def sync(self) -> dict[str, Any]:
        p = self.push()
        q = self.pull()
        p2 = self.push() if any(self.items[i].dirty for i in self.items) else \
            {"pushed": [], "merged": [], "conflicted": [],
             "network_error": False}
        return {"push": p, "push2": p2, "pull": q, "cursor": self.cursor}

    # ---- export ----
    def export_json(self) -> str:
        out = []
        for item_id in sorted(self.items):
            it = self.items[item_id]
            try:
                text, meta = self.get_note(item_id)
            except Exception:  # noqa: BLE001
                text, meta = None, None
            out.append({"id": item_id, "kind": it.kind, "text": text,
                        "meta": meta, "openMeta": it.open_meta,
                        "version": it.version, "dirty": it.dirty,
                        "updatedAt": it.updated_at})
        return json.dumps(out, ensure_ascii=False, indent=1)
