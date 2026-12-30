from __future__ import annotations

import asyncio
import json
import unittest
import uuid

from tao_bot import Bot, Chat, SecretRequest, SecretResponse, StreamingReply
from tao_bot.app import (
    Attachment,
    BannerUpdate,
    RECONNECT_MAX_DELAY,
    DecodedPlaintext,
    TaoBotMessage,
    decode_plaintext,
    message_plaintext,
    message_plaintext_with_attachments,
    first_inline_image_url,
    inline_image_attachment,
    next_reconnect_delay,
    push_preview_from_plaintext,
    reaction_plaintext,
    secret_request_plaintext,
    secret_response_plaintext,
    text_without_inline_image_url,
)
from tao_bot.protocol import MessageEnvelope, json_bytes


class SimpleBotApiTests(unittest.TestCase):
    def test_reconnect_delay_backs_off_to_cap(self) -> None:
        delay = 1.0

        observed: list[float] = []
        for _ in range(8):
            observed.append(delay)
            delay = next_reconnect_delay(delay)

        self.assertEqual(observed[:4], [1.0, 2.0, 4.0, 8.0])
        self.assertEqual(observed[-1], RECONNECT_MAX_DELAY)
        self.assertEqual(next_reconnect_delay(RECONNECT_MAX_DELAY), RECONNECT_MAX_DELAY)

    def test_message_handler_can_reply(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def echo(chat: Chat) -> bytes:
                self.assertEqual(chat.account_id, "alice")
                self.assertEqual(chat.text, "hello")
                return chat.reply(f"echo: {chat.text}")

            reply = await bot._handle_message(message_with_text("hello"))

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["kind"], "tao-silence-message")
            self.assertEqual(payload["text"], "echo: hello")

        asyncio.run(run())

    def test_message_handler_can_return_plain_string(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def ping(chat: Chat) -> str:
                return "pong"

            reply = await bot._handle_message(message_with_text("ping"))

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "pong")

        asyncio.run(run())

    def test_async_message_handler_is_supported(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            async def upper(chat: Chat) -> str:
                await asyncio.sleep(0)
                return chat.text.upper()

            reply = await bot._handle_message(message_with_text("hello"))

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "HELLO")

        asyncio.run(run())

    def test_buttons_handler_receives_button_metadata(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def message(chat: Chat) -> str:
                return "message"

            @bot.buttons
            def buttons(chat: Chat) -> str:
                self.assertIsNotNone(chat.button)
                self.assertEqual(chat.button.title if chat.button else "", "⚂ 3")
                return f"button: {chat.text}"

            reply = await bot._handle_message(button_message("3"))

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "button: 3")

        asyncio.run(run())

    def test_raw_reply_preserves_original_plaintext(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def echo(chat: Chat) -> bytes:
                return chat.reply_raw()

            reply = await bot._handle_message(raw_message(b"raw hello"))

            self.assertEqual(reply, b"raw hello")

        asyncio.run(run())

    def test_message_handler_receives_attachment_descriptions(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def describe(chat: Chat) -> str:
                self.assertEqual(len(chat.attachments), 1)
                attachment = chat.attachments[0]
                self.assertEqual(attachment.kind, "audio")
                self.assertEqual(attachment.filename, "voice.m4a")
                self.assertEqual(attachment.mime_type, "audio/mp4")
                self.assertEqual(attachment.description, "hello from audio")
                return attachment.description or ""

            reply = await bot._handle_message(
                message_with_audio_description("hello from audio")
            )

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "hello from audio")

        asyncio.run(run())

    def test_message_handler_receives_attachment_document_type(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def describe(chat: Chat) -> str:
                self.assertEqual(len(chat.attachments), 1)
                attachment = chat.attachments[0]
                self.assertEqual(attachment.kind, "file")
                self.assertEqual(attachment.filename, "report.pdf")
                self.assertEqual(attachment.mime_type, "application/pdf")
                self.assertEqual(attachment.document_type, "com.adobe.pdf")
                return attachment.document_type or ""

            reply = await bot._handle_message(message_with_file_document_type())

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "com.adobe.pdf")

        asyncio.run(run())

    def test_attachment_payload_includes_document_type(self) -> None:
        plaintext = message_plaintext_with_attachments(
            "",
            (
                Attachment(
                    kind="file",
                    filename="report.pdf",
                    mime_type="application/pdf",
                    document_type="com.adobe.pdf",
                    data=b"pdf",
                ),
            ),
        )
        payload = json.loads(plaintext)

        self.assertEqual(payload["attachments"][0]["document_type"], "com.adobe.pdf")
        self.assertEqual(payload["attachments"][0]["data"], "cGRm")

    def test_chat_can_reply_with_audio_attachment(self) -> None:
        message = message_with_text("hello")
        chat = Chat(message, message_with_text_decoded("hello"))

        reply = chat.reply_audio("", b"mp3-bytes", description="spoken reply")
        payload = json.loads(reply)

        self.assertEqual(payload["kind"], "tao-silence-message")
        self.assertEqual(payload["text"], "")
        self.assertEqual(payload["attachments"][0]["kind"], "audio")
        self.assertEqual(payload["attachments"][0]["filename"], "reply.mp3")
        self.assertEqual(payload["attachments"][0]["mime_type"], "audio/mpeg")
        self.assertEqual(payload["attachments"][0]["description"], "spoken reply")
        self.assertEqual(payload["attachments"][0]["data"], "bXAzLWJ5dGVz")

    def test_markdown_image_url_can_be_moved_to_inline_attachment(self) -> None:
        plaintext = message_plaintext("Look\n\n![sunset](https://cdn.test/sunset.png)")

        self.assertEqual(first_inline_image_url(plaintext), "https://cdn.test/sunset.png")

        updated = inline_image_attachment(
            plaintext,
            "https://cdn.test/sunset.png",
            Attachment(
                kind="image",
                filename="sunset.png",
                mime_type="image/png",
                data=b"png-bytes",
            ),
        )
        payload = json.loads(updated)

        self.assertEqual(payload["text"], "Look\n\nsunset")
        self.assertEqual(payload["attachments"][0]["kind"], "image")
        self.assertEqual(payload["attachments"][0]["filename"], "sunset.png")
        self.assertEqual(payload["attachments"][0]["mime_type"], "image/png")
        self.assertEqual(payload["attachments"][0]["data"], "cG5nLWJ5dGVz")

    def test_every_image_of_a_reply_becomes_an_attachment(self) -> None:
        from unittest import mock

        from tao_bot import app as app_module

        plaintext = message_plaintext(
            "Two cards\n\n![Kui](https://cdn.test/kui.png)\n![Gui Mei](https://cdn.test/guimei.png)\n"
            "and a bare one https://cdn.test/third.webp, again ![Kui](https://cdn.test/kui.png)"
        )
        self.assertEqual(
            app_module.inline_image_urls(plaintext),
            ["https://cdn.test/kui.png", "https://cdn.test/guimei.png", "https://cdn.test/third.webp"],
        )

        async def fetch(url: str) -> Attachment:
            if "third" in url:
                raise OSError("gone")
            return Attachment(kind="image", filename=url.rsplit("/", 1)[1], mime_type="image/png", data=b"png")

        with mock.patch.object(app_module, "fetch_image_attachment", fetch):
            updated, first = asyncio.run(app_module.prepare_outgoing_plaintext(plaintext))
        payload = json.loads(updated)
        self.assertEqual(first, "https://cdn.test/kui.png")
        self.assertEqual([a["filename"] for a in payload["attachments"]], ["kui.png", "guimei.png"])
        self.assertNotIn("kui.png", payload["text"])
        self.assertIn("https://cdn.test/third.webp", payload["text"])  # could not be fetched: stays a link

    def test_bare_image_url_is_removed_when_inlined(self) -> None:
        text = "Generated image: https://cdn.test/generated.webp"

        self.assertEqual(
            text_without_inline_image_url(text, "https://cdn.test/generated.webp"),
            "Generated image:",
        )

    def test_replies_preserve_thread_root_id(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def echo(chat: Chat) -> str:
                self.assertEqual(chat.thread_root_id, "root-message-1")
                return f"echo: {chat.text}"

            reply = await bot._handle_message(
                message_with_text("hello", thread_root_id="root-message-1")
            )

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "echo: hello")
            self.assertEqual(payload["thread_root_id"], "root-message-1")

        asyncio.run(run())

    def test_chat_exposes_sender_display_name(self) -> None:
        # The sender's server-profile display name (fetched in process_envelope) reaches the handler.
        message = raw_message(message_plaintext("hi"), sender_display_name="Alice")
        chat = Chat(message, message_with_text_decoded("hi"))
        self.assertEqual(chat.sender_display_name, "Alice")
        # Default is empty when the sender has no display name.
        bare = Chat(message_with_text("hi"), message_with_text_decoded("hi"))
        self.assertEqual(bare.sender_display_name, "")

    def test_handler_can_return_banner_update(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def banner(chat: Chat) -> BannerUpdate:
                return chat.banner("Rates\n:::[USD|USD=>show usd]")

            result = await bot._handle_message(message_with_text("rates"))

            self.assertIsInstance(result, BannerUpdate)
            payload = json.loads(result.plaintext if isinstance(result, BannerUpdate) else b"{}")
            self.assertEqual(payload["text"], "Rates\n:::[USD|USD=>show usd]")

        asyncio.run(run())


class SecretPayloadTests(unittest.TestCase):
    def test_secret_request_plaintext_builds_spec_payload(self) -> None:
        plaintext = secret_request_plaintext(
            "Введите номер карты",
            placeholder="0000 0000 0000 0000",
            request_id="req-1",
            client_message_id="cm-1",
        )
        payload = json.loads(plaintext)

        self.assertEqual(payload["version"], "v1")
        self.assertEqual(payload["kind"], "tao-silence-secret-request")
        self.assertEqual(payload["request_id"], "req-1")
        self.assertEqual(payload["client_message_id"], "cm-1")
        self.assertEqual(payload["prompt"], "Введите номер карты")
        self.assertEqual(payload["placeholder"], "0000 0000 0000 0000")

    def test_secret_request_plaintext_generates_ids_and_omits_placeholder(self) -> None:
        payload = json.loads(secret_request_plaintext("PIN?"))

        uuid.UUID(payload["request_id"])
        uuid.UUID(payload["client_message_id"])
        self.assertNotIn("placeholder", payload)

    def test_secret_response_plaintext_builds_spec_payload(self) -> None:
        payload = json.loads(secret_response_plaintext("req-1", "4111 1111"))

        self.assertEqual(
            payload,
            {
                "version": "v1",
                "kind": "tao-silence-secret-response",
                "request_id": "req-1",
                "text": "4111 1111",
            },
        )

    def test_decode_admits_secret_request(self) -> None:
        decoded = decode_plaintext(
            secret_request_plaintext(
                "Card?",
                placeholder="hint",
                request_id="req-1",
                client_message_id="cm-1",
            )
        )

        if decoded is None or decoded.secret_request is None:
            raise AssertionError("expected a decoded secret request")
        self.assertEqual(decoded.text, "Card?")
        self.assertEqual(decoded.client_message_id, "cm-1")
        self.assertEqual(decoded.secret_request.request_id, "req-1")
        self.assertEqual(decoded.secret_request.prompt, "Card?")
        self.assertEqual(decoded.secret_request.placeholder, "hint")
        self.assertIsNone(decoded.secret_response)
        self.assertIsNone(decoded.button)

    def test_decode_admits_secret_response(self) -> None:
        decoded = decode_plaintext(secret_response_plaintext("req-1", "s3cret"))

        if decoded is None or decoded.secret_response is None:
            raise AssertionError("expected a decoded secret response")
        self.assertEqual(decoded.secret_response.request_id, "req-1")
        self.assertEqual(decoded.secret_response.text, "s3cret")
        # The secret stays out of the generic text field.
        self.assertEqual(decoded.text, "")
        self.assertIsNone(decoded.secret_request)

    def test_decode_rejects_malformed_and_unrelated_kinds(self) -> None:
        self.assertIsNone(
            decode_plaintext(
                json_bytes(
                    {
                        "version": "v1",
                        "kind": "tao-silence-secret-request",
                        "prompt": "x",
                    }
                )
            )
        )
        self.assertIsNone(
            decode_plaintext(
                json_bytes(
                    {
                        "version": "v1",
                        "kind": "tao-silence-secret-response",
                        "request_id": "req-1",
                    }
                )
            )
        )
        self.assertIsNone(decode_plaintext(reaction_plaintext("cm-1", "👍")))

    def test_secret_response_push_preview_is_neutral(self) -> None:
        preview = push_preview_from_plaintext(
            secret_response_plaintext("req-1", "4111 1111 1111 1111")
        )

        self.assertEqual(preview, "Секрет получен")
        self.assertNotIn("4111", preview or "")

    def test_secret_request_push_preview_is_the_prompt(self) -> None:
        preview = push_preview_from_plaintext(
            secret_request_plaintext("Введите номер карты")
        )

        self.assertEqual(preview, "Введите номер карты")

    def test_secret_handler_receives_chat_and_response(self) -> None:
        async def run() -> None:
            bot = Bot()
            seen: list[tuple[str, SecretResponse]] = []

            @bot.secret
            def secret(chat: Chat, response: SecretResponse) -> None:
                seen.append((chat.account_id, response))

            reply = await bot._handle_message(
                raw_message(secret_response_plaintext("req-1", "1234"))
            )

            self.assertIsNone(reply)
            self.assertEqual(len(seen), 1)
            account_id, response = seen[0]
            self.assertEqual(account_id, "alice")
            self.assertEqual(response.request_id, "req-1")
            self.assertEqual(response.text, "1234")

        asyncio.run(run())

    def test_secret_response_without_handler_is_ignored(self) -> None:
        async def run() -> None:
            silent = Bot()
            self.assertIsNone(
                await silent._handle_message(
                    raw_message(secret_response_plaintext("req-1", "1234"))
                )
            )

            # Even with @bot.message registered, the secret never reaches it.
            seen: list[str] = []
            bot = Bot()

            @bot.message
            def message(chat: Chat) -> None:
                seen.append(chat.text)

            reply = await bot._handle_message(
                raw_message(secret_response_plaintext("req-1", "1234"))
            )

            self.assertIsNone(reply)
            self.assertEqual(seen, [])

        asyncio.run(run())

    def test_secret_request_routes_to_secret_request_handler(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def message(chat: Chat) -> str:
                return "message handler should not run"

            @bot.secret_request
            def on_request(chat: Chat, request: SecretRequest) -> bytes:
                self.assertEqual(request.request_id, "req-9")
                self.assertEqual(request.prompt, "Card?")
                self.assertEqual(chat.secret_request, request)
                return chat.reply_secret(request.request_id, "4111 1111")

            reply = await bot._handle_message(
                raw_message(secret_request_plaintext("Card?", request_id="req-9"))
            )

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["kind"], "tao-silence-secret-response")
            self.assertEqual(payload["request_id"], "req-9")
            self.assertEqual(payload["text"], "4111 1111")

        asyncio.run(run())

    def test_secret_request_falls_back_to_message_handler_with_prompt(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def message(chat: Chat) -> str:
                self.assertEqual(chat.text, "Введите номер карты")
                if chat.secret_request is None:
                    raise AssertionError("expected chat.secret_request")
                self.assertEqual(chat.secret_request.request_id, "req-7")
                return "ok"

            reply = await bot._handle_message(
                raw_message(
                    secret_request_plaintext(
                        "Введите номер карты", request_id="req-7"
                    )
                )
            )

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "ok")

        asyncio.run(run())

    def test_async_secret_handler_is_supported(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.secret
            async def secret(chat: Chat, response: SecretResponse) -> str:
                await asyncio.sleep(0)
                return f"stored {response.request_id}"

            reply = await bot._handle_message(
                raw_message(secret_response_plaintext("req-3", "1234"))
            )

            payload = json.loads(reply_bytes(reply))
            self.assertEqual(payload["text"], "stored req-3")

        asyncio.run(run())

    def test_chat_request_secret_builds_request_payload(self) -> None:
        message = message_with_text("hi")
        chat = Chat(message, message_with_text_decoded("hi"))

        payload = json.loads(chat.request_secret("PIN?", placeholder="4 digits"))

        self.assertEqual(payload["kind"], "tao-silence-secret-request")
        self.assertEqual(payload["prompt"], "PIN?")
        self.assertEqual(payload["placeholder"], "4 digits")
        uuid.UUID(payload["request_id"])
        uuid.UUID(payload["client_message_id"])

    def test_chat_reply_secret_builds_response_payload(self) -> None:
        message = message_with_text("hi")
        chat = Chat(message, message_with_text_decoded("hi"))

        payload = json.loads(chat.reply_secret("req-1", "1234"))

        self.assertEqual(payload["kind"], "tao-silence-secret-response")
        self.assertEqual(payload["request_id"], "req-1")
        self.assertEqual(payload["text"], "1234")


def message_with_text(text: str, *, thread_root_id: str | None = None) -> TaoBotMessage:
    return raw_message(message_plaintext(text, thread_root_id=thread_root_id))


def reply_bytes(
    reply: bytes | StreamingReply | BannerUpdate | None,
) -> bytes:
    if isinstance(reply, bytes):
        return reply
    raise AssertionError(f"expected bytes reply, got {type(reply).__name__}")


def message_with_text_decoded(text: str) -> DecodedPlaintext:
    decoded = decode_plaintext(message_plaintext(text))
    if decoded is None:
        raise AssertionError("expected decoded plaintext")
    return decoded


def button_message(text: str) -> TaoBotMessage:
    return raw_message(
        json_bytes(
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "text": text,
                "attachments": [],
                "button": {
                    "title": "⚂ 3",
                    "chat_text": "⚂ 3",
                    "message_text": text,
                },
            }
        )
    )


def message_with_audio_description(description: str) -> TaoBotMessage:
    return raw_message(
        json_bytes(
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "text": "",
                "attachments": [
                    {
                        "kind": "audio",
                        "filename": "voice.m4a",
                        "mime_type": "audio/mp4",
                        "data": "dm9pY2U",
                        "description": description,
                    }
                ],
            }
        )
    )


def message_with_file_document_type() -> TaoBotMessage:
    return raw_message(
        json_bytes(
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "text": "",
                "attachments": [
                    {
                        "kind": "file",
                        "filename": "report.pdf",
                        "mime_type": "application/pdf",
                        "document_type": "com.adobe.pdf",
                        "data": "cGRm",
                    }
                ],
            }
        )
    )


def raw_message(plaintext: bytes, *, sender_display_name: str = "") -> TaoBotMessage:
    return TaoBotMessage(
        envelope=MessageEnvelope(
            message_id="message-1",
            sender_account_id="alice",
            sender_device_id="alice-device",
            recipient_account_id="bot",
            sent_at=1,
            nonce="nonce",
            ciphertext="ciphertext",
            envelope_signature="signature",
        ),
        plaintext=plaintext,
        sender_encryption_public_key="sender-key",
        sender_display_name=sender_display_name,
    )


if __name__ == "__main__":
    unittest.main()
