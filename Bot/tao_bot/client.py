from __future__ import annotations

import asyncio
import json
import logging
import urllib.error
import urllib.request
from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from dataclasses import asdict
from typing import TYPE_CHECKING, Any

import websockets

from .crypto import AccountKeys
from .files import FileBlob, download_file, upload_file
from .rotation import key_chain_from_json, key_chain_problem
from .protocol import (
    BROKER_CLOCK,
    DELETION_KEY_RE,
    DEVICE_KEYS_V2_CAPABILITY,
    HOST_HEADER,
    REQUEST_V2_CAPABILITY,
    REQUEST_V3_CAPABILITY,
    SIGNER_ACCOUNT,
    SIGNER_DEVICE,
    request_origin,
    KeyBundle,
    MessageEnvelope,
    b64encode,
    delete_messages_payload,
    json_bytes,
)
from .transport import StaleConnectionError, keep_alive_handlers

if TYPE_CHECKING:
    from .app import Attachment, ContactCard
    from .calls import CallInfo
    from .group_chats import GroupsRevision

MAX_ERROR_BODY_BYTES = 64 * 1024

logger = logging.getLogger(__name__)


def clock_skew_server_time(error: BaseException) -> int | None:
    """The broker's time from ``400 {"error": "clock_skew", "server_time": N}`` (docs/protocol.md
    "The device's clock"), else None."""
    if not isinstance(error, TaoBotRequestError) or error.status != 400:
        return None
    payload = error.payload if isinstance(error.payload, dict) else {}
    server_time = payload.get("server_time")
    if payload.get("error") != "clock_skew" or not isinstance(server_time, int) or isinstance(server_time, bool):
        return None
    return server_time


def take_clock_skew(error: BaseException) -> bool:
    """Whether ``error`` was the broker's ``clock_skew``; if so the library's clock follows the
    broker's from now on (``BROKER_CLOCK``), and the caller signs again once."""
    server_time = clock_skew_server_time(error)
    if server_time is None:
        return False
    offset = BROKER_CLOCK.set_from_server_time(server_time)
    logger.warning(
        "this machine's clock is %+d s off the broker's; signing with the broker's time", -offset
    )
    return True


class _RejectAuthenticatedRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> None:
        # Credentials belong to exactly the requested URL, even on same-origin redirects.
        return None


# One opener for every authenticated request: its connections are kept alive between them (transport.py),
# and its ssl context, which reads and parses the whole CA bundle (~15 ms of CPU), is made once.
# It is built again only when build_opener itself is another (a test's transport).
_authenticated_opener_cache: tuple[Any, urllib.request.OpenerDirector] | None = None


def _authenticated_opener() -> urllib.request.OpenerDirector:
    global _authenticated_opener_cache
    build = urllib.request.build_opener
    cached = _authenticated_opener_cache
    if cached is None or cached[0] is not build:
        opener = build(_RejectAuthenticatedRedirects(), *keep_alive_handlers())
        cached = _authenticated_opener_cache = (build, opener)
    return cached[1]


class TaoBotRequestError(RuntimeError):
    """The broker answered with an HTTP error. ``status`` is the HTTP code and ``payload`` the
    decoded ``{"error": ...}`` body. Still a ``RuntimeError`` with the same message as before."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(f"request failed with HTTP {status}: {payload}")
        self.status = status
        self.payload = payload


class RegistrationRefused(TaoBotRequestError):
    """``POST /v1/accounts`` answered ``403 invite_required`` or ``403 invite_invalid``: the broker
    registers only by invitation (docs/protocol.md "Invites") and the bot had neither the operator's
    token (``admin_token`` / ``TAO_ADMIN_TOKEN``) nor a working invitation code (``invite_code`` /
    ``TAO_INVITE_CODE``). Trying again does not help until the configuration changes."""


REGISTRATION_REFUSALS = frozenset({"invite_required", "invite_invalid"})


class DelegationRequired(TaoBotRequestError):
    """``POST /v1/delegated-messages`` answered ``403 delegation_required``: the account has not let
    this bot write its own side of their chat (or revoked that). Fall back to a normal bot message."""


class Blocked(TaoBotRequestError):
    """``403 blocked``: the account the request reaches blocks this bot (docs/protocol.md
    "Blocking"). Final: the library neither retries it nor counts it as an error of the bot; what
    triggered it is acknowledged and the bot goes on."""


class RecipientFrozen(Blocked):
    """``403 account_frozen`` naming another account: the server admin switched off the account the
    request reaches (docs/protocol.md "Frozen accounts"). Final, and handled as ``Blocked`` is (it is
    one): not retried, not an error of the bot; what triggered it is acknowledged and the bot goes
    on. ``account_id`` is the frozen account."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(status, payload)
        account_id = payload.get("account_id") if isinstance(payload, dict) else None
        self.account_id = account_id if isinstance(account_id, str) else None


class LockedOut(TaoBotRequestError):
    """The broker refuses whatever this bot signs from now on: its device was wiped
    (``DeviceWiped``) or its account frozen (``AccountFrozen``). The bot stops with it."""


