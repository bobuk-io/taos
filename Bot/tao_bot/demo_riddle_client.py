from __future__ import annotations

import argparse
import asyncio
import time
import uuid

from .client import TaoBotClient, message_envelope_from_payload
from .crypto import AccountKeys
from .speed_echo_client import (
    is_profile_plaintext,
    message_plaintext,
    message_text,
    require_string,
    retry_send,
    wait_for_echo_state,
)


async def main() -> None:
    parser = argparse.ArgumentParser(
        description="Send one message to the local riddle bot."
    )
    parser.add_argument("text", nargs="?", default="hello")
    parser.add_argument("--base-url", default="http://127.0.0.1:1033")
    parser.add_argument("--state-file", default="/private/tmp/tao-riddle-bot.json")
    parser.add_argument("--timeout", type=float, default=2.0)
    args = parser.parse_args()

    riddle_state = wait_for_echo_state(args.state_file, args.timeout)
    riddle_account_id = require_string(riddle_state, "account_id")
    riddle_encryption_public_key = require_string(riddle_state, "encryption_public_key")

    keys = AccountKeys.generate()
    device_id = f"riddle-demo-{uuid.uuid4()}"
    client = TaoBotClient(args.base_url, keys, device_id)
    await client.register_identity("Riddle Demo", "Riddle Demo")

    envelope = keys.message_envelope(
        sender_device_id=device_id,
        recipient_account_id=riddle_account_id,
        recipient_encryption_public_key=riddle_encryption_public_key,
        plaintext=message_plaintext(args.text),
    )

    await client.request_subscription(riddle_account_id)
    await retry_send(client, envelope, args.timeout)
    reply = await wait_for_riddle_reply(client, keys, args.timeout)
    print(f"RIDDLE_REPLY={reply}", flush=True)


async def wait_for_riddle_reply(
    client: TaoBotClient,
    keys: AccountKeys,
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

                reply = message_text(plaintext)
                if "Guess how many?" not in reply:
                    raise AssertionError(f"unexpected riddle reply: {reply!r}")
                return reply
        await asyncio.sleep(0.005)
    raise TimeoutError("riddle reply did not arrive before timeout")


if __name__ == "__main__":
    asyncio.run(main())
