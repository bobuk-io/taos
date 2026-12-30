from __future__ import annotations

import argparse
import asyncio
import json
import time
import uuid
from pathlib import Path
from typing import Any

from .client import TaoBotClient, message_envelope_from_payload
from .crypto import AccountKeys
from .protocol import json_bytes


async def main() -> None:
    parser = argparse.ArgumentParser(
        description="Measure local echo bot reply latency."
    )
    parser.add_argument("--base-url", default="http://127.0.0.1:1033")
    parser.add_argument("--state-file", default="/private/tmp/tao-echo-bot.json")
    parser.add_argument("--threshold", type=float, default=0.1)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--text", default="speed probe")
    args = parser.parse_args()

    echo_state = wait_for_echo_state(args.state_file, args.timeout)
    echo_account_id = require_string(echo_state, "account_id")
    echo_encryption_public_key = require_string(echo_state, "encryption_public_key")

    keys = AccountKeys.generate()
    device_id = f"speed-client-{uuid.uuid4()}"
    client = TaoBotClient(args.base_url, keys, device_id)
    await client.register_identity("Speed Client", "Speed Client")

    plaintext = message_plaintext(args.text)
    envelope = keys.message_envelope(
        sender_device_id=device_id,
        recipient_account_id=echo_account_id,
        recipient_encryption_public_key=echo_encryption_public_key,
        plaintext=plaintext,
    )

    started = time.perf_counter()
    await client.request_subscription(echo_account_id)
    subscribed = time.perf_counter()
    await retry_send(client, envelope, args.timeout)
    sent = time.perf_counter()
    reply = await wait_for_reply(client, keys, args.text, args.timeout)
    elapsed = time.perf_counter() - started

    print(f"ECHO_SPEED_SECONDS={elapsed:.6f}", flush=True)
    print(f"ECHO_SPEED_SUBSCRIBE_SECONDS={subscribed - started:.6f}", flush=True)
    print(f"ECHO_SPEED_SEND_SECONDS={sent - subscribed:.6f}", flush=True)
    print(f"ECHO_SPEED_REPLY_SECONDS={elapsed - (sent - started):.6f}", flush=True)
    print(f"ECHO_REPLY={reply}", flush=True)
    if elapsed >= args.threshold:
        raise SystemExit(
            f"echo speed {elapsed:.6f}s >= threshold {args.threshold:.6f}s"
        )


async def retry_send(client: TaoBotClient, envelope: Any, timeout: float) -> None:
    deadline = time.perf_counter() + timeout
    last_error: Exception | None = None
    while time.perf_counter() < deadline:
        try:
            await client.send_message(envelope)
            return
        except RuntimeError as error:
            last_error = error
            await asyncio.sleep(0.005)
    raise TimeoutError(f"message was not accepted before timeout: {last_error}")


async def wait_for_reply(
    client: TaoBotClient,
    keys: AccountKeys,
    expected_text: str,
    timeout: float,
) -> str:
    deadline = time.perf_counter() + timeout
    while time.perf_counter() < deadline:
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
                await client.ack([envelope.message_id])
                if is_profile_plaintext(plaintext):
                    continue

                text = message_text(plaintext)
                if text != expected_text:
                    raise AssertionError(f"unexpected echo reply: {text!r}")
                return text
        await asyncio.sleep(0.005)
    raise TimeoutError("echo reply did not arrive before timeout")


def message_plaintext(text: str) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-message",
            "text": text,
            "attachments": [],
        }
    )


def message_text(plaintext: bytes) -> str:
    try:
        payload = json.loads(plaintext)
    except json.JSONDecodeError:
        return plaintext.decode("utf-8", errors="replace")
    if not isinstance(payload, dict):
        return plaintext.decode("utf-8", errors="replace")
    text = payload.get("text")
    return text if isinstance(text, str) else ""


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
    deadline = time.perf_counter() + timeout
    state_path = Path(path)
    while time.perf_counter() < deadline:
        if state_path.exists():
            payload = json.loads(state_path.read_text(encoding="utf-8"))
            if isinstance(payload, dict):
                return payload
        time.sleep(0.01)
    raise TimeoutError(f"echo bot state file did not appear: {path}")


def require_string(payload: dict[str, Any], key: str) -> str:
    value = payload.get(key)
    if not isinstance(value, str) or not value:
        raise ValueError(f"missing string in echo state: {key}")
    return value


if __name__ == "__main__":
    asyncio.run(main())
