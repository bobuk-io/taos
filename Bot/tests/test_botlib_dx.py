"""The bot library's developer kit (docs/python-bot-library.md): proactive sends, files from
handlers, tao_bot.testing, a queue per chat, graceful shutdown, contact-key pins and @bot.error."""

from __future__ import annotations

import asyncio
import json
import os
import signal
import tempfile
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any
from unittest import mock

import pytest

from tao_bot import (
    AccountKeys,
    Bot,
    Chat,
    FileReply,
    KeyChange,
    OutgoingFile,
    SentMessage,
    TaoBotClient,
)
from tao_bot.app import (
    Attachment,
    TaoBotApp,
    TaoBotTokenApp,
    message_plaintext,
    read_state,
    write_state,
    write_token_state,
)
from tao_bot.dispatch import ChatDispatcher, HandledMessages
from tao_bot.pins import KeyPins
from tao_bot.protocol import MessageEnvelope, b64encode
from tao_bot.testing import BotTester


def run(coroutine: Any) -> Any:
    return asyncio.run(coroutine)


# ---- tao_bot.testing ----


def test_the_kit_answers_like_a_running_bot_and_leaves_the_profile_out_of_replies() -> None:
    bot = Bot(label="Echo")

    @bot.message
    def echo(chat: Chat) -> str:
        return f"{chat.sender_display_name}: {chat.text}"

    async def scenario() -> None:
        async with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("hello")
            assert replies.texts == ["Alice: hello"]
            assert [item.kind for item in alice.inbox] == ["tao-silence-message", "tao-silence-iam"]
            assert tester.broker.acked == [tester.broker.acked[0]]
            # Nothing of the kit stays on the bot.
        assert bot._app is None and bot.client is None

    run(scenario())


def test_a_button_press_reaches_the_buttons_handler() -> None:
    bot = Bot()

    @bot.buttons
    def pressed(chat: Chat) -> str:
        assert chat.button is not None
        return f"pressed {chat.button.title}"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            assert (await tester.person().press("Yes")).texts == ["pressed Yes"]

    run(scenario())


# ---- proactive sends ----


def test_chat_send_sends_several_messages_from_one_handler_in_the_thread() -> None:
    bot = Bot()
    sent: list[SentMessage | None] = []

    @bot.message
    async def handle(chat: Chat) -> str:
        sent.append(await chat.send("one moment…"))
        sent.append(await chat.send("still here"))
        return "done"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("work", thread_root_id="root-1")
            assert replies.texts == ["one moment…", "still here", "done"]
            assert {item.thread_root_id for item in replies.messages} == {"root-1"}
            ids = [item.client_message_id for item in replies.messages[:2]]
            assert [s.client_message_id for s in sent if s] == ids
            assert all(ids) and ids[0] != ids[1]
            assert all(s is not None and s.recipient_account_id == alice.account_id for s in sent)

    run(scenario())


def test_bot_send_reaches_a_contact_at_any_time_and_introduces_the_bot_once() -> None:
    bot = Bot(label="Reminder")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            bob = tester.person("Bob")
            first = await bot.send(bob.account_id, "time to stretch")
            second = await bot.send(bob.account_id, "and again", thread_root_id="t-9")
            assert isinstance(first, SentMessage) and first.client_message_id
            kinds = [item.kind for item in bob.inbox]
            assert kinds == ["tao-silence-message", "tao-silence-iam", "tao-silence-message"]
            assert bob.inbox[0].text == "time to stretch"
            assert bob.inbox[2].thread_root_id == "t-9"
            assert second is not None and bob.inbox[2].client_message_id == second.client_message_id
            with pytest.raises(ValueError):
                await bot.send(AccountKeys.generate().account_id, "nobody")

    run(scenario())


