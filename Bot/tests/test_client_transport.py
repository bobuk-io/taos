from __future__ import annotations

import asyncio
import hashlib
import io
import unittest
import urllib.request
import urllib.response
from contextlib import contextmanager
from email.message import Message
from unittest.mock import patch

from tao_bot.client import (
    MAX_ERROR_BODY_BYTES,
    TaoBotClient,
    TaoBotRequestError,
    _blocking_request_bytes,
)
from tao_bot.crypto import AccountKeys
from tao_bot.files import FileBlob, encrypt_file

SIGNED_HEADERS = {
    "x-tao-account-id",
    "x-tao-device-id",
    "x-tao-timestamp",
    "x-tao-nonce",
    "x-tao-signature",
}


class TrackingBody(io.BytesIO):
    def __init__(self, content: bytes) -> None:
        super().__init__(content)
        self.read_sizes: list[int] = []

    def read(self, size: int = -1) -> bytes:
        self.read_sizes.append(size)
        return super().read(size)


class OfflineHTTPHandler(urllib.request.HTTPHandler):
    """Keep real urllib redirect/error processing, replacing only socket transport."""

    handler_order = 100

    def __init__(self, status: int, target: str | None, body: bytes) -> None:
        super().__init__()
        self.status = status
        self.target = target
        self.body = TrackingBody(body)
        self.requests: list[urllib.request.Request] = []

    def http_open(self, request: urllib.request.Request):
        self.requests.append(request)
        headers = Message()
        if len(self.requests) == 1:
            status = self.status
            body = self.body
            if self.target is not None:
                headers["Location"] = self.target
        else:
            status = 200
            body = io.BytesIO(b"redirect followed")
        response = urllib.response.addinfourl(body, headers, request.full_url, status)
        response.msg = "test response"
        return response

    https_open = http_open


@contextmanager
def offline_transport(handler: OfflineHTTPHandler):
    # The SDK still creates and uses a real OpenerDirector and its default processors.
    build_opener = urllib.request.build_opener

    def with_offline_transport(*handlers):
        return build_opener(urllib.request.ProxyHandler({}), handler, *handlers)

    with (
        patch(
            "tao_bot.client.urllib.request.build_opener",
            side_effect=with_offline_transport,
        ),
        patch(
            "socket.create_connection", side_effect=AssertionError("network forbidden")
        ),
        patch("socket.getaddrinfo", side_effect=AssertionError("DNS forbidden")),
    ):
        yield


