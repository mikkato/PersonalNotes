import asyncio, base64, functools, hmac, json, logging, time
from datetime import timedelta, timezone as _dt_timezone
from django.conf import settings
from django.db import IntegrityError, OperationalError, transaction
from django.db.models import Max, Prefetch
from django.db.models.functions import Mod
from django.http import JsonResponse, HttpResponse, StreamingHttpResponse
from django.utils import timezone
from rest_framework.decorators import api_view, permission_classes, authentication_classes
from rest_framework.permissions import AllowAny, IsAuthenticated
from .models import (User, Invite, DeviceSession, Item, ItemRevision,
                     PublishedPage, Change, RefreshTokenHistory, write_change)
from .serializers import (RegisterIn, LoginIn, RefreshIn, ItemIn,
                     PublishIn, RevertIn, PatIn, RecoveryResetIn, KitRotateIn)
from .auth import make_access, make_refresh, JWTAuthentication
from .ulid import ulid, valid_ulid
from . import bus
from .ratelimit import hit as _rl_hit, client_ip as _rl_ip

from django.contrib.auth.password_validation import validate_password as _dj_validate_password
from django.core.exceptions import ValidationError as _DjValidationError

def _err(msg, status=400, **extra):
    return JsonResponse({"error": msg, **extra}, status=status)

def _check_password_policy(pw):
    """NIT: Django validate_password() (min_length + common-password) перед
    set_password — 'password1234' из 12+ символов больше не проходит."""
    try:
        _dj_validate_password(pw)
    except _DjValidationError as e:
        return _err("; ".join(e.messages))
    return None

def _int_param(request, name, default, lo=None, hi=None):
    """B8 (PERF_RELIABILITY): ?limit=abc -> 400 вместо 500 (ValueError наружу)."""
    raw = request.query_params.get(name, default)
    try:
        v = int(raw)
    except (TypeError, ValueError):
        return None, _err(f"{name} must be an int")
    if lo is not None and v < lo:
        v = lo
    if hi is not None and v > hi:
        v = hi
    return v, None

