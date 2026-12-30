"""Kept-alive HTTP connections for urllib, so a bot's requests to its broker share connections
instead of opening one each.

urllib closes the connection after every request. These handlers replace its two transport
handlers and nothing else — redirects, proxies and errors stay urllib's — and keep a connection
whose answer was read to the end for the next request to the same server.

A kept connection may have been closed by the other side in the meantime. One that shows it is
dropped before anything is sent on it. When it only shows after sending, the request is sent again,
on a new connection and at most once, only if that cannot do anything twice:

- the request never left whole: the broker cannot have acted on a part of one; or
- it is a ``GET`` or ``HEAD``. A signed one carries a nonce the broker takes once, so it is not
  repeated here: it fails with :class:`StaleConnectionError` and its caller signs it afresh.

Any other request that may have reached the broker fails as it would on a new connection. A
timeout is never retried."""

from __future__ import annotations

import http.client
import os
import selectors
import socket
import ssl
import threading
import time
import urllib.error
import urllib.request
from typing import Any

# The broker closes a connection idle for 30 seconds (TAO_HEADER_TIMEOUT_SECONDS); proxies in
# front of it usually wait longer. Well below that, so a kept connection is rarely found closed.
MAX_IDLE_SECONDS = 15.0
# Idle connections kept for one server; more requests at once than that open connections of their own.
MAX_IDLE_PER_HOST = 8

SAFE_METHODS = frozenset({"GET", "HEAD"})
NONCE_HEADER = "x-tao-nonce"

_Key = tuple[str, str]


class StaleConnectionError(ConnectionError):
    """A kept-alive connection turned out to be closed after a signed ``GET`` was sent on it. The
    request changes nothing, so it may be repeated, signed again."""


class _Response(http.client.HTTPResponse):
    """An answer that hands its connection back to the pool when it is closed after being read to
    the end, and closes the connection when it is closed earlier."""

    _give_back: tuple[ConnectionPool, _Key, http.client.HTTPConnection] | None = None

    def close(self) -> None:
        given, self._give_back = self._give_back, None
        # ``length`` counts down to 0; it is None for a chunked answer. More than 0: cut short.
        finished = self.isclosed() and not self.length
        super().close()
        if given is None:
            return
        pool, key, connection = given
        if finished:
            pool.put(key, connection)
        else:
            connection.close()


class ConnectionPool:
    """The idle connections, by scheme and ``host:port``; safe to use from any thread."""

    def __init__(self, max_idle_seconds: float = MAX_IDLE_SECONDS, max_idle_per_host: int = MAX_IDLE_PER_HOST) -> None:
        self.max_idle_seconds = max_idle_seconds
        self.max_idle_per_host = max_idle_per_host
        self._lock = threading.Lock()
        self._idle: dict[_Key, list[tuple[http.client.HTTPConnection, float]]] = {}
        self._pid = os.getpid()

    def take(self, key: _Key) -> http.client.HTTPConnection | None:
        """The connection to ``key`` used last that still looks open, or None."""
        while True:
            with self._lock:
                closing = self._drop_expired()
                idle = self._idle.get(key)
                connection = idle.pop()[0] if idle else None
                if idle is not None and not idle:
                    del self._idle[key]
            _close(closing)
            if connection is None:
                return None
            if _looks_open(connection):
                return connection
            connection.close()

    def put(self, key: _Key, connection: http.client.HTTPConnection) -> None:
        """Keeps ``connection`` for the next request, unless its server closed it or asked to."""
        if connection.sock is None:
            return
        with self._lock:
            closing = self._drop_expired()
            idle = self._idle.setdefault(key, [])
            idle.append((connection, time.monotonic()))
            if len(idle) > self.max_idle_per_host:
                closing.append(idle.pop(0)[0])
        _close(closing)

    def close(self) -> None:
        """Closes the idle connections; the pool stays usable."""
        with self._lock:
            closing = [connection for idle in self._idle.values() for connection, _ in idle]
            self._idle.clear()
        _close(closing)

    def _drop_expired(self) -> list[http.client.HTTPConnection]:
        if self._pid != os.getpid():
            # Forked: the connections are the parent's. Closing our copies does not end them, as
            # nothing is sent (a plain close of the descriptor).
            self._pid = os.getpid()
            inherited = [connection for idle in self._idle.values() for connection, _ in idle]
            self._idle.clear()
            return inherited
        oldest = time.monotonic() - self.max_idle_seconds
        expired: list[http.client.HTTPConnection] = []
        for key, idle in list(self._idle.items()):
            expired += [connection for connection, since in idle if since < oldest]
            kept = [entry for entry in idle if entry[1] >= oldest]
            if kept:
                self._idle[key] = kept
            else:
                del self._idle[key]
        return expired


