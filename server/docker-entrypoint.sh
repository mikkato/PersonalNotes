#!/bin/sh
set -e
uv run python manage.py migrate --noinput
if [ -n "$PN_BOOTSTRAP_EMAIL" ] && [ -n "$PN_BOOTSTRAP_PASSWORD" ]; then
  PN_EMAIL="$PN_BOOTSTRAP_EMAIL" PN_PW="$PN_BOOTSTRAP_PASSWORD" uv run python manage.py shell -c "
import os
from core.models import User
e, p = os.environ['PN_EMAIL'], os.environ['PN_PW']
if not User.objects.filter(email__iexact=e).exists():
    User.objects.create_superuser(e, p)
    print('bootstrapped owner', e)
"
fi
exec "$@"
