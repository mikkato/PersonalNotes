import base64, binascii, re
from rest_framework import serializers

BODY_B64_MAX = 2 * 1024 * 1024  # 2 MiB of base64 text

class Base64BodyField(serializers.Field):
    """Opaque base64 (canonical RFC 4648, padded), <= 2 MiB of base64 text."""
    def __init__(self, **kw):
        kw.setdefault("required", False)
        kw.setdefault("allow_null", False)
        kw.setdefault("default", "")
        super().__init__(**kw)
    def to_internal_value(self, data):
        if not isinstance(data, str):
            self.fail("invalid_b64")
        if len(data) > BODY_B64_MAX:
            self.fail("too_large")
        if len(data) % 4 != 0:
            self.fail("invalid_b64")
        try:
            base64.b64decode(data, validate=True)
        except (binascii.Error, ValueError):
            self.fail("invalid_b64")
        return data
    def to_representation(self, value):
        return value
Base64BodyField.default_error_messages = {
    "invalid_b64": "body must be canonical padded base64 (RFC 4648)",
    "too_large": "body exceeds 2 MiB base64 limit"}

class RegisterIn(serializers.Serializer):
    inviteCode = serializers.CharField(source="invite_code")
    email = serializers.EmailField()
    password = serializers.CharField(min_length=12, write_only=True)
    deviceName = serializers.CharField(source="device_name", required=False, allow_blank=True, default="")
    platform = serializers.CharField(required=False, allow_blank=True, default="")
    kdfParams = serializers.JSONField(source="kdf_params", required=False)
    verifier = serializers.CharField(required=False, allow_blank=True, default="")
    # Recovery Kit (RECOVERY_KIT_DESIGN F3): hex32 = 16-байтный fingerprint MK.
    kitFp = serializers.CharField(required=False, allow_blank=True, default="")

class RecoveryResetIn(serializers.Serializer):
    """D4: zero-knowledge сброс пароля по MK-possession (keycheck == kit_fp)."""
    email = serializers.EmailField()
    keycheck = serializers.CharField()          # hex32: 16B HMAC-SHA256(MK, ...)
    password = serializers.CharField(min_length=12, write_only=True)
    kdfParams = serializers.JSONField(source="kdf_params", required=False)
    verifier = serializers.CharField()          # hex Argon2id(newpw, SHA256('pn/v1|'+email))

class KitRotateIn(serializers.Serializer):
    kitFp = serializers.CharField()             # hex32 при ротации комплекта (D6)

class LoginIn(serializers.Serializer):
    email = serializers.EmailField()
    password = serializers.CharField(write_only=True)
    deviceName = serializers.CharField(source="device_name", required=False, allow_blank=True, default="")
    platform = serializers.CharField(required=False, allow_blank=True, default="")

class RefreshIn(serializers.Serializer):
    refresh = serializers.CharField()

class ItemIn(serializers.Serializer):
    id = serializers.CharField(required=False)
    kind = serializers.ChoiceField(choices=["note", "tag", "folder"], default="note")
    openMeta = serializers.JSONField(source="open_meta", required=False)
    body = Base64BodyField()  # opaque base64 envelope (PROTOCOL §2), <=2 MiB b64

class PublishIn(serializers.Serializer):
    slug = serializers.SlugField(max_length=64)
    snapshotHtml = serializers.CharField(source="snapshot_html")

class RevertIn(serializers.Serializer):
    toVersion = serializers.IntegerField(source="to_version", min_value=1)

class PatIn(serializers.Serializer):
    name = serializers.CharField(max_length=100)
    scopes = serializers.ListField(child=serializers.ChoiceField(choices=["read", "write", "publish"]),
                                   allow_empty=False)
    expiresInDays = serializers.IntegerField(source="expires_in_days", required=False,
                                             allow_null=True, min_value=1, max_value=3650)