class DeviceWiped(LockedOut):
    """``403 device_wiped``, or the live socket's ``{"type": "wipe"}`` frame: the server admin or
    the account ordered this bot's device to erase itself (docs/protocol.md "Remote wipe"). The
    broker refuses everything this device signs from now on. The bot stops with this error: it
    acknowledges nothing and leaves its state file, which belongs to its operator, as it is. To run
    again it needs a new device id."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(status, payload)
        by = payload.get("by") if isinstance(payload, dict) else None
        self.by = by if isinstance(by, str) else None
        self.args = (
            f"this bot's device was wiped by order of the {self.by or 'server'}"
            " (403 device_wiped): it stops; run it again with a new device id",
        )


class AccountFrozen(LockedOut):
    """``403 account_frozen`` naming this bot's own account, or the live socket's
    ``{"type": "account_frozen"}`` frame: the server admin switched the bot's account off
    (docs/protocol.md "Frozen accounts"). The broker refuses whatever the bot signs until the admin
    unfreezes it. The bot stops with this error, as on a wipe: it acknowledges nothing and leaves its
    state file as it is, so started again once the account is unfrozen it carries on where it was."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(status, payload)
        account_id = payload.get("account_id") if isinstance(payload, dict) else None
        self.account_id = account_id if isinstance(account_id, str) else None
        self.args = (
            "this bot's account was switched off by the server's administrator"
            " (403 account_frozen): it stops; start it again once the account is unfrozen",
        )


class KeysReissued(LockedOut):
    """``401 key_rotated``: the account this bot signs as reissued its keys from another device
    (docs/protocol.md "Key rotation and device keys"), and the broker refuses the keys the bot holds.
    A bot keeps a single device, so its keys change only where someone else holds them: it does not
    take a package (``AccountKeys.install_key_package`` and ``TaoBotClient.register_device_key`` are
    there for code that does), stops with this error and leaves its state file as it is. To run
    again it needs the account's new keys.

    A broker with ``signed-orders`` sends the account's ``key_chain`` too (docs/protocol.md "Signed
    orders"): ``proven_for`` says whether it proves a rotation past the keys the bot holds. Either
    way the bot only stops — it erases nothing — so an unproven one is just named in the message."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(status, payload)
        generation = payload.get("key_generation") if isinstance(payload, dict) else None
        self.key_generation = generation if type(generation) is int else None
        chain = key_chain_from_json(payload.get("key_chain") if isinstance(payload, dict) else None)
        self.key_chain = chain or []
        self.args = (
            "this bot's account reissued its keys elsewhere (401 key_rotated):"
            " the keys it holds are refused; it stops"
            + ("" if self.key_chain else " (the broker sent no key chain to prove it)"),
        )

    def proven_for(self, account_id: str, signing_public_key: str, key_generation: int) -> bool:
        """Whether ``key_chain`` holds for ``account_id`` and goes on, past ``key_generation``, from
        ``signing_public_key``, the key this bot holds (``orders.key_rotated_proven``)."""
        from .orders import key_rotated_proven

        return key_rotated_proven(
            account_id, signing_public_key, key_generation, [], [record.as_json() for record in self.key_chain]
        )


class WrongHost(LockedOut):
    """``401 wrong_host`` (docs/protocol.md "Request canon v3"): the broker does not answer for the
    origin this bot signed its requests for — the bot reaches it under an address that is neither its
    ``public_url`` nor one of its ``TAO_REQUEST_HOST_ALIASES``. The library never signs for another
    host by itself: the bot stops, and its operator points it at ``public_url`` or adds the origin to
    the broker's aliases."""

    def __init__(self, status: int, payload: Any, signed_host: str | None = None) -> None:
        super().__init__(status, payload)
        public_url = payload.get("public_url") if isinstance(payload, dict) else None
        self.public_url = public_url if isinstance(public_url, str) else None
        self.signed_host = signed_host
        broker = f"the broker's public_url is {self.public_url}" if self.public_url else "the broker has no public_url"
        self.args = (
            f"the broker refused requests signed for {signed_host or 'this address'} (401 wrong_host);"
            f" {broker}: point the bot at the broker's public_url, or add {signed_host or 'this origin'}"
            " to the broker's TAO_REQUEST_HOST_ALIASES",
        )


class DeviceKeyBound(LockedOut):
    """``409 device_key_bound``, or a claim of its own device id that its own request key cannot
    answer (docs/protocol.md "Device request keys"): another installation bound this bot's device id
    first — someone with the account's keys. The bot stops and leaves its state file as it is; to
    run again it needs a new device id (and the account's keys reissued)."""

    def __init__(self, status: int, payload: Any) -> None:
        super().__init__(status, payload)
        self.args = (
            f"this bot's device id is bound to another installation's request key (HTTP {status}"
            f" {payload.get('error') if isinstance(payload, dict) else payload}): it stops; someone"
            " else may hold this account's keys — run it again with a new device id",
        )


def _error_name(error: TaoBotRequestError) -> str | None:
    """The ``error`` of the broker's ``{"error": ...}`` body, if any."""
    name = error.payload.get("error") if isinstance(error.payload, dict) else None
    return name if isinstance(name, str) else None


def request_error(
    status: int, payload: Any, own_account_id: str | None = None, signed_host: str | None = None
) -> TaoBotRequestError:
    """The error for an HTTP failure: ``Blocked`` for ``403 blocked``, ``DeviceWiped`` for
    ``403 device_wiped``, for ``403 account_frozen`` ``AccountFrozen`` when it names
    ``own_account_id`` (the signer of the request; a signed request without a name counts as its
    own) and ``RecipientFrozen`` otherwise, else ``TaoBotRequestError``. ``own_account_id`` is
    ``None`` for a token bot's request: the broker never freezes a server-trusted bot."""
    error = payload.get("error") if isinstance(payload, dict) else None
    if status == 403 and error == "blocked":
        return Blocked(status, payload)
    if status == 403 and error == "device_wiped":
        return DeviceWiped(status, payload)
    if status == 401 and error == "key_rotated":
        return KeysReissued(status, payload)
    if status == 401 and error == "wrong_host":
        return WrongHost(status, payload, signed_host)
    if status == 409 and error == "device_key_bound":
        return DeviceKeyBound(status, payload)
    if status == 403 and error == "account_frozen":
        frozen = payload.get("account_id")
        if own_account_id is not None and frozen in (None, own_account_id):
            return AccountFrozen(status, payload)
        return RecipientFrozen(status, payload)
    return TaoBotRequestError(status, payload)


