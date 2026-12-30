"""A second human account for testing a client on a local Tao server.

    cd Bot && PYTHONPATH=. uv run python ../Client/TaoAndroid/tools/person.py init "Alice"

    person.py init NAME            create the account (a person: no `kind: bot`) and print its contact link
    person.py add ACCOUNT          add an account to the roster and ask for a subscription
    person.py accept               accept pending subscription requests
    person.py send ACCOUNT TEXT    send a message, prints its client_message_id, sequence and transport id
    person.py reply ACCOUNT ROOT TEXT
                                   the same as a thread reply naming ROOT (a client or a transport id)
    person.py react ACCOUNT TARGET EMOJI [remove]
    person.py edit ACCOUNT TARGET TEXT
    person.py read ACCOUNT TARGET...
    person.py iam ACCOUNT NAME
    person.py photo ACCOUNT [TEXT] send an inline PNG
    person.py voice ACCOUNT FILE [inline]
                                   send FILE (an .m4a) as a voice message: an encrypted
                                   upload when the server has `encrypted-files`, else inline
    person.py location ACCOUNT LAT LON [TITLE [ADDRESS]]
                                   share a point (docs/protocol.md "Locations"), ±25 m, with its fallback line
    person.py burst ACCOUNT N      send N short messages (history and unread load)
    person.py inbox [DIR]          print and acknowledge what arrived; attachments are shown
                                   by size and, with DIR, saved there (uploads downloaded)

TAO_BASE_URL (default http://127.0.0.1:18734) and TAO_PERSON_STATE (default
/tmp/tao-person.json, the account's private keys) choose the server and the account.
"""
from __future__ import annotations

import asyncio
import base64
import json
import os
import sys
import time
import uuid
from pathlib import Path

from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys, EncryptedPayload
from tao_bot.files import FileBlob

BASE = os.environ.get("TAO_BASE_URL", "http://127.0.0.1:18734")
STATE = Path(os.environ.get("TAO_PERSON_STATE", "/tmp/tao-person.json"))
DEVICE = "person-device"