def retry_on_locked(fn):
    """A4/B2 (PERF_RELIABILITY): belt-and-braces retry на гонку WAL-writer'ов.

    transaction_mode=IMMEDIATE + busy_timeout=10000 закрывают гонку PUT;
    этот декоратор страхует остаточные 'database is locked' (например, от
    внешнего sqlite-клиента) — повтор до 4 раз с нарастающей паузой.
    Повторяется ВЕСЬ view: к моменту выхода из transaction.atomic()
    транзакция уже откачена, повтор безопасен."""
    @functools.wraps(fn)   # переносит __dict__ (csrf_exempt, cls) с api_view-обёртки
    def wrapper(*args, **kw):
        delay = 0.02
        for attempt in range(4):
            try:
                return fn(*args, **kw)
            except OperationalError as e:
                msg = str(e).lower()
                if ("locked" not in msg and "busy" not in msg) or attempt == 3:
                    raise
                time.sleep(delay)
                delay *= 2
    return wrapper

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
    the lazy retention cap: all versions <=100; older — only multiples of 10 + latest.
    A3 (PERF_RELIABILITY): the drop-set is computed in SQL (one DELETE), not pulled
    into Python."""
    ItemRevision.objects.get_or_create(
        item=it, version=it.version,
        defaults={"body": bytes(it.cipher_body), "open_meta": it.open_meta})
    (ItemRevision.objects.filter(item=it, version__gt=RETENTION_ALL_MAX)
     .exclude(version=it.version)
     .annotate(_m=Mod("version", 10)).exclude(_m=0).delete())

def _issue_session(user, device_name, platform):
    token = make_refresh()
    sess = DeviceSession.objects.create(user=user, name=device_name or "device",
                                        platform=platform, current_hash=DeviceSession.h(token))
    return sess, token

# ---------- recovery kit (RECOVERY_KIT_DESIGN D3/D4) ----------

log = logging.getLogger("core.recovery")

def _parse_hex(s, n_bytes):
    """strict hex of exactly n_bytes (None = any even-length hex); None on deviation."""
    if not isinstance(s, str):
        return None
    if n_bytes is not None and len(s) != n_bytes * 2:
        return None
    try:
        return bytes.fromhex(s)
    except ValueError:
        return None

@retry_on_locked
def _register_body(d):
    try:
        inv = Invite.objects.get(code=d["invite_code"])
    except Invite.DoesNotExist:
        return _err("invalid invite", 403)
    if not inv.valid:
        return _err("invite used or expired", 403)
    if User.objects.filter(email__iexact=d["email"]).exists():
        return _err("email exists", 409)
    # NIT (SECURITY): password policy перед create_user (common-password и пр.)
    bad = _check_password_policy(d["password"])
    if bad is not None:
        return bad
    kit_fp = None
    if d.get("kitFp"):
        kit_fp = _parse_hex(d["kitFp"], 16)
        if kit_fp is None:
            # строгость как verifier: битый hex -> 400 (F4)
            return _err("kitFp must be 32 hex chars (16 bytes)")
    verifier = None
    if d.get("verifier"):
        verifier = _parse_hex(d["verifier"], None)   # тот же строгий парсер, что и kitFp
        if verifier is None:
            return _err("verifier must be hex (even-length, [0-9a-fA-F])")
    # TOCTOU-fix: проверка valid + create_user + захват инвайта — в одной
    # транзакции; захват условным UPDATE (used_by IS NULL), чтобы два
    # параллельных register с одним инвайтом не прошли оба.
    with transaction.atomic():
        user = User.objects.create_user(
            email=d["email"], password=d.get("password"),
            kdf_params=d.get("kdf_params"),
            verifier=verifier)
        claimed = Invite.objects.filter(pk=inv.pk, used_by__isnull=True).update(
            used_by=user)
        if claimed == 0:
            # гонка: инвайт захватил параллельный register — откатываем user.
            # NIT (SECURITY): единый ответ с обычным использованным инвайтом
            # (403 'invite used or expired') — гонка не должна отличаться
            # от нормального пути (нет oracle на конкуренцию за инвайт).
            transaction.set_rollback(True)
            return _err("invite used or expired", 403)
        if inv.expires_at <= timezone.now():
            transaction.set_rollback(True)
            return _err("invite used or expired", 403)
    if kit_fp is not None:
        now = timezone.now()
        user.kit_fp = kit_fp
        user.kit_created_at = now
        user.kit_updated_at = now
        user.save(update_fields=["kit_fp", "kit_created_at", "kit_updated_at"])
    sess, refresh = _issue_session(user, d["device_name"], d["platform"])
    return JsonResponse({"access": make_access(user, sess), "refresh": refresh,
                         "user": {"id": user.id, "email": user.email, "role": user.role}}, status=201)

@api_view(["GET"])
@authentication_classes([])
@permission_classes([AllowAny])
def kit_status(request):
    """D3/D6: без auth — бейдж «kit создан». Unknown email и user без kit
    дают одинаковый created:false (нет oracle существования аккаунта)."""
    email = (request.query_params.get("email") or "").strip()
    user = User.objects.filter(email__iexact=email).first() if email else None
    if user is None or not user.kit_fp:
        return JsonResponse({"created": False, "createdAt": None})
    return JsonResponse({"created": True,
                         "createdAt": user.kit_created_at.isoformat() if user.kit_created_at else None})

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
@retry_on_locked
def recovery_reset(request):
    """D4: zero-knowledge сброс пароля по MK-possession. 403 без деталей на
    unknown email ИЛИ неверный keycheck ИЛИ kit_fp=null — identical responses."""
    if not _rl_hit(f"recovery:{_rl_ip(request)}", 5, 3600):
        return _err("too many requests", 429, retry_after=3600)
    ser = RecoveryResetIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    d = ser.validated_data
    # NIT (SECURITY): min_length=12 недостаточно — 'password1234' проходило.
    # CommonPasswordValidator/MinimumLengthValidator перед set_password.
    bad = _check_password_policy(d["password"])
    if bad is not None:
        return bad
    keycheck = _parse_hex(d["keycheck"], 16)
    verifier = _parse_hex(d["verifier"], None) if d.get("verifier") else None
    # unknown email и mismatch схлопнуты в один ответ (D4/E4: no enumeration)
    fail = _err("recovery failed", 403)
    if keycheck is None:
        return fail
    user = User.objects.filter(email__iexact=d["email"]).first()
    if user is None or not user.kit_fp:
        return fail
    if not hmac.compare_digest(bytes(user.kit_fp), keycheck):
        return fail
    with transaction.atomic():
        user.set_password(d["password"])
        user.verifier = verifier
        user.kdf_params = d.get("kdf_params")
        user.save(update_fields=["password", "verifier", "kdf_params"])
        # отзыв ВСЕХ сессий (убить refresh-семейства); kit_fp не меняется (D4)
        DeviceSession.objects.filter(user=user, revoked=False).update(revoked=True)
    log.info("recovery_reset email=%s ip=%s", user.email, _rl_ip(request))
    return JsonResponse({"ok": True})

@api_view(["PUT"])
@authentication_classes([JWTAuthentication])
def kit_rotate(request):
    """D6: ротация комплекта — клиент присылает новый kitFp, сервер не интерпретирует."""
    bad = _pat_not_allowed(request)
    if bad is not None:
        return bad
    ser = KitRotateIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    kit_fp = _parse_hex(ser.validated_data["kitFp"], 16)
    if kit_fp is None:
        return _err("kitFp must be 32 hex chars (16 bytes)")
    user = request.user
    now = timezone.now()
    user.kit_fp = kit_fp
    user.kit_updated_at = now
    if user.kit_created_at is None:
        user.kit_created_at = now
    user.save(update_fields=["kit_fp", "kit_created_at", "kit_updated_at"])
    return JsonResponse({"ok": True,
                         "createdAt": user.kit_created_at.isoformat(),
                         "updatedAt": user.kit_updated_at.isoformat()})

# ---------- auth ----------

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
def register(request):
    if not _rl_hit(f"reg:{_rl_ip(request)}", 5, 300):
        return _err("too many requests", 429, retry_after=300)
    ser = RegisterIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    return _register_body(ser.validated_data)

@api_view(["POST"])
@authentication_classes([])
@permission_classes([AllowAny])
def login(request):
    if not _rl_hit(f"login:{_rl_ip(request)}", 10, 60):
        return _err("too many requests", 429, retry_after=60)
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
@retry_on_locked
def refresh(request):
    if not _rl_hit(f"refresh:{_rl_ip(request)}", 30, 60):
        return _err("too many requests", 429, retry_after=60)
    bad = _pat_not_allowed(request)   # PAT-заголовок на refresh-эндпоинте — 403 (§2.3, §7.1 #14)
    if bad is not None:
        return bad
    ser = RefreshIn(data=request.data)
    bad = _validate(ser)
    if bad is not None:
        return bad
    token = ser.validated_data["refresh"]
    h = DeviceSession.h(token)
    reused = False
    # B6 (PERF_RELIABILITY): весь lookup+ротация — в одном transaction.atomic().
    # transaction_mode=IMMEDIATE сериализует писателей SQLite (single-flight на
    # семье), а условный UPDATE ... WHERE current_hash=<old> не даёт двойной
    # ротации записать два refresh-токена.
    with transaction.atomic():
        sess = DeviceSession.objects.filter(current_hash=h).first()
        if sess is None:
            sess = DeviceSession.objects.filter(previous_hash=h).first()
            if sess is None:
                # B6: replay токента СТАРШЕ previous_hash — полный reuse-detect
                # (RFC 9700): хрон ротаций хранит все вытесненные хэши семьи.
                hist = RefreshTokenHistory.objects.filter(token_hash=h).first()
                if hist is not None:
                    (DeviceSession.objects
                     .filter(family_id=hist.family_id, revoked=False)
                     .update(revoked=True))
                    return _err("refresh reuse detected", 401)
                return _err("unknown refresh", 401)
            if sess.previous_valid_until and sess.previous_valid_until < timezone.now():
                # reuse outside grace window -> kill family (RFC 9700)
                (DeviceSession.objects
                 .filter(family_id=sess.family_id, revoked=False)
                 .update(revoked=True))
                return _err("refresh reuse detected", 401)
            reused = True
        if sess.revoked:
            return _err("revoked", 401)
        # REFRESH_TTL (SECURITY): сессия старше TTL не ротируется вовсе —
        # kill семьи как в reuse-detect, клиент обязан перезайти по паролю.
        if timezone.now() - sess.created_at > settings.PN["REFRESH_TTL"]:
            (DeviceSession.objects
             .filter(family_id=sess.family_id, revoked=False)
             .update(revoked=True))
            return _err("refresh expired", 401)
        if reused:
            # old token presented again inside the grace window: give access,
            # do not rotate (the legit new refresh lives with the other caller).
            return JsonResponse({"access": make_access(sess.user, sess), "refresh": None})
        new_token = make_refresh()
        n = (DeviceSession.objects.filter(pk=sess.pk, current_hash=h)
             .update(previous_hash=sess.current_hash,
                     previous_valid_until=timezone.now() + settings.PN["REFRESH_GRACE"],
                     current_hash=DeviceSession.h(new_token),
                     last_used_at=timezone.now()))
        if n == 0:
            # проиграли гонку ротации (семья уже повёрнута под IMMEDIATE-локом):
            # не выдаём второй refresh — access-only, как в grace-ветке.
            sess.refresh_from_db()
            return JsonResponse({"access": make_access(sess.user, sess), "refresh": None})
        # B6: вытесненный хрон семьи — в историю; любой его будущий replay = kill.
        RefreshTokenHistory.objects.create(family_id=sess.family_id, token_hash=h)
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

def _published_slug(it: Item):
    """M3: read-only slug активной PublishedPage (или None). На bulk-путях
    используется prefetch to_attr='_pub_pages' (см. items_collection/changes) —
    без N+1; на одиночных ответах — один точечный запрос."""
    pages = getattr(it, "_pub_pages", None)
    if pages is not None:
        return pages[0].slug if pages else None
    pp = PublishedPage.objects.filter(item=it).values_list("slug",
                                                          flat=True).first()
    return pp


def _iso_utc_z(dt):
    """RE2026 H5: клиентский LWW (merge.py::_lww) СТРКОВО сравнивает updatedAt.
    Клиенты шлют '...Z' (UTC), а settings.TIME_ZONE=Europe/Moscow заставлял
    isoformat() печатать '+03:00' — серверная метка казалась 'новее' на 3 часа.
    Все wire-метки — канонический UTC с суффиксом Z."""
    return dt.astimezone(_dt_timezone.utc).isoformat().replace("+00:00", "Z")


def _item_payload(it: Item, seq=None):
    """A1 (PERF_RELIABILITY): seq передаётся из контекста (Change.seq / annotate) —
    больше никакого `it.changes.order_by('-seq').first()` на каждую строку (N+1)."""
    body_b64 = base64.b64encode(bytes(it.cipher_body)).decode("ascii")
    return {"id": it.id, "kind": it.kind, "openMeta": it.open_meta,
            "body": body_b64,
            "version": it.version, "seq": seq,
            "deleted": it.deleted,
            "publishedSlug": _published_slug(it),
            "createdAt": _iso_utc_z(it.created_at), "updatedAt": _iso_utc_z(it.updated_at)}

def _conflict_payload(it: Item):
    """409-ветка (редкая): seq берём одним запросом — это не горячий путь."""
    seq = it.changes.order_by("-seq").values_list("seq", flat=True).first()
    return _item_payload(it, seq)

@api_view(["GET", "POST"])
def items_collection(request):
    if request.method == "GET":
        bad = require_scope(request, "read")
        if bad is not None:
            return bad
        # A2: пустой select_related()/prefetch_related('changes') — no-op при N+1
        # внутри _item_payload; одним annotate(Max) закрываем seq для всех строк.
        # M3: to_attr-prefetch slug'ов — publishedSlug без N+1 на строку.
        qs = (request.user.items
              .annotate(max_seq=Max("changes__seq"))
              .prefetch_related(Prefetch(
                  "published_pages", to_attr="_pub_pages"))
              .order_by("id"))
        return JsonResponse({"items": [_item_payload(i, i.max_seq) for i in qs]})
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
    try:
        with transaction.atomic():
            it = Item.objects.create(id=item_id, user=request.user, kind=d["kind"],
                                     open_meta=d.get("open_meta") or {},
                                     cipher_body=base64.b64decode(d["body"]))
            ch = write_change(it)
            _store_revision(it)
    except IntegrityError:
        # RE2026 S6: exists()-проверка выше — TOCTOU; гонка двух POST с одним
        # ULID давала IntegrityError→500 и обрыв push-батча на клиенте.
        return _err("exists", 409)
    # A3: seq уже в вернувшемся Change — не переспрашиваем БД ради bus.publish.
    bus.publish(request.user.id, ch.seq)
    return JsonResponse(_item_payload(it, ch.seq), status=201)

@api_view(["PUT"])
@retry_on_locked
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
    if if_match is None:
        # MAJOR (SECURITY): blind PUT запрещён — клиенты (pwa/flutter) всегда
        # шлют If-Match; 428 Precondition Required (RFC 6585 §3).
        return _err("If-Match required", 428)
    if "body" not in request.data:
        # RE2026 H3: PUT без явного body ранее молча затирал тело заметки в
        # пустоту (Base64BodyField default=""). Тело меняется только когда оно
        # явно прислано; meta-only правки шлют body текущим значением.
        return _err("body is required on PUT")
    try:
        base = int(if_match)
    except ValueError:
        return _err("If-Match must be an int")
    if base != it.version:
        return _err("conflict", 409, server=_conflict_payload(it))
    with transaction.atomic():
        it.refresh_from_db()
        if if_match is not None and int(if_match) != it.version:
            return _err("conflict", 409, server=_conflict_payload(it))
        if "open_meta" in d and d["open_meta"] is not None:
            it.open_meta = d["open_meta"]
        it.cipher_body = base64.b64decode(d["body"])
        it.deleted = bool((d.get("open_meta") or {}).get("deleted", it.deleted))
        it.version += 1
        it.save()
        ch = write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, ch.seq)
    return JsonResponse(_item_payload(it, ch.seq))

@api_view(["GET"])
def revisions_list(request, item_id):
    bad = require_scope(request, "read")
    if bad is not None:
        return bad
    it = request.user.items.filter(id=item_id).first()
    if it is None:
        return _err("not found", 404)
    limit, bad = _int_param(request, "limit", 50, lo=1, hi=200)
    if bad is None:
        offset, bad = _int_param(request, "offset", 0, lo=0)
    if bad is not None:
        return bad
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
    if if_match is None:
        # MAJOR (SECURITY, PROTOCOL §4): mutate-операции требуют If-Match —
        # revert не исключение (тот же бранч, что item_detail PUT, 428).
        # Flutter уже шлёт If-Match на revert; PWA revert не использует.
        return _err("If-Match required", 428)
    try:
        base = int(if_match)
    except ValueError:
        return _err("If-Match must be an int")
    if base != it.version:
        return _err("conflict", 409, server=_conflict_payload(it))
    with transaction.atomic():
        it.refresh_from_db()
        if int(if_match) != it.version:
            return _err("conflict", 409, server=_conflict_payload(it))
        it.cipher_body = bytes(rev.body)
        it.open_meta = rev.open_meta or {}
        it.deleted = bool(it.open_meta.get("deleted", it.deleted))
        it.version += 1
        it.save()
        ch = write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, ch.seq)
    return JsonResponse(_item_payload(it, ch.seq))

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
            ch = write_change(it)
            _store_revision(it)
        bus.publish(request.user.id, ch.seq)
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
        ch = write_change(it)
        _store_revision(it)
    bus.publish(request.user.id, ch.seq)
    return JsonResponse({"url": f"/p/{slug}/"})

@api_view(["GET"])
@authentication_classes([])
@permission_classes([AllowAny])
def public_page(request, slug):
    pp = PublishedPage.objects.filter(slug=slug).select_related("item").first()
    if pp is None or pp.item.deleted:
        return _err("not found", 404)
    resp = HttpResponse(pp.html, content_type="text/html; charset=utf-8")
    # R7 (SECURITY-анализ): publish-HTML — user content на origin jin.mytolm.ru.
    # Жёсткая CSP: никаких скриптов/фреймов/загрузок с чужих origin (stored-XSS containment).
    resp["Content-Security-Policy"] = (
        "default-src 'none'; style-src 'unsafe-inline'; img-src data: https:; "
        "media-src https:; frame-ancestors 'none'; base-uri 'none'")
    resp["X-Content-Type-Options"] = "nosniff"
    resp["Referrer-Policy"] = "no-referrer"
    return resp

@api_view(["GET"])
def changes(request):
    bad = require_scope(request, "read")
    if bad is not None:
        return bad
    cursor, bad = _int_param(request, "cursor", 0, lo=0)
    if bad is None:
        # B8: ?limit=abc -> 400 (было 500 из незащищённого int()).
        limit, bad = _int_param(request, "limit", "200", lo=1, hi=1000)
    if bad is not None:
        return bad
    # A1: select_related('item') остаётся (1 JOIN на строку), но seq берётся
    # прямо из Change — без per-row запроса в _item_payload (203 query -> 2).
    # B5: tombstone-строки (item=NULL, hard-delete) отдаются как {id, без тела}.
    qs = (Change.objects.filter(user=request.user, seq__gt=cursor)
          .select_related("item")
          .prefetch_related(Prefetch("item__published_pages",
                                     to_attr="_pub_pages"))
          .order_by("seq")[:limit])
    out = []
    for c in qs:
        if c.item is None:
            out.append({"op": c.op, "seq": c.seq,
                        "item": {"id": c.item_id_snapshot, "deleted": True}})
        else:
            out.append({"op": c.op, "seq": c.seq,
                        "item": _item_payload(c.item, c.seq)})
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
        sid = payload["sid"]
    except Exception:
        return _err("unauthorized", 401)

    # MAJOR-3 (SECURITY): как JWTAuthentication (auth.py:41-45) — сессия должна
    # быть жива. Иначе после recovery-reset/revocation SSE-стримы живут вечно.
    from .models import DeviceSession
    def _session_alive():
        return DeviceSession.objects.filter(pk=sid, revoked=False,
                                            user_id=uid).exists()
    if not _session_alive():
        return _err("session revoked", 401)

    async def gen():
        from asgiref.sync import sync_to_async
        q = bus.subscribe(uid)
        try:
            last = await sync_to_async(
                lambda: Change.objects.filter(user_id=uid).order_by("-seq")
                .values_list("seq", flat=True).first() or 0)()
            yield f"event: hello\ndata: {last}\n\n"
            # MINOR (SECURITY): пере-проверка живости сессии не реже чем
            # каждые 25 c на ЛЮБОЙ итерации цикла — насыщенный change-фид
            # не доходит до ветки TimeoutError, и без монотонного гейта
            # проверка случалась только на пинг-такте.
            last_alive = time.monotonic()
            while True:
                if time.monotonic() - last_alive > 25:
                    last_alive = time.monotonic()
                    if not await sync_to_async(_session_alive)():
                        yield "event: revoked\ndata: {}\n\n"
                        return
                try:
                    seq = await asyncio.wait_for(q.get(), timeout=25)
                    yield f"event: change\ndata: {seq}\n\n"
                except asyncio.TimeoutError:
                    # пере-проверка на каждом пинг-такте (~25 c): отзыв сессии
                    # (recovery-reset / revoke / reuse-detect) обрывает стрим.
                    last_alive = time.monotonic()
                    if not await sync_to_async(_session_alive)():
                        yield "event: revoked\ndata: {}\n\n"
                        return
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
