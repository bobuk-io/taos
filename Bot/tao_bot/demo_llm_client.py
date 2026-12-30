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
        description="Send one message to the local LLM bot."
    )
    parser.add_argument("text", nargs="?", default="Say pong in one word.")
    parser.add_argument("--base-url", default="http://127.0.0.1:1033")
    parser.add_argument("--state-file", default="/private/tmp/tao-llm-bot.json")
    parser.add_argument("--timeout", type=float, default=30.0)
    args = parser.parse_args()

    llm_state = wait_for_echo_state(args.state_file, args.timeout)
    llm_account_id = require_string(llm_state, "account_id")
    llm_encryption_public_key = require_string(llm_state, "encryption_public_key")

    keys = AccountKeys.generate()
    device_id = f"llm-demo-{uuid.uuid4()}"
    client = TaoBotClient(args.base_url, keys, device_id)
    await client.register_identity("LLM Demo", "LLM Demo")

    envelope = keys.message_envelope(
        sender_device_id=device_id,
        recipient_account_id=llm_account_id,
        recipient_encryption_public_key=llm_encryption_public_key,
        plaintext=message_plaintext(args.text),
    )

    await client.request_subscription(llm_account_id)
    await retry_send(client, envelope, args.timeout)
    reply = await wait_for_llm_reply(client, keys, args.timeout)
    print(f"LLM_REPLY={reply}", flush=True)


async def wait_for_llm_reply(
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
                if reply:
                    return reply
        await asyncio.sleep(0.05)
    raise TimeoutError("LLM reply did not arrive before timeout")


if __name__ == "__main__":
    asyncio.run(main())
