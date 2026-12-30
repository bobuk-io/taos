"""docs/protocol.md "Account transfer v2 (schema 46)" on the shared vectors
(``tests/transfer_v2_vectors.json``, written by ``make_transfer_v2_vectors.py``; also checked by
tao-core and the Apple clients): the link, the join proof, the fetch token's hash, the six-digit code
and the sealed payload, and everything a reader refuses."""

from __future__ import annotations

import json
import unittest
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric import x25519

from tao_bot import transfer_v2
from tao_bot.crypto import AccountKeys, read_transfer_payload
from tao_bot.protocol import b64decode, b64encode

HERE = Path(__file__).resolve().parent
VECTORS = json.loads((HERE / "transfer_v2_vectors.json").read_text(encoding="utf-8"))


def private(value: str) -> x25519.X25519PrivateKey:
    return x25519.X25519PrivateKey.from_private_bytes(b64decode(value))


class LinkTests(unittest.TestCase):
    def test_valid_links_read_the_same(self) -> None:
        for case in VECTORS["links"]["valid"]:
            with self.subTest(case["why"]):
                link = transfer_v2.parse_transfer_link(case["link"])
                self.assertEqual(link.server, VECTORS["server"])
                self.assertEqual(link.transfer_id, VECTORS["transfer_id"])
                self.assertEqual(b64encode(link.secret), VECTORS["secret"])
                self.assertEqual(b64encode(link.offer_public_key), VECTORS["offer_public_key"])

    def test_the_link_is_written_as_the_vector(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        self.assertEqual(link.as_link(), VECTORS["link"])

    def test_invalid_links_are_refused(self) -> None:
        for case in VECTORS["links"]["invalid"]:
            with self.subTest(case["why"]):
                with self.assertRaises(ValueError) as caught:
                    transfer_v2.parse_transfer_link(case["link"])
                self.assertEqual(str(caught.exception), transfer_v2.NOT_A_TRANSFER_CODE)

    def test_whitespace_around_a_pasted_link_is_dropped(self) -> None:
        self.assertEqual(
            transfer_v2.parse_transfer_link(f"  {VECTORS['link']}\n").transfer_id, VECTORS["transfer_id"]
        )

    def test_is_transfer_link(self) -> None:
        self.assertTrue(transfer_v2.is_transfer_link(VECTORS["link"]))
        self.assertFalse(transfer_v2.is_transfer_link("taos://transfer-account?payload=x"))


class JoinTests(unittest.TestCase):
    def test_the_join_canon_proof_and_token_hash(self) -> None:
        self.assertEqual(
            transfer_v2.join_canon(VECTORS["transfer_id"], VECTORS["join_public_key"], VECTORS["label"]),
            VECTORS["join_canon"],
        )
        secret = b64decode(VECTORS["secret"])
        self.assertEqual(
            transfer_v2.join_proof(secret, VECTORS["transfer_id"], VECTORS["join_public_key"], VECTORS["label"]),
            VECTORS["proof"],
        )
        self.assertEqual(transfer_v2.fetch_token_hash(VECTORS["fetch_token"]), VECTORS["fetch_token_hash"])
        self.assertTrue(
            transfer_v2.proof_verifies(
                secret, VECTORS["transfer_id"], VECTORS["join_public_key"], VECTORS["label"], VECTORS["proof"]
            )
        )

    def test_make_join_from_fixed_material(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        join = transfer_v2.make_join(
            link,
            label=VECTORS["label"],
            private_key=private(VECTORS["join_private_key"]),
            fetch_token=VECTORS["fetch_token"],
        )
        self.assertEqual(
            join.body(),
            {
                "public_key": VECTORS["join_public_key"],
                "label": VECTORS["label"],
                "fetch_token_hash": VECTORS["fetch_token_hash"],
                "proof": VECTORS["proof"],
            },
        )
        self.assertEqual(join.code(), VECTORS["code"])

    def test_a_fresh_join_has_its_own_keys_and_token(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        first = transfer_v2.make_join(link, label="Bot")
        second = transfer_v2.make_join(link, label="Bot")
        self.assertNotEqual(first.public_key, second.public_key)
        self.assertNotEqual(first.fetch_token, second.fetch_token)
        self.assertEqual(len(b64decode(first.fetch_token)), 32)

    def test_labels_outside_the_rule_are_refused(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        for label in ["", "x" * 65, "two\nlines", "tab\there"]:
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    transfer_v2.make_join(link, label=label)
        transfer_v2.make_join(link, label="я" * 64)

    def test_bad_proofs_do_not_verify(self) -> None:
        secret = b64decode(VECTORS["secret"])
        for case in VECTORS["bad_proofs"]:
            with self.subTest(case["why"]):
                self.assertFalse(
                    transfer_v2.proof_verifies(
                        secret, VECTORS["transfer_id"], case["public_key"], case["label"], case["proof"]
                    )
                )

    def test_a_malformed_proof_does_not_verify(self) -> None:
        secret = b64decode(VECTORS["secret"])
        for proof in ["", "not base64!", VECTORS["proof"][:-2]]:
            self.assertFalse(
                transfer_v2.proof_verifies(secret, VECTORS["transfer_id"], VECTORS["join_public_key"], VECTORS["label"], proof)
            )


class CodeAndSealTests(unittest.TestCase):
    def setUp(self) -> None:
        self.secret = b64decode(VECTORS["secret"])
        self.offer_public = b64decode(VECTORS["offer_public_key"])
        self.join_public = b64decode(VECTORS["join_public_key"])

    def test_both_sides_reach_the_same_shared_secret_code_and_key(self) -> None:
        from_offer = transfer_v2.shared_secret(private(VECTORS["offer_private_key"]), self.join_public)
        from_join = transfer_v2.shared_secret(private(VECTORS["join_private_key"]), self.offer_public)
        self.assertEqual(from_offer, from_join)
        self.assertEqual(b64encode(from_offer), VECTORS["shared_secret"])
        self.assertEqual(
            transfer_v2.transfer_code(from_offer, self.secret, self.offer_public, self.join_public), VECTORS["code"]
        )
        self.assertEqual(VECTORS["code"], "090718")
        self.assertEqual(transfer_v2.format_code(VECTORS["code"]), "090 718")
        self.assertEqual(
            b64encode(transfer_v2.payload_key(from_offer, self.secret, self.offer_public, self.join_public)),
            VECTORS["payload_key"],
        )

    def test_an_all_zero_shared_secret_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            transfer_v2.shared_secret(private(VECTORS["join_private_key"]), bytes(32))

    def test_sealing_with_the_vector_nonce_reproduces_sealed(self) -> None:
        key = b64decode(VECTORS["payload_key"])
        self.assertEqual(transfer_v2.transfer_aad(VECTORS["transfer_id"]), VECTORS["aad"].encode())
        sealed = transfer_v2.seal_payload(
            key, VECTORS["transfer_id"], b64decode(VECTORS["plaintext"]), nonce=b64decode(VECTORS["nonce"])
        )
        self.assertEqual(sealed, VECTORS["sealed"])

    def test_the_join_opens_sealed_and_the_payload_reads_at_check_at(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        join = transfer_v2.make_join(
            link, label=VECTORS["label"], private_key=private(VECTORS["join_private_key"]), fetch_token=VECTORS["fetch_token"]
        )
        plaintext = join.open(VECTORS["sealed"])
        self.assertEqual(b64encode(plaintext), VECTORS["plaintext"])
        payload = join.read_payload(VECTORS["sealed"], now=VECTORS["check_at"])
        self.assertEqual(payload.server_url, VECTORS["server"])
        self.assertEqual(payload.account_id, read_transfer_payload(VECTORS["plaintext"], now=VECTORS["check_at"]).account_id)

    def test_bad_sealed_payloads_never_open(self) -> None:
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        join = transfer_v2.make_join(
            link, label=VECTORS["label"], private_key=private(VECTORS["join_private_key"]), fetch_token=VECTORS["fetch_token"]
        )
        key = b64decode(VECTORS["payload_key"])
        for case in VECTORS["bad_sealed"]:
            with self.subTest(case["why"]):
                with self.assertRaises(ValueError) as caught:
                    transfer_v2.open_payload(key, case["transfer_id"], case["sealed"])
                self.assertEqual(str(caught.exception), transfer_v2.DID_NOT_COME_THROUGH)
                if case["transfer_id"] == VECTORS["transfer_id"]:
                    with self.assertRaises(ValueError):
                        join.open(case["sealed"])

    def test_a_payload_for_another_server_is_refused(self) -> None:
        # The same keys and secret, but a link that names another server than the payload's.
        link = transfer_v2.parse_transfer_link(VECTORS["link"])
        other = transfer_v2.TransferLink(
            server="https://other.example.org",
            transfer_id=link.transfer_id,
            secret=link.secret,
            offer_public_key=link.offer_public_key,
        )
        join = transfer_v2.make_join(
            other, label=VECTORS["label"], private_key=private(VECTORS["join_private_key"]), fetch_token=VECTORS["fetch_token"]
        )
        with self.assertRaises(ValueError):
            join.read_payload(VECTORS["sealed"], now=VECTORS["check_at"])

    def test_the_offer_seals_what_the_join_opens(self) -> None:
        keys = AccountKeys.generate()
        offer = transfer_v2.OfferSecrets.make()
        link = offer.link("https://chat.example.org", "abc_DEF-123")
        parsed = transfer_v2.parse_transfer_link(link)
        join = transfer_v2.make_join(parsed, label="New phone")
        body = join.body()
        self.assertTrue(offer.proof_verifies("abc_DEF-123", body["public_key"], body["label"], body["proof"]))
        self.assertEqual(offer.code(body["public_key"]), join.code())
        plaintext = transfer_v2.transfer_payload_bytes(keys, device_id="old", label="Old", server_url="https://chat.example.org")
        sealed = offer.seal("abc_DEF-123", body["public_key"], plaintext)
        self.assertEqual(join.read_payload(sealed).account_id, keys.account_id)


if __name__ == "__main__":
    unittest.main()
