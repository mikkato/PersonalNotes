"""In-process fan-out of change notifications for SSE (single-worker deploy)."""
import asyncio, collections

_subscribers: dict[int, list[asyncio.Queue]] = collections.defaultdict(list)

def subscribe(user_id: int) -> asyncio.Queue:
    q: asyncio.Queue = asyncio.Queue(maxsize=16)
    _subscribers[user_id].append(q)
    return q

def unsubscribe(user_id: int, q):
    try:
        _subscribers[user_id].remove(q)
    except ValueError:
        pass

def publish(user_id: int, seq):
    for q in _subscribers.get(user_id, []):
        try:
            q.put_nowait(seq)
        except asyncio.QueueFull:
            pass