def test_bot_send_waits_for_the_bot_and_refuses_once_it_stopped() -> None:
    bot = Bot()

    async def scenario() -> None:
        tester = BotTester(bot)
        bob = tester.person("Bob")
        tester.close()
        with pytest.raises(RuntimeError, match="not running"):
            await bot.send(bob.account_id, "hi")

    run(scenario())


def test_wait_ready_waits_for_the_bot_and_its_calls_and_refuses_once_it_stopped() -> None:
    bot = Bot()

    class Calls:
        def __init__(self) -> None:
            self.started = asyncio.Event()

        async def wait_started(self) -> None:
            await self.started.wait()

    async def scenario() -> None:
        waiting = asyncio.create_task(bot.wait_ready())
        await asyncio.sleep(0)
        assert not waiting.done()
        tester = BotTester(bot)
        calls = Calls()
        bot._calls = calls  # type: ignore[assignment]
        await asyncio.sleep(0)
        assert not waiting.done()  # connected, but not yet taking calls
        calls.started.set()
        await asyncio.wait_for(waiting, 1)
        await asyncio.wait_for(bot.wait_ready(), 1)
        tester.close()
        with pytest.raises(RuntimeError, match="not running"):
            await bot.wait_ready()

    run(scenario())


def test_a_stream_can_be_sent_from_inside_a_handler() -> None:
    bot = Bot()

    async def words() -> AsyncIterator[str]:
        for word in ("a ", "streamed ", "answer"):
            yield word

    @bot.message
    async def handle(chat: Chat) -> None:
        sent = await chat.send(words())
        assert sent is not None and sent.client_message_id

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("go")
            assert replies.texts == ["a streamed answer"]

    run(scenario())


# ---- files from handlers ----


def test_reply_file_uploads_for_the_recipient_and_guesses_the_kind() -> None:
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> FileReply:
        return chat.reply_file(b"%PDF-1.7 notes", filename="notes.pdf", text="your notes")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("send the notes")
            (attachment,) = replies.attachments
            assert replies.texts == ["your notes"]
            assert (attachment.kind, attachment.mime_type) == ("file", "application/pdf")
            assert attachment.blob is not None and attachment.data is None
            assert await alice.download(attachment) == b"%PDF-1.7 notes"
            assert replies.messages[0].client_message_id

    run(scenario())


def test_reply_video_carries_its_poster_length_and_size() -> None:
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> FileReply:
        return chat.reply_video(
            b"\x00\x00\x00\x18ftypmp42", poster=b"\xff\xd8jpeg", duration_ms=1200, width=640, height=360
        )

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("a clip")
            (video,) = replies.attachments
            assert (video.kind, video.mime_type, video.filename) == ("video", "video/mp4", "video.mp4")
            assert (video.poster, video.duration_ms, video.width, video.height) == (
                b"\xff\xd8jpeg", 1200, 640, 360,
            )
            payload = replies.messages[0].payload
            assert payload is not None
            assert payload["attachments"][0]["poster"]["mime_type"] == "image/jpeg"

    run(scenario())


def test_a_broker_without_hosted_files_gets_the_file_inline() -> None:
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> FileReply:
        return chat.reply_image(b"\x89PNG", text="")

    async def scenario() -> None:
        with BotTester(bot, capabilities=()) as tester:
            replies = await tester.person().say("draw")
            (image,) = replies.attachments
            assert image.kind == "image" and image.blob is None and image.data == b"\x89PNG"

    run(scenario())


def test_chat_download_fetches_what_the_person_attached() -> None:
    bot = Bot()

    @bot.message
    async def handle(chat: Chat) -> str:
        sizes = [len(await chat.download(attachment)) for attachment in chat.attachments]
        return f"got {sizes}"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            hosted = await alice.upload(b"x" * 1000, filename="a.bin")
            inline = Attachment("file", "b.txt", "text/plain", data=b"inline")
            replies = await alice.say("files", attachments=[hosted, inline])
            assert replies.texts == ["got [1000, 6]"]

    run(scenario())


