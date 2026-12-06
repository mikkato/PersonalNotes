import os
from pathlib import Path
from datetime import timedelta

BASE_DIR = Path(__file__).resolve().parent.parent
# RE2026 H1: без явных env — падать, а не подниматься с известным HMAC-ключом
# (подделка JWT для любого sub) и DEBUG-трассировками. Dev-фолбэк SECRET_KEY
# допускается ТОЛЬКО при явно включённом PN_DEBUG=1.
DEBUG = os.environ.get("PN_DEBUG", "0") == "1"
SECRET_KEY = os.environ.get("PN_SECRET_KEY", "")
if not SECRET_KEY:
    if DEBUG:
        SECRET_KEY = "dev-insecure-change-me-0123456789abcdef"
    else:
        from django.core.exceptions import ImproperlyConfigured
        raise ImproperlyConfigured(
            "PN_SECRET_KEY is required (set PN_DEBUG=1 only for local dev)")
ALLOWED = os.environ.get("PN_ALLOWED_HOSTS", "localhost,127.0.0.1,jin.mytolm.ru")
ALLOWED_HOSTS = [h for h in ALLOWED.split(",") if h]

INSTALLED_APPS = [
    "unfold",
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "rest_framework",
    "core",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "whitenoise.middleware.WhiteNoiseMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]
ROOT_URLCONF = "pnserver.urls"
TEMPLATES = [{
    "BACKEND": "django.template.backends.django.DjangoTemplates",
    "DIRS": [], "APP_DIRS": True,
    "OPTIONS": {"context_processors": [
        "django.template.context_processors.request",
        "django.contrib.auth.context_processors.auth",
        "django.contrib.messages.context_processors.messages",
    ]},
}]
WSGI_APPLICATION = "pnserver.wsgi.application"
ASGI_APPLICATION = "pnserver.asgi.application"

DB_PATH = os.environ.get("PN_DB", str(BASE_DIR / "data" / "pn.sqlite3"))
Path(DB_PATH).parent.mkdir(parents=True, exist_ok=True)
DATABASES = {"default": {
    "ENGINE": "django.db.backends.sqlite3",
    "NAME": DB_PATH,
    # A4/B2 (PERF_RELIABILITY): BEGIN IMMEDIATE — writer берёт WAL-write-lock сразу,
    # без deferred→write upgrade (источник SQLITE_BUSY→500 при гонке PUT).
    "OPTIONS": {"timeout": 10, "transaction_mode": "IMMEDIATE"},
}}

AUTH_USER_MODEL = "core.User"
PASSWORD_HASHERS = ["django.contrib.auth.hashers.Argon2PasswordHasher",
                    "django.contrib.auth.hashers.PBKDF2PasswordHasher"]
AUTH_PASSWORD_VALIDATORS = [
    {"NAME": "django.contrib.auth.password_validation.MinimumLengthValidator",
     "OPTIONS": {"min_length": 12}},
    {"NAME": "django.contrib.auth.password_validation.CommonPasswordValidator"},
]

REST_FRAMEWORK = {
    "DEFAULT_AUTHENTICATION_CLASSES": ["core.auth.PATAuthentication", "core.auth.JWTAuthentication"],
    "DEFAULT_PERMISSION_CLASSES": ["rest_framework.permissions.IsAuthenticated"],
    "UNAUTHENTICATED_USER": None,
}

LANGUAGE_CODE = "en-us"
TIME_ZONE = "Europe/Moscow"
USE_I18N = True
USE_TZ = True
STATIC_URL = "static/"
STATIC_ROOT = BASE_DIR / "staticfiles"
STORAGES = {"default": {"BACKEND": "django.core.files.storage.FileSystemStorage"},
            "staticfiles": {"BACKEND": "whitenoise.storage.CompressedManifestStaticFilesStorage"}}
DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"

PN = {
    "ACCESS_TTL": timedelta(minutes=15),
    "REFRESH_TTL": timedelta(days=7),
    "REFRESH_GRACE": timedelta(seconds=30),
    "JWT_ALG": "HS256",
}

REST_FRAMEWORK["EXCEPTION_HANDLER"] = "core.errors.drf_error"

UNFOLD = {"SITE_TITLE": "PersonalNotes admin", "SITE_HEADER": "PersonalNotes"}
