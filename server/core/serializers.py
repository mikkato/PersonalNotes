from rest_framework import serializers

class RegisterIn(serializers.Serializer):
    inviteCode = serializers.CharField(source="invite_code")
    email = serializers.EmailField()
    password = serializers.CharField(min_length=12, write_only=True)
    deviceName = serializers.CharField(source="device_name", required=False, allow_blank=True, default="")
    platform = serializers.CharField(required=False, allow_blank=True, default="")
    kdfParams = serializers.JSONField(source="kdf_params", required=False)
    verifier = serializers.CharField(required=False, allow_blank=True, default="")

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
    body = serializers.CharField(required=False, allow_blank=True, default="")  # utf-8; base64 later for e2ee blob
