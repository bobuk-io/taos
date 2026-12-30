"""Kept-alive connections (tao_bot/transport.py) against a scripted server on a real socket: they
are reused, a dropped one is replaced, and nothing the broker may have acted on is sent twice."""

from __future__ import annotations

import asyncio
import socket
import threading
import time
import urllib.request
from collections.abc import Callable, Iterator
from typing import Any

import pytest

from tao_bot import transport
from tao_bot.client import TaoBotClient, TaoBotRequestError, _blocking_request_bytes
from tao_bot.crypto import AccountKeys
from tao_bot.token_client import TaoBotTokenClient

BEARER = {"authorization": "Bearer token"}


class Request:
    def __init__(self, connection: int, head: bytes, body: bytes) -> None:
        self.connection = connection
        self.method, self.path = head.split(b" ")[0].decode(), head.split(b" ")[1].decode()
        self.headers = {
            name.strip().lower().decode(): value.strip().decode()
            for name, value in (line.split(b":", 1) for line in head.split(b"\r\n")[1:] if line)
        }
        self.body = body


def answer(body: bytes = b"{}", status: str = "200 OK", extra: str = "") -> bytes:
    return f"HTTP/1.1 {status}\r\ncontent-length: {len(body)}\r\n{extra}\r\n".encode() + body


class Server:
    """Answers each request with what ``script`` returns for it: the bytes to send, or None to
    close the connection without an answer. Every whole request received is in ``requests``."""

    def __init__(self, script: Callable[[Request], bytes | None]) -> None:
        self.script = script
        self.requests: list[Request] = []
        self.connections: list[socket.socket] = []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.url = f"http://127.0.0.1:{self.listener.getsockname()[1]}"
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self) -> None:
        while True:
            try:
                connection, _ = self.listener.accept()
            except OSError:
                return
            self.connections.append(connection)
            threading.Thread(
                target=self._serve, args=(connection, len(self.connections)), daemon=True
            ).start()

    def _serve(self, connection: socket.socket, number: int) -> None:
        try:
            with connection, connection.makefile("rb") as stream:
                while True:
                    head = b""
                    while not head.endswith(b"\r\n\r\n"):
                        line = stream.readline()
                        if not line:
                            return
                        head += line
                    request = Request(number, head[:-4], b"")
                    request.body = stream.read(int(request.headers.get("content-length", "0")))
                    self.requests.append(request)
                    reply = self.script(request)
                    if reply is None:
                        return
                    connection.sendall(reply)
        except OSError:
            return

    def drop(self) -> None:
        """Closes every connection from the server's side, as a restarted broker does."""
        for connection in self.connections:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        time.sleep(0.05)

    def seen(self) -> list[tuple[int, str]]:
        return [(request.connection, request.method) for request in self.requests]


@pytest.fixture
def serve(monkeypatch: pytest.MonkeyPatch) -> Iterator[Callable[..., Server]]:
    monkeypatch.setenv("no_proxy", "*")
    servers: list[Server] = []

    def start(script: Callable[[Request], bytes | None] = lambda request: answer()) -> Server:
        servers.append(Server(script))
        return servers[-1]

    yield start
    transport.close_idle_connections()
    for server in servers:
        server.listener.close()
        server.drop()


def fetch(server: Server, method: str = "GET", body: bytes = b"", **options: Any) -> bytes:
    return _blocking_request_bytes(f"{server.url}/v1/x", method, body, BEARER, **options)


def unnoticed(monkeypatch: pytest.MonkeyPatch) -> None:
    """The server closes a kept connection just after the look at it, before the request."""
    monkeypatch.setattr(transport, "_looks_open", lambda connection: True)


def test_requests_share_one_connection(serve: Callable[..., Server]) -> None:
    server = serve()
    for _ in range(3):
        assert fetch(server) == b"{}"
        assert fetch(server, "POST", b"abc") == b"{}"
    assert {request.connection for request in server.requests} == {1}
    assert [request.body for request in server.requests[:2]] == [b"", b"abc"]
    assert "close" not in server.requests[0].headers.get("connection", "")


def test_a_signed_and_a_token_client_keep_their_connections(serve: Callable[..., Server]) -> None:
    server = serve()
    signed = TaoBotClient(server.url, AccountKeys.generate(), "device")
    token = TaoBotTokenClient(server.url, "secret")

    async def exercise() -> None:
        await signed.request_subscription("peer")
        await signed.request_subscription("peer")
        await token.mini_app_state("one")

    asyncio.run(exercise())
    assert [request.connection for request in server.requests] == [1, 1, 1]
    # A connection carries no identity: each request brings its own credentials.
    assert "authorization" not in server.requests[1].headers
    assert server.requests[2].headers["authorization"] == "Bearer secret"
    assert "x-tao-signature" not in server.requests[2].headers


def test_an_error_answer_keeps_the_connection(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: answer(b'{"error":"no"}', "404 Not Found"))
    for _ in range(2):
        with pytest.raises(TaoBotRequestError):
            fetch(server)
    assert server.seen() == [(1, "GET"), (1, "GET")]


def test_chunked_and_empty_answers_keep_the_connection(serve: Callable[..., Server]) -> None:
    replies = iter([
        b"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        b"HTTP/1.1 204 No Content\r\n\r\n",
        answer(b"last"),
    ])
    server = serve(lambda request: next(replies))
    assert [fetch(server) for _ in range(3)] == [b"abc", b"", b"last"]
    assert {request.connection for request in server.requests} == {1}


def test_an_answer_not_read_to_its_end_closes_the_connection(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: answer(b"x" * 1000))
    assert fetch(server, max_bytes=10) == b"x" * 10
    assert fetch(server, max_bytes=2000) == b"x" * 1000
    assert fetch(server, max_bytes=1000) == b"x" * 1000
    assert [request.connection for request in server.requests] == [1, 2, 2]


