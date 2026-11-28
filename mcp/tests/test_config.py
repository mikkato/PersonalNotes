"""Config.from_env: обязательные переменные, regex PAT, default-путь кэша (§4.2/§7.3)."""
import os
import subprocess
import sys
from pathlib import Path

import pytest

from pnmcp.config import Config, ConfigError, default_cache_path, PAT_RE

GOOD = "pn_" + "a1B2c3D4e5F6g7H8i9J0kL1m2N3o4P5q6R7s8T9u0Vw"  # 43 chars


def _set_env(monkeypatch, **kw):
    for k in ("PN_EMAIL", "PN_PASSWORD", "PN_PAT", "PN_MCP_CACHE",
              "PN_MCP_TTL", "PN_MCP_SCOPES"):
        monkeypatch.delenv(k, raising=False)
    for k, v in kw.items():
        monkeypatch.setenv(k, v)


def test_missing_required(monkeypatch):
    _set_env(monkeypatch)
    with pytest.raises(ConfigError, match="PN_EMAIL"):
        Config.from_env()
    _set_env(monkeypatch, PN_EMAIL="a@b.co")
    with pytest.raises(ConfigError, match="PN_PASSWORD"):
        Config.from_env()
    _set_env(monkeypatch, PN_EMAIL="a@b.co", PN_PASSWORD="***")
    with pytest.raises(ConfigError, match="PN_PAT"):
        Config.from_env()


def test_pat_regex(monkeypatch):
    base = dict(PN_EMAIL="a@b.co", PN_PASSWORD="***", PN_PAT="pn_short")
    _set_env(monkeypatch, **base)
    with pytest.raises(ConfigError):
        Config.from_env()
    assert len(GOOD) == 46 and PAT_RE.match(GOOD)
    _set_env(monkeypatch, **{**base, "PN_PAT": GOOD})
    cfg = Config.from_env()
    assert cfg.pat == GOOD


def test_defaults_and_overrides(monkeypatch):
    _set_env(monkeypatch, PN_EMAIL="a@b.co", PN_PASSWORD="***", PN_PAT=GOOD)
    monkeypatch.delenv("PN_URL", raising=False)
    monkeypatch.delenv("PN_MCP_CACHE", raising=False)
    cfg = Config.from_env()
    assert cfg.url == "https://jin.mytolm.ru"
    assert cfg.ttl == 5.0
    assert cfg.scopes == ("read",)
    assert cfg.cache_path == default_cache_path()
    _set_env(monkeypatch, PN_EMAIL="a@b.co", PN_PASSWORD="***", PN_PAT=GOOD,
             PN_MCP_TTL="12.5", PN_MCP_SCOPES="read,write",
             PN_MCP_CACHE="X:/tmp/x.db")
    cfg = Config.from_env()
    assert cfg.ttl == 12.5
    assert cfg.scopes == ("read", "write")
    assert cfg.cache_path == Path("X:/tmp/x.db")


def test_bad_ttl_and_scope(monkeypatch):
    base = dict(PN_EMAIL="a@b.co", PN_PASSWORD="***", PN_PAT=GOOD)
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
    """NIT-2 (§4.3): при отсутствии env pnmcp.server:main выходит с кодом 2."""
    env = {k: v for k, v in os.environ.items()
           if k not in ("PN_EMAIL", "PN_PASSWORD", "PN_PAT")}
    r = subprocess.run([sys.executable, "-m", "pnmcp.server"], env=env,
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 2
    assert "PN_EMAIL" in (r.stderr + r.stdout)
