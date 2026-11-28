from django.contrib import admin
from django.contrib.auth.admin import UserAdmin as BaseUserAdmin
from .models import User, Invite, DeviceSession, Item, Change

@admin.register(User)
class UserAdmin(BaseUserAdmin):
    ordering = ["email"]
    list_display = ["email", "role", "is_active", "date_joined"]
    fieldsets = [(None, {"fields": ("email", "password")}),
                 ("Roles", {"fields": ("role", "is_active", "is_staff", "is_superuser")}),
                 ("E2EE (opaque)", {"fields": ("kdf_params",)}),
                 ("Permissions", {"fields": ("groups", "user_permissions")})]
    add_fieldsets = [(None, {"fields": ("email", "password1", "password2", "role")})]

@admin.register(Invite)
class InviteAdmin(admin.ModelAdmin):
    list_display = ["code", "created_by", "expires_at", "used_by"]
    readonly_fields = ["code", "created_by", "created_at"]
    actions = ["extend_7d"]
    @admin.action(description="Extend +7 days")
    def extend_7d(self, request, qs):
        from django.utils import timezone
        for i in qs:
            i.expires_at = timezone.now() + __import__("datetime").timedelta(days=7)
            i.save(update_fields=["expires_at"])

@admin.register(DeviceSession)
class DeviceAdmin(admin.ModelAdmin):
    list_display = ["name", "user", "platform", "created_at", "last_used_at", "revoked"]
    list_filter = ["revoked", "platform"]
    actions = ["revoke"]
    @admin.action(description="Revoke")
    def revoke(self, request, qs):
        qs.update(revoked=True)

@admin.register(Item)
class ItemAdmin(admin.ModelAdmin):
    list_display = ["id", "user", "kind", "version", "deleted", "updated_at"]
    list_filter = ["kind", "deleted"]
    search_fields = ["id", "user__email"]
    def has_add_permission(self, request): return False

admin.site.register(Change)
