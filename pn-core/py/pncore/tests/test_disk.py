"""Tests for server-less snapshot sync (pncore.disk) against a FakeDisk.

FakeDisk = вменяемый удалённый blob: get/put/sha; опционально симуляция
конкурентной записи (put другой стороны между нашими GET и PUT).
"""
from __future__ import annotations

import hashlib

import pytest

from pncore.crypto import mk_from_password
from pncore.disk import (ContainerError, DiskSyncClient, build_container,
                         parse_container)
from pncore.disk import now_iso

MK = mk_from_password("u@test.dev", "password-1234")


class FakeDisk:
    def __init__(self):
        self.data: bytes | None = None

    def get(self):
        return self.data

    def put(self, data):
        self.data = data

    def sha(self):
        return None if self.data is None else hashlib.sha256(
            self.data).hexdigest()


def _client(disk, device="devA"):
    return DiskSyncClient(MK, device, disk, sleep=lambda s: None)


def test_container_roundtrip_and_tamper():
    c = _client(FakeDisk())
    c.new_note("01A", "раз", {"title": "t", "tags": ["x"]})
    blob = c.snapshot_build()
    doc = parse_container(blob, MK)
    assert doc["header"]["schema"] == 1
    assert doc["header"]["itemsCount"] == 1
    with pytest.raises(ContainerError):
        parse_container(blob[:-4] + bytes(4), MK)      # auth fail
    with pytest.raises(ContainerError):
        parse_container(b"XXXX" + blob[4:], MK)        # bad magic


def test_first_push_then_second_client_pulls():
    disk = FakeDisk()
    a = _client(disk, "devA")
    a.new_note("01A", "привет", {"title": "A"})
    a.new_note("01B", "заметка", {"title": "B"})
    r = a.sync()
    assert r["push"]["pushed"] == ["01A", "01B"]
    assert not any(i.dirty for i in a.items.values())

    b = _client(disk, "devB")
    rb = b.sync()
    assert sorted(rb["pull"]["applied"]) == ["01A", "01B"]
    assert b.get_note("01A")[0] == "привет"


def test_idle_when_no_changes():
    disk = FakeDisk()
    a = _client(disk)
    a.new_note("01A", "x", {"title": "t"})
    a.sync()
    r = a.sync()
    assert r.get("idle") is True


def test_concurrent_edit_merges_both_sides():
    disk = FakeDisk()
    a = _client(disk, "devA")
    a.new_note("01A", "line1\nline2\nline3", {"title": "t"})
    a.sync()
    b = _client(disk, "devB")
    b.sync()                                   # pull baseline
    a.set_note("01A", "line1-editedA\nline2\nline3", {"title": "t"})
    b.set_note("01A", "line1\nline2\nline3-editedB", {"title": "t"})
    a.sync()                                   # A wins the file race
    rb = b.sync()                              # B: lost_update? no: pull-merge-push
    text = b.get_note("01A")[0]
    assert "line1-editedA" in text and "line3-editedB" in text
    assert rb["push"]["pushed"] == ["01A"]


def test_file_race_postcondition_lost_update():
    disk = FakeDisk()
    a = _client(disk, "devA")
    a.new_note("01A", "base", {"title": "t"})
    a.sync()
    b = _client(disk, "devB")
    b.sync()

    class Racer(FakeDisk):
        """C чужой стороны пишет после нашего read-before-write sha()."""
        def __init__(self, inner):
            self.inner, self.fired = inner, False

        def get(self):
            return self.inner.get()

        def sha(self):
            if not self.fired:
                self.fired = True
                return self.inner.sha()        # честный baseline
            # между PUT и post-condition — чужая запись
            self.inner.put(self.inner.data + b"x")
            return self.inner.sha()

        def put(self, data):
            self.inner.put(data)

    b.transport = Racer(disk)
    b.set_note("01A", "base + local edit", {"title": "t"})
    r = b.sync()
    # post-condition видит чужой хеш -> ретраи исчерпаны -> lost_update,
    # правка остаётся dirty (ничего не потеряно)
    assert r["push"]["lost_update"] is True
    assert b.items["01A"].dirty is True
    assert r["attempts"] == 3


def test_deletion_wins_over_older_remote_copy():
    disk = FakeDisk()
    a = _client(disk, "devA")
    a.new_note("01A", "x", {"title": "t"})
    a.sync()
    b = _client(disk, "devB")
    b.sync()
    b.delete_note("01A")
    b.sync()
    # A был офлайн с not-dirty копией
    r = a.sync()
    assert "01A" not in a.items
    assert "01A" in a.tombstones


def test_edit_after_delete_resurrects_as_conflict():
    disk = FakeDisk()
    a = _client(disk, "devA")
    a.new_note("01A", "x", {"title": "t"})
    a.sync()
    b = _client(disk, "devB")
    b.sync()
    b.delete_note("01A")
    b.sync()
    # A правит локально (dirty поверх удаления); updatedAt выставляем явно
    # строго позже deletedAt (wall-clock tie по мс делал тест недетерминированным)
    a.set_note("01A", "recovery edit", {"title": "t"})
    a.items["01A"].updated_at = "2999-01-01T00:00:00.000Z"
    r = a.sync()
    assert "01A" in a.items and a.items["01A"].dirty is False
    assert "01A" not in a.tombstones
    rb = b.sync()
    assert "01A" in rb["pull"]["conflicted"] or "01A" in rb["pull"]["applied"]
    assert b.get_note("01A")[0] == "recovery edit"


def test_tombstone_ttl_purge():
    disk = FakeDisk()
    a = _client(disk)
    a.new_note("01A", "x", {"title": "t"})
    a.sync()
    a.delete_note("01A")
    a.ttl_days = -1                 # просроченный TTL
    a.tombstones["01A"]["ttlExpiry"] = "2000-01-01T00:00:00Z"
    a.sync()
    assert a.tombstones == {}
    doc = parse_container(disk.data or b"", MK)
    assert doc["tombstones"] == []


def test_pending_put_recovery_acks_without_remerge():
    disk = FakeDisk()
    a = _client(disk)
    a.new_note("01A", "x", {"title": "t"})
    snap = a.snapshot_build()
    disk.put(snap)
    a.pending_put = {"snapshotId": "X", "sha": disk.sha(),
                     "itemIds": ["01A"]}
    r = a.sync()
    assert r["recovered"] == ["01A"]
    assert not a.items["01A"].dirty


def test_ghost_persister_signals():
    disk = FakeDisk()
    calls = []
    a = _client(disk)
    a.ghost_persister = lambda i, g, u: calls.append((i, g is not None))
    a.new_note("01A", "x", {"title": "t"})
    a.sync()
    assert ("01A", True) in calls          # ghost after ack
    a.delete_note("01A")
    assert ("01A", False) in calls         # removal signal


def test_unsupported_schema_refuses():
    doc_items = []
    import json as _json
    from pncore.crypto import _rand, _x_encrypt
    from pncore.disk import CONTAINER_AAD, MAGIC
    pt = _json.dumps({"header": {"schema": 99}, "items": [],
                      "tombstones": []}).encode()
    n = _rand(24)
    blob = MAGIC + n + _x_encrypt(MK, n, pt, CONTAINER_AAD)
    with pytest.raises(ContainerError):
        parse_container(blob, MK)
