"""RE2026 H1: pytest-DJANGO_SETTINGS_MODULE. Ставит test-SECRET_KEY ДО импорта
боевых настроек (pytest-django читает settings раньше root conftest).
Продакшен-запуск этот модуль не использует."""
import os

os.environ.setdefault("PN_SECRET_KEY", "test-only-key-not-for-runtime")

from .settings import *  # noqa: F401,F403