def _close(connections: list[http.client.HTTPConnection]) -> None:
    for connection in connections:
        connection.close()


def _looks_open(connection: http.client.HTTPConnection) -> bool:
    """Whether nothing waits to be read on an idle connection: what does is its end, or bytes no
    request asked for, and either way it is of no more use."""
    if connection.sock is None:
        return False
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(connection.sock, selectors.EVENT_READ)
            return not selector.select(0)
    except (OSError, ValueError):
        return False


class _KeepAlive:
    """``http_open``/``https_open`` over a :class:`ConnectionPool`."""

    pool: ConnectionPool

    def _open_kept(
        self, scheme: str, http_class: type[http.client.HTTPConnection], request: Any, **connection_args: Any
    ) -> http.client.HTTPResponse:
        host = request.host
        if not host:
            raise urllib.error.URLError("no host given")
        headers = {**request.unredirected_hdrs, **request.headers}
        headers = {name.title(): value for name, value in headers.items()}
        method = request.get_method()
        safe = method in SAFE_METHODS
        signed = any(name.lower() == NONCE_HEADER for name in headers)
        key = (scheme, host)

        connection = self.pool.take(key)
        if connection is not None:
            connection.timeout = request.timeout
            connection.sock.settimeout(_socket_timeout(request.timeout))
            try:
                return self._exchange(key, connection, request, method, headers)
            except _NotSent as error:
                if not isinstance(error.reason, ConnectionError):
                    raise urllib.error.URLError(error.reason) from error.reason
                # Not all of it was sent, so whatever it is, the broker has not acted on it.
            except ConnectionError as error:
                if not safe:
                    raise
                if signed:
                    raise StaleConnectionError("the kept-alive connection was closed") from error

        connection = http_class(host, timeout=request.timeout, **connection_args)
        connection.response_class = _Response
        try:
            return self._exchange(key, connection, request, method, headers)
        except _NotSent as error:
            raise urllib.error.URLError(error.reason) from error.reason

    def _exchange(
        self, key: _Key, connection: http.client.HTTPConnection, request: Any, method: str, headers: dict[str, str]
    ) -> http.client.HTTPResponse:
        try:
            try:
                connection.request(
                    method,
                    request.selector,
                    request.data,
                    headers,
                    encode_chunked=request.has_header("Transfer-encoding"),
                )
            except OSError as error:
                raise _NotSent(error) from error
            response = connection.getresponse()
        except BaseException:
            connection.close()
            raise
        assert isinstance(response, _Response)
        response._give_back = (self.pool, key, connection)
        response.url = request.get_full_url()
        # As urllib's own handler does: its callers read the reason from ``msg``.
        response.msg = response.reason
        return response


class _NotSent(Exception):
    """The request could not be sent whole, for ``reason``."""

    def __init__(self, reason: OSError) -> None:
        super().__init__(str(reason))
        self.reason = reason


def _socket_timeout(timeout: Any) -> float | None:
    return socket.getdefaulttimeout() if timeout is socket._GLOBAL_DEFAULT_TIMEOUT else timeout  # type: ignore[attr-defined]


class KeepAliveHTTPHandler(_KeepAlive, urllib.request.HTTPHandler):
    def __init__(self, pool: ConnectionPool) -> None:
        super().__init__()
        self.pool = pool

    def http_open(self, req: urllib.request.Request) -> Any:
        return self._open_kept("http", http.client.HTTPConnection, req)


class KeepAliveHTTPSHandler(_KeepAlive, urllib.request.HTTPSHandler):
    def __init__(self, pool: ConnectionPool) -> None:
        # One context for all connections: making it reads and parses the whole CA bundle.
        context = ssl._create_default_https_context()
        super().__init__(context=context)
        self._tls_context = context
        self.pool = pool

    def https_open(self, req: urllib.request.Request) -> Any:
        if getattr(req, "_tunnel_host", None):
            # Through an https proxy: urllib's own one connection per request.
            return super().https_open(req)
        return self._open_kept("https", http.client.HTTPSConnection, req, context=self._tls_context)


_pool = ConnectionPool()


def keep_alive_handlers() -> tuple[urllib.request.BaseHandler, ...]:
    """The handlers for ``urllib.request.build_opener``, over the library's one pool."""
    return KeepAliveHTTPHandler(_pool), KeepAliveHTTPSHandler(_pool)


def close_idle_connections() -> None:
    """Closes the connections kept for the next request; later requests open new ones."""
    _pool.close()