def b64decode(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def load() -> TaoBotClient:
    state = json.loads(STATE.read_text())
    keys = AccountKeys.from_private_key_bytes(
        signing_private_key=b64decode(state["signing"]), encryption_private_key=b64decode(state["encryption"])
    )
    return TaoBotClient(BASE, keys, DEVICE)


async def send(client: TaoBotClient, account: str, payload: dict, push_preview: str | None = None, push: str | None = None) -> dict:
    peer = await client.account_public(account)
    envelope = client.keys.message_envelope(
        sender_device_id=DEVICE,
        recipient_account_id=account,
        recipient_encryption_public_key=peer["encryption_public_key"],
        plaintext=json.dumps(payload).encode(),
        push_behavior=push,
        push_preview=push_preview,
    )
    result = await client.send_message(envelope)
    result.setdefault("message_id", envelope.message_id)
    return result


async def main(args: list[str]) -> None:
    command = args[0]
    if command == "init":
        keys = AccountKeys.generate()
        STATE.write_text(json.dumps({"signing": keys.signing_private_key_b64, "encryption": keys.encryption_private_key_b64}))
        client = TaoBotClient(BASE, keys, DEVICE)
        await client.register_account(args[1])
        await client.register_device("Person script")
        bundle = await client._signed_json(method="POST", path="/v1/contact-bundles",
                                           payload={"title": args[1], "account_ids": [keys.account_id]})
        print("account", keys.account_id)
        print("link", bundle["qr_payload"])
        return
    client = load()
    if command == "add":
        await client._signed_json(method="PUT", path=f"/v1/roster/{args[1]}", payload={})
        print(await client.request_subscription(args[1]))
    elif command == "accept":
        pending = await client.pending_subscriptions()
        for request in pending.get("requests", []):
            print(await client.accept_subscription(request["requester_account_id"]))
    elif command == "send":
        client_id = str(uuid.uuid4()).upper()
        result = await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": args[2],
                                              "client_message_id": client_id, "attachments": []}, push_preview=args[2])
        print("sent", client_id, result.get("server_sequence"), result["message_id"])
    elif command == "reply":
        client_id = str(uuid.uuid4()).upper()
        result = await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": args[3],
                                              "client_message_id": client_id, "thread_root_id": args[2], "attachments": []},
                            push_preview=args[3])
        print("sent", client_id, result.get("server_sequence"), result["message_id"])
    elif command == "react":
        action = "remove" if len(args) > 4 else "add"
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-reaction", "target_client_message_id": args[2],
                                     "emoji": args[3], "action": action, "reacted_at": int(time.time() * 1000)}, push="suppress")
        print("reacted", action)
    elif command == "edit":
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-edit", "target_client_message_id": args[2],
                                     "text": args[3], "edited_at": int(time.time() * 1000)}, push="suppress")
        print("edited")
    elif command == "read":
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-read", "client_message_ids": args[2:],
                                     "read_at": int(time.time() * 1000)}, push="suppress")
        print("read")
    elif command == "photo":
        import struct, zlib
        width, height = 320, 200
        rows = b"".join(b"\x00" + bytes(v for x in range(width) for v in (54 + x * 160 // width, 90 + y * 120 // height, 70)) for y in range(height))
        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
        data = base64.urlsafe_b64encode(png).decode().rstrip("=")
        client_id = str(uuid.uuid4()).upper()
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": args[2] if len(args) > 2 else "",
                                     "client_message_id": client_id,
                                     "attachments": [{"kind": "image", "filename": "gradient.png", "mime_type": "image/png", "data": data}]},
                   push_preview="Photo")
        print("photo", client_id, len(png))
    elif command == "voice":
        data = Path(args[2]).read_bytes()
        attachment = {"kind": "audio", "filename": Path(args[2]).name, "mime_type": "audio/mp4", "data": ""}
        info = await client._request(method="GET", path="/v1/server-info", body=b"", signed=False)
        if "encrypted-files" in info.get("capabilities", []) and "inline" not in args[3:]:
            attachment["blob"] = (await client.upload_encrypted_file(args[1], data)).as_payload()
        else:
            attachment["data"] = base64.urlsafe_b64encode(data).decode().rstrip("=")
        client_id = str(uuid.uuid4()).upper()
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": "", "client_message_id": client_id,
                                     "attachments": [attachment]}, push_preview="Voice message")
        print("voice", client_id, len(data), "blob" if "blob" in attachment else "inline")
    elif command == "location":
        lat, lon = round(float(args[2]), 5), round(float(args[3]), 5)
        location = {"latitude": lat, "longitude": lon, "accuracy_m": 25, "captured_at": int(time.time() * 1000)}
        location.update({key: value for key, value in zip(("title", "address"), args[4:6])})
        text = "\n".join([f"📍 {lat:.5f}, {lon:.5f} (±25 m)", *args[4:6]])
        client_id = str(uuid.uuid4()).upper()
        result = await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": text, "client_message_id": client_id,
                                              "attachments": [], "location": location},
                            push_preview="📍 " + (args[4] if len(args) > 4 else "Location"))
        print("location", client_id, result.get("server_sequence"), result["message_id"])
    elif command == "burst":
        for n in range(int(args[2])):
            await send(client, args[1], {"version": "v1", "kind": "tao-silence-message", "text": f"Burst message {n + 1}: " + "lorem ipsum " * (n % 7),
                                         "client_message_id": str(uuid.uuid4()).upper(), "attachments": []}, push="suppress")
        print("burst", args[2])
    elif command == "iam":
        await send(client, args[1], {"version": "v1", "kind": "tao-silence-iam", "display_name": args[2]}, push="suppress")
        print("iam")
    elif command == "inbox":
        inbox = await client.inbox()
        ids = []
        for item in inbox.get("messages", []):
            envelope = item["envelope"]
            plaintext = client.keys.decrypt_from_payload(EncryptedPayload(nonce=envelope["nonce"], ciphertext=envelope["ciphertext"]))
            try:
                payload = json.loads(plaintext)
            except ValueError:
                payload = None
            for attachment in (payload or {}).get("attachments", []) if isinstance(payload, dict) else []:
                blob = attachment.get("blob")
                data = await client.download_encrypted_file(FileBlob.from_payload(blob)) if blob else b64decode(attachment.get("data", ""))
                if len(args) > 1:
                    target = Path(args[1]) / f"{payload.get('client_message_id', envelope['message_id'])}-{Path(attachment.get('filename') or 'attachment').name}"
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(data)
                attachment["data"] = f"<{len(data)} bytes{' uploaded' if blob else ''}>"
                attachment.pop("blob", None)
            print(envelope["sender_account_id"][:8], envelope.get("push_behavior"), repr(envelope.get("push_preview")),
                  json.dumps(payload, ensure_ascii=False) if isinstance(payload, dict) else plaintext.decode())
            ids.append(envelope["message_id"])
        if ids:
            await client.ack(ids)
        print(len(ids), "envelopes")


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1:]))
