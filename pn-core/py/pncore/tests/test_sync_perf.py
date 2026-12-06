"""Регресс-тесты PERF_RELIABILITY.md на pncore.sync:
B4 (pull = все страницы), B3.3 (cursor после apply + page-commit hook),
B3.1 (openMeta LWW-мердж при 409), B3.2 (ghost_persister).
Всё на httpx.MockTransport — живой сервер не нужен (контракт набора)."""
import json

import httpx
import pytest

from pncore.crypto import mk_from_password, seal_note, unseal_note
from pncore.sync import SyncClient, merge_open_meta

from .test_sync import (EMAIL, PW, PAT, ITEM, META, FakeServer,  # noqa: F401
                        make_client, srv)

MK = mk_from_password(EMAIL, PW)


# ---------- B4: pull потребляет ВСЕ страницы за один вызов ----------

def test_pull_consumes_all_pages(srv):
    """500 pending изменений, limit=200 (FakeServer): раньше — 1 GET и 200 items.
    Теперь все три страницы применяются за один pull()."""
    for i in range(500):
        iid = f"01PAGETEST{i:016d}"[:26]
        srv.items[iid] = {"id": iid, "kind": "note", "openMeta": {},
                          "body": seal_note(iid, MK, f"n{i}", META),
                          "version": 1, "updatedAt": "2026-01-01T00:00:00.000Z"}
        srv.seq += 1
        srv.changes.append({"op": "upsert", "seq": srv.seq, "item": srv.items[iid]})
    c = make_client(srv)
    rep = c.pull()
    assert len(rep["applied"]) == 500
    assert c.cursor == srv.seq == 500


def test_pull_loop_extra_get_only_when_full(srv):
    """Ровно 200 изменений: второй GET обязателен (проверить хвост), третий — нет."""
    for i in range(200):
        iid = f"01EXACTCNT{i:016d}"[:26]
        srv.items[iid] = {"id": iid, "kind": "note", "openMeta": {},
                          "body": seal_note(iid, MK, f"m{i}", META),
                          "version": 1, "updatedAt": "2026-01-01T00:00:00.000Z"}
        srv.seq += 1
        srv.changes.append({"op": "upsert", "seq": srv.seq, "item": srv.items[iid]})
    gets = {"n": 0}
    inner = srv.handle

    def counting(req):
        if req.url.path == "/api/sync/changes":
            gets["n"] += 1
        return inner(req)

    c = SyncClient("http://test", EMAIL, PW, pat=PAT,
                   transport=httpx.MockTransport(counting))
    rep = c.pull()
    assert len(rep["applied"]) == 200
    assert gets["n"] == 2          # полная страница -> проверка хвоста
    rep = c.pull()
    assert rep["applied"] == []    # идемпотентно


# ---------- B3.3: cursor двигается после применения; page-hook ----------

def test_on_page_committed_fires_after_apply(srv):
    c1 = make_client(srv)
    c1.new_note(ITEM, "hooked", META)
    c1.push()
    seen: list[int] = []
    c2 = make_client(srv)
    c2.on_page_committed = seen.append
    rep = c2.pull()
    assert ITEM in rep["applied"]
    assert seen == [c2.cursor]           # ровно один раз, после применения
    assert c2.items[ITEM].dirty is False


