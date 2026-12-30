from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any

from .crypto import AccountKeys
from .protocol import b64decode, json_bytes


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m tao_bot.moderation")
    subparsers = parser.add_subparsers(dest="command", required=True)

    send = subparsers.add_parser("send")
    # Unset: TAO_BASE_URL, else a transfer payload's server_url, else the local broker.
    send.add_argument("--base-url", default=os.getenv("TAO_BASE_URL"))
    send.add_argument("--admin-token", default=os.getenv("TAO_ADMIN_TOKEN"))
    send.add_argument("--state-file")
    send.add_argument("--transfer-payload")
    send.add_argument("--device-id")
    send.add_argument("--sender-account-id")
    send.add_argument("--recipient-account-id", required=True)
    send.add_argument("--text")
    send.add_argument("--text-file")
    send.add_argument("--push-behavior", choices=["notify", "suppress"], default="notify")
    send.add_argument("--self-sync", action="store_true")

    args = parser.parse_args(argv)
    match args.command:
        case "send":
            result = send_message(args)
        case _:
            parser.error(f"unknown command: {args.command}")
            return 2

    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


def send_message(args: argparse.Namespace) -> dict[str, Any]:
    admin_token = require_string(args.admin_token, "--admin-token or TAO_ADMIN_TOKEN")
    keys, state = load_keys(args)
    if not args.base_url:
        server_url = state.get("server_url")
        args.base_url = server_url if isinstance(server_url, str) and server_url else "http://127.0.0.1:1033"
    sender_account_id = args.sender_account_id or keys.account_id
    if sender_account_id != keys.account_id:
        raise RuntimeError(
            f"key material belongs to {keys.account_id}, not {sender_account_id}"
        )

    device_id = args.device_id or state.get("device_id")
    if not isinstance(device_id, str) or not device_id:
        raise RuntimeError("--device-id is required when the state file has no device_id")

    text = message_text(args)
    accounts = admin_request(
        args.base_url,
        admin_token,
        "GET",
        "/v1/admin/accounts",
    ).get("accounts", [])
    if not isinstance(accounts, list):
        raise RuntimeError("admin accounts response is malformed")

    sender = account_by_id(accounts, sender_account_id)
    recipient = account_by_id(accounts, args.recipient_account_id)
    ensure_active_device(sender, device_id)

    client_message_id = str(uuid.uuid4())
    push_behavior = None if args.push_behavior == "notify" else args.push_behavior
    envelope = keys.message_envelope(
        sender_device_id=device_id,
        recipient_account_id=args.recipient_account_id,
        recipient_encryption_public_key=require_account_string(
            recipient, "encryption_public_key"
        ),
        plaintext=message_plaintext(text, client_message_id=client_message_id),
        push_behavior=push_behavior,
        push_preview=compact_push_preview(text),
    )
    sent = admin_request(
        args.base_url,
        admin_token,
        "POST",
        "/v1/admin/messages/send",
        body=envelope.as_json(),
    )

    result: dict[str, Any] = {
        "sent": sent,
        "sender_account_id": sender_account_id,
        "recipient_account_id": args.recipient_account_id,
        "client_message_id": client_message_id,
    }

    if args.self_sync:
        sync_envelope = keys.message_envelope(
            sender_device_id=device_id,
            recipient_account_id=sender_account_id,
            recipient_encryption_public_key=require_account_string(
                sender, "encryption_public_key"
            ),
            plaintext=message_plaintext(
                text,
                client_message_id=client_message_id,
                sync_recipient_account_id=args.recipient_account_id,
            ),
            push_behavior="suppress",
        )
        result["self_sync"] = admin_request(
            args.base_url,
            admin_token,
            "POST",
            "/v1/admin/messages/send",
            body=sync_envelope.as_json(),
        )

    return result