def test_a_server_that_asks_to_close_gets_a_new_connection(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: answer(extra="connection: close\r\n"))
    fetch(server)
    fetch(server)
    assert [request.connection for request in server.requests] == [1, 2]


@pytest.mark.parametrize("method", ["GET", "POST"])
def test_a_dropped_connection_is_replaced_before_anything_is_sent(
    serve: Callable[..., Server], method: str
) -> None:
    server = serve()
    fetch(server)
    server.drop()
    assert fetch(server, method, b"" if method == "GET" else b"abc") == b"{}"
    assert server.seen() == [(1, "GET"), (2, method)]


def test_a_get_the_drop_swallowed_is_sent_once_more(serve: Callable[..., Server]) -> None:
    # The second request on the first connection gets no answer, only its end.
    server = serve(lambda request: None if len(server.requests) == 2 else answer())
    fetch(server)
    assert fetch(server) == b"{}"
    assert server.seen() == [(1, "GET"), (1, "GET"), (2, "GET")]


def test_a_get_is_not_sent_a_third_time(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: answer() if len(server.requests) == 1 else None)
    fetch(server)
    with pytest.raises(ConnectionError):
        fetch(server)
    assert server.seen() == [(1, "GET"), (1, "GET"), (2, "GET")]


@pytest.mark.parametrize("method", ["POST", "PUT", "PATCH", "DELETE"])
def test_a_request_the_broker_may_have_acted_on_is_not_repeated(
    serve: Callable[..., Server], method: str
) -> None:
    server = serve(lambda request: None if request.method == method else answer())
    fetch(server)
    with pytest.raises(ConnectionError):
        fetch(server, method, b"abc")
    time.sleep(0.05)
    assert server.seen() == [(1, "GET"), (1, method)]
    # The next one gets a connection of its own.
    fetch(server)
    assert server.seen()[-1] == (2, "GET")


def test_a_post_that_did_not_leave_whole_is_sent_on_a_new_connection(
    serve: Callable[..., Server], monkeypatch: pytest.MonkeyPatch
) -> None:
    server = serve()
    fetch(server)
    unnoticed(monkeypatch)
    # Far more than the socket's buffers hold, so the server's reset breaks the sending itself.
    body = b"b" * (32 * 1024 * 1024)
    server.drop()
    assert fetch(server, "POST", body) == b"{}"
    assert server.seen() == [(1, "GET"), (2, "POST")]
    assert server.requests[1].body == body


def test_a_signed_get_is_repeated_with_a_nonce_of_its_own(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: None if len(server.requests) == 2 else answer())
    client = TaoBotClient(server.url, AccountKeys.generate(), "device")

    async def exercise() -> None:
        for _ in range(2):
            await client._request(method="GET", path="/v1/x", body=b"", signed=True)

    asyncio.run(exercise())
    assert server.seen() == [(1, "GET"), (1, "GET"), (2, "GET")]
    nonces = [request.headers["x-tao-nonce"] for request in server.requests]
    assert len(set(nonces)) == 3


def test_a_signed_post_is_not_repeated(serve: Callable[..., Server]) -> None:
    server = serve(lambda request: None if len(server.requests) == 2 else answer())
    client = TaoBotClient(server.url, AccountKeys.generate(), "device")

    async def exercise() -> None:
        await client.request_subscription("peer")
        with pytest.raises(ConnectionError):
            await client.request_subscription("peer")

    asyncio.run(exercise())
    assert server.seen() == [(1, "POST"), (1, "POST")]


def test_a_timeout_is_not_retried(serve: Callable[..., Server]) -> None:
    def slow(request: Request) -> bytes:
        if len(server.requests) > 1:
            time.sleep(0.5)
        return answer()

    server = serve(slow)
    fetch(server)
    with pytest.raises(TimeoutError):
        fetch(server, timeout=0.1)
    time.sleep(0.6)
    assert server.seen() == [(1, "GET"), (1, "GET")]
    # The late answer went with its connection: it is not read as the next one's.
    fetch(server)
    assert server.seen()[-1] == (2, "GET")


def test_requests_at_once_do_not_share_a_connection(serve: Callable[..., Server]) -> None:
    gate = threading.Barrier(4, timeout=5)

    def together(request: Request) -> bytes:
        gate.wait()
        return answer(request.body)

    server = serve(together)
    results: dict[int, bytes] = {}

    def post(number: int) -> None:
        results[number] = fetch(server, "POST", str(number).encode())

    for _ in range(2):
        threads = [threading.Thread(target=post, args=(number,)) for number in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(10)
        assert results == {number: str(number).encode() for number in range(4)}
        results.clear()
    assert len(server.connections) == 4


def test_the_pool_drops_old_connections_and_those_over_its_limit(serve: Callable[..., Server]) -> None:
    server = serve()
    pool = transport.ConnectionPool(max_idle_seconds=0.1, max_idle_per_host=2)
    opener = urllib.request.build_opener(transport.KeepAliveHTTPHandler(pool))
    responses = [opener.open(server.url, timeout=5) for _ in range(3)]
    for response in responses:
        with response:
            response.read()
    assert sum(len(idle) for idle in pool._idle.values()) == 2
    time.sleep(0.15)
    with opener.open(server.url, timeout=5) as response:
        response.read()
    assert server.requests[-1].connection == 4
    pool.close()
    assert not pool._idle


def test_idle_connections_end_before_the_broker_ends_them() -> None:
    # Server/src/serve.rs DEFAULT_HEADER_TIMEOUT.
    assert transport.MAX_IDLE_SECONDS <= 30 / 2
