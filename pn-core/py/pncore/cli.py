"""pn CLI (server-less): pull/push/sync/status/export-json/export/import + Recovery Kit.

Единственный синк-бэкенд — один E2EE-контейнер на Яндекс.Диске
(pncore.disk.DiskSyncClient + pncore.yadisk.YandexDiskTransport).
Сервера/аккаунтов нет: MK выводится из (account, password), где account —
стабильный id хранилища (env PN_ACCOUNT, default "default"; ВАЖНО: другой
account = другой MK = контейнер не откроется). OAuth-токен Диска — env
YADISK_TOKEN. Локальный кэш снимков items — PN_HOME/client.json
(по умолчанию ~/.pn/client.json), как и раньше.
"""
from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from .disk import DiskSyncClient
from .kit import write_kit_file
from .yadisk import DEFAULT_PATH, YandexDiskTransport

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


def _account(args) -> str:
    return getattr(args, "account", None) or os.environ.get("PN_ACCOUNT") \
        or "default"


def _password(args, prompt: str) -> str:
    return getattr(args, "password", None) or os.environ.get("PN_PASSWORD") \
        or getpass.getpass(prompt)


def _client(args, *, prompt: str = "password (для MK): ") -> DiskSyncClient:
    """MK из (account, password); транспорт — Яндекс.Диск (YADISK_TOKEN)."""
    from .crypto import mk_from_password
    token = os.environ.get("YADISK_TOKEN")
    if not token:
        raise SystemExit("env YADISK_TOKEN is required "
                         "(OAuth-токен Яндекс.Диска)")
    account = _account(args)
    mk = mk_from_password(account, _password(args, prompt))
    transport = YandexDiskTransport(token,
                                    path=getattr(args, "disk_path", None)
                                    or os.environ.get("PN_DISK_PATH")
                                    or DEFAULT_PATH)
    return DiskSyncClient(mk, getattr(args, "device", None) or "pn-cli",
                          transport)


def _client_persist_items(c: DiskSyncClient) -> None:
    st = _load_state()
    exported = {row["id"]: row for row in json.loads(_export_json(c))}
    merged = st.get("items") or {}
    merged.update(exported)
    st["items"] = merged
    _save_state(st)


def _export_json(c: DiskSyncClient) -> str:
    """Items клиента в export-формате (SPEC §2.1), без сети."""
    out = []
    for item_id in sorted(c.items):
        it = c.items[item_id]
        try:
            text, meta = c.get_note(item_id)
        except Exception:  # noqa: BLE001
            text, meta = None, None
        out.append({"id": item_id, "kind": it.kind, "text": text,
                    "meta": meta, "openMeta": it.open_meta,
                    "version": it.version, "dirty": it.dirty,
                    "updatedAt": it.updated_at})
    return json.dumps(out, ensure_ascii=False, indent=1)


# ---- sync commands ----

def cmd_pull(args) -> int:
    c = _client(args)
    rep = c.snapshot_pull()
    _client_persist_items(c)
    print(json.dumps(rep, ensure_ascii=False))
    return 0


def cmd_push(args) -> int:
    c = _client(args)
    c.snapshot_pull()          # read-before-write baseline
    rep = c.snapshot_push()
    _client_persist_items(c)
    print(json.dumps(rep, ensure_ascii=False))
    return 0


def cmd_sync(args) -> int:
    c = _client(args)
    rep = c.sync()
    _client_persist_items(c)
    print(json.dumps(rep, ensure_ascii=False))
    return 0


def cmd_status(args) -> int:
    c = _client(args)
    rep = c.snapshot_pull()
    dirty = [i for i, v in sorted(c.items.items()) if v.dirty]
    print(json.dumps({"account": _account(args),
                      "items": len(c.items),
                      "tombstones": len(c.tombstones),
                      "counter": c.counter,
                      "remoteSnapshotId": c.remote_snapshot_id,
                      "dirty": dirty},
                     ensure_ascii=False, indent=1))
    if rep.get("container_error"):
        print("WARNING: контейнер не читается текущим MK:",
              rep["container_error"], file=sys.stderr)
    return 0


def cmd_status_local(args) -> int:
    st = _load_state()
    out = st.get("items") or {}
    print(json.dumps(list(out.values()), ensure_ascii=False, indent=1))
    return 0


def cmd_export(args) -> int:
    from .export import export_user
    if args.source:                       # items-dir / export.json с диска
        source = args.source
    else:
        c = _client(args)
        c.snapshot_pull()                 # полный контейнер перед экспортом
        source = c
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
    c.snapshot_pull()                     # не перетирать чужое вслепую
    rep = import_data(c, args.path, args.fmt)
    _client_persist_items(c)
    print(json.dumps({"fmt": args.fmt, "notes": len(rep["pushed"]),
                      "folders": len(rep["folders"]),
                      "ack": rep["ack"]}, ensure_ascii=False))
    return 0


# ---- Recovery Kit (RECOVERY_KIT_DESIGN D3, полностью локальный) ----

