import secrets, hashlib, uuid
from datetime import timedelta
from django.contrib.auth.models import AbstractBaseUser, BaseUserManager, PermissionsMixin
from django.db import models
from django.db.models.signals import pre_delete
from django.dispatch import receiver
from django.utils import timezone

from .ulid import ulid

class UserManager(BaseUserManager):
    def create_user(self, email, password=None, **kw):
        u = self.model(email=self.normalize_email(email), **kw)
        u.set_password(password)
        u.save()
        return u
    def create_superuser(self, email, password=None, **kw):
        kw.setdefault("role", "owner"); kw.setdefault("is_staff", True)
        return self.create_user(email, password, **kw)

def _invite_code():
    return secrets.token_urlsafe(16)

class User(AbstractBaseUser, PermissionsMixin):
    ROLE_CHOICES = [("owner", "owner"), ("member", "member")]
    email = models.EmailField(unique=True)
    role = models.CharField(max_length=10, choices=ROLE_CHOICES, default="member")
    is_staff = models.BooleanField(default=False)
    is_active = models.BooleanField(default=True)
    date_joined = models.DateTimeField(auto_now_add=True)
    # E2EE opaque fields (server never interprets):
    kdf_params = models.JSONField(null=True, blank=True)
    verifier = models.BinaryField(null=True, blank=True)
    # Recovery Kit (RECOVERY_KIT_DESIGN D3): fingerprint владения MK, не секрет.
    kit_fp = models.BinaryField(max_length=16, null=True, blank=True)
    kit_created_at = models.DateTimeField(null=True, blank=True)
    kit_updated_at = models.DateTimeField(null=True, blank=True)
    USERNAME_FIELD = "email"
    objects = UserManager()
    def __str__(self): return self.email

class Invite(models.Model):
    code = models.CharField(max_length=64, unique=True, default=_invite_code)
    created_by = models.ForeignKey(User, on_delete=models.CASCADE, related_name="invites")
    note = models.CharField(max_length=200, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    expires_at = models.DateTimeField()
    used_by = models.ForeignKey(User, null=True, blank=True, on_delete=models.SET_NULL, related_name="used_invite")
    @property
    def valid(self):
        return self.used_by is None and self.expires_at > timezone.now()
    @property
    def is_expired(self):
        return self.expires_at <= timezone.now()

class DeviceSession(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name="devices")
    name = models.CharField(max_length=100, default="device")
    platform = models.CharField(max_length=20, blank=True)
    family_id = models.UUIDField(default=uuid.uuid4)
    current_hash = models.CharField(max_length=64, unique=True)
    # B10 (PERF_RELIABILITY): reuse-detect ищет по previous_hash — индекс дешёв.
    previous_hash = models.CharField(max_length=64, null=True, blank=True, db_index=True)
    previous_valid_until = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    last_used_at = models.DateTimeField(auto_now=True)
    revoked = models.BooleanField(default=False)
    @staticmethod
    def h(t: str) -> str:
        return hashlib.sha256(t.encode()).hexdigest()

class Pat(models.Model):
    """Long-lived Bearer token `pn_<secret>`; server stores only SHA-256 hash (PAT_MCP_DESIGN §1)."""
    SCOPES = ("read", "write", "publish")
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name="pats")
    name = models.CharField(max_length=100)                 # "claude-desktop", "backup-cron"
    scopes = models.JSONField(default=list)                 # ["read","write"] ⊆ SCOPES
    prefix = models.CharField(max_length=16)                # "pn_Ab3dEf9" — first 11 chars, for lists
    token_hash = models.CharField(max_length=64, unique=True)  # sha256 hex of the WHOLE token
    expires_at = models.DateTimeField(null=True, blank=True)   # null = never
    last_used_at = models.DateTimeField(null=True, blank=True)
    revoked = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)

    @staticmethod
    def h(t: str) -> str: return hashlib.sha256(t.encode()).hexdigest()

    @classmethod
    def create_for(cls, user, name, scopes, expires_at=None) -> tuple["Pat", str]:
        secret = secrets.token_urlsafe(32)          # 43 chars [A-Za-z0-9_-]
        plain = "pn_" + secret                      # 46 chars total
        pat = cls.objects.create(user=user, name=name, scopes=sorted(scopes),
                                 prefix=plain[:11], token_hash=cls.h(plain),
                                 expires_at=expires_at)
        return pat, plain                           # plain shown EXACTLY ONCE

    @property
    def active(self) -> bool:
        return not self.revoked and (self.expires_at is None or self.expires_at > timezone.now())

class Item(models.Model):
    KINDS = [("note", "note"), ("tag", "tag"), ("folder", "folder")]
    id = models.CharField(max_length=26, primary_key=True, default=ulid)
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name="items")
    kind = models.CharField(max_length=6, choices=KINDS, default="note")
    open_meta = models.JSONField(default=dict)     # sortKey, deleted, pinned, folderId, publish flags...
    cipher_body = models.BinaryField(blank=True, default=b"")  # at M0: plaintext bytes; later E2EE blob
    version = models.IntegerField(default=1)
    deleted = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

class ItemRevision(models.Model):
    """Snapshot of the FINAL state of version N, created on every successful PUT/revert."""
    item = models.ForeignKey(Item, on_delete=models.CASCADE, related_name="revisions")
    version = models.IntegerField()
    body = models.BinaryField()                       # opaque envelope bytes (BlobField)
    open_meta = models.JSONField(default=dict)
    created_at = models.DateTimeField(auto_now_add=True)
    class Meta:
        unique_together = [("item", "version")]
        ordering = ["-version"]

class PublishedPage(models.Model):
    slug = models.CharField(max_length=64, unique=True)
    item = models.ForeignKey(Item, on_delete=models.CASCADE, related_name="published_pages")
    html = models.TextField()
    updated_at = models.DateTimeField(auto_now=True)

class Change(models.Model):
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name="changes")
    seq = models.BigAutoField(primary_key=True)
    # B5 (PERF_RELIABILITY): hard-delete больше не CASCADE-стирает событие —
    # tombstone op="delete" переживает физическое удаление item (item=NULL),
    # id сохраняется в item_id_snapshot.
    item = models.ForeignKey(Item, on_delete=models.SET_NULL, null=True,
                             related_name="changes")
    item_id_snapshot = models.CharField(max_length=26, blank=True, default="")
    op = models.CharField(max_length=6, default="upsert")  # upsert|delete
    created_at = models.DateTimeField(auto_now_add=True)

def write_change(item, op="upsert"):
    """Append-only change log entry, same transaction as item save."""
    c = Change(user=item.user, item=item, op=op, item_id_snapshot=item.id)
    c.save(force_insert=True)
    return c

class RefreshTokenHistory(models.Model):
    """B6 (PERF_RELIABILITY): every SUPERSEDED refresh-token hash, per family.

    previous_hash stores exactly one predecessor; without this history a stolen
    token older than the previous rotation replays as 'unknown refresh' and the
    family survives. RFC 9700: any replay -> kill the whole family."""
    family_id = models.UUIDField(db_index=True)
    token_hash = models.CharField(max_length=64, unique=True)
    created_at = models.DateTimeField(auto_now_add=True)

@receiver(pre_delete, sender=Item)
def _tombstone_on_item_delete(sender, instance, **kwargs):
    """B5: physical Item delete (admin/queryset) emits an op='delete' tombstone
    before the row vanishes, so clients (MCP cache!) learn about it."""
    if instance.pk is None or instance.user_id is None:
        return
    Change.objects.create(user_id=instance.user_id, item=None, op="delete",
                          item_id_snapshot=instance.pk)