class ClientTransportTests(unittest.TestCase):
    def test_signed_file_upload_receipt_is_bounded_before_json_decode(self):
        client = TaoBotClient("https://broker.invalid", AccountKeys.generate(), "device")
        handler = OfflineHTTPHandler(200, None, b" " * (256 * 1024))
        with offline_transport(handler), self.assertRaisesRegex(ValueError, "response body too large"):
            asyncio.run(client.upload_encrypted_file(client.keys.account_id, b"file"))
        self.assertEqual(len(handler.requests), 1)
        self.assertEqual(handler.body.read_sizes, [4097])
        self.assertTrue(handler.body.closed)

    def test_signed_operations_reject_all_redirects_before_any_second_request(self):
        client = TaoBotClient(
            "https://broker.invalid", AccountKeys.generate(), "device"
        )
        ciphertext, key = encrypt_file(b"private content")
        blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 15)
        operations = {
            "file GET": lambda: client.download_encrypted_file(blob),
            "file POST": lambda: client.upload_encrypted_file(
                client.keys.account_id, b"upload"
            ),
            "other signed POST": lambda: client.request_subscription("peer"),
        }
        for status in (301, 302, 303, 307, 308):
            for target in (
                "https://third-party.invalid/redirected",
                "http://third-party.invalid/redirected",
                "http://broker.invalid/redirected",
                "https://broker.invalid/redirected",
                "/relative-redirect",
            ):
                for name, operation in operations.items():
                    with self.subTest(status=status, target=target, operation=name):
                        handler = OfflineHTTPHandler(status, target, b"redirect denied")
                        with (
                            offline_transport(handler),
                            self.assertRaises(TaoBotRequestError) as raised,
                        ):
                            asyncio.run(operation())
                        self.assertEqual(raised.exception.status, status)
                        self.assertEqual(len(handler.requests), 1)
                        request = handler.requests[0]
                        headers = {name.lower() for name, _ in request.header_items()}
                        self.assertTrue(SIGNED_HEADERS <= headers)
                        self.assertTrue(
                            request.full_url.startswith("https://broker.invalid/v1/")
                        )
                        self.assertTrue(handler.body.closed)
                        self.assertEqual(
                            handler.body.read_sizes, [MAX_ERROR_BODY_BYTES + 1]
                        )

    def test_signed_success_preserves_binary_limit_and_json_transport(self):
        client = TaoBotClient(
            "https://broker.invalid", AccountKeys.generate(), "device"
        )
        ciphertext, key = encrypt_file(b"private content")
        blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 15)
        binary = OfflineHTTPHandler(200, None, ciphertext)
        with offline_transport(binary):
            self.assertEqual(
                asyncio.run(client.download_encrypted_file(blob)), b"private content"
            )
        self.assertEqual(binary.body.read_sizes, [len(ciphertext) + 1])
        self.assertTrue(binary.body.closed)
        self.assertEqual(len(binary.requests), 1)
        json_response = OfflineHTTPHandler(200, None, b'{"state":"requested"}')
        with offline_transport(json_response):
            result = asyncio.run(client.request_subscription("peer"))
        self.assertEqual(result, {"state": "requested"})
        self.assertEqual(json_response.requests[0].get_method(), "POST")
        self.assertEqual(
            json_response.requests[0].data, b'{"target_account_id":"peer"}'
        )
        self.assertTrue(json_response.body.closed)

    def test_unsigned_requests_keep_existing_redirect_behavior(self):
        handler = OfflineHTTPHandler(
            302, "http://third-party.invalid/public", b"redirect"
        )
        with offline_transport(handler):
            # Install only the in-memory transport; urlopen still uses normal redirect handling.
            opener = urllib.request.build_opener()
            with patch("urllib.request._opener", opener):
                result = _blocking_request_bytes(
                    "https://broker.invalid/public", "GET", b"", {}
                )
        self.assertEqual(result, b"redirect followed")
        self.assertEqual(len(handler.requests), 2)
        self.assertFalse(
            any(
                name.lower() in SIGNED_HEADERS
                for name, _ in handler.requests[1].header_items()
            )
        )

    def test_error_bodies_are_bounded_and_closed_for_binary_and_json_operations(self):
        client = TaoBotClient(
            "https://broker.invalid", AccountKeys.generate(), "device"
        )
        for signed in (False, True):
            for binary in (False, True):
                with self.subTest(signed=signed, binary=binary):
                    handler = OfflineHTTPHandler(
                        500, None, b"x" * (MAX_ERROR_BODY_BYTES + 100)
                    )
                    with offline_transport(handler):
                        opener = urllib.request.build_opener()
                        with (
                            patch("urllib.request._opener", opener),
                            self.assertRaises(TaoBotRequestError) as raised,
                        ):
                            if binary:
                                headers = (
                                    client.keys.sign_request(
                                        method="GET",
                                        path="/v1/files/" + "a" * 32,
                                        body=b"",
                                        device_id=client.device_id,
                                    ).headers()
                                    if signed
                                    else {}
                                )
                                _blocking_request_bytes(
                                    "https://broker.invalid/v1/files/" + "a" * 32,
                                    "GET",
                                    b"",
                                    headers,
                                    29,
                                )
                            else:
                                asyncio.run(
                                    client._request(
                                        method="GET",
                                        path="/v1/server-info",
                                        body=b"",
                                        signed=signed,
                                    )
                                )
                    self.assertEqual(raised.exception.status, 500)
                    self.assertEqual(
                        raised.exception.payload,
                        {"error": "HTTP error response body too large"},
                    )
                    self.assertEqual(
                        handler.body.read_sizes, [MAX_ERROR_BODY_BYTES + 1]
                    )
                    self.assertTrue(handler.body.closed)
                    self.assertEqual(len(handler.requests), 1)

    def test_small_error_json_plaintext_and_invalid_utf8_remain_bounded(self):
        for body, expected in (
            (b'{"error":"file not found"}', {"error": "file not found"}),
            (b"plain failure", {"error": "plain failure"}),
            (b"\xff", {"error": "\ufffd"}),
        ):
            with self.subTest(body=body):
                handler = OfflineHTTPHandler(404, None, body)
                with (
                    offline_transport(handler),
                    self.assertRaises(TaoBotRequestError) as raised,
                ):
                    _blocking_request_bytes(
                        "https://broker.invalid/v1/files/" + "a" * 32,
                        "GET",
                        b"",
                        {"x-tao-signature": "signature"},
                        29,
                    )
                self.assertEqual(raised.exception.status, 404)
                self.assertEqual(raised.exception.payload, expected)
                self.assertEqual(handler.body.read_sizes, [MAX_ERROR_BODY_BYTES + 1])
                self.assertTrue(handler.body.closed)


if __name__ == "__main__":
    unittest.main()
