import asyncio, base64, json
from datetime import timedelta
from django.conf import settings
from django.db import transaction
from django.http import JsonResponse, HttpResponse, StreamingHttpResponse
from django.utils import timezone
from rest_framework.decorators import api_view, permission_classes, authentication_classes
from rest_framework.permissions import AllowAny, IsAuthenticated
from .models import (User, Invite, DeviceSession, Item, ItemRevision,
                     PublishedPage, Change, write_change)
from .serializers import (RegisterIn, LoginIn, RefreshIn, ItemIn,
                     PublishIn, RevertIn, PatIn)
from .auth import make_access, make_refresh, JWTAuthentication
from .ulid import ulid, valid_ulid
from . import bus

def _err(msg, status=400, **extra):
    return JsonResponse({"error": msg, **extra}, status=status)

def require_scope(request, scope: str):
    """Return None (ok) or JsonResponse 403. JWT sessions always pass (PAT_MCP_DESIGN §2.2)."""
    from .models import Pat
    if not isinstance(request.auth, Pat):
        return None
    if scope not in (request.auth.scopes or []):
        return _err("insufficient scope", 403)
    return None

def _pat_not_allowed(request):
    """JWT-only endpoints: PAT sessions get 403 (PAT_MCP_DESIGN §2.3)."""
    from .models import Pat
    if isinstance(request.auth, Pat) or request.headers.get("Authorization", "").startswith("Bearer pn_"):
        return _err("pat not allowed", 403)
    return None

from rest_framework.exceptions import APIException

def _validate(ser):
    """Validate; return None or a 400 JsonResponse shaped {"error":..., "fields":...}."""
    try:
        ser.is_valid(raise_exception=True)
    except APIException as e:
        detail = e.detail
        if isinstance(detail, dict):
            flat = {k: [str(x) for x in (v if isinstance(v, list) else [v])]
                    for k, v in detail.items()}
            msg = "; ".join(f"{k}: {v[0]}" for k, v in flat.items()) or "invalid input"
            return JsonResponse({"error": msg, "fields": flat}, status=400)
        msgs = detail if isinstance(detail, list) else [detail]
        return JsonResponse({"error": "; ".join(str(m) for m in msgs)}, status=400)
    return None

RETENTION_ALL_MAX = 100  # PROTOCOL §4: keep every revision <=100

def _store_revision(it: Item):
    """Save the FINAL state of the item's current version as a revision, then apply
    the lazy retention cap: all versions <=100; older — only multiples of 10 + latest."""
    ItemRevision.objects.get_or_create(
        item=it, version=it.version,
        defaults={"body": bytes(it.cipher_body), "open_meta": it.open_meta})
    drop = [v for v in ItemRevision.objects.filter(item=it, version__gt=RETENTION_ALL_MAX)
            .exclude(version=it.version).values_list("version", flat=True)
            if v % 10 != 0]
    if drop:
        ItemRevision.objects.filter(item=it, version__in=drop).delete()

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
    bad = _validate(ser)
    if bad is not None:
        return bad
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
    bad = _validate(ser)
    if bad is not None:
        return bad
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
    bad = _pat_not_allowed(request)   # PAT-заголовок на refresh-эндпоинте — 403 (§2.3, §7.1 #14)
    if bad is not None:
        return bad
    ser = RefreshIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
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
@authentication_classes([JWTAuthentication])   # §9.4: PAT-заголовок здесь — 401 bad token
def logout(request):
    bad = _pat_not_allowed(request)
    if bad is not None:
        return bad
    request.auth.revoked = True
    request.auth.save(update_fields=["revoked"])
    return JsonResponse({"ok": True})

# ---------- sync ----------

def _item_payload(it: Item):
    body_b64 = base64.b64encode(bytes(it.cipher_body)).decode("ascii")
    return {"id": it.id, "kind": it.kind, "openMeta": it.open_meta,
            "body": body_b64,
            "version": it.version, "seq": it.changes.order_by("-seq").values_list("seq", flat=True).first(),
            "deleted": it.deleted,
            "createdAt": it.created_at.isoformat(), "updatedAt": it.updated_at.isoformat()}