def test_cursor_not_advanced_when_apply_raises(srv):
    """Исключение при применении item (битый конверт) НЕ оставляет cursor
    проглотившим этот seq: курсор сдвигается только после успешного apply."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "ok note", META)
    c1.push()
    # испортим тело на сервере — unseal взорвётся при merge-пути dirty-клиента
    srv.items[ITEM] = {**srv.items[ITEM], "body": "!!!not-base64-envelope!!!"}
    srv.changes.append({"op": "upsert", "seq": srv.seq + 1, "item": srv.items[ITEM]})
    c2 = make_client(srv)
    c2.pull()                              # чистый apply битого тела не мерджит
    # dirty-клиент с конфликтом -> merge -> SealError
    c3 = make_client(srv)
    c3.items[ITEM] = c2.items[ITEM]
    c3.items[ITEM].dirty = True
    c3.ghosts[ITEM] = c2.ghosts[ITEM]
    cur_before = c3.cursor
    with pytest.raises(Exception):
        c3.pull()
    # курсор не перепрыгнул_seq_сбойной_записи (заменён на <= — курсор мог
    # встать ровно на предыдущий применённый seq)
    bad_seq = srv.changes[-1]["seq"]
    assert c3.cursor < bad_seq or c3.cursor == cur_before


# ---------- B3.1: merge_open_meta ----------

def test_merge_open_meta_keeps_local_edits():
    base = {"sortKey": "0|A", "pinned": False, "folderOpenId": None}
    local = {"sortKey": "0|B", "pinned": True, "folderOpenId": None}   # пиным локально
    server = {"sortKey": "0|A", "pinned": False, "published": True}    # публикация на сервере
    out = merge_open_meta(base, local, server,
                          "2026-01-02T00:00:00.000Z", "2026-01-01T00:00:00.000Z")
    assert out["pinned"] is True            # локальный новый wins
    assert out["sortKey"] == "0|B"
    assert out["published"] is True         # серверный ключ сохранён
    assert out["folderOpenId"] is None


def test_merge_open_meta_server_wins_when_newer():
    base = {"pinned": False}
    out = merge_open_meta(base, {"pinned": True}, {"pinned": False},
                          "2026-01-01T00:00:00.000Z", "2026-01-05T00:00:00.000Z")
    assert out["pinned"] is False           # сервер новее


def test_merge_open_meta_tie_prefers_server():
    out = merge_open_meta({}, {"x": 1}, {"x": 2}, "T", "T")
    assert out["x"] == 2


def test_merge_open_meta_local_delete_survives():
    # локально удалили ключ, сервер его не трогал -> удаление переживает
    out = merge_open_meta({"a": 1, "b": 2}, {"b": 2}, {"a": 1, "b": 2},
                          "2026-01-02", "2026-01-01")
    assert "a" not in out and out["b"] == 2


# ---------- review MINOR (2): серверные удаления openMeta на 409 ----------

def test_merge_open_meta_full_remote_honors_server_delete():
    """full_remote=True (путь 409, сервер шлёт полный item): ключ из base,
    удалённый на сервере и нетронутый локально, обязан исчезнуть."""
    out = merge_open_meta({"a": 1, "b": 2}, {"a": 1, "b": 2}, {"b": 2},
                          "2026-01-02", "2026-01-03", full_remote=True)
    assert "a" not in out and out["b"] == 2


def test_merge_open_meta_full_remote_local_edit_beats_server_delete():
    """Конфликт «локально изменили / сервер удалил» (full_remote): лока wins."""
    out = merge_open_meta({"a": 1, "b": 2}, {"a": 9, "b": 2}, {"b": 2},
                          "2026-01-05", "2026-01-03", full_remote=True)
    assert out["a"] == 9


def test_merge_open_meta_full_remote_keeps_local_only_keys():
    """Ключ, добавленный локально и невиданный сервером, в полном снимке
    отсутствующий, остаётся (это НЕ серверное удаление — его не было в base)."""
    out = merge_open_meta({"b": 2}, {"b": 2, "sortKey": "0|L"}, {"b": 2},
                          "2026-01-02", "2026-01-03", full_remote=True)
    assert out["sortKey"] == "0|L"


def test_merge_open_meta_partial_path_unchanged():
    """Регресс semantics: без full_remote отсутствие ключа на сервере —
    по-прежнему no-change (частичный wire-путь не считает его удалением)."""
    out = merge_open_meta({"a": 1, "b": 2}, {"a": 1, "b": 2}, {"b": 2},
                          "2026-01-02", "2026-01-03")
    assert out["a"] == 1 and out["b"] == 2


def test_push_409_full_remote_drops_server_deleted_openmeta(srv):
    """Сквозной 409: сервер удалил ключ openMeta (в PUT-ответе его нет),
    клиент с нетронутым локально ключом теряет его после merge — resurrection
    на 409 пути исправлен."""
    cA = make_client(srv)
    cA.new_note(ITEM, "base text", META,
                open_meta={"published": True, "pinned": False})
    cA.push()

    cB = make_client(srv)
    cB.pull()
    # cB офлайн правит ТОЛЬКО текст (openMeta не трогал)
    cB.set_note(ITEM, "base text edited", META,
                open_meta={"published": True, "pinned": False})
    # сервер успел убрать published (PUT без него) -> версия уехала, 409
    cA.items[ITEM].open_meta = {"pinned": False}   # published удалён на сервере
    cA.set_note(ITEM, "base text", META)
    cA.items[ITEM].open_meta = {"pinned": False}
    cA.push()

    rep = cB.push()                                 # 409 -> full_remote merge
    assert ITEM in rep["merged"] or ITEM in rep["pushed"]
    om = cB.items[ITEM].open_meta
    assert "published" not in om                    # серверное удаление живёт
    assert om.get("pinned") is False


def test_push_409_merge_preserves_local_openmeta(srv):
    """Сквозной 409: локальный pinned НЕ затирается серверным openMeta."""
    cA = make_client(srv)
    cA.new_note(ITEM, "the quick fox", META, open_meta={"pinned": False})
    cA.push()

    cB = make_client(srv)
    cB.pull()
    # локальная правка pinned=True + офлайн-правка текста (на другой конец)
    cB.set_note(ITEM, "the quick fox lazy",
                {**META, "pinned": True},
                open_meta={"pinned": True, "sortKey": "0|LOCAL"})
    # сервер успел поставить published=True (другая правка A)
    cA.items[ITEM].open_meta = {"pinned": False, "published": True}
    cA.set_note(ITEM, "a quick fox", META)
    cA.items[ITEM].open_meta = {"pinned": False, "published": True}
    cA.push()

    rep = cB.push()                        # 409 -> merge
    assert cB.items[ITEM].open_meta.get("published") is True   # серверный ключ жив
    assert cB.items[ITEM].open_meta.get("sortKey") == "0|LOCAL"  # локальный жив


# ---------- B3.2: ghost_persister ----------

def test_ghost_persister_called_on_ack_and_pull(srv):
    calls: list[tuple] = []
    c1 = make_client(srv)
    c1.ghost_persister = lambda iid, g, u: calls.append((iid, g[2], u))
    c1.new_note(ITEM, "persist me", META)
    c1.push()
    assert calls == [(ITEM, 1, "2026-01-01T00:00:00.000Z")]

    c2 = make_client(srv)
    c2.ghost_persister = lambda iid, g, u: calls.append((iid, g[2], u))
    c2.pull()
    assert calls[-1][0] == ITEM and calls[-1][1] == 1


def test_delete_tombstone_removes_item(srv):
    """B5-контракт на клиенте: op=delete вычищает item/ghost из модели."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "gone soon", META)
    c1.push()
    srv.seq += 1
    srv.changes.append({"op": "delete", "seq": srv.seq,
                        "item": {"id": ITEM, "deleted": True}})
    c2 = make_client(srv)
    rep = c2.pull()
    assert ITEM not in c2.items and ITEM not in c2.ghosts
    assert c2.cursor == srv.seq


