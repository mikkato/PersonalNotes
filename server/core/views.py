import asyncio, json
from datetime import timedelta
from django.conf import settings
from django.db import transaction
from django.http import JsonResponse, HttpResponse, StreamingHttpResponse
from django.utils import timezone
from rest_framework.decorators import api_view, permission_classes, authentication_classes
from rest_framework.permissions import AllowAny, IsAuthenticated
from .models import User, Invite, DeviceSession, Item, Change, write_change
from .serializers import RegisterIn, LoginIn, RefreshIn, ItemIn
from .auth import make_access, make_refresh, JWTAuthentication
from .ulid import ulid, valid_ulid
from . import bus

def _err(msg, status=400, **extra):
    return JsonResponse({"error": msg, **extra}, status=status)

def _issue_session(user, device_name, platform):
    token = make_refresh()
    sess = DeviceSession.objects.create(user=user, name=device_name or "device",
                                        platform=platform, current_hash=DeviceSession.h(token))
    return sess, token

# ---------- auth ----------

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
def register(request):
    ser = RegisterIn(data=request.data)
    ser.is_valid(raise_exception=True)
    d = ser.validated_data
    try:
        inv = Invite.objects.get(code=d["invite_code"])
    except Invite.DoesNotExist:
        return _err("invalid invite", 403)
    if not inv.valid:
        return _err("invite used or expired", 403)
    if User.objects.filter(email__iexact=d["email"]).exists():
        return _err("email exists", 409)
    user = User.objects.create_user(
        email=d["email"], password=d.get("password"),
        kdf_params=d.get("kdf_params"),
        verifier=bytes.fromhex(d["verifier"]) if d.get("verifier") else None)
    inv.used_by = user
    inv.save(update_fields=["used_by"])
    sess, refresh = _issue_session(user, d["device_name"], d["platform"])
    return JsonResponse({"access": make_access(user, sess), "refresh": refresh,
                         "user": {"id": user.id, "email": user.email, "role": user.role}}, status=201)

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
def login(request):
    ser = LoginIn(data=request.data)
    ser.is_valid(raise_exception=True)
    d = ser.validated_data
    user = auth = None
    from django.contrib.auth import authenticate
    user = authenticate(request=None, username=d["email"], password=d["password"])
    if user is None or not user.is_active:
        return _err("bad credentials", 401)
    sess, refresh = _issue_session(user, d["device_name"], d["platform"])
    return JsonResponse({"access": make_access(user, sess), "refresh": refresh,
                         "user": {"id": user.id, "email": user.email, "role": user.role}})

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
def refresh(request):
    ser = RefreshIn(data=request.data)
    ser.is_valid(raise_exception=True)
    token = ser.validated_data["refresh"]
    h = DeviceSession.h(token)
    sess = DeviceSession.objects.filter(current_hash=h).first()
    reused = False
    if sess is None:
        sess = DeviceSession.filter = None
        sess = DeviceSession.objects.filter(previous_hash=h).first()
        if sess is None:
            return _err("unknown refresh", 401)
        if sess.previous_valid_until and sess.previous_valid_until < timezone.now():
            # reuse outside grace window -> kill family (RFC 9700)
            DeviceSession.objects.filter(family_id=sess.family_id, revoked=False).update(revoked=True)
            return _err("refresh reuse detected", 401)
        reused = True
    if sess.revoked:
        return _err("revoked", 401)
    if reused:
        # old token presented again inside the grace window: give access,
        # do not rotate (the legit new refresh lives with the other caller).
        return JsonResponse({"access": make_access(sess.user, sess), "refresh": None})
    new_token = make_refresh()
    with transaction.atomic():
        sess.previous_hash = sess.current_hash
        sess.previous_valid_until = timezone.now() + settings.PN["REFRESH_GRACE"]
        sess.current_hash = DeviceSession.h(new_token)
        sess.save(update_fields=["previous_hash", "previous_valid_until", "current_hash", "last_used_at"])
    user = sess.user
    return JsonResponse({"access": make_access(user, sess), "refresh": new_token})

@api_view(["POST"])
def logout(request):
    request.auth.revoked = True
    request.auth.save(update_fields=["revoked"])
    return JsonResponse({"ok": True})

# ---------- sync ----------

def _item_payload(it: Item):
    body = bytes(it.cipher_body)
    return {"id": it.id, "kind": it.kind, "openMeta": it.open_meta,
            "body": body.decode("utf-8", "replace"),
            "version": it.version, "seq": it.changes.order_by("-seq").values_list("seq", flat=True).first(),
            "deleted": it.deleted,
            "createdAt": it.created_at.isoformat(), "updatedAt": it.updated_at.isoformat()}

