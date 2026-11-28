"""Конфигурация из окружения.

env:
  PN_URL        — адрес сервера (default https://jin.mytolm.ru)
  PN_EMAIL      — email аккаунта
  PN_PASSWORD   — пароль (из него производный мастер-ключ; обязателен для
                  расшифровки заметок)
  PN_TOKEN_FILE — путь к JSON-кэшу сессии {email, access, refresh}
"""
from __future__ import annotations

import json
import os
from dataclasses import dataclass
from pathlib import Path

DEFAULT_URL = "https://jin.mytolm.ru"


@dataclass
class Config:
    url: str = DEFAULT_URL
    email: str | None = None
    password: str | None = None
    token_file: Path | None = None

    @staticmethod
    def from_env() -> "Config":
        tf = os.environ.get("PN_TOKEN_FILE")
        return Config(
            url=os.environ.get("PN_URL", DEFAULT_URL),
            email=os.environ.get("PN_EMAIL"),
            password=os.environ.get("PN_PASSWORD"),
            token_file=Path(tf) if tf else None,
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
