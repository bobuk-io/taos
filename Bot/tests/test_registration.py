"""Registering with a broker that takes new accounts only by invitation (docs/protocol.md "Invites"):
the operator's token or an invitation code. The last tests run against a build of the real broker
beside this library (``cd ../Server && cargo build --release``) in invite mode, and are skipped
without one."""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import tempfile
import unittest
import urllib.request
from pathlib import Path
from typing import Any
from unittest import mock

from test_calls_e2e import BROKER_MISSING, broker_command, free_ports, wait_for_port

from tao_bot import Bot, RegistrationRefused, TaoBotClient, TaoBotRequestError
from tao_bot.app import register_account_if_needed, register_with_reconnect
from tao_bot.protocol import KeyBundle, verify_key_bundle_v2
from tao_bot.crypto import AccountKeys

ADMIN_TOKEN = "registration-e2e-admin-token-0123456789abcdef"


class RefusingClient(TaoBotClient):
    """Answers POST /v1/accounts as an invite-only broker would, and records what it was sent."""

    def __init__(self, answer: tuple[int, Any] | None = None, **options: Any) -> None:
        super().__init__("http://127.0.0.1:1033", AccountKeys.generate(), "device", **options)
        self.answer = answer
        self.sent: list[tuple[dict[str, Any], dict[str, str] | None]] = []

    async def _request(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        signed: bool,
        query: str = "",
        headers: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        assert (method, path, signed) == ("POST", "/v1/accounts", False)
        self.sent.append((json.loads(body), headers))
        if self.answer is not None:
            raise TaoBotRequestError(*self.answer)
        return {"account_id": self.keys.account_id}


class RegistrationTests(unittest.TestCase):
    def test_the_token_goes_only_in_a_header_and_the_code_only_in_the_body(self) -> None:
        plain = RefusingClient()
        asyncio.run(plain.register_account("Bot"))
        body, headers = plain.sent[0]
        self.assertNotIn("invite_code", body)
        self.assertIsNone(headers)

        invited = RefusingClient(admin_token="operator", invite_code="7Gx2kQ9mPz4LwT1vRb8N")
        asyncio.run(invited.register_account("Bot"))
        body, headers = invited.sent[0]
        self.assertEqual(body["invite_code"], "7Gx2kQ9mPz4LwT1vRb8N")
        self.assertEqual(headers, {"x-tao-admin-token": "operator"})
        self.assertNotIn("operator", json.dumps(body))
        # The key-bundle signatures do not cover the code: the rest is the plain registration (the v2
        # bundle is issued at the moment of each call, so it is checked, not compared).
        plain_body = json.loads(invited.keys.registration("Bot", issued_at=body["key_bundle"]["issued_at"]).as_json())
        self.assertEqual({key: value for key, value in body.items() if key != "invite_code"}, plain_body)
        self.assertTrue(verify_key_bundle_v2(
            invited.keys.account_id, invited.keys.signing_public_key, invited.keys.encryption_public_key,
            KeyBundle(**body["key_bundle"]),
        ))

    def test_an_invitation_refusal_is_its_own_error_and_is_not_retried(self) -> None:
        for refusal in ("invite_required", "invite_invalid"):
            client = RefusingClient((403, {"error": refusal}))
            with self.assertRaises(RegistrationRefused) as raised:
                asyncio.run(client.register_account("Bot"))
            self.assertEqual(raised.exception.payload, {"error": refusal})
            with mock.patch("tao_bot.app.asyncio.sleep") as sleep:
                with self.assertRaises(RegistrationRefused):
                    asyncio.run(register_with_reconnect(client, "Bot", None))
                sleep.assert_not_called()
        # Any other refusal is the plain error, as before.
        other = RefusingClient((403, {"error": "something else"}))
        with self.assertRaises(TaoBotRequestError) as raised:
            asyncio.run(other.register_account("Bot"))
        self.assertNotIsInstance(raised.exception, RegistrationRefused)
        # An existing account is fine: 409 comes before any invitation rule.
        existing = RefusingClient((409, {"error": "account already exists"}))
        asyncio.run(register_account_if_needed(existing, "Bot"))

    def test_the_bot_reads_its_credentials_from_options_and_the_environment(self) -> None:
        environment = {"TAO_ADMIN_TOKEN": "from-env", "MYBOT_INVITE_CODE": "prefixed-code"}
        with mock.patch.dict(os.environ, environment, clear=False), mock.patch(
            "sys.argv", ["bot"]
        ):
            bot = Bot(env_prefix="MYBOT")
            bot.parse_args()
        self.assertEqual((bot.admin_token, bot.invite_code), ("from-env", "prefixed-code"))
        with mock.patch.dict(os.environ, environment, clear=False), mock.patch(
            "sys.argv", ["bot", "--admin-token", "flag", "--invite-code", "flag-code"]
        ):
            bot = Bot(env_prefix="MYBOT")
            bot.parse_args()
        self.assertEqual((bot.admin_token, bot.invite_code), ("flag", "flag-code"))
        cleared = {key: value for key, value in os.environ.items()
                   if key not in ("TAO_ADMIN_TOKEN", "TAO_INVITE_CODE")}
        with mock.patch.dict(os.environ, cleared, clear=True), mock.patch("sys.argv", ["bot"]):
            bot = Bot()
            bot.parse_args()
        self.assertEqual((bot.admin_token, bot.invite_code), (None, None))


def broker_missing() -> str | None:
    return BROKER_MISSING if broker_command() is None else None


@unittest.skipIf(broker_missing() is not None, broker_missing() or "")
class InviteOnlyBrokerTests(unittest.TestCase):
    """The broker with TAO_REGISTRATION=invite."""

    process: subprocess.Popen[bytes]
    base_url: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.workdir = tempfile.TemporaryDirectory(prefix="tao-registration-e2e-")
        workdir = Path(cls.workdir.name)
        (port,) = free_ports(1)
        environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
        environment.update(
            TAO_BIND=f"127.0.0.1:{port}",
            TAO_DB=str(workdir / "broker.sqlite3"),
            TAO_FILE_DIRECTORY=str(workdir / "files"),
            TAO_ADMIN_TOKEN=ADMIN_TOKEN,
            TAO_REGISTRATION="invite",
        )
        cls.log = (workdir / "broker.log").open("wb")
        command = broker_command()
        assert command is not None
        cls.process = subprocess.Popen(
            command, env=environment, cwd=workdir, stdout=cls.log, stderr=subprocess.STDOUT
        )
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

    def admin(self, method: str, path: str, payload: dict[str, Any] | None = None) -> Any:
        request = urllib.request.Request(
            f"{self.base_url}{path}",
            data=json.dumps(payload).encode() if payload is not None else None,
            method=method,
            headers={"content-type": "application/json", "x-tao-admin-token": ADMIN_TOKEN},
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.loads(response.read())

    def client(self, **options: Any) -> TaoBotClient:
        return TaoBotClient(self.base_url, AccountKeys.generate(), "bot-device", **options)

    def circle_of(self, account_id: str) -> str:
        snapshot = self.admin("GET", "/v1/server-admin")
        for row in snapshot["people"] + snapshot["bots"]:
            if row["account_id"] == account_id:
                return str(row["circle"])
        raise AssertionError(account_id)

    def test_the_broker_says_it_registers_by_invitation(self) -> None:
        with urllib.request.urlopen(f"{self.base_url}/v1/server-info", timeout=10) as response:
            info = json.loads(response.read())
        self.assertEqual(info["registration"], "invite")
        self.assertIn("invites", info["capabilities"])

    def test_without_a_token_or_a_code_the_bot_is_refused(self) -> None:
        with self.assertRaises(RegistrationRefused) as raised:
            asyncio.run(self.client().register_account("Bot"))
        self.assertEqual(raised.exception.payload, {"error": "invite_required"})
        with self.assertRaises(RegistrationRefused) as raised:
            asyncio.run(self.client(invite_code="NoSuchInvite0000000000").register_account("Bot"))
        self.assertEqual(raised.exception.payload, {"error": "invite_invalid"})

    def test_the_operators_token_registers_the_bot_and_every_restart_is_fine(self) -> None:
        client = self.client(admin_token=ADMIN_TOKEN)

        async def start() -> None:
            await register_with_reconnect(client, "Operator Bot", None)

        asyncio.run(start())
        # A restart registers again: 409, which the library takes as registered, token or not.
        asyncio.run(start())
        anonymous = TaoBotClient(self.base_url, client.keys, "bot-device")
        asyncio.run(register_account_if_needed(anonymous, "Operator Bot"))
        self.assertEqual(self.circle_of(client.keys.account_id), "member")

    def test_an_invitation_registers_the_bot_with_its_circle(self) -> None:
        invite = self.admin("POST", "/v1/server-admin/invites", {"circle": "outer", "label": "bot"})
        client = self.client(invite_code=invite["code"])
        asyncio.run(register_with_reconnect(client, "Guest Bot", None))
        self.assertEqual(self.circle_of(client.keys.account_id), "outer")
        # The invitation is used up: another bot with it is refused.
        with self.assertRaises(RegistrationRefused):
            asyncio.run(self.client(invite_code=invite["code"]).register_account("Bot"))


if __name__ == "__main__":
    unittest.main()
