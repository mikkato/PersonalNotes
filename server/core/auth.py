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
