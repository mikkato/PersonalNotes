"""Живой dart->py interop: конверты, запечатанные Dart-реализацией
(fixtures/seal_dart.json, генератор pn-core/dart/tool/gen_seal_dart.dart),
распечатываются Python'ом и совпадают побайтово/по-структурно."""
import base64
import json
from pathlib import Path

import pytest

from pncore.crypto import unseal_note

FIXTURE = Path(__file__).resolve().parents[3] / "dart" / "test" / "fixtures" / "seal_dart.json"

@pytest.mark.skipif(not FIXTURE.exists(), reason="dart fixtures not generated")
def test_dart_sealed_unseals_in_python():
    vectors = json.loads(FIXTURE.read_text(encoding="utf-8"))
    assert len(vectors) >= 3
    for v in vectors:
        mk = bytes.fromhex(v["mkHex"])
        text, meta = unseal_note(v["id"], mk, v["envelope"])
        assert text == v["expectText"]
        assert meta == v["expectMeta"]