# ---------- review MINOR (3): ghost_persister видит удаление ----------

def test_tombstone_notifies_ghost_persister_of_deletion(srv):
    """ghost удалён tombstone'ом -> persister обязан получить None-сигнал,
    иначе caller resurrect'ит призрака из своей БД после перезапуска."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "gone soon", META)
    c1.push()
    srv.seq += 1
    srv.changes.append({"op": "delete", "seq": srv.seq, "item":
                        {"id": ITEM, "deleted": True,
                         "updatedAt": "2026-02-02T00:00:00.000Z"}})
    calls: list[tuple] = []
    c2 = make_client(srv)
    c2.ghost_persister = lambda iid, g, u: calls.append((iid, g, u))
    c2.pull()
    assert calls and calls[-1][0] == ITEM
    assert calls[-1][1] is None                        # delete-сигнал
    assert calls[-1][2] == "2026-02-02T00:00:00.000Z"


def test_tombstone_clean_item_no_ghost_stays_quiet(srv):
    """Клиент, у которого item/ghost никогда не было (чистый tombstone):
    ложного None-сигнала persister'у нет — стирать из БД нечего."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "x", META)
    c1.push()
    srv.seq += 1
    srv.changes.append({"op": "delete", "seq": srv.seq,
                        "item": {"id": ITEM, "deleted": True}})
    calls: list[tuple] = []
    c2 = make_client(srv)
    c2.ghost_persister = lambda iid, g, u: calls.append((iid, g, u))
    c2.cursor = 0
    # пропускаем create/update, оставляем только delete
    srv.changes = [ch for ch in srv.changes if ch["op"] == "delete"]
    rep = c2.pull()
    assert calls == []
    assert rep["applied"] == []


# ---------- RE2026 H4: tombstone поверх dirty — правка переживает (dart-паритет) ----------

def test_tombstone_over_dirty_local_reports_conflict(srv):
    """RE2026 H4 (паритет с dart v1.7.9 C4): tombstone поверх не-аканутых
    локальных правок — правка переживает tombstone как новый dirty-item
    (synced_version=0 → push пересоздаст запись), а не теряется."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "server copy", META)
    c1.push()
    c2 = make_client(srv)
    c2.pull()
    c2.set_note(ITEM, "unacked local edit", META)      # dirty, push не делали
    srv.seq += 1
    srv.changes.append({"op": "delete", "seq": srv.seq,
                        "item": {"id": ITEM, "deleted": True}})
    rep = c2.pull()
    assert ITEM in rep["conflicted"]
    kept = c2.items[ITEM]
    assert kept.dirty and kept.synced_version == 0
    c2.push()                                          # пересоздаёт на сервере
    text, _ = unseal_note(ITEM, MK, srv.items[ITEM]["body"])
    assert text == "unacked local edit"


def test_tombstone_over_clean_local_not_conflicted(srv):
    """Синхронизированная (не dirty) копия, удалённая сервером — штатный
    apply, в conflicted не попадает."""
    c1 = make_client(srv)
    c1.new_note(ITEM, "server copy", META)
    c1.push()
    c2 = make_client(srv)
    c2.pull()                                            # чистая копия
    srv.seq += 1
    srv.changes.append({"op": "delete", "seq": srv.seq,
                        "item": {"id": ITEM, "deleted": True}})
    rep = c2.pull()
    assert rep["conflicted"] == []
    assert ITEM not in c2.items