def test_outgoing_files_check_what_they_are_given() -> None:
    assert OutgoingFile(b"", "x.mp3").kind == "audio"
    assert OutgoingFile(b"", "x.unknownext").mime_type == "application/octet-stream"
    with pytest.raises(ValueError):
        OutgoingFile(b"", "")
    with pytest.raises(ValueError):
        OutgoingFile(b"", "x.bin", kind="sticker")


def test_chat_send_needs_a_running_bot() -> None:
    from tao_bot.app import decode_plaintext
    from tao_bot.app import TaoBotMessage

    keys = AccountKeys.generate()
    envelope = keys.message_envelope(
        sender_device_id="d",
        recipient_account_id="bot",
        recipient_encryption_public_key=AccountKeys.generate().encryption_public_key,
        plaintext=b"hi",
    )
    message = TaoBotMessage(envelope=envelope, plaintext=b"hi", sender_encryption_public_key="")
    decoded = decode_plaintext(b"hi")
    assert decoded is not None
    chat = Chat(message, decoded)
    with pytest.raises(RuntimeError, match="running bot"):
        run(chat.send("x"))


# ---- @bot.error and attempts ----


def test_a_failing_handler_is_answered_by_bot_error_and_acknowledged(
    caplog: pytest.LogCaptureFixture,
) -> None:
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> str:
        raise RuntimeError("the model is down")

    @bot.error
    async def sorry(chat: Chat, error: Exception) -> str:
        return f"sorry, {chat.sender_display_name}: {error}"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            with caplog.at_level("ERROR", logger="tao_bot"):
                replies = await alice.say("hi")
            assert replies.texts == ["sorry, Alice: the model is down"]
            assert len(tester.broker.acked) == 1
            assert [str(error) for error in tester.errors] == ["the model is down"]
            assert "Traceback" in caplog.text

    run(scenario())


def test_without_bot_error_a_failure_is_silent_and_acknowledged() -> None:
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> str:
        raise RuntimeError("bug")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("hi")
            assert replies.texts == []
            assert len(tester.broker.acked) == 1 and len(tester.errors) == 1

    run(scenario())


def test_max_attempts_runs_a_failing_handler_again() -> None:
    bot = Bot(max_attempts=3, retry_delay=0)
    calls: list[str] = []

    @bot.message
    def flaky(chat: Chat) -> str:
        calls.append(chat.text)
        if len(calls) < 2:
            raise ConnectionError("try again")
        return "worked"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("hi")
            assert replies.texts == ["worked"]
            assert calls == ["hi", "hi"] and tester.errors == []

    run(scenario())


def test_a_broken_error_handler_loses_nothing_but_its_reply() -> None:
    bot = Bot()
    bot.message(lambda chat: 1 / 0)

    @bot.error
    def broken(chat: Chat, error: Exception) -> str:
        raise ValueError("also broken")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            assert (await tester.person().say("hi")).texts == []
            assert len(tester.broker.acked) == 1

    run(scenario())


def test_a_stream_that_fails_midway_ends_with_what_it_had_and_then_says_sorry() -> None:
    bot = Bot(max_attempts=3, retry_delay=0)

    @bot.message
    async def handle(chat: Chat) -> AsyncIterator[str]:
        yield "half an "
        raise RuntimeError("cut off")

    bot.error(lambda chat, error: "something broke")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("tell me")
            assert replies.texts == ["something broke", "half an "]
            assert len(tester.errors) == 1, "a stream is never run twice"

    run(scenario())


# ---- answered messages are not answered twice ----


def test_a_message_answered_before_its_ack_was_lost_is_only_acknowledged() -> None:
    bot = Bot()
    seen: list[str] = []

    @bot.message
    def handle(chat: Chat) -> str:
        seen.append(chat.text)
        return "ok"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person()
            envelope = alice.envelope(alice.plaintext("once"))
            await tester.deliver(envelope)
            await tester.deliver(envelope)
            assert seen == ["once"]
            assert tester.broker.acked == [envelope.message_id, envelope.message_id]

    run(scenario())


