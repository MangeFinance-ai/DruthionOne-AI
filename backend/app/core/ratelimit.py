import time
from collections import defaultdict, deque


class SlidingWindowLimiter:
    """
    Per-user requests-per-minute, in process memory.

    ⚠️ PER INSTANCE. Cloud Run scales out, so N instances allow up to N x the limit.
       That is acceptable for a cost guard on a single small service; it is not a
       security boundary. Move this to a shared store if the limit ever has to be exact.
    """

    def __init__(self, limit: int, window_seconds: float = 60.0, clock=time.monotonic):
        self._limit = limit
        self._window = window_seconds
        self._clock = clock
        self._hits: dict[str, deque[float]] = defaultdict(deque)

    def allow(self, key: str) -> bool:
        now = self._clock()
        hits = self._hits[key]
        while hits and now - hits[0] >= self._window:
            hits.popleft()
        if len(hits) >= self._limit:
            return False
        hits.append(now)
        return True
