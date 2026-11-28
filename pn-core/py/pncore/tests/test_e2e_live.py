"""Live E2E (M3): живой dev-сервер на 127.0.0.1:8941+ (порт из PN_E2E_PORT,
default 8941; занят — следующий свободный) + полный pncore-флоу:
bootstrap owner -> login -> MK -> 3 notes push/pull -> 409-conflict merge двух
SyncClients -> publish snapshot -> GET /p/<slug>/ -> publishedSlug -> unpublish.

Маркер slow — по умолчанию deselected (addopts в pyproject).
Запуск:  uv run pytest -m slow   (или python e2e_selftest.py [port])"""
import os
import subprocess
import tempfile
from pathlib import Path

import pytest

import e2e_selftest as e2e


@pytest.mark.slow
def test_live_server_full_flow():
    port = e2e._free_port(int(os.environ.get("PN_E2E_PORT", "8941")))
    with tempfile.TemporaryDirectory() as td:
        proc, base = e2e.start_server(port, Path(td) / "e2e.sqlite3")
        try:
            report: dict = {}
            e2e.run_scenario(base, report)
            assert report == {"login": True, "push_pull": True,
                              "conflict_merge": True, "publish": True,
                              "revisions": True}
        finally:
            proc.terminate()
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