def test_handled_messages_keep_the_newest_ids_only() -> None:
    handled = HandledMessages([str(i) for i in range(5)], limit=3)
    assert handled.as_state() == ["2", "3", "4"]
    assert HandledMessages.from_state("junk").as_state() == []


def test_the_state_file_keeps_pins_and_answered_ids() -> None:
    keys = AccountKeys.generate()
    peer = AccountKeys.generate()
    pins = KeyPins()
    pins.apply(peer.account_id, {
        "signing_public_key": peer.signing_public_key,
        "encryption_public_key": peer.encryption_public_key,
        "display_name": "Peer",
    })
    with tempfile.TemporaryDirectory() as directory:
        path = str(Path(directory) / "bot.json")
        write_state(path, keys, "d", "Bot", None, set(), pinned_keys=pins.as_state(),
                    handled_message_ids=["m1", "m2"])
        state = read_state(path)
        assert state["handled_message_ids"] == ["m1", "m2"]
        restored = KeyPins.from_state(state["pinned_keys"]).get(peer.account_id)
        assert restored is not None and restored.encryption_public_key == peer.encryption_public_key
        assert restored.display_name == "Peer" and not restored.is_fresh(1.0)
        write_token_state(path, "a", "d", "Bot", "c", handled_message_ids=["u1"])
        assert read_state(path)["handled_message_ids"] == ["u1"]


# ---- contact keys ----


class CountingBroker:
    """Counts the lookups of a tester's broker."""

    def __init__(self, tester: BotTester) -> None:
        self.count = 0
        original = tester.broker.account_public

        async def counted(account_id: str) -> dict[str, Any]:
            self.count += 1
            return await original(account_id)

        tester.broker.account_public = counted  # type: ignore[method-assign]


def test_contact_keys_are_looked_up_once_not_per_message() -> None:
    bot = Bot()
    bot.message(lambda chat: "ok")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            lookups = CountingBroker(tester)
            alice = tester.person("Alice")
            for _ in range(3):
                await alice.say("hi")
            assert lookups.count == 1
            tester.expire_pins()
            await alice.say("hi")
            assert lookups.count == 2

    run(scenario())


def test_a_key_the_account_did_not_sign_is_held_aside_and_replies_stay_sealed_to_the_pin() -> None:
    bot = Bot()
    bot.message(lambda chat: "ok")
    changes: list[KeyChange] = []
    bot.key_changed(changes.append)

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            await alice.say("hi")
            offered = tester.broker.swap_key(alice.account_id)
            tester.expire_pins()
            replies = await alice.say("hi again")
            # Alice still opens the reply: it is sealed to her pinned key, not the offered one.
            assert replies.texts == ["ok"]
            tester.expire_pins()
            await alice.say("and again")
            assert [(c.signed, c.offered_encryption_public_key) for c in changes] == [(False, offered)]
            assert bot.accept_new_key(alice.account_id)
            assert await tester.app.recipient_key(alice.account_id) == offered

    run(scenario())


def test_a_key_change_handler_can_accept_the_new_key() -> None:
    bot = Bot()
    bot.message(lambda chat: "ok")
    bot.key_changed(lambda change: True)

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            await alice.say("hi")
            offered = tester.broker.swap_key(alice.account_id)
            tester.expire_pins()
            with pytest.raises(AssertionError, match="does not have"):
                await alice.say("hi again")
            assert await tester.app.recipient_key(alice.account_id) == offered

    run(scenario())