@api_view(["GET", "POST"])
def items_collection(request):
    if request.method == "GET":
        qs = request.user.items.select_related().prefetch_related("changes").order_by("id")
        return JsonResponse({"items": [_item_payload(i) for i in qs]})
    ser = ItemIn(data=request.data)
    ser.is_valid(raise_exception=True)
    d = ser.validated_data
    item_id = d.get("id") or ulid()
    if not valid_ulid(item_id):
        return _err("id must be a ULID")
    if request.user.items.filter(id=item_id).exists():
        return _err("exists", 409)
    with transaction.atomic():
        it = Item.objects.create(id=item_id, user=request.user, kind=d["kind"],
                                 open_meta=d.get("open_meta") or {},
                                 cipher_body=d["body"].encode())
        write_change(it)
    bus.publish(request.user.id, it.user.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse(_item_payload(it), status=201)

@api_view(["PUT"])
def item_detail(request, item_id):
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    ser = ItemIn(data=request.data)
    ser.is_valid(raise_exception=True)
    d = ser.validated_data
    if_match = request.headers.get("If-Match")
    if if_match is not None:
        try:
            base = int(if_match)
        except ValueError:
            return _err("If-Match must be an int")
        if base != it.version:
            return _err("conflict", 409, server=_item_payload(it))
    with transaction.atomic():
        it.refresh_from_db()
        if if_match is not None and int(if_match) != it.version:
            return _err("conflict", 409, server=_item_payload(it))
        if "open_meta" in d and d["open_meta"] is not None:
            it.open_meta = d["open_meta"]
        it.cipher_body = d["body"].encode()
        it.deleted = bool((d.get("open_meta") or {}).get("deleted", it.deleted))
        it.version += 1
        it.save()
        write_change(it)
    bus.publish(request.user.id, it.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse(_item_payload(it))

@api_view(["GET"])
def changes(request):
    try:
        cursor = int(request.query_params.get("cursor", "0"))
    except ValueError:
        return _err("cursor must be int")
    limit = min(int(request.query_params.get("limit", "200")), 1000)
    qs = (Change.objects.filter(user=request.user, seq__gt=cursor)
          .select_related("item").order_by("seq")[:limit])
    out = [{"op": c.op, "seq": c.seq, "item": _item_payload(c.item)} for c in qs]
    next_cursor = out[-1]["seq"] if out else cursor
    return JsonResponse({"changes": out, "nextCursor": next_cursor})

@api_view(["GET"])
@authentication_classes([])
def events(request):
    """SSE ping stream: 'change' events carry the user's latest seq.
    Token via ?access= query (EventSource can't send headers)."""
    from rest_framework.exceptions import AuthenticationFailed
    from .auth import JWTAuthentication as JA
    import jwt
    tok = request.query_params.get("access", "")
    try:
        payload = jwt.decode(tok, settings.SECRET_KEY, algorithms=[settings.PN["JWT_ALG"]])
        if payload.get("typ") != "access":
            raise AuthenticationFailed()
        uid = int(payload["sub"])
    except Exception:
        return _err("unauthorized", 401)

    async def gen():
        q = bus.subscribe(uid)
        try:
            last = Change.objects.filter(user_id=uid).order_by("-seq").values_list("seq", flat=True).first() or 0
            yield f"event: hello\ndata: {last}\n\n"
            while True:
                try:
                    seq = await asyncio.wait_for(q.get(), timeout=25)
                    yield f"event: change\ndata: {seq}\n\n"
                except asyncio.TimeoutError:
                    yield ": ping\n\n"
        finally:
            bus.unsubscribe(uid, q)
    resp = StreamingHttpResponse(gen(), content_type="text/event-stream")
    resp["Cache-Control"] = "no-cache"
    resp["X-Accel-Buffering"] = "no"
    return resp

# ---------- devices ----------

@api_view(["GET"])
def devices(request):
    qs = request.user.devices.order_by("-created_at")
    return JsonResponse({"devices": [{"id": str(s.id), "name": s.name, "platform": s.platform,
                                      "createdAt": s.created_at.isoformat(),
                                      "lastUsedAt": s.last_used_at.isoformat(),
                                      "revoked": s.revoked} for s in qs if not s.revoked]})

@api_view(["POST"])
def revoke_device(request, device_id):
    n = request.user.devices.filter(id=device_id, revoked=False).update(revoked=True)
    return JsonResponse({"ok": bool(n)})
