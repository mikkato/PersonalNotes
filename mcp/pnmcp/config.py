"""Конфигурация из окружения (disk-sync-revision).

env:
  YADISK_TOKEN  — OAuth-токен Яндекс.Диска (обязателен)
  YADISK_PATH   — путь контейнера (default app:PersonalNotes/PersonalNotes.pnote)
  PN_PASSWORD   — пароль (только для MK; обязателен)
  PN_ACCOUNT    — аккаунтный id для MK-соли (default "default"; СМ. client.py:
                  mk_from_password(account, password) — Flutter-клиент обязан
                  использовать ТОТ ЖЕ account)
  PN_MCP_DEVICE — имя устройства в заголовке контейнера (default "pnmcp")
  PN_MCP_CACHE  — путь SQLite-кэша (default %LOCALAPPDATA%/pnmcp/cache.db / ~/.local/share/...)
  PN_MCP_TTL    — TTL инкрементального pull, сек (default 5.0)
  PN_MCP_SCOPES — декларация намерений клиента, напр. "read,write" (default "read")

HTTP-серверные поля (PN_URL / PN_PAT / PN_EMAIL / JWT token_file) удалены:
сервер выведен из стека, синк идёт на Яндекс.Диск (pn-core pncore.disk).
"""
from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_YADISK_PATH = "app:PersonalNotes/PersonalNotes.pnote"
DEFAULT_ACCOUNT = "default"
VALID_SCOPES = ("read", "write")


class ConfigError(Exception):
    """Отсутствует/некорректная обязательная переменная окружения."""


def default_cache_path() -> Path:
    """%LOCALAPPDATA%/pnmcp/cache.db на Windows, иначе ~/.local/share/pnmcp/cache.db."""
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
    else:
        base = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local" / "share")
    return Path(base) / "pnmcp" / "cache.db"


@dataclass
class Config:
    token: str | None = None          # OAuth-токен Яндекс.Диска
    path: str = DEFAULT_YADISK_PATH   # путь контейнера на Диске
    account: str = DEFAULT_ACCOUNT    # MK-salt (паритет с Flutter-клиентом)
    password: str | None = None       # только для MK, на транспорт не уходит
    device: str = "pnmcp"             # header.device в контейнере
    cache_path: Path = field(default_factory=default_cache_path)
    ttl: float = 5.0
    scopes: tuple[str, ...] = ("read",)

    @staticmethod
    def from_env() -> "Config":
        missing = [k for k in ("YADISK_TOKEN", "PN_PASSWORD")
                   if not os.environ.get(k)]
        if missing:
            raise ConfigError(f"missing required env: {', '.join(missing)}")
        ttl_raw = os.environ.get("PN_MCP_TTL", "5.0")
        try:
            ttl = float(ttl_raw)
        except ValueError:
            raise ConfigError(f"PN_MCP_TTL must be a number, got {ttl_raw!r}") from None
        scopes_raw = os.environ.get("PN_MCP_SCOPES", "read")
        scopes = tuple(s.strip() for s in scopes_raw.split(",") if s.strip())
        bad = [s for s in scopes if s not in VALID_SCOPES]
        if bad:
            raise ConfigError(f"PN_MCP_SCOPES: unknown scope(s): {', '.join(bad)}")
        cache = os.environ.get("PN_MCP_CACHE")
        return Config(
            token=os.environ["YADISK_TOKEN"],
            path=os.environ.get("YADISK_PATH", DEFAULT_YADISK_PATH),
            account=os.environ.get("PN_ACCOUNT", DEFAULT_ACCOUNT),
            password=os.environ["PN_PASSWORD"],
            device=os.environ.get("PN_MCP_DEVICE", "pnmcp"),
            cache_path=Path(cache) if cache else default_cache_path(),
            ttl=ttl,
            scopes=scopes,
        )
