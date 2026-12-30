from __future__ import annotations

import argparse
import asyncio
import json
import time
from pathlib import Path
from typing import Any

from .client import TaoBotClient, message_envelope_from_payload
from .crypto import AccountKeys


async def main() -> None:
    parser = argparse.ArgumentParser(
        description="Send one message to the local echo bot."
    )
    parser.add_argument("text")
    parser.add_argument("--base-url", default="http://127.0.0.1:1033")
    parser.add_argument("--device-id", default="demo-client-device")
    parser.add_argument("--state-file", default="/private/tmp/tao-echo-bot.json")
    parser.add_argument("--timeout", type=float, default=20.0)
    args = parser.parse_args()

    echo_state = wait_for_echo_state(args.state_file, args.timeout)
    echo_account_id = require_string(echo_state, "account_id")
    echo_encryption_public_key = require_string(echo_state, "encryption_public_key")

    keys = AccountKeys.generate()
    client = TaoBotClient(args.base_url, keys, args.device_id)
    await client.register_identity("Demo Client", "Demo Client")
    await client.request_subscription(echo_account_id)

    envelope = keys.message_envelope(
        sender_device_id=args.device_id,
        recipient_account_id=echo_account_id,
        recipient_encryption_public_key=echo_encryption_public_key,
        plaintext=args.text.encode("utf-8"),
    )

    await retry_send(client, envelope, args.timeout)
    reply = await wait_for_reply(client, keys, args.text, args.timeout)
    print(f"ECHO_REPLY={reply}", flush=True)


async def retry_send(client: TaoBotClient, envelope: Any, timeout: float) -> None:
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            await client.send_message(envelope)
            return
        except RuntimeError as error:
            last_error = error
            await asyncio.sleep(0.5)
    raise TimeoutError(f"message was not accepted before timeout: {last_error}")


async def wait_for_reply(
    client: TaoBotClient,
    keys: AccountKeys,
    expected_text: str,
    timeout: float,
) -> str:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        inbox = await client.inbox()
        messages = inbox.get("messages", [])
        if isinstance(messages, list):
            for item in messages:
                if not isinstance(item, dict):
                    continue
                raw_envelope = item.get("envelope")
                if not isinstance(raw_envelope, dict):
                    continue
                envelope = message_envelope_from_payload(raw_envelope)
                plaintext = keys.decrypt_from_payload(envelope)
                if is_profile_plaintext(plaintext):
                    await client.ack([envelope.message_id])
                    continue

                text = plaintext.decode("utf-8", errors="replace")
                await client.ack([envelope.message_id])
                if text != expected_text:
                    raise AssertionError(f"unexpected echo reply: {text!r}")
                return text
        await asyncio.sleep(0.5)
    raise TimeoutError("echo reply did not arrive before timeout")


def is_profile_plaintext(plaintext: bytes) -> bool:
    try:
        payload = json.loads(plaintext)
    except json.JSONDecodeError:
        return False
    return (
        isinstance(payload, dict)
        and payload.get("version") == "v1"
        and payload.get("kind") == "tao-silence-iam"
    )


def wait_for_echo_state(path: str, timeout: float) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    state_path = Path(path)
    while time.monotonic() < deadline:
        if state_path.exists():
            payload = json.loads(state_path.read_text(encoding="utf-8"))
            if isinstance(payload, dict):
                return payload
        time.sleep(0.2)
    raise TimeoutError(f"echo bot state file did not appear: {path}")


def require_string(payload: dict[str, Any], key: str) -> str:
    value = payload.get(key)
    if not isinstance(value, str) or not value:
        raise ValueError(f"missing string in echo state: {key}")
    return value


if __name__ == "__main__":
    asyncio.run(main())
