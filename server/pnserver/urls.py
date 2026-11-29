from django.contrib import admin
from django.urls import path
import core.views as v

urlpatterns = [
    path("admin/", admin.site.urls),
    path("api/auth/register", v.register),
    path("api/auth/login", v.login),
    path("api/auth/refresh", v.refresh),
    path("api/auth/logout", v.logout),
    path("api/auth/kit-status", v.kit_status),
    path("api/auth/recovery-reset", v.recovery_reset),
    path("api/auth/kit", v.kit_rotate),
    path("api/items", v.items_collection),
    path("api/items/<str:item_id>", v.item_detail),
    path("api/items/<str:item_id>/revisions", v.revisions_list),
    path("api/items/<str:item_id>/revisions/<int:version>", v.revision_detail),
    path("api/items/<str:item_id>/revert", v.item_revert),
    path("api/items/<str:item_id>/publish", v.item_publish),
    path("p/<slug:slug>/", v.public_page),
    path("api/sync/changes", v.changes),
    path("api/events", v.events),
    path("api/devices", v.devices),
    path("api/devices/<uuid:device_id>/revoke", v.revoke_device),
    path("api/pat", v.pat_collection),
    path("api/pat/<uuid:pat_id>/revoke", v.pat_revoke),
]
