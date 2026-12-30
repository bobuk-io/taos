from __future__ import annotations

import asyncio
import json
import unittest

from tao_bot.app import (
    BannerUpdate,
    StreamingReply,
    TaoBotMessage,
    message_plaintext,
)
from tao_bot.protocol import MessageEnvelope
from tao_bot.riddle import (
    answer_map,
    bot,
    guess_prompt,
    pending_answers,
    parse_guess,
    reply_for_text,
    rng,
)


class RiddleBotTests(unittest.TestCase):
    def test_guess_prompt_contains_dice_buttons(self) -> None:
        prompt = guess_prompt()

        self.assertIn("Guess how many?", prompt)
        self.assertIn(":::", prompt)
        self.assertIn("[⚀ 1|⚀ 1=>1]", prompt)
        self.assertIn("[⚅ 6|⚅ 6=>6]", prompt)

    def test_parse_guess_accepts_digits_and_dice_button_chat_text(self) -> None:
        self.assertEqual(parse_guess("4"), 4)
        self.assertEqual(parse_guess("⚂ 3"), 3)
        self.assertIsNone(parse_guess("7"))
        self.assertIsNone(parse_guess("hello"))

    def test_answer_map_filters_invalid_values(self) -> None:
        self.assertEqual(answer_map({"alice": "2", "bob": 9, 1: 3}), {"alice": 2})

    def test_reply_for_text_starts_and_finishes_round(self) -> None:
        pending_answers: dict[str, int] = {}

        prompt = reply_for_text("alice", "hello", pending_answers, FixedRng(4))
        correct = reply_for_text("alice", "4", pending_answers, FixedRng(1))

        self.assertIn("Guess how many?", prompt)
        self.assertEqual(correct, "Correct: 4.")
        self.assertEqual(pending_answers, {})

    def test_registered_riddle_handler_mutates_pending_answers(self) -> None:
        async def run() -> None:
            old_rng = rng
            pending_answers.clear()
            try:
                import tao_bot.riddle as riddle_module

                riddle_module.rng = FixedRng(4)

                first_reply = await bot._handle_message(message_with_text("hello"))
                second_reply = await bot._handle_message(message_with_text("4"))
            finally:
                import tao_bot.riddle as riddle_module

                riddle_module.rng = old_rng
                pending_answers.clear()

            first_payload = json.loads(reply_bytes(first_reply))
            second_payload = json.loads(reply_bytes(second_reply))
            self.assertIn("Guess how many?", first_payload["text"])
            self.assertEqual(second_payload["text"], "Correct: 4.")
            self.assertEqual(pending_answers, {})

        asyncio.run(run())


class FixedRng:
    def __init__(self, value: int) -> None:
        self.value = value

    def randint(self, start: int, end: int) -> int:
        if start != 1 or end != 6:
            raise AssertionError((start, end))
        return self.value


def message_with_text(text: str) -> TaoBotMessage:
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


def reply_bytes(
    reply: bytes | StreamingReply | BannerUpdate | None,
) -> bytes:
    if isinstance(reply, bytes):
        return reply
    raise AssertionError(f"expected bytes reply, got {type(reply).__name__}")


if __name__ == "__main__":
    unittest.main()
