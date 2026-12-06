"""Config.from_env: обязательные переменные (YADISK_TOKEN/PN_PASSWORD),
default-путь кэша, PN_ACCOUNT/PN_MCP_DEVICE, scopes read|write."""
import os
import subprocess
import sys
from pathlib import Path

import pytest

from pnmcp.config import (Config, ConfigError, DEFAULT_YADISK_PATH,
                          default_cache_path)

TOKEN = "y0_Aq...token"


def _set_env(monkeypatch, **kw):
    for k in ("YADISK_TOKEN", "YADISK_PATH", "PN_PASSWORD", "PN_ACCOUNT",
              "PN_MCP_DEVICE", "PN_MCP_CACHE", "PN_MCP_TTL", "PN_MCP_SCOPES",
              "PN_URL", "PN_PAT", "PN_EMAIL"):
        monkeypatch.delenv(k, raising=False)
    for k, v in kw.items():
        monkeypatch.setenv(k, v)


def test_missing_required(monkeypatch):
    _set_env(monkeypatch)
    with pytest.raises(ConfigError, match="YADISK_TOKEN"):
        Config.from_env()
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN)
    with pytest.raises(ConfigError, match="PN_PASSWORD"):
        Config.from_env()


def test_token_and_path(monkeypatch):
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***")
    cfg = Config.from_env()
    assert cfg.token == TOKEN
    assert cfg.path == DEFAULT_YADISK_PATH == "app:PersonalNotes/PersonalNotes.pnote"
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***",
             YADISK_PATH="app:Other/x.pnote")
    assert Config.from_env().path == "app:Other/x.pnote"


def test_account_and_device_defaults(monkeypatch):
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***")
    cfg = Config.from_env()
    assert cfg.account == "default"          # MK-salt по умолчанию
    assert cfg.device == "pnmcp"
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***",
             PN_ACCOUNT="mcp@example.com", PN_MCP_DEVICE="laptop")
    cfg = Config.from_env()
    assert cfg.account == "mcp@example.com"
    assert cfg.device == "laptop"


def test_defaults_and_overrides(monkeypatch):
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***")
    monkeypatch.delenv("PN_MCP_CACHE", raising=False)
    cfg = Config.from_env()
    assert cfg.ttl == 5.0
    assert cfg.scopes == ("read",)
    assert cfg.cache_path == default_cache_path()
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***",
             PN_MCP_TTL="12.5", PN_MCP_SCOPES="read,write",
             PN_MCP_CACHE="X:/tmp/x.db")
    cfg = Config.from_env()
    assert cfg.ttl == 12.5
    assert cfg.scopes == ("read", "write")
    assert cfg.cache_path == Path("X:/tmp/x.db")


def test_publish_scope_rejected(monkeypatch):
    """Publish-фича удалена: scope 'publish' больше не валиден."""
    _set_env(monkeypatch, YADISK_TOKEN=TOKEN, PN_PASSWORD="***",
             PN_MCP_SCOPES="read,publish")
    with pytest.raises(ConfigError, match="publish"):
        Config.from_env()


def test_bad_ttl_and_scope(monkeypatch):
    base = dict(YADISK_TOKEN=TOKEN, PN_PASSWORD="***")
    _set_env(monkeypatch, **base, PN_MCP_TTL="abc")
    with pytest.raises(ConfigError):
        Config.from_env()
    _set_env(monkeypatch, **base, PN_MCP_SCOPES="read,admin")
    with pytest.raises(ConfigError):
        Config.from_env()


def test_default_cache_path_shape():
    p = default_cache_path()
    assert p.name == "cache.db"
    assert p.parent.name == "pnmcp"
    if os.name == "nt":
        assert "AppData" in str(p) or "LOCALAPPDATA" in os.environ


def test_main_exit_code_2_on_config_error():
    """§4.3: при отсутствии env pnmcp.server:main выходит с кодом 2."""
    env = {k: v for k, v in os.environ.items()
           if k not in ("YADISK_TOKEN", "PN_PASSWORD")}
    r = subprocess.run([sys.executable, "-m", "pnmcp.server"], env=env,
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 2
    assert "YADISK_TOKEN" in (r.stderr + r.stdout)