@api_view(["GET", "POST"])
def items_collection(request):
    if request.method == "GET":
        bad = require_scope(request, "read")
        if bad is not None:
            return bad
        qs = request.user.items.select_related().prefetch_related("changes").order_by("id")
        return JsonResponse({"items": [_item_payload(i) for i in qs]})
    bad = require_scope(request, "write")
    if bad is not None:
        return bad
    ser = ItemIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    d = ser.validated_data
    item_id = d.get("id") or ulid()
    if not valid_ulid(item_id):
        return _err("id must be a ULID")
    if request.user.items.filter(id=item_id).exists():
        return _err("exists", 409)
    with transaction.atomic():
        it = Item.objects.create(id=item_id, user=request.user, kind=d["kind"],
                                 open_meta=d.get("open_meta") or {},
                                 cipher_body=base64.b64decode(d["body"]))
        write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, it.user.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse(_item_payload(it), status=201)

@api_view(["PUT"])
def item_detail(request, item_id):
    bad = require_scope(request, "write")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    ser = ItemIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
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
        it.cipher_body = base64.b64decode(d["body"])
        it.deleted = bool((d.get("open_meta") or {}).get("deleted", it.deleted))
        it.version += 1
        it.save()
        write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, it.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse(_item_payload(it))

@api_view(["GET"])
def revisions_list(request, item_id):
    bad = require_scope(request, "read")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    try:
        limit = min(int(request.query_params.get("limit", "50")), 200)
        offset = max(int(request.query_params.get("offset", "0")), 0)
    except ValueError:
        return _err("limit/offset must be ints")
    qs = it.revisions.order_by("-version")[offset:offset + limit]
    return JsonResponse({"revisions": [
        {"version": r.version, "createdAt": r.created_at.isoformat(),
         "bytes": len(bytes(r.body))} for r in qs]})

@api_view(["GET"])
def revision_detail(request, item_id, version):
    bad = require_scope(request, "read")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    r = it.revisions.filter(version=version).first()
    if r is None:
        return _err("revision not found", 404)
    return JsonResponse({"version": r.version, "createdAt": r.created_at.isoformat(),
                         "body": base64.b64encode(bytes(r.body)).decode("ascii")})

@api_view(["POST"])
def item_revert(request, item_id):
    bad = require_scope(request, "write")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    ser = RevertIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    to_version = ser.validated_data["to_version"]
    rev = it.revisions.filter(version=to_version).first()
    if rev is None:
        return _err("revision not found", 404)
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
        it.cipher_body = bytes(rev.body)
        it.open_meta = rev.open_meta or {}
        it.deleted = bool(it.open_meta.get("deleted", it.deleted))
        it.version += 1
        it.save()
        write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, it.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse(_item_payload(it))

@api_view(["POST", "DELETE"])
def item_publish(request, item_id):
    bad = require_scope(request, "publish")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    if request.method == "DELETE":
        PublishedPage.objects.filter(item=it).delete()
        meta = dict(it.open_meta or {})
        meta["published"] = False
        with transaction.atomic():
            it.open_meta = meta
            it.version += 1
            it.save(update_fields=["open_meta", "version", "updated_at"])
            write_change(it)
            _store_revision(it)
        bus.publish(request.user.id, it.changes.order_by("-seq").values_list("seq", flat=True).first())
        return JsonResponse({"ok": True})
    ser = PublishIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    d = ser.validated_data
    slug = d["slug"]
    # slug must be globally unique: belongs to this item or free
    clash = PublishedPage.objects.filter(slug=slug).exclude(item=it).first()
    if clash is not None:
        return _err("slug taken", 409)
    with transaction.atomic():
        PublishedPage.objects.update_or_create(
            slug=slug, defaults={"item": it, "html": d["snapshot_html"]})
        PublishedPage.objects.filter(item=it).exclude(slug=slug).delete()
        meta = dict(it.open_meta or {})
        meta["published"] = True
        it.open_meta = meta
        it.version += 1
        it.save(update_fields=["open_meta", "version", "updated_at"])
        write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, it.changes.order_by("-seq").values_list("seq", flat=True).first())
    return JsonResponse({"url": f"/p/{slug}/"})