class TaoBotClient:
    def __init__(
        self,
        base_url: str,
        keys: AccountKeys,
        device_id: str,
        *,
        admin_token: str | None = None,
        invite_code: str | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.keys = keys
        self.device_id = device_id
        # How the bot registers with a broker that takes new accounts only by invitation
        # (docs/protocol.md "Invites"): the operator's token, sent only with POST /v1/accounts, or
        # an invitation code. Either is harmless on an open broker; neither matters once the account
        # exists (409 comes first).
        self.admin_token = admin_token or None
        self.invite_code = invite_code or None
        # docs/protocol.md "Request canon v2": whether the broker lists `request-v2`, once known.
        self._signs_v2: bool | None = None
        # docs/protocol.md "Request canon v3", "Device request keys": whether the broker lists
        # `request-v3` and `device-keys-v2`, once known; the origin canon v3 names (the configured
        # address, normalized); and whether this device's request key is bound there.
        self._signs_v3 = False
        self.device_keys_v2 = False
        self.origin = request_origin(self.base_url)
        self.request_key_bound = False
        # Called whenever `request_key_bound` changes, so the bot's state file follows it.
        self.on_binding_change: Callable[[], None] | None = None

    async def _can_sign_as_device(self) -> bool:
        """Whether canon v3 is there to sign with. A client made from a state file for one request
        never read ``server_info()`` and signed v1 with the account's key: it reads it now."""
        if not self._signs_v3:
            await self.server_info()
        return self._signs_v3 and self.origin is not None

    async def _uses_request_v2(self) -> bool:
        """Whether requests are signed with the v2 canon: once ``server_info()`` saw the broker list
        ``request-v2`` (the bot reads it as it starts). Until then v1, which every broker takes."""
        return bool(self._signs_v2)

    def binding(self) -> dict[str, str] | None:
        """What the state file keeps of the binding: the origin, account and device it holds for;
        None while the request key is not bound."""
        if not self.request_key_bound or self.origin is None:
            return None
        return {"origin": self.origin, "account_id": self.keys.account_id, "device_id": self.device_id}

    def restore_binding(self, value: Any) -> None:
        """The binding the state file kept: taken only when it is for this origin, account and device."""
        self.request_key_bound = bool(
            isinstance(value, dict)
            and self.keys.request_private_key is not None
            and value.get("origin") == self.origin
            and value.get("account_id") == self.keys.account_id
            and value.get("device_id") == self.device_id
        )

    def _set_bound(self, bound: bool) -> None:
        bound = bound and self.keys.request_private_key is not None
        if bound == self.request_key_bound:
            return
        self.request_key_bound = bound
        if self.on_binding_change is not None:
            self.on_binding_change()

    def _signer_for(self, method: str, path: str) -> str:
        """``device`` once this device's request key is bound; the account's key before that, and
        always for ``POST /v1/devices`` (docs/client.md "Device request keys")."""
        if method == "POST" and path == "/v1/devices":
            return SIGNER_ACCOUNT
        if self.request_key_bound and self.keys.request_private_key is not None:
            return SIGNER_DEVICE
        return SIGNER_ACCOUNT

    async def _sign(
        self, *, method: str, path: str, body: bytes, query: str = "", signer: str | None = None
    ) -> dict[str, str]:
        """Signature headers for a request to ``path`` + ``query`` (``""`` or ``"?a=1&b=2"``, as it
        goes on the URL): canon v3 when the broker lists ``request-v3``, else v2 or v1."""
        if self._signs_v3 and self.origin is not None:
            return self.keys.sign_request(
                method=method,
                path=path,
                body=body,
                device_id=self.device_id,
                query=query.removeprefix("?"),
                host=self.origin,
                signer=signer or self._signer_for(method, path),
            ).headers()
        signed_query = query.removeprefix("?") if await self._uses_request_v2() else None
        return self.keys.sign_request(
            method=method, path=path, body=body, device_id=self.device_id, query=signed_query
        ).headers()

    async def register_account(self, display_name: str | None) -> dict[str, Any]:
        """``POST /v1/accounts``. Raises :class:`RegistrationRefused` when the broker wants an
        invitation the bot does not have, and ``TaoBotRequestError`` 409 when the account exists."""
        payload: dict[str, Any] = json.loads(self.keys.registration(display_name).as_json())
        if self.invite_code:
            payload["invite_code"] = self.invite_code
        extra: dict[str, Any] = {}
        if self.admin_token:
            extra["headers"] = {"x-tao-admin-token": self.admin_token}
        try:
            return await self._request(
                method="POST",
                path="/v1/accounts",
                body=json_bytes(payload),
                signed=False,
                **extra,
            )
        except TaoBotRequestError as error:
            refusal = error.payload.get("error") if isinstance(error.payload, dict) else None
            if error.status == 403 and refusal in REGISTRATION_REFUSALS:
                raise RegistrationRefused(error.status, error.payload) from error
            raise

    async def register_device(self, label: str) -> dict[str, Any]:
        """``POST /v1/devices``, signed with the account's key. With a broker that lists
        ``device-keys-v2`` it carries this device's certificate v2, which binds its request key
        (docs/protocol.md "Device request keys"); store the keys before calling it."""
        payload: dict[str, Any] = {"device_id": self.device_id, "label": label}
        if self.device_keys_v2:
            payload["device_key"] = self.keys.device_key_certificate_v2(self.device_id)
        answer = await self._signed_json(method="POST", path="/v1/devices", payload=payload)
        if self.device_keys_v2:
            self._set_bound(True)
        return answer

    async def register_device_key(self) -> dict[str, Any]:
        """``PUT /v1/devices/{device_id}/key`` with this device's certificate v2 under the account's
        current keys (docs/client.md "Device request keys"): signed with the request key once it is
        bound, else with the account's — the claim. Sent at every start, and after the account's keys
        changed (recertifying). Raises ``DeviceKeyBound`` when another installation bound this id."""
        answer = await self._signed_json(
            method="PUT",
            path=f"/v1/devices/{self.device_id}/key",
            payload={"device_key": self.keys.device_key_certificate_v2(self.device_id)},
        )
        self._set_bound(True)
        return answer

    async def register_identity(
        self,
        display_name: str | None,
        device_label: str,
        avatar: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        await self.register_account(display_name)
        await self.register_device(device_label)
        return await self.update_account_profile(display_name, avatar)

    async def update_account_profile(
        self,
        display_name: str | None,
        avatar: dict[str, str] | None,
        *,
        accepts_calls: bool | None = None,
        notification_sound: str | None = None,
    ) -> dict[str, Any]:
        # Every account this library drives is automated: saying so makes it a bot in the roster of
        # everyone who talks to it (bot chrome, `quiet`, delegated self-sync — docs/protocol.md).
        # `accepts_calls` makes clients show its call button; `notification_sound` is the sound its
        # messages knock with ("" for the default) — omitted (None), each is left as it is.
        payload: dict[str, Any] = {"display_name": display_name, "avatar": avatar, "kind": "bot"}
        if accepts_calls is not None:
            payload["accepts_calls"] = accepts_calls
        if notification_sound is not None:
            payload["notification_sound"] = notification_sound
        return await self._signed_json(
            method="PUT", path="/v1/accounts/me/profile", payload=payload
        )

    async def update_account_keys(self, bundle: KeyBundle) -> dict[str, Any]:
        """``PUT /v1/accounts/me/keys`` (docs/protocol.md "Key bundle v2"): the account's checkable
        signature over its own keys, for an account registered before the bundle existed."""
        return await self._signed_json(
            method="PUT",
            path="/v1/accounts/me/keys",
            payload={"key_bundle": asdict(bundle)},
        )

    async def set_avatar_video(self, data: bytes) -> dict[str, Any]:
        """The account's video avatar (docs/protocol.md "Video avatars"): an MP4 of at most 4 MiB."""
        return await self._signed_json(
            method="PUT",
            path="/v1/accounts/me/avatar-video",
            payload={"mime_type": "video/mp4", "data": b64encode(data)},
        )

    async def delete_avatar_video(self) -> dict[str, Any]:
        return await self._request(
            method="DELETE",
            path="/v1/accounts/me/avatar-video",
            body=b"",
            signed=True,
        )

    async def account_public(self, account_id: str) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/accounts/{account_id}",
            body=b"",
            signed=True,
        )

    async def account_contact_card(
        self,
        account_id: str,
        *,
        display_name: str | None = None,
        kind: str | None = None,
    ) -> ContactCard:
        """A contact card (docs/protocol.md "Contact Cards") for ``account_id`` from
        ``GET /v1/accounts/{id}``: its public keys, and its profile name and kind unless given."""
        from .app import ContactCard

        account = await self.account_public(account_id)
        signing_public_key = account.get("signing_public_key")
        encryption_public_key = account.get("encryption_public_key")
        chain = key_chain_from_json(account.get("key_chain"))
        if not (
            isinstance(signing_public_key, str)
            and isinstance(encryption_public_key, str)
            and encryption_public_key
            and chain is not None
            and key_chain_problem(account_id, chain, signing_public_key, encryption_public_key) is None
        ):
            raise ValueError(f"broker returned no usable keys for account {account_id}")
        name = display_name if display_name is not None else account.get("display_name")
        card_kind = kind if kind is not None else account.get("kind")
        return ContactCard(
            account_id=account_id,
            display_name=name if isinstance(name, str) else "",
            kind=card_kind if card_kind in ("person", "bot") else None,
            signing_public_key=signing_public_key,
            encryption_public_key=encryption_public_key,
        )

    async def request_subscription(self, target_account_id: str) -> dict[str, Any]:
        return await self._signed_json(
            method="POST",
            path="/v1/subscriptions/request",
            payload={"target_account_id": target_account_id},
        )

    async def pending_subscriptions(self) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path="/v1/subscriptions/pending",
            body=b"",
            signed=True,
        )

    async def presence(self, account_id: str) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/presence/{account_id}",
            body=b"",
            signed=True,
        )

    async def accept_subscription(self, requester_account_id: str) -> dict[str, Any]:
        return await self._signed_json(
            method="POST",
            path="/v1/subscriptions/accept",
            payload={"requester_account_id": requester_account_id},
        )

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        # docs/protocol.md "Retired keys": what a retired key signed goes signed by the current one.
        envelope = self.keys.signed_by_current_key(envelope)
        return await self._request(
            method="POST",
            path="/v1/messages",
            body=envelope.as_json(),
            signed=True,
        )

    async def send_saved_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        """Persist an own-to-own envelope, not an ordinary prunable self-sync copy."""
        if (
            envelope.sender_account_id != self.keys.account_id
            or envelope.recipient_account_id != self.keys.account_id
            or envelope.sender_device_id != self.device_id
        ):
            raise ValueError("saved envelope must belong to this account and device")
        envelope = self.keys.signed_by_current_key(envelope)
        return await self._request(
            method="POST",
            path="/v1/saved-messages",
            body=envelope.as_json(),
            signed=True,
        )

    async def save_message(
        self, text: str, *, attachments: tuple[Attachment, ...] = ()
    ) -> dict[str, Any]:
        from .app import delegated_sync_plaintext

        plaintext = delegated_sync_plaintext(
            text, chat_account_id=self.keys.account_id, attachments=attachments
        )
        envelope = self.keys.message_envelope(
            sender_device_id=self.device_id,
            recipient_account_id=self.keys.account_id,
            recipient_encryption_public_key=self.keys.encryption_public_key,
            plaintext=plaintext,
            push_behavior="suppress",
        )
        return await self.send_saved_message(envelope)

    async def upload_encrypted_file(
        self, recipient_account_id: str, data: bytes
    ) -> FileBlob:
        """Encrypt with a fresh AES-256-GCM key and upload only combined ciphertext: one file, or
        parts of at most 64 MiB each when it does not fit one (docs/protocol.md "Big files in
        parts")."""

        async def upload(ciphertext: bytes) -> dict[str, Any]:
            return await self._signed_json(
                method="POST",
                path="/v1/files",
                payload={
                    "recipient_account_id": recipient_account_id,
                    "ciphertext": b64encode(ciphertext),
                },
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
        """Use lazy encrypted hosting when advertised; older brokers keep inline compatibility."""
        from .app import Attachment

        info = await self._request(
            method="GET", path="/v1/server-info", body=b"", signed=False
        )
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

    async def upload_group_file(self, group_id: str, data: bytes) -> FileBlob:
        """A group file (docs/protocol.md "Group files"): encrypted with a fresh key and uploaded
        **once** for every member of ``group_id``; the key travels only inside each member's sealed
        copy. The bot must be a member of the group, which must not be archived. A file bigger than
        one upload goes in parts, each a group file (docs/protocol.md "Big files in parts")."""

        async def upload(ciphertext: bytes) -> dict[str, Any]:
            return await self._signed_json(
                method="POST",
                path="/v1/files",
                payload={"chat_id": group_id, "ciphertext": b64encode(ciphertext)},
            )

        return await upload_file(data, upload)

    async def groups(self) -> dict[str, Any]:
        """``GET /v1/groups`` (docs/protocol.md "Reading groups"): ``revision`` (the account's
        groups revision), ``admin``, ``manager`` and ``groups`` — every group the account is or was
        in, each with its latest ``document``, the ``leaves`` against it, the ``members`` (names and
        keys, a hint) and ``after_sequence``. Check each document before trusting it
        (``tao_bot.groups.group_document_decision``)."""
        return await self._request(method="GET", path="/v1/groups", body=b"", signed=True)

    async def group(self, group_id: str) -> dict[str, Any]:
        """``GET /v1/groups/{group_id}``: one group, as ``groups()`` lists it."""
        return await self._request(
            method="GET", path=f"/v1/groups/{_group_id(group_id)}", body=b"", signed=True
        )

    async def group_revisions(self, group_id: str) -> dict[str, Any]:
        """``GET /v1/groups/{group_id}/revisions``: every revision and leave statement the account
        may see, oldest first, each with its ``after_sequence``."""
        return await self._request(
            method="GET",
            path=f"/v1/groups/{_group_id(group_id)}/revisions",
            body=b"",
            signed=True,
        )

    async def send_group_message(
        self, group_id: str, copies: Sequence[MessageEnvelope]
    ) -> dict[str, Any]:
        """``POST /v1/groups/{group_id}/messages`` (docs/protocol.md "Writing to a group"): the
        copies of one message, 1 to 1,000 per request, each sealed for its recipient with
        ``chat_id`` the group's id. Answers ``accepted``, ``rejected`` and
        ``missing_account_ids``."""
        if not 1 <= len(copies) <= 1000:
            raise ValueError("a group send carries 1 to 1000 copies")
        copies = [self.keys.signed_by_current_key(copy) for copy in copies]
        body = b'{"copies":[' + b",".join(copy.as_json() for copy in copies) + b"]}"
        return await self._request(
            method="POST",
            path=f"/v1/groups/{_group_id(group_id)}/messages",
            body=body,
            signed=True,
        )

    async def add_file_reader(self, file_id: str, account_id: str) -> dict[str, Any]:
        return await self._request(
            method="POST",
            path=f"/v1/files/{file_id}/readers",
            body=json_bytes({"account_id": account_id}),
            signed=True,
        )

    async def get_file_vault(self) -> dict[str, Any]:
        return await self._request(
            method="GET", path="/v1/accounts/me/file-vault", body=b"", signed=True
        )

    async def set_file_vault(self, enabled: bool) -> dict[str, Any]:
        if type(enabled) is not bool:
            raise TypeError("enabled must be a bool")
        return await self._request(
            method="PUT",
            path="/v1/accounts/me/file-vault",
            body=json_bytes({"enabled": enabled}),
            signed=True,
        )

    async def download_encrypted_file(self, blob: FileBlob) -> bytes:
        """Explicit on-demand fetch; verifies encrypted digest, AEAD tag and plaintext size of the
        file or of each of its parts."""

        async def fetch(one: FileBlob) -> bytes:
            # Every attempt is signed afresh: the broker refuses a nonce it has seen.
            path = f"/v1/files/{one.file_id}"
            headers = await self._sign(method="GET", path=path, body=b"")
            return await asyncio.to_thread(
                _blocking_request_bytes,
                f"{self.base_url}{path}",
                "GET",
                b"",
                headers,
                one.size_bytes + 29,
            )

        return await download_file(blob, fetch)

    async def send_delegated_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        """Post a delegated self-sync envelope (``AccountKeys.delegated_sync_envelope``) into the
        granting account's own side of its chat with this bot. Raises :class:`DelegationRequired`
        when the account has not granted this bot ``self-sync``."""
        envelope = self.keys.signed_by_current_key(envelope)
        try:
            return await self._request(
                method="POST",
                path="/v1/delegated-messages",
                body=envelope.as_json(),
                signed=True,
            )
        except TaoBotRequestError as error:
            if error.status == 403 and _is_delegation_required(error.payload):
                raise DelegationRequired(error.status, error.payload) from error
            raise

    async def delete_messages(
        self,
        *,
        peer_account_id: str | None = None,
        chat_id: str | None = None,
        client_message_ids: Sequence[str] = (),
        message_ids: Sequence[str] = (),
        file_ids: Sequence[str] = (),
    ) -> dict[str, Any]:
        """``POST /v1/messages/delete`` (docs/protocol.md "Deleting Messages"): the broker drops
        every stored copy of the messages — both sides, reactions, edits and stream chunks — and the
        encrypted files in ``file_ids``. Name the chat with ``peer_account_id`` (your own id for
        Saved Messages) or ``chat_id="we"``; ``message_ids`` are transport ids of messages that have
        no ``client_message_id``. Send the ``tao-silence-delete`` tombstone first
        (``TaoBotApp.delete_messages`` does both). Returns ``deleted_message_ids``,
        ``deleted_file_ids`` and ``refused_client_message_ids``."""
        return await self._signed_json(
            method="POST",
            path="/v1/messages/delete",
            payload=delete_messages_payload(
                peer_account_id=peer_account_id,
                chat_id=chat_id,
                client_message_ids=client_message_ids,
                message_ids=message_ids,
                file_ids=file_ids,
            ),
        )

    async def inbox(self) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/inbox/{self.device_id}",
            body=b"",
            signed=True,
        )

    async def history(
        self,
        *,
        limit: int = 200,
        before: int | None = None,
        before_sequence: int | None = None,
    ) -> dict[str, Any]:
        query = f"?limit={limit}"
        if before_sequence is not None:
            query += f"&before_sequence={before_sequence}"
        elif before is not None:
            query += f"&before={before}"
        return await self._request(
            method="GET",
            path=f"/v1/history/{self.device_id}",
            body=b"",
            signed=True,
            query=query,
        )

    async def history_around(
        self, message_id: str, *, limit: int = 200
    ) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/history/{self.device_id}/around/{message_id}",
            body=b"",
            signed=True,
            query=f"?limit={limit}",
        )

    async def chat_pins(self, peer_account_id: str) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/chats/{peer_account_id}/pins",
            body=b"",
            signed=True,
        )

    async def pin_message(
        self,
        peer_account_id: str,
        *,
        client_message_id: str | None = None,
        transport_message_id: str | None = None,
    ) -> dict[str, Any]:
        return await self._signed_json(
            method="POST",
            path=f"/v1/chats/{peer_account_id}/pins",
            payload={
                "message_ref": {
                    "client_message_id": client_message_id,
                    "transport_message_id": transport_message_id,
                }
            },
        )

    async def unpin_message(self, peer_account_id: str, pin_id: str) -> dict[str, Any]:
        return await self._request(
            method="DELETE",
            path=f"/v1/chats/{peer_account_id}/pins/{pin_id}",
            body=b"",
            signed=True,
        )

    async def chat_banner(self, bot_account_id: str) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/chats/{bot_account_id}/banner",
            body=b"",
            signed=True,
        )

    async def bot_chat_banner(self, viewer_account_id: str) -> dict[str, Any]:
        return await self._request(
            method="GET",
            path=f"/v1/bot/chats/{viewer_account_id}/banner",
            body=b"",
            signed=True,
        )

    async def set_bot_chat_banner(
        self,
        viewer_account_id: str,
        envelope: MessageEnvelope,
    ) -> dict[str, Any]:
        return await self._request(
            method="PUT",
            path=f"/v1/bot/chats/{viewer_account_id}/banner",
            body=envelope.as_json(),
            signed=True,
        )

    async def clear_bot_chat_banner(self, viewer_account_id: str) -> dict[str, Any]:
        return await self._request(
            method="DELETE",
            path=f"/v1/bot/chats/{viewer_account_id}/banner",
            body=b"",
            signed=True,
        )

    async def live_ticket(self) -> dict[str, Any]:
        return await self._signed_json(
            method="POST",
            path="/v1/live-tickets",
            payload={},
        )

    async def live_deliveries(
        self,
        *,
        calls: bool = False,
        connected: Callable[[], Awaitable[None]] | None = None,
        groups: bool = False,
    ) -> AsyncIterator[MessageEnvelope | CallInfo | GroupsRevision]:
        """The signed live socket: each envelope as it arrives, and with ``calls`` (the socket is
        opened with ``?calls=1``, docs/protocol.md "Calls") a ``CallInfo`` for every change of a
        call of this account, starting with the calls there are as the socket opens; with
        ``groups`` (``?groups=1``, docs/protocol.md "When groups change") a ``GroupsRevision``
        whenever the account's groups change, and once as it opens. A frame of a type this library
        does not know is skipped. ``connected`` is awaited once the socket is open, before any
        frame is read — the moment to read the inbox for what arrived while there was no socket,
        since the broker replays nothing on connect."""
        from .calls import CallInfo
        from .group_chats import GroupsRevision

        path = f"/v1/live/{self.device_id}"
        flags = [name for name, on in (("calls", calls), ("groups", groups)) if on]
        query = "?" + "&".join(f"{name}=1" for name in flags) if flags else ""
        url = self._websocket_url(path) + query
        # The v2 canon signs the query too (docs/protocol.md "Request canon v2").
        signed_headers = await self._sign(method="GET", path=path, body=b"", query=query)
        # Attachments travel inline in the envelope, so a delivery frame has no size bound.
        try:
            async with websockets.connect(
                url, additional_headers=signed_headers, max_size=None
            ) as socket:
                if connected is not None:
                    await connected()
                async for raw in socket:
                    if not isinstance(raw, str):
                        continue
                    payload = json.loads(raw)
                    if not isinstance(payload, dict):
                        continue
                    # Envelope frames have no `type`.
                    if "type" in payload:
                        if payload["type"] == "wipe":
                            raise DeviceWiped(
                                403, {"error": "device_wiped", "by": payload.get("by")}
                            )
                        if payload["type"] == "account_frozen":
                            raise AccountFrozen(
                                403,
                                {"error": "account_frozen", "account_id": self.keys.account_id},
                            )
                        if payload["type"] == "call" and (
                            info := CallInfo.from_payload(payload.get("call"))
                        ):
                            yield info
                        if payload["type"] == "groups" and (
                            change := GroupsRevision.from_payload(payload)
                        ):
                            yield change
                        continue
                    yield message_envelope_from_payload(payload)
        except websockets.exceptions.InvalidStatus as error:
            # A refused handshake has no body to read: a signed request says whether this device
            # was wiped or its account frozen (403: it raises DeviceWiped or AccountFrozen then),
            # or the account reissued its keys elsewhere (401 key_rotated, docs/protocol.md "Key
            # rotation and device keys": the broker closes the socket on a rotation and refuses
            # the handshake after it; it raises KeysReissued then); otherwise the handshake's error
            # stands.
            if error.response.status_code in (401, 403):
                await self.devices()
            raise

    async def devices(self) -> dict[str, Any]:
        """``GET /v1/devices`` (docs/protocol.md "Remote wipe"): this account's devices."""
        return await self._request(method="GET", path="/v1/devices", body=b"", signed=True)

    async def live_envelopes(self) -> AsyncIterator[MessageEnvelope]:
        async for item in self.live_deliveries():
            if isinstance(item, MessageEnvelope):
                yield item

    async def start_call(
        self, call_id: str, invite: MessageEnvelope, *, media: str = "audio"
    ) -> dict[str, Any]:
        """``POST /v1/calls`` (docs/protocol.md "Calls"): ring the invite's recipient. ``invite`` is
        the sealed ``tao-silence-call`` envelope from this device. Returns ``{call, livekit}``."""
        return await self._signed_json(
            method="POST",
            path="/v1/calls",
            payload={
                "call_id": _call_id(call_id),
                "media": media,
                "invite": json.loads(invite.as_json()),
            },
        )

    async def answer_call(self, call_id: str) -> dict[str, Any]:
        """``POST /v1/calls/{call_id}/answer``: this device takes a call that rings. Returns
        ``{call, livekit}``."""
        return await self._signed_json(
            method="POST", path=f"/v1/calls/{_call_id(call_id)}/answer", payload={}
        )

    async def end_call(self, call_id: str, reason: str) -> dict[str, Any]:
        """``POST /v1/calls/{call_id}/end`` with ``declined``, ``busy``, ``cancelled``, ``hangup``
        or ``failed``. Returns ``{call}``."""
        return await self._signed_json(
            method="POST",
            path=f"/v1/calls/{_call_id(call_id)}/end",
            payload={"reason": reason},
        )

    async def calls(self) -> dict[str, Any]:
        """``GET /v1/calls``: the calls of this account that ring or talk, and the ones that ended
        less than a minute ago."""
        return await self._request(method="GET", path="/v1/calls", body=b"", signed=True)

    async def server_info(self) -> dict[str, Any]:
        """``GET /v1/server-info``; it also sets the library's clock from ``server_time``
        (docs/protocol.md "The device's clock") and learns whether to sign with the v2 canon."""
        info = await self._request(
            method="GET", path="/v1/server-info", body=b"", signed=False
        )
        server_time = info.get("server_time")
        if isinstance(server_time, int) and not isinstance(server_time, bool):
            BROKER_CLOCK.set_from_server_time(server_time)
        capabilities = info.get("capabilities")
        if isinstance(capabilities, list):
            self._signs_v2 = REQUEST_V2_CAPABILITY in capabilities
            self._signs_v3 = REQUEST_V3_CAPABILITY in capabilities
            self.device_keys_v2 = DEVICE_KEYS_V2_CAPABILITY in capabilities
        return info

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        return await self._signed_json(
            method="POST",
            path=f"/v1/inbox/{self.device_id}/ack",
            payload={"message_ids": message_ids},
        )

    def _websocket_url(self, path: str) -> str:
        if self.base_url.startswith("https://"):
            return f"wss://{self.base_url.removeprefix('https://')}{path}"
        if self.base_url.startswith("http://"):
            return f"ws://{self.base_url.removeprefix('http://')}{path}"
        return f"{self.base_url}{path}"

    async def _signed_json(
        self, *, method: str, path: str, payload: dict[str, Any]
    ) -> dict[str, Any]:
        return await self._request(
            method=method,
            path=path,
            body=json_bytes(payload),
            signed=True,
        )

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
        if not signed:
            return await self._send(method, path, body, query, {"content-type": "application/json", **(headers or {})})
        skew_retried = False
        stale_retried = False
        # None until the request was sent again with the other signer; then the signer it went with.
        retried_as: str | None = None
        while True:
            sent_headers = await self._signed_headers(method, path, body, query, headers)
            sent_as = sent_headers.get("x-tao-signer")
            try:
                return await self._send(method, path, body, query, sent_headers)
            except StaleConnectionError:
                # Only a GET fails so (transport.py): once more, with a nonce of its own.
                if stale_retried:
                    raise
                stale_retried = True
            except TaoBotRequestError as error:
                # docs/protocol.md "The device's clock": once more, with the broker's time.
                if not skew_retried and take_clock_skew(error):
                    skew_retried = True
                    continue
                reason = _error_name(error) if error.status == 401 else None
                if retried_as is not None:
                    # The id said `device_key_required`, but this device's request key does not
                    # answer it: another installation bound it first (docs/client.md "Device
                    # request keys"). A second signer error is an ordinary one: no loop.
                    if retried_as == SIGNER_DEVICE and reason == "invalid signature":
                        raise DeviceKeyBound(error.status, error.payload) from error
                    raise
                # docs/client.md "Device request keys": once more with the other signer.
                if (
                    reason == "device_key_required"
                    and sent_as in (None, SIGNER_ACCOUNT)
                    and self.keys.request_private_key is not None
                    and await self._can_sign_as_device()
                ):
                    self._set_bound(True)
                    retried_as = SIGNER_DEVICE
                elif reason == "device_key_unknown" and sent_as == SIGNER_DEVICE:
                    self._set_bound(False)
                    retried_as = SIGNER_ACCOUNT
                else:
                    raise

    async def _signed_headers(
        self, method: str, path: str, body: bytes, query: str, headers: dict[str, str] | None
    ) -> dict[str, str]:
        # Signed afresh each time: a new nonce, the clock as it now stands.
        return {
            "content-type": "application/json",
            **(headers or {}),
            **await self._sign(method=method, path=path, body=body, query=query),
        }

    async def _send(
        self, method: str, path: str, body: bytes, query: str, headers: dict[str, str]
    ) -> dict[str, Any]:
        if method == "POST" and path == "/v1/files":
            return await asyncio.to_thread(
                _blocking_request, f"{self.base_url}{path}{query}", method, body, headers, 4096
            )
        return await asyncio.to_thread(
            _blocking_request,
            f"{self.base_url}{path}{query}",
            method,
            body,
            headers,
        )