def _print_kit(kit: dict, out_path: Path) -> None:
    write_kit_file(out_path, kit["file"])
    print(f"kit file: {out_path}")
    print(f"keycheck (kitFp, hex): {kit['keycheckHex']}")
    print("words (нигде не хранить отдельно — эквивалентны KitKey, D2):")
    print("  " + " ".join(kit["words"]))
    print("recovery codes (12; это последний момент их увидеть):")
    for i, code in enumerate(kit["codes"], 1):
        print(f"  {i:2d}. {code}")


def cmd_kit_new(args) -> int:
    """MK из account+пароля -> комплект + вывод 12 кодов + .pnkit (D3).
    Сервера нет: регистрация не нужна — MK выводится из (account, password),
    комплект — страховка на случай потери пароля."""
    from .crypto import mk_from_password
    from .kit import generate_kit
    account = _account(args)
    password = _password(args, "password: ")
    mk = mk_from_password(account, password)
    kit = generate_kit(account, mk)
    out = Path(args.kit_file or f"pn-recovery-{account}.pnkit")
    _print_kit(kit, out)
    print("сохрани файл и ≥4 кода в двух местах")
    return 0


def cmd_kit_open(args) -> int:
    """`.pnkit` + (слова | ≥4 кода) → MK (D3 CLI recovery path)."""
    from .kit import KitError, restore_mk
    file_bytes = open(args.file, "rb").read()
    account = args.account or input("account: ").strip()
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
        mk, payload = restore_mk(file_bytes, account,
                                 words=args.words, codes=codes or None)
    except KitError:
        print("не удалось восстановить: проверьте файл и коды")
        return 1
    print(f"masterKeyHex: {mk.hex()}")
    print(f"payload account: {payload.get('email')} "
          f"createdAt: {payload.get('createdAt')}")
    if args.out:
        Path(args.out).write_text(mk.hex() + "\n")
        Path(args.out).chmod(0o600)
        print(f"MK hex записан: {args.out}")
    return 0


def cmd_kit_migrate(args) -> int:
    """legacy `.pnrecovery.json` → новый комплект (D3); старый файл удалить!
    Полностью локально: сверка MK(legacy) == MK(account+password), на
    сервер больше не пишем (его нет)."""
    from .crypto import mk_from_password
    from .kit import generate_kit, parse_legacy_recovery
    account, legacy_mk = parse_legacy_recovery(args.legacy_json)
    password = _password(args, f"password for {account}: ")
    if mk_from_password(account, password) != legacy_mk:
        print("не удалось восстановить: проверьте файл и пароль")
        return 1
    kit = generate_kit(account, legacy_mk)
    out = Path(args.kit_file or f"pn-recovery-{account}.pnkit")
    _print_kit(kit, out)
    print(f"WARNING: УДАЛИ legacy-файл {args.legacy_json} — MK там открытым текстом!")
    return 0


def _add_disk_opts(s: argparse.ArgumentParser) -> None:
    s.add_argument("--account",
                   help="id хранилища (env PN_ACCOUNT, default 'default')")
    s.add_argument("--password", help="мастер-пароль (env PN_PASSWORD)")
    s.add_argument("--disk-path", dest="disk_path",
                   help=f"путь контейнера на Диске (default {DEFAULT_PATH})")
    s.add_argument("--device", help="имя устройства в заголовке снапшота")


def main(argv=None) -> int:
    p = argparse.ArgumentParser(
        prog="pn",
        description="PersonalNotes client (E2EE-контейнер на Яндекс.Диске)")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name, fn, hlp in (("pull", cmd_pull, "только pull контейнера"),
                          ("push", cmd_push, "pull + push локальных изменений"),
                          ("sync", cmd_sync, "полный цикл с ретраями"),
                          ("status", cmd_status,
                           "состояние контейнера (pull, счётчики, dirty)")):
        s = sub.add_parser(name, help=hlp)
        _add_disk_opts(s)
        s.set_defaults(fn=fn)
    s = sub.add_parser("status-local", help="локальный кэш items без сети")
    s.set_defaults(fn=cmd_status_local)
    s = sub.add_parser("export", help="экспорт: json|md|enex (SPEC §2.1)")
    s.add_argument("--fmt", choices=("json", "md", "enex"), required=True)
    s.add_argument("--out", required=True, help="выходная директория")
    s.add_argument("--source", help="items-dir/export.json вместо live-контейнера")
    _add_disk_opts(s)
    s.set_defaults(fn=cmd_export)
    s = sub.add_parser("import", help="импорт: json|md|enex|txt (SPEC §2.1)")
    s.add_argument("--fmt", choices=("json", "md", "enex", "txt"), required=True)
    s.add_argument("--path", required=True, help="файл или директория")
    _add_disk_opts(s)
    s.set_defaults(fn=cmd_import)
    s = sub.add_parser("kit-new",
                       help="Recovery Kit из account+пароля: 12 кодов + .pnkit (D3)")
    s.add_argument("--account")
    s.add_argument("--password")
    s.add_argument("--kit-file", dest="kit_file",
                   help="куда положить .pnkit (default pn-recovery-<account>.pnkit)")
    s.set_defaults(fn=cmd_kit_new)
    s = sub.add_parser("kit-open",
                       help="открыть .pnkit словами или ≥4 кодами → MK (D3)")
    s.add_argument("file")
    s.add_argument("--account")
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
    s.add_argument("--kit-file", dest="kit_file")
    s.set_defaults(fn=cmd_kit_migrate)
    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
