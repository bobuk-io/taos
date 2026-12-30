from __future__ import annotations

import asyncio
import json
import unittest
from collections.abc import AsyncIterator
from typing import Any
from unittest.mock import AsyncMock, patch

from tao_bot import Bot, Chat, SecretResponse, StreamingReply
from tao_bot.app import TaoBotTokenApp
from tao_bot.client import TaoBotRequestError
from tao_bot.protocol import b64encode
from tao_bot.token_client import TaoBotTokenClient


class FakeTokenClient(TaoBotTokenClient):
    def __init__(self) -> None:
        super().__init__("http://127.0.0.1:1033", "test-token", device_id="server")
        self.sent: list[dict[str, Any]] = []
        self.acked: list[list[str]] = []

    async def send(
        self,
        recipient_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
    ) -> dict[str, Any]:
        self.sent.append(
            {
                "recipient": recipient_account_id,
                "payload": json.loads(plaintext),
                "push_behavior": push_behavior,
                "push_preview": push_preview,
                "push_image_url": push_image_url,
            }
        )
        return {"message_id": "reply", "delivered_device_ids": []}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {"acked_message_ids": list(message_ids)}


def update(text: str, *, message_id: str = "m-1", sender: str = "alice") -> dict[str, Any]:
    payload = {"version": "v1", "kind": "tao-silence-message", "text": text}
    return payload_update(payload, message_id=message_id, sender=sender)


def payload_update(
    payload: dict[str, Any], *, message_id: str = "m-1", sender: str = "alice"
) -> dict[str, Any]:
    return {
        "message_id": message_id,
        "sender_account_id": sender,
        "sender_device_id": "mac",
        "sender_display_name": "Alice",
        "sent_at": 1_700_000_000_000,
        "plaintext_b64": b64encode(json.dumps(payload).encode()),
    }


def build_app(bot: Bot, client: FakeTokenClient) -> TaoBotTokenApp:
    return TaoBotTokenApp(
        client=client, account_id="bot-account", write_cursor=lambda _cursor: None
    )


