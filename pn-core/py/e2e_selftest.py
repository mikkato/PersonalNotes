"""M3 E2E selftest: живой dev-сервер PersonalNotes + полный pncore-флоу.

Не требует подготовленного сервера: subprocess'ом поднимает Django dev-сервер
(`manage.py runserver`) на 127.0.0.1:PN_E2E_PORT (default 8941 — НЕ 8931),
с отдельной SQLite (PN_DB в tmp), бутстрапит owner как docker-entrypoint.sh
(PN_BOOTSTRAP_EMAIL/PASSWORD через manage.py shell), затем:

  login -> MK -> 3 заметки push -> pull вторым клиентом -> edit ->
  409-конфликт merge двух SyncClients -> publish snapshot -> GET /p/<slug>/ ->
  publishedSlug в item payload -> unpublish.

Ручной запуск:  uv run python e2e_selftest.py [port]
В pytest:       pncore/tests/test_e2e_live.py (маркер slow).
"""
from __future__ import annotations

import os
import socket
import subprocess
import sys
import time
from pathlib import Path

import httpx

from pncore.crypto import mk_from_password, seal_note, unseal_note
from pncore.sync import SyncClient, ulid

SERVER_DIR = Path(__file__).resolve().parent.parent.parent / "server"
OWNER_EMAIL = "e2e-owner@example.com"
OWNER_PW = "e2e-bootstrap-password-42"

NOTE1 = "Заметка раз\nbase line two\nbase line three"


def _free_port(preferred: int) -> int:
    for port in range(preferred, preferred + 20):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    raise RuntimeError("no free port")