@api_view(["GET"])
@authentication_classes([])
@permission_classes([AllowAny])
def public_page(request, slug):
    pp = PublishedPage.objects.filter(slug=slug).select_related("item").first()
    if pp is None or pp.item.deleted:
        return _err("not found", 404)
    return HttpResponse(pp.html, content_type="text/html; charset=utf-8")

@api_view(["GET"])
def changes(request):
    bad = require_scope(request, "read")
    if bad is not None:
        return bad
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
@permission_classes([AllowAny])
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
        from asgiref.sync import sync_to_async
        q = bus.subscribe(uid)
        try:
            last = await sync_to_async(
                lambda: Change.objects.filter(user_id=uid).order_by("-seq")
                .values_list("seq", flat=True).first() or 0)()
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
@authentication_classes([JWTAuthentication])   # §9.4: PAT-заголовок здесь — 401 bad token
def devices(request):
    bad = _pat_not_allowed(request)
    if bad is not None:
        return bad
    qs = request.user.devices.order_by("-created_at")
    return JsonResponse({"devices": [{"id": str(s.id), "name": s.name, "platform": s.platform,
                                      "createdAt": s.created_at.isoformat(),
                                      "lastUsedAt": s.last_used_at.isoformat(),
                                      "revoked": s.revoked} for s in qs if not s.revoked]})

@api_view(["POST"])
@authentication_classes([JWTAuthentication])   # §9.4: PAT-заголовок здесь — 401 bad token
def revoke_device(request, device_id):
    bad = _pat_not_allowed(request)
    if bad is not None:
        return bad
    n = request.user.devices.filter(id=device_id, revoked=False).update(revoked=True)
    return JsonResponse({"ok": bool(n)})

# ---------- PAT management (owner JWT session only, PAT_MCP_DESIGN §3) ----------

def _pat_payload(p) -> dict:
    return {"id": str(p.id), "name": p.name, "scopes": p.scopes, "prefix": p.prefix,
            "createdAt": p.created_at.isoformat(),
            "expiresAt": p.expires_at.isoformat() if p.expires_at else None,
            "lastUsedAt": p.last_used_at.isoformat() if p.last_used_at else None,
            "revoked": p.revoked}

@api_view(["GET", "POST"])
@authentication_classes([JWTAuthentication])
def pat_collection(request):
    """GET /api/pat — list; POST /api/pat — create (Django маршрутизирует один URL
    одним path(), поэтому GET+POST в одном view)."""
    if request.method == "GET":
        return _pat_list(request)
    return _pat_create(request)

def _pat_list(request):
    from .models import Pat
    qs = Pat.objects.filter(user=request.user).order_by("-created_at")
    return JsonResponse({"pats": [_pat_payload(p) for p in qs]})

def _pat_create(request):
    from datetime import timedelta as _td
    from .models import Pat
    ser = PatIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    d = ser.validated_data
    scopes = sorted(set(d["scopes"]))
    expires_at = (timezone.now() + _td(days=d["expires_in_days"])
                  if d.get("expires_in_days") else None)
    pat, plain = Pat.create_for(request.user, d["name"], scopes, expires_at=expires_at)
    return JsonResponse({"pat": _pat_payload(pat), "token": plain}, status=201)

@api_view(["POST"])
@authentication_classes([JWTAuthentication])
def pat_revoke(request, pat_id):
    from .models import Pat
    pat = Pat.objects.filter(user=request.user, id=pat_id).first()
    if pat is None:
        return _err("not found", 404)
    pat.revoked = True
    pat.save(update_fields=["revoked"])
    return JsonResponse({"ok": True})
