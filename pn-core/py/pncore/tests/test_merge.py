"""Merge tests: every canonical vector in pn-core/vectors/merge-*.json plus
determinism/idempotence properties."""
import json
from pathlib import Path

import pytest

from pncore.merge import merge

VECTORS_DIR = Path(__file__).resolve().parents[3] / "vectors"


def _vectors():
    return sorted(VECTORS_DIR.glob("merge-*.json"))


IDS = [p.name for p in _vectors()]


def test_vector_count():
    assert len(IDS) >= 12, f"only {len(IDS)} merge vectors"


@pytest.mark.parametrize("path", _vectors(), ids=IDS)
def test_merge_vector(path):
    v = json.loads(path.read_text(encoding="utf-8"))
    got = merge(v["base"], v["local"], v["remote"])
    exp = v["expected"]
    assert got["text"] == exp["text"], "text mismatch"
    assert got["meta"] == exp["meta"], "meta mismatch"
    assert got["flags"] == exp.get("flags", {}), "flags mismatch"


@pytest.mark.parametrize("path", _vectors(), ids=IDS)
def test_merge_deterministic(path):
    v = json.loads(path.read_text(encoding="utf-8"))
    a = merge(v["base"], v["local"], v["remote"])
    for _ in range(3):
        assert merge(v["base"], v["local"], v["remote"]) == a


@pytest.mark.parametrize("path", _vectors(), ids=IDS)
def test_merge_noop_side(path):
    """merge(base, X, base) must equal X's text when base==remote."""
    v = json.loads(path.read_text(encoding="utf-8"))
    got = merge(v["base"], v["local"], v["base"])
    assert got["text"] == v["local"]["text"]
