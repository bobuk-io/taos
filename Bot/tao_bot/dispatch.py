"""Order per chat, parallel across chats (docs/python-bot-library.md "Runtime Model").

A bot answers each chat in the order its messages came, and different chats at the same time:
one person's ten-second model call does not hold up anyone else. ``ChatDispatcher`` runs jobs
one at a time per chat key, chats side by side, at most ``max_concurrency`` jobs at once.
``HandledMessages`` remembers the messages already answered, so one whose acknowledgement was
lost — the bot stopped between its reply and its ack — is acknowledged again, not answered twice.
"""

from __future__ import annotations

import asyncio
import logging
from collections import OrderedDict, deque
from collections.abc import Awaitable, Callable, Iterable
from typing import Any

log = logging.getLogger(__name__)

# How many answered message ids the state file keeps: far more than a broker holds unacknowledged.
HANDLED_MESSAGES_KEPT = 1000

Job = Callable[[], Awaitable[None]]


class HandledMessages:
    """The ids of the last ``limit`` messages answered, oldest first."""

    def __init__(self, ids: Iterable[str] = (), *, limit: int = HANDLED_MESSAGES_KEPT) -> None:
        self.limit = limit
        self._ids: OrderedDict[str, None] = OrderedDict()
        for message_id in ids:
            if isinstance(message_id, str) and message_id:
                self.add(message_id)

    @classmethod
    def from_state(cls, value: Any) -> HandledMessages:
        return cls(value if isinstance(value, list) else ())

    def add(self, message_id: str) -> None:
        self._ids[message_id] = None
        self._ids.move_to_end(message_id)
        while len(self._ids) > self.limit:
            self._ids.popitem(last=False)

    def __contains__(self, message_id: object) -> bool:
        return message_id in self._ids

    def __len__(self) -> int:
        return len(self._ids)

    def as_state(self) -> list[str]:
        return list(self._ids)


class ChatDispatcher:
    """Runs submitted jobs one at a time per chat key, chats in parallel, at most
    ``max_concurrency`` jobs at once (None: no limit).

    A job is ``(job_id, run, dropped)``: ``run()`` does the work and handles its own errors — one
    that escapes is logged, except :class:`asyncio.CancelledError` and the ``fatal`` exception
    types, which stop the dispatcher (``failed`` is set and ``error`` holds it). ``dropped()`` is
    called for a job that never started because the dispatcher closed first."""

    def __init__(
        self,
        max_concurrency: int | None = None,
        *,
        fatal: tuple[type[BaseException], ...] = (),
    ) -> None:
        if max_concurrency is not None and max_concurrency < 1:
            raise ValueError("max_concurrency is at least 1 (or None for no limit)")
        self.max_concurrency = max_concurrency
        self._semaphore = asyncio.Semaphore(max_concurrency) if max_concurrency else None
        self._fatal = fatal
        self._pending: dict[str, deque[tuple[Job, Callable[[], None] | None]]] = {}
        self._workers: dict[str, asyncio.Task[None]] = {}
        self._closing = False
        self._progress = asyncio.Event()
        self.failed = asyncio.Event()
        self.error: BaseException | None = None

    @property
    def busy(self) -> int:
        """Jobs waiting or running."""
        return sum(len(queue) for queue in self._pending.values()) + len(self._workers)

    @property
    def closing(self) -> bool:
        return self._closing

    def submit(self, chat_key: str, run: Job, *, dropped: Callable[[], None] | None = None) -> bool:
        """Queues ``run`` behind the chat's earlier jobs; False (and ``dropped`` is called) when
        the dispatcher is closing."""
        if self._closing:
            if dropped is not None:
                dropped()
            return False
        self._pending.setdefault(chat_key, deque()).append((run, dropped))
        if chat_key not in self._workers:
            self._workers[chat_key] = asyncio.create_task(self._work(chat_key))
        return True

    async def wait_for_progress(self, timeout: float) -> None:
        """Returns when a job finishes, or after ``timeout`` seconds."""
        self._progress.clear()
        try:
            await asyncio.wait_for(self._progress.wait(), timeout)
        except TimeoutError:
            pass

    async def close(self, timeout: float) -> None:
        """Takes no more jobs, drops the ones that have not started, and waits up to ``timeout``
        seconds for the running ones; what is still running then is cancelled."""
        self._closing = True
        self._drop_pending()
        workers = list(self._workers.values())
        if workers:
            _done, still_running = await asyncio.wait(workers, timeout=max(timeout, 0.0))
            if still_running:
                log.warning(
                    "%d message(s) still being handled after %gs: stopped; the broker gives "
                    "them back at the next start",
                    len(still_running),
                    timeout,
                )
        await self.cancel()

    async def cancel(self) -> None:
        """Cancels every job at once; the ones not started are dropped."""
        self._closing = True
        self._drop_pending()
        workers = list(self._workers.values())
        for worker in workers:
            worker.cancel()
        if workers:
            await asyncio.gather(*workers, return_exceptions=True)

    def _drop_pending(self) -> None:
        for queue in self._pending.values():
            while queue:
                _run, dropped = queue.popleft()
                if dropped is not None:
                    try:
                        dropped()
                    except Exception:  # noqa: BLE001 — bookkeeping must not stop the close
                        log.exception("dropping a queued job failed")

    async def _work(self, chat_key: str) -> None:
        queue = self._pending[chat_key]
        try:
            while queue and not self._closing:
                run, dropped = queue.popleft()
                if self._semaphore is not None:
                    try:
                        await self._semaphore.acquire()
                    except asyncio.CancelledError:
                        if dropped is not None:
                            dropped()
                        raise
                try:
                    if self._closing:
                        if dropped is not None:
                            dropped()
                        break
                    await run()
                except asyncio.CancelledError:
                    raise
                except self._fatal as error:
                    if self.error is None:
                        self.error = error
                    self.failed.set()
                    return
                except Exception:  # noqa: BLE001 — one job must never stop its chat
                    log.exception("a job of chat %s failed", chat_key)
                finally:
                    if self._semaphore is not None:
                        self._semaphore.release()
                    self._progress.set()
        finally:
            if self._workers.get(chat_key) is asyncio.current_task():
                del self._workers[chat_key]
            if not queue and self._pending.get(chat_key) is queue:
                del self._pending[chat_key]
