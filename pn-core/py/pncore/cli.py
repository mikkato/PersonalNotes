"""pn CLI: login, pull, push, status, export-json (§6 client)."""
from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from .kit import write_kit_file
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


# ---- Recovery Kit (RECOVERY_KIT_DESIGN D3) ----

def _print_kit(kit: dict, out_path: Path) -> None:
    write_kit_file(out_path, kit["file"])
    print(f"kit file: {out_path}")
    print(f"keycheck (kitFp, hex): {kit['keycheckHex']}")
    print("words (нигде не хранить отдельно — эквивалентны KitKey, D2):")
    print("  " + " ".join(kit["words"]))
    print("recovery codes (12; это последний момент их увидеть):")
    for i, code in enumerate(kit["codes"], 1):
        print(f"  {i:2d}. {code}")


def cmd_register(args) -> int:
    """register + генерация комплекта + вывод 12 кодов + атомарная запись .pnkit (D3)."""
    import getpass as _gp
    import httpx
    from .crypto import mk_from_password
    from .kit import generate_kit
    email = (args.email or input("email: ")).strip()
    password = args.password or _gp.getpass("password: ")
    invite = args.invite or input("invite code: ").strip()
    base_url = args.url or _load_state().get("baseUrl") or "http://127.0.0.1:8000"
    mk = mk_from_password(email, password)
    kit = generate_kit(email, mk)
    body = {"inviteCode": invite, "email": email, "password": password,
            "deviceName": "pncore-py", "kitFp": kit["keycheckHex"]}
    r = httpx.post(f"{base_url}/api/auth/register", json=body, timeout=30.0)
    r.raise_for_status()
    d = r.json()
    out = Path(args.kit_file or f"pn-recovery-{email.split('@')[0]}.pnkit")
    _print_kit(kit, out)
    _save_state({"baseUrl": base_url, "email": email,
                 "tokens": {"access": d.get("access"), "refresh": d.get("refresh")}})
    print("registered; сохрани файл и ≥4 кода в двух местах")
    return 0


def cmd_kit_open(args) -> int:
    """`.pnkit` + (слова | ≥4 кода) → MK (D3 CLI recovery path)."""
    from .kit import KitError, restore_mk
    file_bytes = open(args.file, "rb").read()
    email = args.email or input("email: ").strip()
    codes = args.codes or []
    if len(codes) < 4 and getattr(args, "codes_file", None):
        codes = [ln.strip() for ln in
                 open(args.codes_file, encoding="utf-8") if ln.strip()]
    if not codes and not args.words and sys.stdin.isatty():
        lines = []
        print("вставь коды (4..12, по строке на код, пустая строка — конец):")
        while True:
            ln = input().strip()
            if not ln:
                break
            lines.append(ln)
        codes = lines
    try:
        mk, payload = restore_mk(file_bytes, email,
                                 words=args.words, codes=codes or None)
    except KitError:
        print("не удалось восстановить: проверьте файл и коды")
        return 1
    print(f"masterKeyHex: {mk.hex()}")
    print(f"payload email: {payload.get('email')} createdAt: {payload.get('createdAt')}")
    if args.out:
        Path(args.out).write_text(mk.hex() + "\n")
        Path(args.out).chmod(0o600)
        print(f"MK hex записан: {args.out}")
    return 0


def cmd_kit_migrate(args) -> int:
    """legacy `.pnrecovery.json` → новый комплект (D3); старый файл удалить!"""
    import getpass as _gp
    from .crypto import mk_from_password
    from .kit import parse_legacy_recovery
    email, legacy_mk = parse_legacy_recovery(args.legacy_json)
    password = args.password or os.environ.get("PN_PASSWORD") \
        or _gp.getpass(f"password for {email}: ")
    if mk_from_password(email, password) != legacy_mk:
        # сверка без oracle-утечки: пароль нужен, чтобы сервер мог заменить verifier
        print("не удалось восстановить: проверьте файл и коды")
        return 1
    from .kit import generate_kit
    kit = generate_kit(email, legacy_mk)
    out = Path(args.kit_file or f"pn-recovery-{email.split('@')[0]}.pnkit")
    _print_kit(kit, out)
    base_url = args.url or _load_state().get("baseUrl") or "http://127.0.0.1:8000"
    c = SyncClient(base_url, email, password=password)
    c.login()
    r = c._http.put("/api/auth/kit", json={"kitFp": kit["keycheckHex"]},
                    headers=c._headers())
    r.raise_for_status()
    print(f"WARNING: УДАЛИ legacy-файл {args.legacy_json} — MK там открытым текстом!")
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
    s = sub.add_parser("register",
                       help="регистрация + Recovery Kit: 12 кодов + .pnkit (D3)")
    s.add_argument("--email")
    s.add_argument("--password")
    s.add_argument("--invite")
    s.add_argument("--url")
    s.add_argument("--kit-file", dest="kit_file",
                   help="куда положить .pnkit (default pn-recovery-<local>.pnkit)")
    s.set_defaults(fn=cmd_register)
    s = sub.add_parser("kit-open",
                       help="открыть .pnkit словами или ≥4 кодами → MK (D3)")
    s.add_argument("file")
    s.add_argument("--email")
    s.add_argument("--words", nargs=32, metavar="WORD",
                   help="32 слова-пароль (вместо кодов)")
    s.add_argument("--codes", nargs="+", metavar="CODE",
                   help="4..12 recovery-кодов")
    s.add_argument("--codes-file", dest="codes_file",
                   help="файл с кодами (по строке на код)")
    s.add_argument("--out", help="файл, куда записать MK hex")
    s.set_defaults(fn=cmd_kit_open)
    s = sub.add_parser("kit-migrate",
                       help="legacy .pnrecovery.json → новый .pnkit + коды (D3)")
    s.add_argument("legacy_json")
    s.add_argument("--password")
    s.add_argument("--url")
    s.add_argument("--kit-file", dest="kit_file")
    s.set_defaults(fn=cmd_kit_migrate)
    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