def test_a_rotation_the_account_signed_is_taken() -> None:
    bot = Bot()
    bot.message(lambda chat: "ok")
    changes: list[KeyChange] = []

    @bot.key_changed
    async def told(change: KeyChange) -> None:
        changes.append(change)

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            await alice.say("hi")
            alice.rotate_key()
            tester.expire_pins()
            replies = await alice.say("new phone")
            assert replies.texts == ["ok"]
            assert replies[0].envelope.recipient_account_id == alice.account_id
            assert [c.signed for c in changes] == [True]
            assert await tester.app.recipient_key(alice.account_id) == alice.keys.encryption_public_key

    run(scenario())


def test_a_new_contact_whose_key_bundle_does_not_verify_is_dropped(
    caplog: pytest.LogCaptureFixture,
) -> None:
    bot = Bot()
    seen: list[str] = []
    bot.message(lambda chat: seen.append(chat.text))

    async def scenario() -> None:
        with BotTester(bot) as tester:
            mallory = tester.person("Mallory")
            record = tester.broker.accounts[mallory.account_id]
            record["encryption_public_key"] = AccountKeys.generate().encryption_public_key
            with caplog.at_level("WARNING", logger="tao_bot"):
                await mallory.say("hi")
            assert seen == [] and len(tester.broker.acked) == 1
            assert "key bundle" in caplog.text

    run(scenario())


def test_pins_survive_a_broker_that_cannot_answer() -> None:
    bot = Bot()
    bot.message(lambda chat: "ok")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            await alice.say("hi")

            async def down(account_id: str) -> dict[str, Any]:
                raise ConnectionError("broker down")

            tester.broker.account_public = down  # type: ignore[method-assign]
            tester.expire_pins()
            assert (await alice.say("still there?")).texts == ["ok"]

    run(scenario())


# ---- a queue per chat ----


class LiveClient(TaoBotClient):
    """A broker whose live socket delivers ``envelopes`` and then stays open."""

    def __init__(self, keys: AccountKeys, accounts: dict[str, dict[str, Any]],
                 envelopes: list[MessageEnvelope]) -> None:
        super().__init__("http://127.0.0.1:1", keys, "bot-device")
        self.accounts = accounts
        self.envelopes = envelopes
        self.acked: list[str] = []
        self.sent: list[MessageEnvelope] = []

    async def account_public(self, account_id: str) -> dict[str, Any]:
        return self.accounts[account_id]

    async def pending_subscriptions(self) -> dict[str, Any]:
        return {"requests": []}

    async def inbox(self) -> dict[str, Any]:
        return {"messages": []}

    async def live_deliveries(self, *, calls: bool = False, connected: Any = None) -> AsyncIterator[Any]:
        for envelope in self.envelopes:
            yield envelope
        await asyncio.Event().wait()

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        self.sent.append(envelope)
        return {"message_id": envelope.message_id}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.extend(message_ids)
        return {}


def record(keys: AccountKeys) -> dict[str, Any]:
    return {
        "account_id": keys.account_id,
        "signing_public_key": keys.signing_public_key,
        "encryption_public_key": keys.encryption_public_key,
    }


def live_app(envelopes_from: list[tuple[AccountKeys, str]], bot_keys: AccountKeys,
             **kwargs: Any) -> tuple[TaoBotApp, LiveClient, list[MessageEnvelope]]:
    envelopes = [
        sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=bot_keys.encryption_public_key,
            plaintext=message_plaintext(text),
        )
        for sender, text in envelopes_from
    ]
    accounts = {sender.account_id: record(sender) for sender, _ in envelopes_from}
    client = LiveClient(bot_keys, accounts, envelopes)
    app = TaoBotApp(
        client=client,
        keys=bot_keys,
        label="Bot",
        avatar_file=None,
        sent_profile_account_ids=set(accounts),
        write_profile_state=lambda _p: None,
        **kwargs,
    )
    return app, client, envelopes


