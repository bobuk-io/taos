"""Transport for server-trusted bots.

This client carries no private identity keys. Its message API authenticates with a bearer token
and exchanges *plaintext*: the server encrypts, signs and decrypts on the bot's behalf. File helpers
use fresh symmetric encryption but descriptors/keys traverse that server-trusted message API;
this is deliberately not end-to-end encrypted against the server.
"""

from __future__ import annotations

import asyncio
import json
import urllib.parse
from collections.abc import Sequence
from typing import TYPE_CHECKING, Any

from .client import _blocking_request_bytes
from .files import FileBlob, download_file, upload_file
from .protocol import b64encode, delete_messages_payload, json_bytes

if TYPE_CHECKING:
    from .app import Attachment

MAX_FILE_RECEIPT_BYTES = 4096


class _Unset:
    pass


_UNSET = _Unset()


class TaoBotTokenClient:
    def __init__(self, base_url: str, token: str, *, device_id: str = "server") -> None:
        self.base_url = base_url.rstrip("/")
        self.token = token
        self.device_id = device_id

    async def whoami(self) -> dict[str, Any]:
        return await self._request("GET", "/v1/bot-api/whoami")

    async def update_profile(
        self,
        display_name: str,
        avatar: dict[str, str] | None,
        *,
        accepts_calls: bool | None = None,
        notification_sound: str | None = None,
    ) -> dict[str, Any]:
        """``PUT /v1/bot-api/profile``; ``accepts_calls`` makes clients show the bot's call button,
        ``notification_sound`` is the sound its messages knock with ("" for the default) — omitted (None),
        each is left as it is."""
        payload: dict[str, Any] = {"display_name": display_name, "avatar": avatar}
        if accepts_calls is not None:
            payload["accepts_calls"] = accepts_calls
        if notification_sound is not None:
            payload["notification_sound"] = notification_sound
        return await self._request("PUT", "/v1/bot-api/profile", body=json_bytes(payload))

    async def send(
        self,
        recipient_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "recipient_account_id": recipient_account_id,
            "plaintext_b64": b64encode(plaintext),
        }
        if push_behavior is not None:
            payload["push_behavior"] = push_behavior
        # ``push_preview`` is retired (docs/protocol.md "Messages"): a push carries no text of the
        # message, so it is accepted here for older callers and never sent.
        del push_preview
        if push_image_url is not None:
            payload["push_image_url"] = push_image_url
        return await self._request(
            "POST", "/v1/bot-api/messages", body=json_bytes(payload)
        )

    async def delete_messages(
        self,
        peer_account_id: str,
        client_message_ids: Sequence[str],
        *,
        message_ids: Sequence[str] = (),
        file_ids: Sequence[str] = (),
    ) -> dict[str, Any]:
        """Delete messages of the chat with a subscriber for both sides
        (``POST /v1/bot-api/messages/delete``): the broker sends the ``tao-silence-delete``
        tombstone from the bot to the peer itself, then drops every stored copy and the files in
        ``file_ids``. ``message_ids`` are transport ids of messages that have no
        ``client_message_id``. Returns ``deleted_message_ids``, ``deleted_file_ids`` and
        ``refused_client_message_ids``."""
        return await self._request(
            "POST",
            "/v1/bot-api/messages/delete",
            body=json_bytes(
                delete_messages_payload(
                    peer_account_id=peer_account_id,
                    client_message_ids=client_message_ids,
                    message_ids=message_ids,
                    file_ids=file_ids,
                )
            ),
        )

    async def upload_encrypted_file(
        self, recipient_account_id: str, data: bytes
    ) -> FileBlob:
        """Encrypt an opaque blob — one file, or parts when it does not fit one (docs/protocol.md
        "Big files in parts"); token-mode message descriptors remain server-trusted."""

        async def upload(ciphertext: bytes) -> dict[str, Any]:
            return await self._request(
                "POST",
                "/v1/bot-api/files",
                body=json_bytes(
                    {
                        "recipient_account_id": recipient_account_id,
                        "ciphertext": b64encode(ciphertext),
                    }
                ),
                max_bytes=MAX_FILE_RECEIPT_BYTES,
            )

        return await upload_file(data, upload)

    async def publish_attachment(
        self,
        recipient_account_id: str,
        data: bytes,
        *,
        filename: str,
        mime_type: str,
        kind: str = "file",
        document_type: str | None = None,
    ) -> Attachment:
        """Publish lazily when advertised, otherwise preserve legacy inline payloads."""
        from .app import Attachment

        info = await self._request("GET", "/v1/server-info")
        if "encrypted-files" not in info.get("capabilities", []):
            return Attachment(
                kind=kind,
                filename=filename,
                mime_type=mime_type,
                data=data,
                document_type=document_type,
            )
        blob = await self.upload_encrypted_file(recipient_account_id, data)
        return Attachment(
            kind=kind,
            filename=filename,
            mime_type=mime_type,
            blob=blob,
            document_type=document_type,
        )

    async def download_encrypted_file(self, blob: FileBlob) -> bytes:
        """Explicit bearer fetch with encrypted digest, AEAD and plaintext size checks of the file
        or of each of its parts."""

        async def fetch(one: FileBlob) -> bytes:
            return await asyncio.to_thread(
                _blocking_request_bytes,
                f"{self.base_url}/v1/bot-api/files/{one.file_id}",
                "GET",
                b"",
                {"authorization": f"Bearer {self.token}"},
                one.size_bytes + 29,
            )

        return await download_file(blob, fetch)

    async def publish_mini_app(
        self, recipient_account_id: str, title: str, html: str, *, pinned: bool = False,
        icon: bytes | None = None, icon_mime_type: str = "image/png",
    ) -> dict[str, Any]:
        """Publish a server-hosted HTML Mini App instance for one subscribed account."""
        return await self._request(
            "POST",
            "/v1/bot-api/mini-apps",
            body=json_bytes(
                {
                    "recipient_account_id": recipient_account_id,
                    "title": title,
                    "html": html,
                    "pinned": pinned,
                    **({"icon": {"mime_type": icon_mime_type, "data_b64": b64encode(icon)}}
                       if icon is not None else {}),
                }
            ),
        )

    async def update_mini_app(
        self, instance_id: str, *, title: str | None = None,
        icon: bytes | None | _Unset = _UNSET, icon_mime_type: str = "image/png",
        html: str | None = None,
    ) -> dict[str, Any]:
        """Update owned app metadata/HTML without resetting its instance or state.

        Omit icon to preserve it, pass None to clear; html=None preserves the page.
        """
        payload: dict[str, Any] = {}
        if title is not None:
            payload["title"] = title
        if html is not None:
            payload["html"] = html
        if not isinstance(icon, _Unset):
            payload["icon"] = (
                {"mime_type": icon_mime_type, "data_b64": b64encode(icon)}
                if icon is not None else None
            )
        return await self._request(
            "PATCH", f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id, safe='')}",
            body=json_bytes(payload),
        )

    async def delete_mini_app(self, instance_id: str) -> dict[str, Any]:
        """Remove an owned instance and its events; invalidate existing launch buttons."""
        return await self._request(
            "DELETE", f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id, safe='')}"
        )

    async def mini_app_events(self, instance_id: str) -> dict[str, Any]:
        return await self._request(
            "GET", f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id)}/events"
        )

    async def ack_mini_app_events(
        self, instance_id: str, event_ids: list[str]
    ) -> dict[str, Any]:
        return await self._request(
            "POST",
            f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id)}/events/ack",
            body=json_bytes({"event_ids": event_ids}),
        )

    async def mini_app_event_stream(
        self, *, wait: float = 0, limit: int = 100
    ) -> dict[str, Any]:
        """The pending events of every Mini App instance this bot owns, oldest first, each with
        its ``instance_id``: ``{"events": [...]}`` (broker capability ``mini-apps-events``).

        ``limit`` is 1–100. With ``wait`` (0–30 seconds) an empty read is held until an event
        arrives, and is ``{"events": []}`` if none does. Events stay pending until
        :meth:`ack_mini_app_event_stream`.
        """
        # Plain decimals: the broker takes no exponent ("1e-05"), sign, NaN or infinity.
        query = f"?wait={wait:.3f}&limit={limit}"
        # The socket timeout must outlast the server's long-poll wait, or urllib aborts the request
        # before the server responds.
        return await self._request(
            "GET", "/v1/bot-api/mini-apps/events", query=query, timeout=wait + 10.0
        )

    async def ack_mini_app_event_stream(self, acks: list[dict[str, str]]) -> dict[str, Any]:
        """Acknowledge stream events by ``{"instance_id": ..., "event_id": ...}`` pair, up to 100
        across instances (an event is named by its instance and its id). Returns
        ``{"acked": [...]}``: the pairs this call acknowledged. A pair of another bot's or a removed
        instance, an unknown or an already acknowledged event is skipped, not an error."""
        return await self._request(
            "POST",
            "/v1/bot-api/mini-apps/events/ack",
            body=json_bytes({"acks": acks}),
        )

    async def mini_app_state(self, instance_id: str) -> dict[str, Any]:
        return await self._request(
            "GET", f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id)}/state"
        )

    async def set_mini_app_state(
        self, instance_id: str, state: dict[str, Any], *, expected_version: int
    ) -> dict[str, Any]:
        return await self._request(
            "PUT",
            f"/v1/bot-api/mini-apps/{urllib.parse.quote(instance_id)}/state",
            body=json_bytes({"state": state, "expected_version": expected_version}),
        )

    async def poll(
        self, *, cursor: str | None = None, wait: float = 25.0
    ) -> dict[str, Any]:
        query = f"?wait={wait}"
        if cursor:
            query += f"&cursor={urllib.parse.quote(cursor)}"
        # The socket timeout must outlast the server's long-poll wait, or urllib aborts the request
        # before the server responds.
        return await self._request(
            "GET", "/v1/bot-api/updates", query=query, timeout=wait + 10.0
        )

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        return await self._request(
            "POST",
            "/v1/bot-api/updates/ack",
            body=json_bytes({"message_ids": message_ids}),
        )

    async def broadcast(
        self,
        plaintext: bytes,
        *,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
    ) -> dict[str, Any]:
        """Fan a plaintext post out to every account that has added this bot (open consent). The
        server encrypts a copy per subscriber. Returns ``{recipient_count, message_ids}``."""
        payload: dict[str, Any] = {"plaintext_b64": b64encode(plaintext)}
        if push_behavior is not None:
            payload["push_behavior"] = push_behavior
        # ``push_preview`` is retired (docs/protocol.md "Messages"): a push carries no text of the
        # message, so it is accepted here for older callers and never sent.
        del push_preview
        if push_image_url is not None:
            payload["push_image_url"] = push_image_url
        return await self._request(
            "POST", "/v1/bot-api/broadcast", body=json_bytes(payload)
        )

    async def start_call(
        self, recipient_account_id: str, *, media: str = "audio"
    ) -> dict[str, Any]:
        """Ring an account that added this bot (``POST /v1/bot-api/calls``, docs/protocol.md
        "Calls"). The server makes the call id and key and seals the invite. Returns
        ``{call, livekit, key}``."""
        return await self._request(
            "POST",
            "/v1/bot-api/calls",
            body=json_bytes({"recipient_account_id": recipient_account_id, "media": media}),
        )

    async def answer_call(self, call_id: str) -> dict[str, Any]:
        """Take a call that rings for this bot. Returns ``{call, livekit, key}``."""
        return await self._request(
            "POST",
            f"/v1/bot-api/calls/{urllib.parse.quote(call_id, safe='')}/answer",
            body=json_bytes({}),
        )

    async def end_call(self, call_id: str, reason: str) -> dict[str, Any]:
        """End a call with ``declined``, ``busy``, ``cancelled``, ``hangup`` or ``failed``.
        Returns ``{call}``."""
        return await self._request(
            "POST",
            f"/v1/bot-api/calls/{urllib.parse.quote(call_id, safe='')}/end",
            body=json_bytes({"reason": reason}),
        )

    async def calls(self, *, after: int = 0, wait: float = 0) -> dict[str, Any]:
        """The bot's calls whose revision is above ``after``: ``{calls, cursor}``, where ``cursor``
        is the next ``after``. With ``wait`` (0–25 seconds) an empty read is held until a call
        changes. A call that rings for the bot carries its ``key``."""
        # Plain decimals: the broker takes no exponent, sign, NaN or infinity.
        query = f"?after={int(after)}&wait={wait:.3f}"
        # The socket timeout must outlast the server's long-poll wait.
        return await self._request(
            "GET", "/v1/bot-api/calls", query=query, timeout=wait + 10.0
        )

    async def server_info(self) -> dict[str, Any]:
        return await self._request("GET", "/v1/server-info")

    async def set_banner(self, viewer_account_id: str, plaintext: bytes) -> dict[str, Any]:
        raise NotImplementedError(
            "chat banners are not yet supported for server-trusted token bots"
        )

    async def _request(
        self,
        method: str,
        path: str,
        *,
        body: bytes = b"",
        query: str = "",
        timeout: float = 15.0,
        max_bytes: int | None = None,
    ) -> dict[str, Any]:
        headers = {
            "content-type": "application/json",
            "authorization": f"Bearer {self.token}",
        }
        return await asyncio.to_thread(
            _blocking_request,
            f"{self.base_url}{path}{query}",
            method,
            body,
            headers,
            timeout,
            max_bytes,
        )


def _blocking_request(
    url: str,
    method: str,
    body: bytes,
    headers: dict[str, str],
    timeout: float,
    max_bytes: int | None = None,
) -> dict[str, Any]:
    raw = _blocking_request_bytes(
        url,
        method,
        body,
        headers,
        None if max_bytes is None else max_bytes + 1,
        timeout,
    )
    if max_bytes is not None and len(raw) > max_bytes:
        raise ValueError("file upload response body too large")
    if not raw:
        return {}
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise TypeError(f"expected json object response, got {type(payload).__name__}")
    return payload
