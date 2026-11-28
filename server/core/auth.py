import re
import secrets, uuid
from datetime import timedelta
import jwt
from django.conf import settings
from django.utils import timezone
from rest_framework.authentication import BaseAuthentication
from rest_framework.exceptions import AuthenticationFailed
from .models import DeviceSession

def _now(): return timezone.now()

def make_access(user, session: DeviceSession) -> str:
    now = _now()
    payload = {"sub": str(user.id), "sid": str(session.id), "typ": "access",
               "iat": now, "exp": now + settings.PN["ACCESS_TTL"], "jti": uuid.uuid4().hex}
    return jwt.encode(payload, settings.SECRET_KEY, algorithm=settings.PN["JWT_ALG"])

def make_refresh() -> str:
    return secrets.token_urlsafe(48)

class JWTAuthentication(BaseAuthentication):
    def authenticate_header(self, request):
        return 'Bearer'  # 401 (не 403) на AuthenticationFailed — PAT_MCP_DESIGN §2.2

    def authenticate(self, request):
        hdr = request.headers.get("Authorization", "")
        if not hdr.startswith("Bearer "):
            return None
        token = hdr[7:]
        try:
            payload = jwt.decode(token, settings.PN["JWT_ALG"] and settings.SECRET_KEY,
                                 algorithms=[settings.PN["JWT_ALG"]])
        except jwt.PyJWTError:
            raise AuthenticationFailed("bad token")
        if payload.get("typ") != "access":
            raise AuthenticationFailed("wrong token type")
        from .models import User
        try:
            user = User.objects.get(pk=payload["sub"], is_active=True)
            session = DeviceSession.objects.get(pk=payload["sid"], revoked=False)
        except (User.DoesNotExist, DeviceSession.DoesNotExist):
            raise AuthenticationFailed("session revoked")
        if session.user_id != user.id:
            raise AuthenticationFailed("session mismatch")
        return (user, session)

_PAT_RE = re.compile(r"^pn_[A-Za-z0-9_-]{43}$")

class PATAuthentication(BaseAuthentication):
    def authenticate_header(self, request):
        return 'Bearer'  # 401 на bad/revoked token (§2.2)

    def authenticate(self, request):
        from .models import Pat
        hdr = request.headers.get("Authorization", "")
        if not hdr.startswith("Bearer pn_"):
            return None                                   # not ours — pass on
        token = hdr[7:]
        if not _PAT_RE.match(token):                      # ^pn_[A-Za-z0-9_-]{43}$
            raise AuthenticationFailed("bad token")
        pat = Pat.objects.select_related("user").filter(token_hash=Pat.h(token)).first()
        if pat is None:
            raise AuthenticationFailed("bad token")
        if not pat.active:
            raise AuthenticationFailed("token revoked or expired")
        if not pat.user.is_active:
            raise AuthenticationFailed("user inactive")
        now = _now()
        if pat.last_used_at is None or now - pat.last_used_at > timedelta(seconds=60):
            Pat.objects.filter(pk=pat.pk).update(last_used_at=now)   # throttle write amplification
        return (pat.user, pat)                            # request.auth — Pat, NOT DeviceSession