def load_keys(args: argparse.Namespace) -> tuple[AccountKeys, dict[str, Any]]:
    if args.state_file and args.transfer_payload:
        raise RuntimeError("use either --state-file or --transfer-payload, not both")
    if args.transfer_payload:
        return (
            AccountKeys.import_transfer_payload(args.transfer_payload),
            transfer_payload_state(args.transfer_payload),
        )
    if not args.state_file:
        raise RuntimeError("--state-file or --transfer-payload is required")

    state = json.loads(Path(args.state_file).read_text(encoding="utf-8"))
    if not isinstance(state, dict):
        raise RuntimeError("state file must contain a JSON object")
    signing_private_key = require_account_string(state, "signing_private_key")
    encryption_private_key = require_account_string(state, "encryption_private_key")
    keys = AccountKeys.from_private_key_bytes(
        signing_private_key=b64decode(signing_private_key),
        encryption_private_key=b64decode(encryption_private_key),
    )
    return keys, state


def transfer_payload_state(payload: str) -> dict[str, Any]:
    value = payload.strip()
    if value.startswith("taos://transfer-account"):
        parsed = urllib.parse.urlparse(value)
        value = urllib.parse.parse_qs(parsed.query).get("payload", [""])[0]
    if not value:
        return {}
    decoded = json.loads(b64decode(value))
    return decoded if isinstance(decoded, dict) else {}


def message_text(args: argparse.Namespace) -> str:
    if args.text and args.text_file:
        raise RuntimeError("use either --text or --text-file, not both")
    if args.text_file:
        return Path(args.text_file).read_text(encoding="utf-8")
    if args.text:
        return args.text
    raise RuntimeError("--text or --text-file is required")


def compact_push_preview(text: str, *, limit: int = 180) -> str | None:
    compact = " ".join(text.split())
    if not compact:
        return None
    if len(compact) <= limit:
        return compact
    return f"{compact[: limit - 3]}..."


def message_plaintext(
    text: str,
    *,
    client_message_id: str,
    sync_recipient_account_id: str | None = None,
) -> bytes:
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-message",
        "text": text,
        "client_message_id": client_message_id,
    }
    if sync_recipient_account_id:
        payload["sync_recipient_account_id"] = sync_recipient_account_id
    return json_bytes(payload)


def admin_request(
    base_url: str,
    admin_token: str,
    method: str,
    path: str,
    *,
    body: bytes = b"",
) -> dict[str, Any]:
    request = urllib.request.Request(
        url=f"{base_url.rstrip('/')}{path}",
        method=method,
        data=body or None,
        headers={
            "content-type": "application/json",
            "x-tao-admin-token": admin_token,
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            raw = response.read()
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError:
            payload = {"error": raw.decode("utf-8", errors="replace")}
        raise RuntimeError(f"request failed with HTTP {error.code}: {payload}") from error

    if not raw:
        return {}
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise RuntimeError(f"expected JSON object response, got {type(payload).__name__}")
    return payload


def account_by_id(accounts: list[Any], account_id: str) -> dict[str, Any]:
    for account in accounts:
        if isinstance(account, dict) and account.get("account_id") == account_id:
            return account
    raise RuntimeError(f"account not found in admin account list: {account_id}")


def ensure_active_device(account: dict[str, Any], device_id: str) -> None:
    devices = account.get("devices")
    if not isinstance(devices, list):
        raise RuntimeError("admin account devices response is malformed")
    for device in devices:
        if (
            isinstance(device, dict)
            and device.get("device_id") == device_id
            and device.get("active") is True
        ):
            return
    raise RuntimeError(f"active sender device not found: {device_id}")


def require_account_string(value: dict[str, Any], key: str) -> str:
    result = value.get(key)
    if not isinstance(result, str) or not result:
        raise RuntimeError(f"missing {key}")
    return result


def require_string(value: str | None, name: str) -> str:
    if not value:
        raise RuntimeError(f"{name} is required")
    return value


def cli() -> int:
    """The command: ``main`` with its refusals printed as one line."""
    try:
        return main()
    except RuntimeError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(cli())