def test_chats_are_answered_side_by_side_and_each_in_order() -> None:
    bot_keys, alice, bob = AccountKeys.generate(), AccountKeys.generate(), AccountKeys.generate()
    app, client, envelopes = live_app(
        [(alice, "slow"), (alice, "after slow"), (bob, "quick")], bot_keys
    )
    bot = Bot()
    order: list[str] = []
    release = asyncio.Event()

    @bot.message
    async def handle(chat: Chat) -> str:
        order.append(f"start {chat.text}")
        if chat.text == "slow":
            await release.wait()
        order.append(f"end {chat.text}")
        if chat.text == "quick":
            release.set()
        return "ok"

    async def scenario() -> None:
        stop = asyncio.Event()
        task = asyncio.create_task(app.run(bot._handle_message, poll_interval=60, stop=stop))
        while len(client.acked) < 3:
            await asyncio.sleep(0.01)
        stop.set()
        await asyncio.wait_for(task, 5)

    run(scenario())
    # Bob was answered while Alice's first message waited; Alice's second came after her first.
    assert order.index("end quick") < order.index("end slow")
    assert order.index("end slow") < order.index("start after slow")
    assert set(client.acked) == {e.message_id for e in envelopes}


def test_a_stopping_bot_finishes_the_message_in_hand_and_leaves_the_queued_ones() -> None:
    bot_keys, alice = AccountKeys.generate(), AccountKeys.generate()
    app, client, envelopes = live_app([(alice, "first"), (alice, "second")], bot_keys)
    bot = Bot()
    started = asyncio.Event()
    release = asyncio.Event()

    @bot.message
    async def handle(chat: Chat) -> str:
        started.set()
        await release.wait()
        return "answered"

    async def scenario() -> None:
        stop = asyncio.Event()
        task = asyncio.create_task(
            app.run(bot._handle_message, poll_interval=60, stop=stop, shutdown_timeout=5)
        )
        await started.wait()
        stop.set()
        await asyncio.sleep(0.05)
        assert not task.done(), "the message in hand is still being answered"
        release.set()
        await asyncio.wait_for(task, 5)

    run(scenario())
    assert client.acked == [envelopes[0].message_id], "the second one waits for the next start"
    assert len(client.sent) == 1


def test_a_stop_that_runs_out_of_time_cancels_the_message_in_hand() -> None:
    bot_keys, alice = AccountKeys.generate(), AccountKeys.generate()
    app, client, _ = live_app([(alice, "endless")], bot_keys)
    bot = Bot()
    started = asyncio.Event()

    @bot.message
    async def handle(chat: Chat) -> str:
        started.set()
        await asyncio.Event().wait()
        return "never"

    async def scenario() -> None:
        stop = asyncio.Event()
        task = asyncio.create_task(
            app.run(bot._handle_message, poll_interval=60, stop=stop, shutdown_timeout=0.05)
        )
        await started.wait()
        stop.set()
        await asyncio.wait_for(task, 5)

    run(scenario())
    assert client.acked == [], "not acknowledged: the broker gives it back at the next start"


def test_the_dispatcher_limits_how_many_chats_run_at_once() -> None:
    async def scenario() -> int:
        dispatcher = ChatDispatcher(2)
        running = 0
        peak = 0
        done = 0

        async def job() -> None:
            nonlocal running, peak, done
            running += 1
            peak = max(peak, running)
            await asyncio.sleep(0.01)
            running -= 1
            done += 1

        for chat in "abcde":
            dispatcher.submit(chat, job)
        while done < 5:
            await asyncio.sleep(0.01)
        await dispatcher.close(1)
        return peak

    assert run(scenario()) == 2


class PendingTokenClient:
    """A token broker that returns every unacknowledged update on each poll, as the real one."""

    def __init__(self, updates: list[dict[str, Any]]) -> None:
        self.pending = list(updates)
        self.polls = 0
        self.sent: list[tuple[str, bytes]] = []
        self.acked: list[str] = []

    async def poll(self, *, cursor: str | None, wait: float) -> dict[str, Any]:
        self.polls += 1
        if not self.pending:
            await asyncio.sleep(min(wait, 0.05))
        return {"updates": list(self.pending)}

    async def send(self, recipient: str, plaintext: bytes, **_: Any) -> dict[str, Any]:
        self.sent.append((recipient, plaintext))
        return {"message_id": f"reply-{len(self.sent)}"}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.extend(message_ids)
        self.pending = [u for u in self.pending if u["message_id"] not in message_ids]
        return {}


