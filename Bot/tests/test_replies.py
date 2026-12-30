"""Quote replies (docs/protocol.md "Replies")."""

from __future__ import annotations

import json
import unittest

from tao_bot import ReplyTo
from tao_bot.app import decode_plaintext, message_plaintext


class ReplyTests(unittest.TestCase):
    def test_a_reply_round_trips(self) -> None:
        quoted = ReplyTo("m-1", "alice", "  see   you\nat 7  " + "x" * 300, "image")
        payload = json.loads(message_plaintext("ok", reply_to=quoted))
        self.assertEqual(payload["reply_to"]["message_id"], "m-1")
        self.assertEqual(payload["reply_to"]["author_account_id"], "alice")
        self.assertEqual(len(payload["reply_to"]["text"]), 200)
        self.assertTrue(payload["reply_to"]["text"].startswith("see you at 7 x"))
        self.assertTrue(payload["reply_to"]["text"].endswith("..."))
        self.assertEqual(payload["reply_to"]["media"], "image")
        decoded = decode_plaintext(json.dumps(payload).encode())
        assert decoded is not None and decoded.reply_to is not None
        self.assertEqual(decoded.reply_to.message_id, "m-1")
        self.assertEqual(decoded.reply_to.media, "image")

    def test_only_the_required_fields_are_required(self) -> None:
        payload = json.loads(message_plaintext("ok", reply_to=ReplyTo("m-2", "bob")))
        self.assertEqual(payload["reply_to"], {"message_id": "m-2", "author_account_id": "bob"})
        self.assertNotIn("reply_to", json.loads(message_plaintext("plain")))

    def test_a_broken_reply_to_reads_as_a_plain_message(self) -> None:
        for broken in ({"message_id": "m"}, {"author_account_id": "a"}, "m-1", {"message_id": "", "author_account_id": "a"}):
            plaintext = json.dumps({"version": "v1", "kind": "tao-silence-message", "text": "hi", "reply_to": broken})
            decoded = decode_plaintext(plaintext.encode())
            assert decoded is not None
            self.assertIsNone(decoded.reply_to)
            self.assertEqual(decoded.text, "hi")
        odd = json.dumps({"version": "v1", "kind": "tao-silence-message", "text": "hi",
                          "reply_to": {"message_id": "m", "author_account_id": "a", "media": "hologram"}})
        decoded = decode_plaintext(odd.encode())
        assert decoded is not None and decoded.reply_to is not None
        self.assertIsNone(decoded.reply_to.media)


if __name__ == "__main__":
    unittest.main()