def start_server(port: int, db_path: Path):
    """migrate + bootstrap owner + runserver --noreload (свой PN_DB в tmp)."""
    env = {**os.environ,
           "PN_DB": str(db_path),
           "PN_DEBUG": "1",
           "PN_BOOTSTRAP_EMAIL": OWNER_EMAIL,
           "PN_BOOTSTRAP_PASSWORD": OWNER_PW}
    uv = "uv"   # сервер живёт в СВОЁМ venv — всё через uv в SERVER_DIR
    def run(args, **kw):
        r = subprocess.run([uv, "run"] + args, cwd=SERVER_DIR, env=env,
                           capture_output=True, text=True, timeout=300, **kw)
        if r.returncode != 0:
            raise RuntimeError(f"{args} failed: {r.stdout}\n{r.stderr}")
        return r
    run(["manage.py", "migrate", "--noinput"])
    # bootstrap owner — та же механика, что docker-entrypoint.sh
    bootstrap = (
        "import os\n"
        "from core.models import User\n"
        f"e, p = {OWNER_EMAIL!r}, {OWNER_PW!r}\n"
        "if not User.objects.filter(email__iexact=e).exists():\n"
        "    User.objects.create_superuser(e, p)\n"
        "    print('bootstrapped owner', e)\n")
    run(["manage.py", "shell", "-c", bootstrap])
    proc = subprocess.Popen([uv, "run", "manage.py", "runserver",
                             f"127.0.0.1:{port}", "--noreload",
                             "--skip-checks"],
                            cwd=SERVER_DIR, env=env,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    base = f"http://127.0.0.1:{port}"
    for _ in range(120):                       # до 60 с на старт (Windows)
        try:
            if httpx.get(base + "/api/auth/login", timeout=2).status_code in (200, 405, 400):
                return proc, base
        except Exception:  # noqa: BLE001
            pass
        if proc.poll() is not None:
            raise RuntimeError("server died at startup")
        time.sleep(0.5)
    proc.terminate()
    raise RuntimeError("server did not come up")


def run_scenario(base: str, report: dict) -> None:
    """Полный флоу против живого сервера; кидает AssertionError на провале."""
    email, pw = OWNER_EMAIL, OWNER_PW
    # ---- login (device) + MK ----
    c1 = SyncClient(base, email, pw)
    c1.login()
    assert c1.access_token
    assert len(mk_from_password(email, pw)) == 32
    report["login"] = True

    # ---- 3 заметки: push -> pull вторым клиентом ----
    ids = []
    for i, txt in enumerate((NOTE1, "Заметка два\nтело два", "Third note")):
        iid = ulid()
        ids.append(iid)
        meta = {"title": txt.split("\n", 1)[0], "tags": ["э2е"], "pinned": i == 0,
                "folderId": None, "markdown": True, "deleted": False,
                "trashedAt": None}
        c1.new_note(iid, txt, meta, open_meta={"deleted": False,
                                               "sortKey": f"0|{iid}",
                                               "folderOpenId": None,
                                               "published": False})
    rep = c1.push()
    assert len(rep["pushed"]) == 3, rep
    c2 = SyncClient(base, email, pw)
    c2.login()
    q = c2.pull()
    assert set(ids) <= set(q["applied"]), q
    report["push_pull"] = True

    # ---- edit + 409-конфликт merge двух клиентов ----
    # c1 правит tail, c2 держит локальную правку head (не канутую) и sync'ит.
    _, m1 = c1.get_note(ids[0])
    c1.set_note(ids[0], NOTE1 + "\nadded by c1", m1)
    c1.push()
    _, m1b = c2.get_note(ids[0])               # старая база у c2
    c2.set_note(ids[0], "added by c2\n" + NOTE1, m1b)
    rep2 = c2.sync()                            # dirty + remote -> merge
    merged_any = (ids[0] in rep2["push"]["merged"] or
                  ids[0] in rep2["push"]["conflicted"] or
                  ids[0] in rep2["pull"]["merged"] or
                  ids[0] in rep2["pull"]["conflicted"])
    assert merged_any or rep2["push2"]["pushed"], rep2
    text, _ = c2.get_note(ids[0])
    assert "added by c2" in text and "added by c1" in text, text
    c1b = SyncClient(base, email, pw)
    c1b.login()
    c1b.pull()
    assert c1b.get_note(ids[0])[0] == text     # merge сошёлся к консенсусу
    report["conflict_merge"] = True

    # ---- publish snapshot -> GET /p/<slug>/ ----
    _, m = c1b.get_note(ids[1])
    html = "<h1>Заметка два</h1><p>«снимок» &amp; safe</p>"
    r = httpx.post(f"{base}/api/items/{ids[1]}/publish",
                   json={"slug": "e2e-snapshot", "snapshotHtml": html},
                   headers={"Authorization": f"Bearer {c1b.access_token}"})
    assert r.status_code == 200, r.text
    pub = httpx.get(f"{base}/p/e2e-snapshot/")
    assert pub.status_code == 200 and "text/html" in pub.headers["content-type"]
    assert "Заметка два".encode() in pub.content
    # publishedSlug + published в payload (read via sync)
    c3 = SyncClient(base, email, pw)
    c3.login()
    c3.pull()
    it = c3.items[ids[1]]
    assert it.published_slug == "e2e-snapshot"
    assert it.open_meta.get("published") is True
    # unpublish -> 404
    r = httpx.request("DELETE", f"{base}/api/items/{ids[1]}/publish",
                      headers={"Authorization": f"Bearer {c1b.access_token}"})
    assert r.status_code == 200
    assert httpx.get(f"{base}/p/e2e-snapshot/").status_code == 404
    c3b = SyncClient(base, email, pw)
    c3b.login()
    c3b.pull()
    assert c3b.items[ids[1]].published_slug is None
    report["publish"] = True

    # ---- revisions (M1) вокруг publish bump ----
    r = httpx.get(f"{base}/api/items/{ids[1]}/revisions?limit=10",
                  headers={"Authorization": f"Bearer {c1b.access_token}"})
    assert r.status_code == 200 and r.json()["revisions"]
    report["revisions"] = True


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    port = int(argv[0]) if argv else int(os.environ.get("PN_E2E_PORT", "8941"))
    port = _free_port(port)
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        proc, base = start_server(port, Path(td) / "e2e.sqlite3")
        try:
            report: dict = {}
            run_scenario(base, report)
            print("E2E OK:", base, report)
            return 0
        finally:
            proc.terminate()
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()


if __name__ == "__main__":
    sys.exit(main())
