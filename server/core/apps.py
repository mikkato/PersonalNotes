from django.apps import AppConfig
from django.db.backends.signals import connection_created

def _pragmas(sender, connection, **kwargs):
    if connection.vendor == "sqlite":
        with connection.cursor() as c:
            c.execute("PRAGMA journal_mode=wal;")
            c.execute("PRAGMA synchronous=normal;")
            c.execute("PRAGMA busy_timeout=10000;")

class CoreConfig(AppConfig):
    default_auto_field = "django.db.models.BigAutoField"
    name = "core"
    def ready(self):
        connection_created.connect(_pragmas)