class TokenAppTests(unittest.TestCase):
    def test_mini_app_html_update_wire_shape(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            client._request = AsyncMock(return_value={})
            html = "<!doctype html><html><body>New board</body></html>"
            await client.update_mini_app("id/one", html=html)
            self.assertEqual(client._request.await_args.args,
                             ("PATCH", "/v1/bot-api/mini-apps/id%2Fone"))
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {"html": html})
            await client.update_mini_app("id", title="New", html=html, icon=None)
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]),
                             {"title": "New", "html": html, "icon": None})
            await client.update_mini_app("id", html=None)
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {})
            await client.update_mini_app("id", html="")
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {"html": ""})
        asyncio.run(exercise())

    def test_mini_app_icon_wire_shape(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            client._request = AsyncMock(return_value={})
            await client.publish_mini_app("alice", "Pi", "<html></html>", icon=b"icon")
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"])["icon"],
                             {"mime_type": "image/png", "data_b64": b64encode(b"icon")})
            await client.update_mini_app("id/one", title="New")
            self.assertEqual(client._request.await_args.args, ("PATCH", "/v1/bot-api/mini-apps/id%2Fone"))
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {"title": "New"})
            await client.update_mini_app("id", icon=None)
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {"icon": None})
            await client.update_mini_app("id", icon=b"image", icon_mime_type="image/webp")
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]),
                             {"icon": {"mime_type": "image/webp", "data_b64": b64encode(b"image")}})
        asyncio.run(exercise())

    def test_mini_app_pin_on_publish_and_delete(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            client._request = AsyncMock(return_value={})
            await client.publish_mini_app("alice", "Pi", "<html></html>")
            self.assertIs(json.loads(client._request.await_args.kwargs["body"])["pinned"], False)
            await client.publish_mini_app("alice", "Pi", "<html></html>", pinned=True)
            self.assertIs(json.loads(client._request.await_args.kwargs["body"])["pinned"], True)
            await client.delete_mini_app("instance/with slash")
            client._request.assert_awaited_with("DELETE", "/v1/bot-api/mini-apps/instance%2Fwith%20slash")
        asyncio.run(exercise())

    def test_token_client_exposes_mini_app_publish_and_versioned_state_api(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            client._request = AsyncMock(
                side_effect=[
                    {"instance_id": "instance", "url": "/mini-apps/instance"},
                    {"events": [{"event_id": "e1", "event": {"kind": "toggle"}}]},
                    {"acked_event_ids": ["e1"]},
                    {"instance_id": "instance", "state": {}, "version": 0},
                    {"instance_id": "instance", "state": {"done": True}, "version": 1},
                ]
            )  # type: ignore[method-assign]
            await client.publish_mini_app(
                "recipient", "Todo", "<!doctype html><html></html>"
            )
            await client.mini_app_events("instance")
            await client.ack_mini_app_events("instance", ["e1"])
            await client.mini_app_state("instance")
            await client.set_mini_app_state(
                "instance", {"done": True}, expected_version=0
            )
            self.assertEqual(
                [call.args[:2] for call in client._request.await_args_list],
                [
                    ("POST", "/v1/bot-api/mini-apps"),
                    ("GET", "/v1/bot-api/mini-apps/instance/events"),
                    ("POST", "/v1/bot-api/mini-apps/instance/events/ack"),
                    ("GET", "/v1/bot-api/mini-apps/instance/state"),
                    ("PUT", "/v1/bot-api/mini-apps/instance/state"),
                ],
            )
            body = client._request.await_args_list[4].kwargs["body"]
            self.assertEqual(
                json.loads(body), {"state": {"done": True}, "expected_version": 0}
            )

        asyncio.run(exercise())

    def test_mini_app_event_stream_wire_shape(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            client._request = AsyncMock(return_value={"events": []})  # type: ignore[method-assign]
            await client.mini_app_event_stream()
            self.assertEqual(client._request.await_args.args,
                             ("GET", "/v1/bot-api/mini-apps/events"))
            self.assertEqual(client._request.await_args.kwargs["query"], "?wait=0.000&limit=100")
            await client.mini_app_event_stream(wait=25, limit=10)
            kwargs = client._request.await_args.kwargs
            self.assertEqual(kwargs["query"], "?wait=25.000&limit=10")
            # The socket outlasts the broker's wait.
            self.assertGreater(kwargs["timeout"], 25)
            await client.mini_app_event_stream(wait=0.00001)
            self.assertEqual(client._request.await_args.kwargs["query"], "?wait=0.000&limit=100")

            acks = [{"instance_id": "one", "event_id": "e1"}, {"instance_id": "two", "event_id": "e1"}]
            await client.ack_mini_app_event_stream(acks)
            self.assertEqual(client._request.await_args.args,
                             ("POST", "/v1/bot-api/mini-apps/events/ack"))
            self.assertEqual(json.loads(client._request.await_args.kwargs["body"]), {"acks": acks})
        asyncio.run(exercise())

    def test_mini_app_event_stream_errors_carry_the_http_status(self) -> None:
        async def exercise() -> None:
            client = TaoBotTokenClient("https://tao.example", "bot-token")
            with patch(
                "tao_bot.token_client._blocking_request_bytes",
                side_effect=TaoBotRequestError(
                    400, {"error": "wait must be a number of seconds from 0 to 30"}
                ),
            ) as request:
                with self.assertRaisesRegex(RuntimeError, "HTTP 400"):
                    await client.mini_app_event_stream(wait=31)
            url, method = request.call_args.args[:2]
            self.assertEqual(
                (url, method),
                ("https://tao.example/v1/bot-api/mini-apps/events?wait=31.000&limit=100", "GET"),
            )
            self.assertEqual(request.call_args.args[5], 41.0)
        asyncio.run(exercise())

    def test_text_reply_and_ack(self) -> None:
        bot = Bot(label="Echo")

        @bot.message
        def handle(chat: Chat) -> str:
            return f"echo: {chat.text} from {chat.sender_display_name}"

        client = FakeTokenClient()
        app = build_app(bot, client)
        asyncio.run(app.process_update(update("hello"), bot._handle_message))

        self.assertEqual(len(client.sent), 1)
        sent = client.sent[0]
        self.assertEqual(sent["recipient"], "alice")
        self.assertEqual(sent["payload"]["text"], "echo: hello from Alice")
        self.assertEqual(sent["push_preview"], "echo: hello from Alice")
        self.assertEqual(client.acked, [["m-1"]])

    def test_none_reply_still_acks_and_sends_nothing(self) -> None:
        bot = Bot(label="Silent")

        @bot.message
        def handle(chat: Chat) -> None:
            return None

        client = FakeTokenClient()
        app = build_app(bot, client)
        asyncio.run(app.process_update(update("ignored"), bot._handle_message))

        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [["m-1"]])

    def test_streaming_reply_emits_anchor_deltas_and_done(self) -> None:
        bot = Bot(label="Streamer")

        @bot.message
        async def handle(chat: Chat) -> StreamingReply:
            async def chunks() -> AsyncIterator[str]:
                for piece in ["Hel", "lo ", "world"]:
                    yield piece

            return chat.stream(chunks())

        client = FakeTokenClient()
        app = build_app(bot, client)
        asyncio.run(app.process_update(update("go"), bot._handle_message))

        kinds = [s["payload"]["kind"] for s in client.sent]
        # anchor (streaming message) + at least one delta + a done frame
        self.assertEqual(kinds[0], "tao-silence-message")
        self.assertTrue(client.sent[0]["payload"].get("streaming"))
        self.assertEqual(client.sent[0]["push_behavior"], "suppress")
        self.assertEqual(kinds[-1], "tao-silence-stream")
        self.assertEqual(client.sent[-1]["payload"]["state"], "done")
        self.assertEqual(client.sent[-1]["payload"]["text"], "Hello world")
        self.assertEqual(client.sent[-1]["push_behavior"], "notify")
        # deltas in between are suppressed appends
        for middle in client.sent[1:-1]:
            self.assertEqual(middle["payload"]["kind"], "tao-silence-stream")
            self.assertEqual(middle["payload"]["state"], "append")
            self.assertEqual(middle["push_behavior"], "suppress")
        self.assertEqual(client.acked, [["m-1"]])

    def test_message_from_update_builds_chat_without_crypto(self) -> None:
        client = FakeTokenClient()
        app = build_app(Bot(label="X"), client)
        message = app._message_from_update(update("hi", message_id="mid"))
        assert message is not None
        self.assertEqual(message.plaintext and json.loads(message.plaintext)["text"], "hi")
        self.assertEqual(message.envelope.message_id, "mid")
        self.assertEqual(message.sender_account_id, "alice")
        self.assertEqual(message.envelope.recipient_account_id, "bot-account")
        # crypto fields are empty — the server already decrypted
        self.assertEqual(message.envelope.nonce, "")
        self.assertEqual(message.envelope.ciphertext, "")

    def test_secret_response_routes_to_secret_handler(self) -> None:
        bot = Bot(label="Vault")
        seen: list[tuple[str, SecretResponse]] = []

        @bot.secret
        def handle(chat: Chat, response: SecretResponse) -> None:
            seen.append((chat.sender_display_name, response))

        client = FakeTokenClient()
        app = build_app(bot, client)
        payload = {
            "version": "v1",
            "kind": "tao-silence-secret-response",
            "request_id": "req-1",
            "text": "1234",
        }
        asyncio.run(
            app.process_update(
                payload_update(payload, message_id="m-9"), bot._handle_message
            )
        )

        self.assertEqual(len(seen), 1)
        display_name, response = seen[0]
        self.assertEqual(display_name, "Alice")
        self.assertEqual(response.text, "1234")
        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [["m-9"]])

    def test_secret_response_without_handler_is_dropped_but_acked(self) -> None:
        bot = Bot(label="Vault")

        @bot.message
        def handle(chat: Chat) -> str:
            return "should not run"

        client = FakeTokenClient()
        app = build_app(bot, client)
        payload = {
            "version": "v1",
            "kind": "tao-silence-secret-response",
            "request_id": "req-1",
            "text": "1234",
        }
        asyncio.run(
            app.process_update(
                payload_update(payload, message_id="m-10"), bot._handle_message
            )
        )

        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [["m-10"]])

    def test_secret_request_falls_back_to_message_handler(self) -> None:
        bot = Bot(label="Vault")

        @bot.message
        def handle(chat: Chat) -> bytes:
            self.assertEqual(chat.text, "Введите номер карты")
            return chat.reply_secret(
                chat.secret_request.request_id if chat.secret_request else "", "4111"
            )

        client = FakeTokenClient()
        app = build_app(bot, client)
        payload = {
            "version": "v1",
            "kind": "tao-silence-secret-request",
            "request_id": "req-5",
            "client_message_id": "cm-5",
            "prompt": "Введите номер карты",
        }
        asyncio.run(
            app.process_update(
                payload_update(payload, message_id="m-11"), bot._handle_message
            )
        )

        self.assertEqual(len(client.sent), 1)
        sent = client.sent[0]
        self.assertEqual(sent["payload"]["kind"], "tao-silence-secret-response")
        self.assertEqual(sent["payload"]["request_id"], "req-5")
        self.assertEqual(sent["payload"]["text"], "4111")
        self.assertEqual(sent["push_preview"], "Секрет получен")
        self.assertNotIn("4111", sent["push_preview"])
        self.assertEqual(client.acked, [["m-11"]])

    def test_request_secret_reply_previews_the_prompt(self) -> None:
        bot = Bot(label="Vault")

        @bot.message
        def handle(chat: Chat) -> bytes:
            return chat.request_secret(
                "Введите номер карты", placeholder="0000 0000 0000 0000"
            )

        client = FakeTokenClient()
        app = build_app(bot, client)
        asyncio.run(app.process_update(update("card"), bot._handle_message))

        self.assertEqual(len(client.sent), 1)
        sent = client.sent[0]
        self.assertEqual(sent["payload"]["kind"], "tao-silence-secret-request")
        self.assertEqual(sent["payload"]["prompt"], "Введите номер карты")
        self.assertEqual(sent["payload"]["placeholder"], "0000 0000 0000 0000")
        self.assertEqual(sent["push_preview"], "Введите номер карты")
        self.assertEqual(client.acked, [["m-1"]])


if __name__ == "__main__":
    unittest.main()