def token_update(message_id: str, sender: str, text: str) -> dict[str, Any]:
    return {
        "message_id": message_id,
        "sender_account_id": sender,
        "sender_device_id": "phone",
        "sent_at": 1_700_000_000_000,
        "plaintext_b64": b64encode(message_plaintext(text)),
    }


def test_a_token_bot_answers_chats_side_by_side_without_polling_in_a_loop() -> None:
    client = PendingTokenClient(
        [token_update("u1", "alice", "slow"), token_update("u2", "bob", "quick")]
    )
    app = TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _c: None)  # type: ignore[arg-type]
    bot = Bot()
    order: list[str] = []

    @bot.message
    async def handle(chat: Chat) -> str:
        if chat.text == "slow":
            await asyncio.sleep(0.3)
        order.append(chat.text)
        return "ok"

    async def scenario() -> None:
        stop = asyncio.Event()
        task = asyncio.create_task(app.run(bot._handle_message, wait=0.05, stop=stop))
        while len(client.acked) < 2:
            await asyncio.sleep(0.01)
        stop.set()
        await asyncio.wait_for(task, 5)

    run(scenario())
    assert order == ["quick", "slow"]
    assert sorted(client.acked) == ["u1", "u2"]
    assert client.polls < 10, "while everything is in hand the broker is asked about once a second"


# ---- graceful shutdown from a signal ----


def test_sigterm_stops_a_running_bot_gracefully() -> None:
    bot = Bot()
    seen: list[str] = []

    async def fake_run_async() -> None:
        bot._stop = asyncio.Event()
        bot._app = object()  # type: ignore[assignment]
        os.kill(os.getpid(), signal.SIGTERM)
        await bot._stop.wait()
        seen.append("stopped gracefully")

    bot.run_async = fake_run_async  # type: ignore[method-assign]
    asyncio.run(bot._run_until_signalled())
    assert seen == ["stopped gracefully"]


def test_bot_stop_before_the_bot_runs_makes_it_return_at_once() -> None:
    bot = Bot()
    bot.stop()
    assert bot._stop_requested


# ---- secrets off the command line ----


