"""DRF exception handler: единый формат {"error": msg} (PROTOCOL §4), включая 401."""
from rest_framework.views import exception_handler as drf_default
from rest_framework.response import Response


def drf_error(exc, context):
    resp = drf_default(exc, context)
    if resp is None:
        return None
    detail = resp.data.get("detail") if isinstance(resp.data, dict) else None
    if detail is not None:
        resp.data = {"error": str(detail)}
    return resp
