"""docs/protocol.md "Account transfer v2 (schema 46)" against a build of the real broker beside this
library (``cd ../Server && cargo build --release``); skipped without one. The library is both
devices: A offers, N joins, both reach the same code, A seals, N fetches once and joins the account
under its own device id and request key."""

from __future__ import annotations

import asyncio
import os
import subprocess
import tempfile
import unittest
import urllib.parse
from pathlib import Path
from typing import Any

from test_calls_e2e import BROKER_MISSING, broker_command, free_ports, wait_for_port

from tao_bot import TaoBotClient, TaoBotRequestError
from tao_bot import transfer_v2
from tao_bot.app import register_with_reconnect
from tao_bot.crypto import AccountKeys

ADMIN_TOKEN = "transfer-v2-e2e-admin-token-0123456789abcdef"


@unittest.skipIf(broker_command() is None, BROKER_MISSING)
class TransferV2Tests(unittest.TestCase):
    process: subprocess.Popen[bytes]
    base_url: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.workdir = tempfile.TemporaryDirectory(prefix="tao-transfer-v2-e2e-")
        workdir = Path(cls.workdir.name)
        (port,) = free_ports(1)
        environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
        environment.update(
            TAO_BIND=f"127.0.0.1:{port}",
            TAO_DB=str(workdir / "broker.sqlite3"),
            TAO_FILE_DIRECTORY=str(workdir / "files"),
            TAO_ADMIN_TOKEN=ADMIN_TOKEN,
        )
        cls.log = (workdir / "broker.log").open("wb")
        command = broker_command()
        assert command is not None
        cls.process = subprocess.Popen(command, env=environment, cwd=workdir, stdout=cls.log, stderr=subprocess.STDOUT)
        cls.base_url = f"http://127.0.0.1:{port}"
        try:
            wait_for_port(port, cls.process, seconds=60)
        except Exception:
            cls.tearDownClass()
            raise

    @classmethod
    def tearDownClass(cls) -> None:
        cls.process.terminate()
        try:
            cls.process.wait(10)
        except subprocess.TimeoutExpired:
            cls.process.kill()
            cls.process.wait(5)
        cls.log.close()
        cls.workdir.cleanup()

    def started(self, keys: AccountKeys, device_id: str) -> TaoBotClient:
        """A bot's start: server-info, its device keys, registration (its own request key bound)."""
        client = TaoBotClient(self.base_url, keys, device_id, admin_token=ADMIN_TOKEN)

        async def start() -> None:
            await client.server_info()
            if client.device_keys_v2:
                keys.ensure_device_keys()
            await register_with_reconnect(client, "Transfer Bot", None)

        asyncio.run(start())
        return client

    def offer(self) -> transfer_v2.TransferOffer:
        client = self.started(AccountKeys.generate(), "a-device")
        return asyncio.run(transfer_v2.offer_transfer(client))

    def join(self, offer: transfer_v2.TransferOffer, label: str = "New Bot") -> transfer_v2.TransferJoin:
        join = transfer_v2.make_join(transfer_v2.parse_transfer_link(offer.link), label=label)
        self.post_join(offer, join.body())
        return join

    def post_join(self, offer: transfer_v2.TransferOffer, body: dict[str, Any]) -> dict[str, Any]:
        return asyncio.run(transfer_v2._unsigned(self.base_url, "POST", f"{offer.path}/join", body))

    def fetch(self, offer: transfer_v2.TransferOffer, token: str) -> dict[str, Any]:
        query = urllib.parse.urlencode({"token": token})
        return asyncio.run(transfer_v2._unsigned(self.base_url, "GET", f"{offer.path}/payload?{query}"))

    def assert_refused(self, call: Any, status: int, error: str) -> None:
        with self.assertRaises(TaoBotRequestError) as caught:
            call()
        self.assertEqual((caught.exception.status, caught.exception.payload.get("error")), (status, error))

    def test_the_broker_lists_the_capability(self) -> None:
        client = TaoBotClient(self.base_url, AccountKeys.generate(), "d")
        info = asyncio.run(client.server_info())
        self.assertIn(transfer_v2.TRANSFER_V2_CAPABILITY, info["capabilities"])

    def test_the_account_moves_and_the_new_device_joins_with_its_own_key(self) -> None:
        a_keys = AccountKeys.generate()
        a = self.started(a_keys, "a-device")
        codes: list[str] = []

        async def both() -> tuple[Any, transfer_v2.JoinedDevice]:
            offer = await transfer_v2.offer_transfer(a)
            self.assertTrue(offer.link.startswith("taos://link-device?v=2&"))
            self.assertEqual((await offer.status())["state"], "waiting")
            n = asyncio.create_task(
                transfer_v2.link_device(offer.link, label="Ноутбук", on_code=codes.append, poll_interval=0.1)
            )
            joined = await offer.wait_for_join(poll_interval=0.1, timeout=20)
            await offer.send(label="A bot")
            payload = await asyncio.wait_for(n, 20)
            await offer.wait_for_delivery(poll_interval=0.1, timeout=20)
            self.assertEqual((await offer.status())["joiner"]["label"], "Ноутбук")
            return payload, joined

        payload, joined = asyncio.run(both())
        self.assertEqual(joined.label, "Ноутбук")
        self.assertEqual(codes, [joined.code])
        self.assertRegex(joined.code, r"^\d{6}$")
        self.assertEqual(payload.account_id, a_keys.account_id)
        self.assertEqual(payload.server_url, self.base_url)
        self.assertEqual(payload.keys.signing_private_key_b64, a_keys.signing_private_key_b64)

        # N joins the account as a new device of its own: its own package and request keys.
        n = self.started(payload.keys, "n-device")
        self.assertTrue(n.request_key_bound)
        devices = asyncio.run(n.devices())["devices"]
        self.assertEqual({device["device_id"] for device in devices}, {"a-device", "n-device"})
        n_key = next(device for device in devices if device["device_id"] == "n-device")["device_key"]
        a_key = next(device for device in devices if device["device_id"] == "a-device")["device_key"]
        self.assertNotEqual(n_key["request_public_key"], a_key["request_public_key"])

    def test_the_payload_is_fetched_once(self) -> None:
        offer = self.offer()
        join = self.join(offer)
        self.assertEqual(self.fetch(offer, join.fetch_token), {"state": "joined"})
        asyncio.run(offer.wait_for_join(poll_interval=0.1, timeout=10))
        asyncio.run(offer.send())
        self.assertEqual(asyncio.run(offer.status())["state"], "sealed")
        answer = self.fetch(offer, join.fetch_token)
        self.assertEqual(answer["state"], "sealed")
        self.assertEqual(join.read_payload(answer["sealed"]).account_id, offer.client.keys.account_id)
        self.assert_refused(lambda: self.fetch(offer, join.fetch_token), 410, "transfer_delivered")
        status = asyncio.run(offer.status())
        self.assertEqual(status["state"], "delivered")
        self.assertNotIn("public_key", status["joiner"])

    def test_a_wrong_token_is_refused(self) -> None:
        offer = self.offer()
        self.join(offer)
        self.assert_refused(lambda: self.fetch(offer, "not-the-token"), 403, "transfer_token_invalid")

    def test_the_first_join_wins(self) -> None:
        offer = self.offer()
        first = transfer_v2.make_join(transfer_v2.parse_transfer_link(offer.link), label="First")
        self.post_join(offer, first.body())
        # The same join again: N may retry.
        self.post_join(offer, first.body())
        second = transfer_v2.make_join(transfer_v2.parse_transfer_link(offer.link), label="Second")
        self.assert_refused(lambda: self.post_join(offer, second.body()), 409, "transfer_taken")
        with self.assertRaises(transfer_v2.TransferFailed) as caught:
            asyncio.run(transfer_v2.link_device(offer.link, label="Third", on_code=lambda _: None))
        self.assertEqual(caught.exception.error, "transfer_taken")
        self.assertEqual(asyncio.run(offer.wait_for_join(timeout=5)).label, "First")

    def test_a_cancelled_offer_tells_the_new_device(self) -> None:
        offer = self.offer()
        join = self.join(offer)
        asyncio.run(offer.wait_for_join(poll_interval=0.1, timeout=10))
        self.assertEqual(asyncio.run(offer.cancel())["state"], "cancelled")
        self.assertEqual(asyncio.run(offer.cancel())["state"], "cancelled")
        self.assert_refused(lambda: self.fetch(offer, join.fetch_token), 410, "transfer_cancelled")
        with self.assertRaises(transfer_v2.TransferFailed) as caught:
            asyncio.run(transfer_v2.link_device(offer.link, label="Late", on_code=lambda _: None))
        self.assertEqual(caught.exception.error, "transfer_cancelled")

    def test_a_join_without_the_secret_is_found_out_and_cancels(self) -> None:
        offer = self.offer()
        link = transfer_v2.parse_transfer_link(offer.link)
        forged = transfer_v2.make_join(
            transfer_v2.TransferLink(link.server, link.transfer_id, os.urandom(32), link.offer_public_key),
            label="Thief",
        )
        self.post_join(offer, forged.body())
        with self.assertRaises(transfer_v2.TransferFailed) as caught:
            asyncio.run(offer.wait_for_join(poll_interval=0.1, timeout=10))
        self.assertEqual(caught.exception.error, "proof_invalid")
        self.assertEqual(asyncio.run(offer.status())["state"], "cancelled")

    def test_an_unknown_rendezvous(self) -> None:
        offer = self.offer()
        link = transfer_v2.parse_transfer_link(offer.link)
        unknown = transfer_v2.TransferLink(link.server, "no-such-transfer", link.secret, link.offer_public_key)
        with self.assertRaises(transfer_v2.TransferFailed) as caught:
            asyncio.run(transfer_v2.link_device(unknown.as_link(), label="Bot", on_code=lambda _: None))
        self.assertEqual(caught.exception.error, "transfer_not_found")

    def test_a_new_offer_cancels_the_devices_earlier_one(self) -> None:
        client = self.started(AccountKeys.generate(), "a-device")
        first = asyncio.run(transfer_v2.offer_transfer(client))
        second = asyncio.run(transfer_v2.offer_transfer(client))
        self.assertNotEqual(first.transfer_id, second.transfer_id)
        self.assertEqual(asyncio.run(first.status())["state"], "cancelled")
        self.assertEqual(asyncio.run(second.status())["state"], "waiting")


if __name__ == "__main__":
    unittest.main()