def test_a_token_on_the_command_line_is_warned_about_and_a_token_file_is_read(
    caplog: pytest.LogCaptureFixture,
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        token_file = Path(directory) / "token"
        token_file.write_text("from-a-file\n", encoding="utf-8")
        bot = Bot(env_prefix="MY_BOT")
        with mock.patch("sys.argv", ["bot"]), mock.patch.dict(
            os.environ, {"MY_BOT_TOKEN_FILE": str(token_file)}, clear=False
        ):
            os.environ.pop("MY_BOT_TOKEN", None)
            bot.parse_args()
        assert bot.token == "from-a-file"

        bot = Bot(env_prefix="MY_BOT")
        with mock.patch("sys.argv", ["bot", "--token", "secret"]), caplog.at_level(
            "WARNING", logger="tao_bot"
        ):
            bot.parse_args()
        assert bot.token == "secret"
        assert "visible to every user" in caplog.text and "secret" not in caplog.text

    bot = Bot(env_prefix="MY_BOT")
    with mock.patch("sys.argv", ["bot"]), mock.patch.dict(
        os.environ, {"MY_BOT_TOKEN_FILE": "/nonexistent/token"}, clear=False
    ), pytest.raises(RuntimeError, match="cannot be read"):
        bot.parse_args()


def test_sent_message_ids_come_from_the_payload() -> None:
    from tao_bot.app import plaintext_client_message_id

    assert plaintext_client_message_id(json.dumps({"client_message_id": "c"}).encode()) == "c"
    assert plaintext_client_message_id(b"not json") is None


# ---- runtimes written against the older library (a subclass of TaoBotApp) ----


def test_an_app_built_with_the_old_arguments_still_gives_handlers_send_and_download() -> None:
    from tao_bot.testing import FakeBroker

    bot = Bot()

    @bot.message
    async def handle(chat: Chat) -> str:
        data = [await chat.download(a) for a in chat.attachments]
        await chat.send("first")
        return f"second {data}"

    async def scenario() -> None:
        keys, alice = AccountKeys.generate(), AccountKeys.generate()
        broker = FakeBroker(keys)
        broker.add_account(alice, "Alice")
        app = TaoBotApp(
            client=broker, keys=keys, label="Bot", avatar_file=None, avatar_video_file=None,
            sent_profile_account_ids={alice.account_id}, write_profile_state=lambda _p: None,
        )
        hosted = await broker.publish_attachment(
            keys.account_id, b"abc", filename="a.bin", mime_type="application/octet-stream"
        )
        from tao_bot.app import message_plaintext_with_attachments

        envelope = alice.message_envelope(
            sender_device_id="d", recipient_account_id=keys.account_id,
            recipient_encryption_public_key=keys.encryption_public_key,
            plaintext=message_plaintext_with_attachments("hi", (hosted,)),
        )
        await app.process_envelope(envelope, bot._handle_message)
        assert len(broker.sent) == 2 and broker.acked == [envelope.message_id]

    run(scenario())


def test_startup_given_a_handler_instead_of_a_queue_handles_the_inbox() -> None:
    from tao_bot.testing import FakeBroker

    bot = Bot()
    seen: list[str] = []
    bot.message(lambda chat: seen.append(chat.text))

    async def scenario() -> None:
        keys, alice = AccountKeys.generate(), AccountKeys.generate()
        broker = FakeBroker(keys)
        broker.add_account(alice)
        broker.inbox_envelopes.append(alice.message_envelope(
            sender_device_id="d", recipient_account_id=keys.account_id,
            recipient_encryption_public_key=keys.encryption_public_key,
            plaintext=message_plaintext("waited in the inbox"),
        ))
        app = TaoBotApp(
            client=broker, keys=keys, label="Bot", avatar_file=None,
            sent_profile_account_ids={alice.account_id}, write_profile_state=lambda _p: None,
        )
        await asyncio.wait_for(app.startup_with_reconnect(bot._handle_message), 2)  # type: ignore[arg-type]

    run(scenario())
    assert seen == ["waited in the inbox"]


def test_a_reply_refused_for_good_is_acknowledged_but_a_wiped_device_stops() -> None:
    from tao_bot import DeviceWiped, TaoBotRequestError

    bot = Bot()
    bot.message(lambda chat: "reply")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person()

            async def refuse(envelope: MessageEnvelope) -> dict[str, Any]:
                raise TaoBotRequestError(413, {"error": "too large"})

            tester.broker.send_message = refuse  # type: ignore[method-assign]
            await alice.say("hi")
            assert len(tester.broker.acked) == 1

            async def busy(envelope: MessageEnvelope) -> dict[str, Any]:
                raise TaoBotRequestError(429, {"error": "slow down"})

            tester.broker.send_message = busy  # type: ignore[method-assign]
            with pytest.raises(TaoBotRequestError):
                await alice.say("hi")
            assert len(tester.broker.acked) == 1, "kept for the next try"

            async def wiped(envelope: MessageEnvelope) -> dict[str, Any]:
                raise DeviceWiped(403, {"error": "device_wiped", "by": "admin"})

            tester.broker.send_message = wiped  # type: ignore[method-assign]
            with pytest.raises(DeviceWiped):
                await alice.say("hi")
            assert len(tester.broker.acked) == 1

    run(scenario())
