from __future__ import annotations

import asyncio
import os
import unittest
from collections.abc import AsyncIterator, Iterator
from typing import Literal
from unittest.mock import patch

import tao_bot.llm as llm_module
from tao_bot import StreamingReply
from tao_bot.app import Attachment, TaoBotMessage, message_plaintext
from tao_bot.llm import (
    MAX_HISTORY_MESSAGES,
    _stream_delta_content,
    blocking_stream_chat,
    build_messages,
    chat_history_key,
    chat_user_content,
    history_map,
    parse_env_line,
    record_history,
    resolve_model,
    should_reply_with_audio,
    venice_tts_speed,
)
from tao_bot.protocol import MessageEnvelope


class LlmBotTests(unittest.TestCase):
    def test_history_map_keeps_user_and_assistant_messages(self) -> None:
        mapped = history_map(
            {
                "alice": [
                    {"role": "system", "content": "skip"},
                    {"role": "user", "content": "hello"},
                    {"role": "assistant", "content": "hi"},
                    {"role": "assistant", "content": 1},
                ],
                1: [{"role": "user", "content": "skip"}],
            }
        )

        self.assertEqual(
            mapped,
            {
                "alice": [
                    {"role": "user", "content": "hello"},
                    {"role": "assistant", "content": "hi"},
                ]
            },
        )

    def test_history_map_bounds_history(self) -> None:
        messages = [{"role": "user", "content": str(index)} for index in range(100)]

        mapped = history_map({"alice": messages})

        self.assertEqual(len(mapped["alice"]), MAX_HISTORY_MESSAGES)
        self.assertEqual(mapped["alice"][0]["content"], str(100 - MAX_HISTORY_MESSAGES))

    def test_parse_env_line_unquotes_values(self) -> None:
        self.assertEqual(
            parse_env_line("OPENROUTER_API_KEY='secret'"),
            ("OPENROUTER_API_KEY", "secret"),
        )
        self.assertEqual(parse_env_line("# comment"), (None, ""))

    def test_resolve_model_maps_project_alias_to_openrouter_id(self) -> None:
        self.assertEqual(resolve_model("qwen-3.7plus"), "qwen/qwen3.7-plus")

    def test_chat_user_content_sends_only_audio_description_for_audio(self) -> None:
        chat = FakeChat(
            text="",
            attachments=(
                Attachment(
                    kind="audio",
                    filename="voice.m4a",
                    mime_type="audio/mp4",
                    data=b"raw audio bytes",
                    description="hello from audio",
                ),
            ),
        )
        content = chat_user_content(chat)

        self.assertEqual(content, "hello from audio")
        self.assertNotIn("voice.m4a", content)
        self.assertNotIn("audio/mp4", content)
        self.assertNotIn("raw audio bytes", content)

    def test_chat_user_content_keeps_non_audio_attachment_metadata(self) -> None:
        chat = FakeChat(
            text="",
            attachments=(
                Attachment(
                    kind="image",
                    filename="photo.png",
                    mime_type="image/png",
                    description="a small photo",
                ),
            ),
        )

        self.assertIn("Attachment 1: photo.png", chat_user_content(chat))
        self.assertIn("Description: a small photo", chat_user_content(chat))

    def test_audio_text_message_requests_audio_reply(self) -> None:
        chat = FakeChat(
            text="",
            attachments=(
                Attachment(
                    kind="audio",
                    filename="voice.m4a",
                    mime_type="audio/mp4",
                    description="hello from audio",
                ),
            ),
        )

        self.assertTrue(should_reply_with_audio(chat))

    def test_plain_text_message_does_not_request_audio_reply(self) -> None:
        chat = FakeChat(text="hello", attachments=())

        self.assertFalse(should_reply_with_audio(chat))

    def test_venice_tts_speed_is_bounded(self) -> None:
        old_value = os.environ.get("VENICE_TTS_SPEED")
        try:
            os.environ["VENICE_TTS_SPEED"] = "10"
            self.assertEqual(venice_tts_speed(), 4.0)
            os.environ["VENICE_TTS_SPEED"] = "bad"
            self.assertEqual(venice_tts_speed(), 1.0)
        finally:
            if old_value is None:
                os.environ.pop("VENICE_TTS_SPEED", None)
            else:
                os.environ["VENICE_TTS_SPEED"] = old_value

    def test_thread_history_key_is_thread_scoped(self) -> None:
        self.assertEqual(
            chat_history_key(
                FakeChat(text="hello", attachments=(), thread_root_id="root-1")
            ),
            "alice:thread:root-1",
        )
        self.assertEqual(
            chat_history_key(FakeChat(text="hello", attachments=())), "alice"
        )

    def test_stream_delta_content_extracts_openrouter_chunks(self) -> None:
        self.assertEqual(
            _stream_delta_content({"choices": [{"delta": {"content": "Hi"}}]}),
            "Hi",
        )
        self.assertIsNone(_stream_delta_content({"choices": [{"delta": {}}]}))
        self.assertIsNone(_stream_delta_content({"choices": []}))
        self.assertIsNone(_stream_delta_content("not-a-dict"))

    def test_blocking_stream_chat_parses_sse_lines(self) -> None:
        lines = [
            b": openrouter keepalive\n",
            b'data: {"choices":[{"delta":{"content":"Hello"}}]}\n',
            b"\n",
            b'data: {"choices":[{"delta":{"content":" world"}}]}\n',
            b"data: [DONE]\n",
            b'data: {"choices":[{"delta":{"content":"ignored after done"}}]}\n',
        ]
        def fake_urlopen(*_args: object, **_kwargs: object) -> _FakeResponse:
            return _FakeResponse(lines)

        with patch.object(llm_module.urllib.request, "urlopen", new=fake_urlopen):
            deltas = list(blocking_stream_chat("key", "model", []))
        self.assertEqual(deltas, ["Hello", " world"])

    def test_record_history_appends_and_bounds(self) -> None:
        history: list[dict[str, str]] = []
        record_history(history, "hi", "hello")
        self.assertEqual(
            history,
            [
                {"role": "user", "content": "hi"},
                {"role": "assistant", "content": "hello"},
            ],
        )
        record_history(history, "ignored", "")  # empty assistant reply is not recorded
        self.assertEqual(len(history), 2)

    def test_build_messages_prepends_system_and_appends_user(self) -> None:
        messages = build_messages([{"role": "user", "content": "earlier"}], "now")
        self.assertEqual(messages[0]["role"], "system")
        self.assertEqual(messages[-1], {"role": "user", "content": "now"})

    def test_text_message_streams_a_reply(self) -> None:
        async def fake_stream(
            *, api_key: str, model: str, messages: list
        ) -> AsyncIterator[str]:
            for piece in ["Hel", "lo"]:
                yield piece

        async def run() -> None:
            old_key = os.environ.get("OPENROUTER_API_KEY")
            os.environ["OPENROUTER_API_KEY"] = "test-key"
            original_stream = llm_module.stream_completion
            llm_module.stream_completion = fake_stream
            llm_module.histories.clear()
            try:
                reply = await llm_module.bot._handle_message(_text_message("hello"))
                self.assertIsInstance(reply, StreamingReply)
                if not isinstance(reply, StreamingReply):
                    raise AssertionError(f"expected streaming reply, got {type(reply).__name__}")
                chunks = [chunk async for chunk in reply.chunks]
                self.assertEqual("".join(chunks), "Hello")
            finally:
                llm_module.stream_completion = original_stream
                llm_module.histories.clear()
                if old_key is None:
                    os.environ.pop("OPENROUTER_API_KEY", None)
                else:
                    os.environ["OPENROUTER_API_KEY"] = old_key

        asyncio.run(run())


class _FakeResponse:
    def __init__(self, lines: list[bytes]) -> None:
        self._lines = lines

    def __enter__(self) -> "_FakeResponse":
        return self

    def __exit__(self, *_args: object) -> Literal[False]:
        return False

    def __iter__(self) -> Iterator[bytes]:
        return iter(self._lines)


def _text_message(text: str) -> TaoBotMessage:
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
        plaintext=message_plaintext(text),
        sender_encryption_public_key="sender-key",
    )


class FakeChat:
    def __init__(
        self,
        text: str,
        attachments: tuple[Attachment, ...],
        thread_root_id: str | None = None,
    ) -> None:
        self.account_id = "alice"
        self.text = text
        self.attachments = attachments
        self.thread_root_id = thread_root_id


if __name__ == "__main__":
    unittest.main()
