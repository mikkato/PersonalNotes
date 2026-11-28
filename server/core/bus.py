"""In-process fan-out of change notifications for SSE (single-worker deploy).

B7 (PERF_RELIABILITY): sync DRF views run in a worker-thread pool under uvicorn,
while asyncio.Queue lives in the event loop. asyncio.Queue is NOT thread-safe, so
publish() hops onto the subscriber's loop via loop.call_soon_threadsafe. The
subscriber registry itself is guarded by a plain threading.Lock (subscribe/
unsubscribe may race with publish from another thread).
"""
import asyncio, collections, threading

_lock = threading.Lock()
_subscribers: dict[int, list[asyncio.Queue]] = collections.defaultdict(list)

def subscribe(user_id: int) -> asyncio.Queue:
    q: asyncio.Queue = asyncio.Queue(maxsize=16)
    # subscribe() is called from inside the consumer coroutine → loop is running here.
    try:
        q._pn_loop = asyncio.get_running_loop()   # type: ignore[attr-defined]
    except RuntimeError:
        q._pn_loop = None                          # type: ignore[attr-defined]
    with _lock:
        _subscribers[user_id].append(q)
    return q

def unsubscribe(user_id: int, q):
    with _lock:
        try:
            _subscribers[user_id].remove(q)
        except ValueError:
            pass

def _put(q, seq):
    try:
        q.put_nowait(seq)
    except asyncio.QueueFull:
        pass

def publish(user_id: int, seq):
    with _lock:
        queues = list(_subscribers.get(user_id, ()))
    for q in queues:
        loop = getattr(q, "_pn_loop", None)
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        if loop is not None and running is not loop and not loop.is_closed():
            # worker thread → hand off to the loop that owns the queue
            try:
                loop.call_soon_threadsafe(_put, q, seq)
            except RuntimeError:      # loop died mid-publish
                pass
        else:
            _put(q, seq)
