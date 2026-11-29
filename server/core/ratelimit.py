"""R3 (SECURITY): простой in-memory rate limit для auth-эндпоинтов.
Без внешних зависимостей: скользящее окно на (view, client-ip) в LocMem-кэше Django.
Однопроцессный uvicorn — состояние общее для потока; при смене воркера пересмотреть."""
import time
from django.core.cache import cache

def hit(key: str, limit: int, window_s: int) -> bool:
    """True если разрешено; False если превышен limit событий за window_s."""
    now = time.monotonic()
    k = f"rl:{key}"
    ts = cache.get(k) or []
    ts = [t for t in ts if now - t < window_s]
    if len(ts) >= limit:
        return False
    ts.append(now)
    cache.set(k, ts, timeout=window_s + 1)
    return True

def client_ip(request) -> str:
    """Берём ПОСЛЕДНИЙ элемент XFF: доверенный фронт (nginx) добавляет его сам,
    а всё левее — controlled клиентом (uvicorn --forwarded-allow-ips * не даёт
    нам права доверять первым элементам)."""
    xff = request.META.get("HTTP_X_FORWARDED_FOR")
    if xff:
        return xff.split(",")[-1].strip()
    return request.META.get("REMOTE_ADDR", "?")
