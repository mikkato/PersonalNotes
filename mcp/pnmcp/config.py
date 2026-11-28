"""Конфигурация из окружения (PAT_MCP_DESIGN §4.2).

env:
  PN_URL        — адрес сервера (default https://jin.mytolm.ru)
  PN_EMAIL      — email аккаунта (обязателен; из него MK-salt)
  PN_PASSWORD   — пароль (только для MK; обязателен)
  PN_PAT        — Bearer-токен `pn_...` (обязателен, regex-валидация)
  PN_MCP_CACHE  — путь SQLite-кэша (default %LOCALAPPDATA%/pnmcp/cache.db / ~/.local/share/...)
  PN_MCP_TTL    — TTL инкрементального pull, сек (default 5.0)
  PN_MCP_SCOPES — декларация намерений клиента, напр. "read,write" (default "read"; §5.4)
  PN_TOKEN_FILE — остаётся для pn CLI; MCP его не трогает
"""
from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_URL = "https://jin.mytolm.ru"
PAT_RE = re.compile(r"^pn_[A-Za-z0-9_-]{43}$")
VALID_SCOPES = ("read", "write", "publish")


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
    url: str = DEFAULT_URL
    email: str | None = None
    password: str | None = None
    token_file: Path | None = None
    pat: str | None = None
    cache_path: Path = field(default_factory=default_cache_path)
    ttl: float = 5.0
    scopes: tuple[str, ...] = ("read",)

    @staticmethod
    def from_env() -> "Config":
        missing = [k for k in ("PN_EMAIL", "PN_PASSWORD", "PN_PAT")
                   if not os.environ.get(k)]
        if missing:
            raise ConfigError(f"missing required env: {', '.join(missing)}")
        pat = os.environ["PN_PAT"]
        if not PAT_RE.match(pat):
            raise ConfigError("PN_PAT must match ^pn_[A-Za-z0-9_-]{43}$")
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
        tf = os.environ.get("PN_TOKEN_FILE")
        return Config(
            url=os.environ.get("PN_URL", DEFAULT_URL),
            email=os.environ["PN_EMAIL"],
            password=os.environ["PN_PASSWORD"],
            token_file=Path(tf) if tf else None,
            pat=pat,
            cache_path=Path(cache) if cache else default_cache_path(),
            ttl=ttl,
            scopes=scopes,
        )

    def load_tokens(self) -> dict:
        if self.token_file and self.token_file.exists():
            try:
                d = json.loads(self.token_file.read_text())
                if not self.email:
                    self.email = d.get("email")
                return d
            except Exception:  # noqa: BLE001
                return {}
        return {}

    def save_tokens(self, access: str | None, refresh: str | None) -> None:
        if not self.token_file:
            return
        self.token_file.parent.mkdir(parents=True, exist_ok=True)
        self.token_file.write_text(json.dumps(
            {"email": self.email, "access": access, "refresh": refresh}))
        self.token_file.chmod(0o600)
