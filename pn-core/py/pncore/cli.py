"""pn CLI: login, pull, push, status, export-json (§6 client)."""
from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from .sync import SyncClient

STATE_DIR = Path(os.environ.get("PN_HOME", Path.home() / ".pn"))
STATE_FILE = STATE_DIR / "client.json"


def _load_state() -> dict:
    if STATE_FILE.exists():
        return json.loads(STATE_FILE.read_text())
    return {}


def _save_state(st: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    STATE_FILE.write_text(json.dumps(st, indent=1))
    STATE_FILE.chmod(0o600)


def _client(args) -> SyncClient:
    st = _load_state()
    base_url = getattr(args, "url", None) or st.get("baseUrl") or "http://127.0.0.1:8000"
    email = st.get("email")
    tokens = st.get("tokens") or {}
    c = SyncClient(base_url, email, password=getattr(args, "password", None),
                   access_token=tokens.get("access"),
                   refresh_token=tokens.get("refresh"))
    return c


def cmd_login(args) -> int:
    email = args.email or input("email: ").strip()
    password = args.password or getpass.getpass("password: ")
    base_url = args.url or _load_state().get("baseUrl") or "http://127.0.0.1:8000"
    c = SyncClient(base_url, email, password=password)
    c.login()
    _save_state({"baseUrl": base_url, "email": email,
                 "tokens": {"access": c.access_token, "refresh": c.refresh_token}})
    print(f"logged in as {email}")
    return 0


def cmd_pull(args) -> int:
    c = _client(args)
    rep = c.pull()
    _client_persist_items(c)
    print(json.dumps(rep, ensure_ascii=False))
    return 0


def cmd_push(args) -> int:
    c = _client(args)
    rep = c.push()
    _client_persist_items(c)
    print(json.dumps(rep, ensure_ascii=False))
    return 0


def cmd_status(args) -> int:
    st = _load_state()
    items = st.get("items") or {}
    dirty = [i for i, v in items.items() if v.get("dirty")]
    print(json.dumps({"email": st.get("email"), "baseUrl": st.get("baseUrl"),
                      "cursor": st.get("cursor", 0), "items": len(items),
                      "dirty": dirty}, ensure_ascii=False, indent=1))
    return 0


def cmd_export_json(args) -> int:
    st = _load_state()
    out = st.get("items") or {}
    print(json.dumps(list(out.values()), ensure_ascii=False, indent=1))
    return 0


def _export_client(args) -> SyncClient:
    """Клиент с живым MK и полной историей (pull перед экспортом).
    MK выводится из email+пароля (PN_PASSWORD / --password / login-промпт)."""
    c = _client(args)
    if c._mk is None:
        pw = getattr(args, "password", None) or os.environ.get("PN_PASSWORD") \
            or getpass.getpass("password (для MK): ")
        from .crypto import mk_from_password
        c._mk = mk_from_password(c.email, pw)
    c.pull()
    return c


def cmd_export(args) -> int:
    from .export import export_user
    if args.source:                       # items-dir / export.json с диска
        source = args.source
    else:
        source = _export_client(args)
    files = export_user(source, args.fmt)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for rel, blob in files.items():
        f = out / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_bytes(blob)
    print(json.dumps({"fmt": args.fmt, "out": str(out),
                      "files": len(files)}, ensure_ascii=False))
    return 0


def cmd_import(args) -> int:
    from .export import import_data
    c = _client(args)
    rep = import_data(c, args.path, args.fmt)
    _client_persist_items(c)
    print(json.dumps({"fmt": args.fmt, "notes": len(rep["pushed"]),
                      "folders": len(rep["folders"]),
                      "ack": rep["ack"]}, ensure_ascii=False))
    return 0


def _client_persist_items(c: SyncClient) -> None:
    st = _load_state()
    exported = {row["id"]: row for row in json.loads(c.export_json())}
    merged = st.get("items") or {}
    merged.update(exported)
    st["items"] = merged
    st["cursor"] = c.cursor
    st["tokens"] = {"access": c.access_token, "refresh": c.refresh_token}
    _save_state(st)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="pn", description="PersonalNotes client")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("login")
    s.add_argument("--email")
    s.add_argument("--password")
    s.add_argument("--url")
    s.set_defaults(fn=cmd_login)
    for name, fn in (("pull", cmd_pull), ("push", cmd_push)):
        s = sub.add_parser(name)
        s.add_argument("--url")
        s.set_defaults(fn=fn)
    s = sub.add_parser("status")
    s.set_defaults(fn=cmd_status)
    s = sub.add_parser("export-json")
    s.set_defaults(fn=cmd_export_json)
    s = sub.add_parser("export", help="экспорт: json|md|enex (SPEC §2.1)")
    s.add_argument("--fmt", choices=("json", "md", "enex"), required=True)
    s.add_argument("--out", required=True, help="выходная директория")
    s.add_argument("--source", help="items-dir/export.json вместо live-сервера")
    s.add_argument("--url")
    s.add_argument("--password")
    s.set_defaults(fn=cmd_export)
    s = sub.add_parser("import", help="импорт: json|md|enex|txt (SPEC §2.1)")
    s.add_argument("--fmt", choices=("json", "md", "enex", "txt"), required=True)
    s.add_argument("--path", required=True, help="файл или директория")
    s.add_argument("--url")
    s.add_argument("--password")
    s.set_defaults(fn=cmd_import)
    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