def _blocking_request(
    url: str,
    method: str,
    body: bytes,
    headers: dict[str, str],
    max_bytes: int | None = None,
) -> dict[str, Any]:
    if max_bytes is None:
        raw = _blocking_request_bytes(url, method, body, headers)
    else:
        raw = _blocking_request_bytes(url, method, body, headers, max_bytes + 1)
        if len(raw) > max_bytes:
            raise ValueError("file upload response body too large")
    if not raw:
        return {}
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise RuntimeError(
            f"expected json object response, got {type(payload).__name__}"
        )
    return payload


def _blocking_request_bytes(
    url: str,
    method: str,
    body: bytes,
    headers: dict[str, str],
    max_bytes: int | None = None,
    timeout: float = 15.0,
) -> bytes:
    request = urllib.request.Request(
        url=url, method=method, data=body or None, headers=headers
    )
    # Binary downloads, signed requests and bearer requests share one credential-safe policy.
    if any(
        name.lower().startswith("x-tao-") or name.lower() == "authorization"
        for name in headers
    ):
        open_request = _authenticated_opener().open
    else:
        open_request = urllib.request.urlopen
    try:
        with open_request(request, timeout=timeout) as response:
            raw = response.read(max_bytes) if max_bytes is not None else response.read()
    except urllib.error.HTTPError as error:
        with error:
            raw = error.read(MAX_ERROR_BODY_BYTES + 1)
        if len(raw) > MAX_ERROR_BODY_BYTES:
            payload = {"error": "HTTP error response body too large"}
        else:
            try:
                payload = json.loads(raw)
            except (json.JSONDecodeError, UnicodeDecodeError):
                payload = {"error": raw.decode("utf-8", errors="replace")}
        own_account_id = next(
            (value for name, value in headers.items() if name.lower() == "x-tao-account-id"), None
        )
        signed_host = next((value for name, value in headers.items() if name.lower() == HOST_HEADER), None)
        raise request_error(error.code, payload, own_account_id, signed_host) from error

    return raw


