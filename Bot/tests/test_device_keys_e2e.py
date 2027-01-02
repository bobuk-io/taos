"""docs/protocol.md "Device request keys (schema 44)" and "Request canon v3" against a build of the
real broker beside this library (``cd ../Server && cargo build --release``); skipped without one.
The bot binds its request key and signs with it; whoever else holds the account's keys can neither
sign in its name nor replace its key."""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Any

from test_calls_e2e import BROKER_MISSING, broker_command, free_ports, wait_for_port

from tao_bot import DeviceKeyBound, TaoBotClient, TaoBotRequestError, WrongHost
from tao_bot import rotation
from tao_bot.app import register_with_reconnect
from tao_bot.crypto import AccountKeys

ADMIN_TOKEN = "device-keys-e2e-admin-token-0123456789abcdef"


@unittest.skipIf(broker_command() is None, BROKER_MISSING)
class DeviceRequestKeyTests(unittest.TestCase):
    process: subprocess.Popen[bytes]
    base_url: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.workdir = tempfile.TemporaryDirectory(prefix="tao-device-keys-e2e-")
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
        """A bot's start: server-info, its device keys, registration and the claim."""
        client = TaoBotClient(self.base_url, keys, device_id, admin_token=ADMIN_TOKEN)

        async def start() -> None:
            await client.server_info()
            if client.device_keys_v2:
                keys.ensure_device_keys()
            await register_with_reconnect(client, "Keys Bot", None)

        asyncio.run(start())
        return client

    def test_the_broker_lists_the_capabilities(self) -> None:
        client = TaoBotClient(self.base_url, AccountKeys.generate(), "d")
        info = asyncio.run(client.server_info())
        self.assertIn("request-v3", info["capabilities"])
        self.assertIn("device-keys-v2", info["capabilities"])

    def test_the_bot_binds_its_request_key_and_signs_with_it(self) -> None:
        keys = AccountKeys.generate()
        client = self.started(keys, "bot-device")
        self.assertTrue(client.request_key_bound)
        devices = asyncio.run(client.devices())
        (own,) = [device for device in devices["devices"] if device["device_id"] == "bot-device"]
        self.assertIsNone(rotation.device_key_v2_problem(
            keys.account_id, "bot-device", own["device_key"], keys.signing_public_key, 0
        ))
        self.assertEqual(own["device_key"]["request_public_key"], keys.request_public_key)
        # A restart that forgot the binding finds it again (device_key_required, then the device).
        again = TaoBotClient(self.base_url, keys, "bot-device", admin_token=ADMIN_TOKEN)

        async def restart() -> dict[str, Any]:
            await again.server_info()
            await register_with_reconnect(again, "Keys Bot", None)
            return await again.inbox()

        asyncio.run(restart())
        self.assertTrue(again.request_key_bound)

    def test_the_accounts_key_signs_nothing_for_a_bound_device(self) -> None:
        keys = AccountKeys.generate()
        self.started(keys, "victim")
        # Another holder of the account's keys (a wiped or left-out device), without the request key.
        thief_keys = AccountKeys(keys.signing_private_key, keys.encryption_private_key)
        thief = TaoBotClient(self.base_url, thief_keys, "victim")
        asyncio.run(thief.server_info())
        with self.assertRaises(TaoBotRequestError) as raised:
            asyncio.run(thief.inbox())
        self.assertEqual((raised.exception.status, raised.exception.payload["error"]), (401, "device_key_required"))
        # Nor does it replace the victim's key: the claim of a bound id is refused...
        thief_keys.ensure_device_keys()
        with self.assertRaises(DeviceKeyBound):
            asyncio.run(thief.register_device_key())
        # ... and so is registering the id again with another request key.
        with self.assertRaises(DeviceKeyBound):
            asyncio.run(thief.register_device("Victim"))

    def test_a_sibling_cannot_sign_in_a_bound_devices_name(self) -> None:
        keys = AccountKeys.generate()
        self.started(keys, "phone")
        sibling_keys = AccountKeys(keys.signing_private_key, keys.encryption_private_key)
        self.started(sibling_keys, "old-laptop")
        # The sibling's own request key, naming the phone, does not verify.
        impostor = TaoBotClient(self.base_url, sibling_keys, "phone")
        asyncio.run(impostor.server_info())
        impostor.request_key_bound = True
        with self.assertRaises(TaoBotRequestError) as raised:
            asyncio.run(impostor.inbox())
        self.assertEqual(raised.exception.status, 401)
        # And replacing the phone's key from the sibling's own id is refused.
        with self.assertRaises(TaoBotRequestError) as raised:
            asyncio.run(TaoBotClient(self.base_url, sibling_keys, "old-laptop")._request(
                method="PUT", path="/v1/devices/phone/key", body=json.dumps(
                    {"device_key": sibling_keys.device_key_certificate_v2("phone")}
                ).encode(), signed=True,
            ))
        self.assertIn(raised.exception.status, (401, 403))

    def test_a_request_signed_for_another_host_stops_the_bot(self) -> None:
        keys = AccountKeys.generate()
        client = self.started(keys, "bot-device")
        client.origin = "https://elsewhere.example.org"
        with self.assertRaises(WrongHost) as raised:
            asyncio.run(client.inbox())
        self.assertIn("https://elsewhere.example.org", str(raised.exception))
        self.assertIn("TAO_REQUEST_HOST_ALIASES", str(raised.exception))

    def test_a_device_offline_through_two_erasures_keeps_the_account(self) -> None:
        """docs/protocol.md "Late devices": the laptop erases two old phones, each time reissuing the keys,
        while the phone is offline; the phone then takes the newest package and goes on."""
        keys = AccountKeys.generate()
        laptop = self.started(keys, "laptop")
        twins = {name: AccountKeys(keys.signing_private_key, keys.encryption_private_key) for name in ("phone", "old-1", "old-2")}
        phone = self.started(twins["phone"], "phone")
        for name in ("old-1", "old-2"):
            self.started(twins[name], name)

        def ask(client: TaoBotClient, method: str, path: str, body: Any = None) -> dict[str, Any]:
            raw = b"" if body is None else json.dumps(body).encode()
            answer: dict[str, Any] = asyncio.run(client._request(method=method, path=path, body=raw, signed=True))
            return answer

        current = keys
        for step, erased in enumerate(("old-1", "old-2")):
            ask(laptop, "POST", f"/v1/devices/{erased}/wipe", {})
            answer = ask(laptop, "GET", "/v1/devices")
            waiting = {item["device_id"] for item in answer["devices"] if item.get("key_package_waiting")}
            self.assertEqual(waiting, {"phone"} if step else set())
            devices = [
                device
                for item in answer["devices"]
                if item["wipe"] is None and (device := rotation.RotationDevice.from_json(item)) is not None
            ]
            chain = rotation.key_chain_from_json(answer["key_chain"])
            assert chain is not None
            current, body, left_out = current.rotate(devices=devices, key_chain=chain, own_device_id="laptop")
            self.assertEqual(left_out, [])
            ask(laptop, "POST", "/v1/accounts/me/keys/rotate", body)
            laptop = TaoBotClient(self.base_url, current, "laptop")
            asyncio.run(laptop.server_info())
            laptop.request_key_bound = True

        # The phone opens: its keys are two generations old.
        with self.assertRaises(TaoBotRequestError) as raised:
            asyncio.run(phone.inbox())
        self.assertEqual(raised.exception.payload["error"], "key_rotated")
        package = ask(phone, "GET", "/v1/devices/phone/key-package")
        now = twins["phone"].install_key_package(package, "phone")
        self.assertEqual((now.key_generation, now.signing_public_key), (2, current.signing_public_key))
        ask(phone, "PUT", "/v1/devices/phone/key", {"device_key": now.device_key_certificate_v2("phone")})
        opened = TaoBotClient(self.base_url, now, "phone")

        async def read() -> None:
            await opened.server_info()
            opened.request_key_bound = True
            await opened.inbox()

        asyncio.run(read())
        listed = ask(laptop, "GET", "/v1/devices")["devices"]
        self.assertFalse(any(item.get("key_package_waiting") for item in listed))
