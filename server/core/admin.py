from django.contrib import admin
from django.contrib.auth.admin import UserAdmin as BaseUserAdmin
from .models import User, Invite, DeviceSession, Pat, Item, ItemRevision, PublishedPage, Change

@admin.register(User)
class UserAdmin(BaseUserAdmin):
    ordering = ["email"]
    list_display = ["email", "role", "is_active", "date_joined", "kit_created_at", "kit_updated_at"]
    fieldsets = [(None, {"fields": ("email", "password")}),
                 ("Roles", {"fields": ("role", "is_active", "is_staff", "is_superuser")}),
                 ("E2EE (opaque)", {"fields": ("kdf_params",)}),
                 ("Recovery Kit (read-only)", {"fields": ("kit_fp", "kit_created_at", "kit_updated_at")}),
                 ("Permissions", {"fields": ("groups", "user_permissions")})]
    add_fieldsets = [(None, {"fields": ("email", "password1", "password2", "role")})]
    readonly_fields = ["kit_fp", "kit_created_at", "kit_updated_at"]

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

@admin.register(Pat)
class PatAdmin(admin.ModelAdmin):
    list_display = ["name", "user", "prefix", "scopes", "expires_at", "last_used_at", "revoked"]
    list_filter = ["revoked"]
    search_fields = ["name", "prefix", "user__email"]
    readonly_fields = ["prefix", "token_hash", "created_at"]
    actions = ["revoke"]
    @admin.action(description="Revoke")
    def revoke(self, request, qs): qs.update(revoked=True)
    def has_add_permission(self, request): return False  # секрета всё равно нет

@admin.register(Item)
class ItemAdmin(admin.ModelAdmin):
    list_display = ["id", "user", "kind", "version", "deleted", "updated_at"]
    list_filter = ["kind", "deleted"]
    search_fields = ["id", "user__email"]
    inlines = []
    def get_inlines(self, request, obj):
        class ItemRevisionInline(admin.TabularInline):
            model = ItemRevision
            fields = ["version", "created_at", "open_meta"]
            readonly_fields = ["version", "created_at", "open_meta"]
            extra = 0
            can_delete = False
            show_change_list_row_actions = False
            def has_add_permission(self, request, obj=None): return False
            def has_change_permission(self, request, obj=None): return False
        self.inlines = [ItemRevisionInline] if obj else []
        return self.inlines
    def has_add_permission(self, request): return False

@admin.register(ItemRevision)
class ItemRevisionAdmin(admin.ModelAdmin):
    list_display = ["item", "version", "created_at"]
    search_fields = ["item_id"]
    def has_add_permission(self, request): return False
    def has_change_permission(self, request, obj=None): return False
    def has_delete_permission(self, request, obj=None): return False
    def has_view_permission(self, request, obj=None): return True

@admin.register(PublishedPage)
class PublishedPageAdmin(admin.ModelAdmin):
    list_display = ["slug", "item", "updated_at"]
    search_fields = ["slug", "item_id"]

admin.site.register(Change)