def _group_id(group_id: str) -> str:
    # The id goes into the signed path as it is: only a well-formed group id does.
    from .groups import is_group_id

    if not is_group_id(group_id):
        raise ValueError("a group id is grp_ and 22 base62 characters")
    return group_id


def _call_id(call_id: str) -> str:
    # The id goes into the signed path as it is, so it must be one the broker takes unescaped.
    if not isinstance(call_id, str) or not DELETION_KEY_RE.fullmatch(call_id):
        raise ValueError("call_id must be 1 to 128 characters of [A-Za-z0-9._:-]")
    return call_id


def _is_delegation_required(payload: Any) -> bool:
    if not isinstance(payload, dict):
        return False
    return any(
        isinstance(value, str)
        and value.strip().lower().replace(" ", "_") == "delegation_required"
        for value in (payload.get("error"), payload.get("code"))
    )


def message_envelope_from_payload(value: dict[str, Any]) -> MessageEnvelope:
    push_behavior = value.get("push_behavior")
    push_preview = value.get("push_preview")
    push_image_url = value.get("push_image_url")
    version = value.get("version")
    chat_id = value.get("chat_id")
    server_sequence = value.get("server_sequence")
    return MessageEnvelope(
        chat_id=chat_id if isinstance(chat_id, str) and chat_id else None,
        server_sequence=server_sequence
        if type(server_sequence) is int and server_sequence >= 0
        else None,
        # docs/protocol.md "Envelope v2": absent is a stored v1 envelope; any other value is kept
        # as it came, so its signature check fails instead of reading it as v1.
        version=None if version is None else str(version),
        message_id=str(value["message_id"]),
        sender_account_id=str(value["sender_account_id"]),
        sender_device_id=str(value["sender_device_id"]),
        recipient_account_id=str(value["recipient_account_id"]),
        sent_at=int(value["sent_at"]),
        accepted_at_ms=int(value["accepted_at_ms"])
        if value.get("accepted_at_ms") is not None
        else None,
        nonce=str(value["nonce"]),
        ciphertext=str(value["ciphertext"]),
        envelope_signature=str(value["envelope_signature"]),
        push_behavior=str(push_behavior) if isinstance(push_behavior, str) else None,
        push_preview=str(push_preview) if isinstance(push_preview, str) else None,
        push_image_url=str(push_image_url) if isinstance(push_image_url, str) else None,
    )
