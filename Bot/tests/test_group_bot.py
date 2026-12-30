"""A key-holding bot in groups (docs/group-chats.md §7, docs/python-bot-library.md "Groups"): what
it receives — only what is addressed to it, with its history package, from a member at the time
of the copy, in a group whose signed document it checked — and how it answers: copies for the
people of the checked document, files once as group files, a stream as one message, and banners,
buttons, secrets and read receipts refused with a plain error."""

from __future__ import annotations

import asyncio
import functools
import json
from collections.abc import Callable, Coroutine
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from tao_bot import Bot, Chat
from tao_bot.app import TaoBotApp, write_state
from tao_bot.crypto import AccountKeys
from tao_bot.group_chats import (
    GroupFeatureError,
    GroupRecord,
    GroupStore,
    GroupUnavailable,
    GroupsRevision,
)
import tao_bot.groups as groups_module
from tao_bot.groups import (
    ChatRevision,
    GroupDocument,
    GroupHistoryEntry,
    GroupRevisionRecord,
    group_document_hash,
    new_group_id,
    sign_group_document,
)
from tao_bot.testing import BotTester


@pytest.fixture(autouse=True)
def before_the_revision_was_required(monkeypatch: pytest.MonkeyPatch) -> None:
    """Older clients' copies count here whatever today is; a test of the rule itself moves the date."""
    monkeypatch.setattr(groups_module, "CHAT_REVISION_REQUIRED_FROM_MS", 2**62)


def run_async(test: Callable[..., Coroutine[Any, Any, None]]) -> Callable[..., None]:
    """An async test, run to its end on a loop of its own."""

    @functools.wraps(test)
    def wrapper(*args: Any, **kwargs: Any) -> None:
        asyncio.run(test(*args, **kwargs))

    return wrapper


def heard(bot: Bot) -> list[Chat]:
    """The chats ``@bot.message`` saw; it answers each with who asked and what."""
    chats: list[Chat] = []

    @bot.message
    def answer(chat: Chat) -> str:
        chats.append(chat)
        return f"{chat.sender_display_name}: {chat.text}"

    return chats


@run_async
async def test_a_message_addressed_to_the_bot_reaches_the_handler_with_its_group_and_history() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        history = [
            GroupHistoryEntry("m-1", bob.account_id, 1792600000000, "Rain tomorrow?"),
            GroupHistoryEntry("m-2", alice.account_id, 1792600001000, "Ask Wika", thread_root_id="m-1"),
        ]

        replies = await alice.say_in(group, "@Wika what about the weather?", history=history)

        assert len(chats) == 1
        chat = chats[0]
        assert chat.is_group and chat.chat_id == group.group_id
        assert chat.account_id == alice.account_id
        assert chat.addressed_to_me and chat.addressed_to == (tester.account_id,)
        assert chat.group is not None and chat.group.title == "Family"
        assert {member.account_id for member in chat.group.people} == {alice.account_id, bob.account_id}
        assert chat.group.bot_account_id == tester.account_id and chat.group.member
        assert [(item.client_message_id, item.author_name, item.text, item.thread_root_id) for item in chat.history] == [
            ("m-1", "Bob", "Rain tomorrow?", None),
            ("m-2", "Alice", "Ask Wika", "m-1"),
        ]
        assert replies.texts == ["Alice: @Wika what about the weather?"]
        # One message, a copy for every person of the document — none for the bot itself.
        send = tester.broker.group_sends[-1]
        assert {copy.recipient_account_id for copy in send["copies"]} == {alice.account_id, bob.account_id}
        assert all(copy.chat_id == group.group_id for copy in send["copies"])
        assert bob.inbox.texts == ["Alice: @Wika what about the weather?"]
        mine, theirs = replies[0], bob.inbox[0]
        assert mine.payload["chat"] == theirs.payload["chat"] == group.group_id
        assert mine.client_message_id == theirs.client_message_id
        assert mine.push_behavior is None
        assert tester.broker.acked and not tester.failures


@run_async
async def test_the_reply_stays_in_the_thread_it_was_asked_in() -> None:
    bot = Bot(label="Wika")
    heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])

        in_thread = await alice.say_in(group, "and now?", thread_root_id="root-1")
        in_feed = await alice.say_in(group, "hello")

        assert in_thread[0].thread_root_id == "root-1"
        assert in_feed[0].thread_root_id is None


@run_async
async def test_a_message_not_addressed_to_the_bot_is_acknowledged_and_not_handled() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])

        replies = await alice.say_in(group, "@Bob hi", addressed=False, mentioned=[bob])

        assert replies == [] and chats == []
        assert len(tester.broker.acked) == 1


@run_async
async def test_a_copy_from_someone_outside_the_group_is_dropped() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, mallory = tester.person("Alice"), tester.person("Mallory")
        group = tester.group("Family", [alice])

        replies = await mallory.say_in(group, "@Wika let me in")

        assert replies == [] and chats == []
        assert len(tester.broker.acked) == 1
        assert tester.broker.group_sends == []


@run_async
async def test_without_chat_revision_the_author_must_be_a_member_when_the_broker_stored_the_copy() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        # An older client's copies (no chat_revision, signed before the date it became
        # mandatory): stored before he leaves, delivered after.
        early = bob.envelope(
            bob.group_plaintext(group, "before I go", chat_revision=None), chat_id=group.group_id
        )
        bob.leave(group)
        late = bob.envelope(
            bob.group_plaintext(group, "after I left", chat_revision=None), chat_id=group.group_id
        )

        await tester.deliver(early)
        await tester.deliver(late)

        assert [chat.text for chat in chats] == ["before I go"]
        # Bob left: the answer goes to Alice only.
        assert {c.recipient_account_id for c in tester.broker.group_sends[-1]["copies"]} == {alice.account_id}


@run_async
async def test_a_copy_from_a_member_who_has_left_since_is_dropped_whatever_the_broker_says() -> None:
    """docs/protocol.md "The chat's revision in a payload", owner's decision 3.4-1: a copy that
    names a revision its author is no longer in after the bot applied a later one is dropped,
    however early the broker says it was stored."""
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        early = bob.envelope(bob.group_plaintext(group, "before I go"), chat_id=group.group_id)
        bob.leave(group)
        group.update(members=[alice])
        late = bob.envelope(bob.group_plaintext(group, "after I left"), chat_id=group.group_id)

        await tester.deliver(early)
        await tester.deliver(late)

        assert chats == []
        assert len(tester.broker.acked) == 2
        assert tester.broker.group_sends == []


@run_async
async def test_the_bot_names_the_revision_it_seals_under() -> None:
    bot = Bot(label="Wika")
    heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        group.update(members=[alice, bob], title="Family 2")

        replies = await alice.say_in(group, "hi")

        assert replies.texts == ["Alice: hi"]
        named = replies[0].payload["chat_revision"]
        assert named == {"revision": 2, "hash": group_document_hash(group.document)}
        assert bob.inbox[0].payload["chat_revision"] == named


@run_async
async def test_a_copy_naming_a_revision_the_bot_has_not_read_makes_it_read_the_groups() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, carol = tester.person("Alice"), tester.person("Carol")
        group = tester.group("Family", [alice])
        await alice.say_in(group, "first")
        group.update(members=[alice, carol])

        # Alice already applied revision 2; the bot reads it before it judges her copy.
        await alice.say_in(group, "second")
        # A revision nobody signed: dropped once the groups are read and it is still not there.
        unknown = ChatRevision(9, group_document_hash(group.document))
        dropped = await alice.say_in(group, "from the future", chat_revision=unknown)

        assert [chat.text for chat in chats] == ["first", "second"]
        assert dropped == []


@run_async
async def test_a_copy_with_a_forged_revision_or_from_outside_it_is_dropped() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        first = group.document
        group.update(members=[alice])

        forged = ChatRevision(2, group_document_hash(first))
        await alice.say_in(group, "forked", chat_revision=forged)
        await bob.say_in(group, "named revision 2", chat_revision=group.document)
        await alice.say_in(group, "fine")

        assert [chat.text for chat in chats] == ["fine"]


@run_async
async def test_without_chat_revision_after_the_date_a_copy_is_dropped() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        await alice.say_in(group, "before the date", chat_revision=None)
        # The date has come: an older client's copy, signed now, no longer counts.
        with pytest.MonkeyPatch.context() as patch:
            patch.setattr(groups_module, "CHAT_REVISION_REQUIRED_FROM_MS", 0)
            dropped = await alice.say_in(group, "after the date", chat_revision=None)
            await alice.say_in(group, "a current client")

        assert [chat.text for chat in chats] == ["before the date", "a current client"]
        assert dropped == []


@run_async
async def test_a_member_added_after_the_bot_read_the_group_is_checked_against_the_new_revision() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, carol = tester.person("Alice"), tester.person("Carol")
        group = tester.group("Family", [alice])
        await alice.say_in(group, "first")
        group.update(members=[alice, carol])

        replies = await carol.say_in(group, "hi, I am new")

        assert [chat.text for chat in chats] == ["first", "hi, I am new"]
        assert replies.texts == ["Carol: hi, I am new"]


@run_async
async def test_copies_whose_chat_marks_disagree_are_dropped() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        plaintext = alice.group_plaintext(group, "hi")

        await tester.deliver(alice.envelope(plaintext))  # chat in the payload only
        await tester.deliver(alice.envelope(alice.plaintext("hi"), chat_id=group.group_id))

        assert chats == []
        assert len(tester.broker.acked) == 2


@run_async
async def test_a_copy_from_a_group_the_broker_does_not_show_is_dropped() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice], bot=False)

        await alice.say_in(group, "@Wika?")

        assert chats == [] and len(tester.broker.acked) == 1


@run_async
async def test_reactions_edits_and_deletes_reach_the_runtime_but_streams_and_secrets_do_not() -> None:
    seen: list[tuple[str | None, bool]] = []

    async with BotTester(Bot(label="Wika")) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])

        async def handler(message: Any) -> None:
            payload = json.loads(message.plaintext)
            seen.append((payload["kind"], message.addressed_to_me))
            assert message.chat_id == group.group_id and message.group is not None

        def copy(kind: str, **fields: Any) -> bytes:
            return json.dumps({"version": "v1", "kind": kind, "chat": group.group_id, **fields}).encode()

        for plaintext in (
            copy("tao-silence-reaction", target_client_message_id="m-1", emoji="👍", action="add"),
            copy("tao-silence-edit", target_client_message_id="m-1", text="fixed", edited_at=1),
            copy("tao-silence-delete", target_client_message_id=None, target_client_message_ids=["m-1"]),
            copy("tao-silence-stream", target_client_message_id="m-1", delta="x", state="append"),
            copy("tao-silence-secret-request", request_id="r", prompt="password?", client_message_id="c"),
            copy("tao-silence-read", client_message_ids=["m-1"], read_at=1),
        ):
            await tester.app.process_envelope(alice.envelope(plaintext, chat_id=group.group_id), handler)

        assert seen == [
            ("tao-silence-reaction", False),
            ("tao-silence-edit", False),
            ("tao-silence-delete", False),
        ]
        assert len(tester.broker.acked) == 6


@run_async
async def test_deleted_handler_hears_a_tombstone_in_the_group() -> None:
    bot = Bot(label="Wika")
    gone: list[tuple[str | None, tuple[str, ...], str]] = []

    @bot.deleted
    def forget(chat: Chat, ids: tuple[str, ...]) -> None:
        gone.append((chat.chat_id, ids, chat.account_id))

    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        tombstone = json.dumps(
            {"version": "v1", "kind": "tao-silence-delete", "chat": group.group_id,
             "target_client_message_ids": ["m-7"], "deleted_at": 1}
        ).encode()

        assert await alice.send_in(group, tombstone) == []
        assert gone == [(group.group_id, ("m-7",), alice.account_id)]


@run_async
async def test_a_stream_in_a_group_goes_as_one_message() -> None:
    bot = Bot(label="Wika")

    @bot.message
    async def stream(chat: Chat):  # type: ignore[no-untyped-def]
        for word in ("one ", "two ", "three"):
            yield word

    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])

        replies = await alice.say_in(group, "count", thread_root_id="t-1")

        assert [item.kind for item in replies] == ["tao-silence-message"]
        assert replies.texts == ["one two three"]
        assert replies[0].thread_root_id == "t-1"
        assert replies[0].payload.get("streaming") is None
        assert len(tester.broker.group_sends) == 1


@run_async
async def test_files_go_up_once_as_group_files() -> None:
    bot = Bot(label="Wika")

    @bot.message
    async def files(chat: Chat) -> Any:
        if chat.text == "audio":
            return chat.reply_audio("listen", b"ID3 voice")
        return chat.reply_file(b"%PDF-1.7 report", filename="report.pdf", text="here")

    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])

        replies = await alice.say_in(group, "file please")
        [attachment] = replies.attachments
        [theirs] = bob.inbox.attachments
        assert attachment.blob is not None and attachment.blob == theirs.blob
        assert tester.broker.group_files == {attachment.blob.file_id: group.group_id}
        assert await bob.download(theirs) == b"%PDF-1.7 report"

        # An inline attachment (a voice reply) is uploaded as a group file too.
        audio = await alice.say_in(group, "audio")
        [voice] = audio.attachments
        assert voice.blob is not None and voice.data is None
        assert tester.broker.group_files[voice.blob.file_id] == group.group_id
        assert await alice.download(voice) == b"ID3 voice"


@run_async
async def test_a_handler_reads_a_file_the_history_package_carries() -> None:
    bot = Bot(label="Wika")
    read: list[bytes] = []

    @bot.message
    async def read_history(chat: Chat) -> None:
        for entry in chat.history:
            for attachment in entry.attachments:
                read.append(await chat.download(attachment))

    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        blob = await tester.broker.upload_group_file(group.group_id, b"photo bytes")
        entry = {
            "client_message_id": "m-1", "author_account_id": alice.account_id,
            "sent_at": 1792600000000, "text": "look",
            "attachments": [{"kind": "image", "filename": "a.jpg", "mime_type": "image/jpeg",
                             "data": "", "blob": blob.as_payload()}],
        }

        await alice.say_in(group, "what is in the photo?", history=[entry])

        assert read == [b"photo bytes"]


@pytest.mark.parametrize(
    ("answer", "error"),
    [
        (lambda chat: chat.banner("hi"), "bot chat banners are not in groups"),
        (lambda chat: chat.request_secret("password?"), "secret requests are not in groups"),
        (lambda chat: chat.mark_read(), "read receipts are not in groups"),
        (lambda chat: "Pick one :::[Yes] [No]", "buttons are not in groups"),
    ],
)
@run_async
async def test_banners_secrets_receipts_and_buttons_in_a_group_are_errors(answer: Any, error: str) -> None:
    bot = Bot(label="Wika")

    @bot.message
    def handler(chat: Chat) -> Any:
        return answer(chat)

    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])

        replies = await alice.say_in(group, "?")

        assert replies == []
        assert tester.broker.group_sends == []
        if tester.failures:
            [failure] = tester.errors
        else:
            # Returned from the handler, the reply fails as it goes out: logged, acknowledged.
            with pytest.raises(GroupFeatureError) as raised:
                await tester.app.deliver_group(group.group_id, answer(_group_chat(tester, alice, group)))
            failure = raised.value
        assert isinstance(failure, GroupFeatureError) and error in str(failure)
        assert tester.broker.acked


def _group_chat(tester: BotTester, person: Any, group: Any) -> Chat:
    from tao_bot.app import decode_plaintext

    record = tester.app.groups.get(group.group_id)
    assert record is not None
    envelope = person.envelope(person.group_plaintext(group, "?"), chat_id=group.group_id)
    from tao_bot.app import TaoBotMessage

    message = TaoBotMessage(
        envelope=envelope,
        plaintext=b"{}",
        sender_encryption_public_key=person.keys.encryption_public_key,
        runtime=tester.app,
        chat_id=group.group_id,
        group=record.info(tester.account_id),
    )
    decoded = decode_plaintext(person.group_plaintext(group, "?"))
    assert decoded is not None
    return Chat(message, decoded)


@run_async
async def test_a_reaction_goes_to_every_person_without_a_push() -> None:
    bot = Bot(label="Wika")

    @bot.message
    async def eyes(chat: Chat) -> str:
        await chat.send(chat.react("👀"))
        return "done"

    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])

        replies = await alice.say_in(group, "think", client_message_id="q-1")

        reaction, answer = replies
        assert reaction.kind == "tao-silence-reaction"
        assert reaction.payload["chat"] == group.group_id
        assert reaction.payload["target_client_message_id"] == "q-1"
        assert reaction.push_behavior == "suppress"
        assert answer.text == "done"
        assert [item.kind for item in bob.inbox] == ["tao-silence-reaction", "tao-silence-message"]


@run_async
async def test_bot_send_writes_into_a_group_by_its_id() -> None:
    bot = Bot(label="Wika")
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])

        sent = await bot.send(group.group_id, "Good morning", thread_root_id="t-9")

        assert sent is not None and sent.recipient_account_id == group.group_id
        assert alice.inbox.texts == bob.inbox.texts == ["Good morning"]
        assert alice.inbox[0].client_message_id == sent.client_message_id
        assert alice.inbox[0].thread_root_id == "t-9"
        assert [info.group_id for info in bot.groups] == [group.group_id]
        assert bot.group(group.group_id) is not None


@run_async
async def test_the_bot_cannot_write_to_an_archived_group_or_one_it_left() -> None:
    bot = Bot(label="Wika")
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        archived = tester.group("Old", [alice])
        removed = tester.group("Without the bot", [alice])
        archived.update(archived=True)
        removed.update(bot=False)

        with pytest.raises(GroupUnavailable, match="archived"):
            await bot.send(archived.group_id, "hello?")
        with pytest.raises(GroupUnavailable, match="no longer a member"):
            await bot.send(removed.group_id, "hello?")
        with pytest.raises(GroupUnavailable, match="not in group"):
            await bot.send(new_group_id(), "hello?")
        assert tester.broker.group_sends == []


@run_async
async def test_missing_members_get_their_copy_and_a_reader_the_document_does_not_list_does_not() -> None:
    bot = Bot(label="Wika")
    async with BotTester(bot) as tester:
        alice, bob, eve = tester.person("Alice"), tester.person("Bob"), tester.person("Eve")
        group = tester.group("Family", [alice])
        await bot.send(group.group_id, "first")
        # The admin adds Bob after the bot read the group; the broker also names Eve, whom no
        # document lists.
        group.update(members=[alice, bob])
        tester.broker.extra_missing.add(eve.account_id)

        sent = await bot.send(group.group_id, "second")

        assert bob.inbox.texts == ["second"]
        assert bob.inbox[0].client_message_id == sent.client_message_id
        assert eve.inbox == []
        assert len(tester.broker.group_sends) == 3


@run_async
async def test_a_document_that_does_not_verify_is_not_applied() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, mallory = tester.person("Alice"), tester.person("Mallory")
        group = tester.group("Family", [alice])
        await alice.say_in(group, "one")
        # The broker shows a revision 2 the admin never signed, with Mallory in it.
        forged = replace(
            group.document,
            revision=2,
            previous=group_document_hash(group.document),
            members=tuple(sorted([alice.account_id, mallory.account_id])),
        )
        tester.broker.add_group_revision(forged)

        await mallory.say_in(group, "let me in")
        await bot.send(group.group_id, "news")

        assert [chat.text for chat in chats] == ["one"]
        assert mallory.inbox.texts == []
        assert tester.app.groups.get(group.group_id).latest.revision == 1


@run_async
async def test_a_new_group_from_another_admin_is_held_until_accepted() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        first = tester.group("Family", [alice])
        await alice.say_in(first, "hello")
        assert tester.app.groups.server_admin_account_id == tester.admin.account_id
        other_admin = tester.person("Other admin")
        foreign = tester.group("Elsewhere", [alice], admin=other_admin)

        await alice.say_in(foreign, "hello there")
        assert [chat.text for chat in chats] == ["hello"]
        assert foreign.group_id in tester.app.groups.held

        assert bot.accept_group_admin(foreign.group_id)
        await tester.app.sync_groups()
        await alice.say_in(foreign, "and now?")

        assert [chat.text for chat in chats] == ["hello", "and now?"]
        assert foreign.group_id not in tester.app.groups.held
        assert tester.app.groups.server_admin_account_id == tester.admin.account_id


@run_async
async def test_a_group_handed_over_follows_its_new_admin() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        old_admin = tester.admin
        group = tester.group("Family", [alice])
        await alice.say_in(group, "before")
        assert tester.app.groups.server_admin_account_id == old_admin.account_id

        # The server's admin changed; the previous one hands the group over.
        nadia = tester.person("Nadia")
        group.hand_over(nadia)
        await tester.app.sync_groups()
        record = tester.app.groups.get(group.group_id)
        assert record.admin_account_id == nadia.account_id
        assert [item.document.revision for item in record.revisions] == [1, 2]
        assert tester.app.groups.server_admin_account_id == nadia.account_id
        assert tester.app.groups.former_server_admins == {old_admin.account_id}

        # The new admin's revisions apply; its new groups and the previous admin's are not foreign.
        group.update(members=[alice, bob])
        await tester.app.sync_groups()
        assert tester.app.groups.get(group.group_id).latest.revision == 3
        await bob.say_in(group, "after")
        newer = tester.group("Newer", [alice], admin=nadia)
        older = tester.group("Older", [alice], admin=old_admin)
        await alice.say_in(newer, "new admin's")
        await alice.say_in(older, "old admin's")
        assert [chat.text for chat in chats] == ["before", "after", "new admin's", "old admin's"]
        assert not tester.app.groups.held

        # The pins survive the state file.
        restored = GroupStore.from_state(json.loads(json.dumps(tester.app.groups.as_state())))
        assert restored.former_server_admins == {old_admin.account_id}
        assert restored.get(group.group_id).admin_account_id == nadia.account_id


@run_async
async def test_a_bot_that_first_meets_a_handed_over_group_checks_it_through_the_chain() -> None:
    bot = Bot(label="Wika")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        old_admin = tester.admin
        group = tester.group("Family", [alice])
        nadia = tester.person("Nadia")
        group.hand_over(nadia)
        await alice.say_in(group, "handed over")
        assert tester.app.groups.get(group.group_id).admin_account_id == nadia.account_id
        group.update(title="Family, Nadia's")
        await alice.say_in(group, "renamed")
        assert [chat.text for chat in chats] == ["handed over", "renamed"]
        assert tester.app.groups.server_admin_account_id == nadia.account_id
        assert tester.app.groups.former_server_admins == {old_admin.account_id}


@run_async
async def test_a_group_signed_over_without_the_previous_admin_is_not_applied() -> None:
    bot = Bot(label="Wika")
    async with BotTester(bot) as tester:
        alice, mallory = tester.person("Alice"), tester.person("Mallory")
        group = tester.group("Family", [alice])
        await bot.send(group.group_id, "one")
        # The broker shows a revision 2 naming Mallory as the admin, signed by Mallory alone.
        current = group.document
        forged = sign_group_document(
            mallory.keys,
            replace(
                current, revision=2, previous=group_document_hash(current),
                admin_account_id=mallory.account_id, members=(alice.account_id, mallory.account_id),
            ),
        )
        tester.broker.add_group_revision(forged)

        await tester.app.sync_groups()
        await bot.send(group.group_id, "two")

        record = tester.app.groups.get(group.group_id)
        assert (record.admin_account_id, record.latest.revision) == (tester.admin.account_id, 1)
        assert mallory.inbox.texts == []


@run_async
async def test_the_broker_cannot_roll_a_group_back() -> None:
    bot = Bot(label="Wika")
    async with BotTester(bot) as tester:
        alice, bob = tester.person("Alice"), tester.person("Bob")
        group = tester.group("Family", [alice, bob])
        group.update(members=[alice])
        await bot.send(group.group_id, "one")
        # The broker shows revision 1 again, where Bob is still a member.
        revisions = tester.broker.group_revisions_by_id[group.group_id]
        tester.broker.group_revisions_by_id[group.group_id] = revisions[:1]

        await tester.app.sync_groups()
        await bot.send(group.group_id, "two")

        assert tester.app.groups.get(group.group_id).latest.revision == 2
        assert bob.inbox.texts == []


@run_async
async def test_inbox_and_live_socket_revisions_make_the_bot_read_the_groups() -> None:
    async with BotTester(Bot(label="Wika")) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        app = tester.app
        app.groups_live = True

        tester.broker.inbox = _inbox_with(tester.broker.inbox, tester.broker)  # type: ignore[method-assign]
        await app.inbox_envelopes()
        assert app.groups.get(group.group_id) is not None
        assert app.groups.revision == tester.broker.groups_revision

        group.update(title="Family & friends")
        app.groups_changed(tester.broker.groups_revision)
        for task in list(app._group_tasks):
            await task
        assert app.groups.get(group.group_id).latest.title == "Family & friends"
        assert GroupsRevision.from_payload({"type": "groups", "revision": 4}) == GroupsRevision(4)
        assert GroupsRevision.from_payload({"type": "groups"}) is None


def _inbox_with(inbox: Any, broker: Any) -> Any:
    async def with_revision() -> dict[str, Any]:
        return {**await inbox(), "groups_revision": broker.groups_revision}

    return with_revision


@run_async
async def test_the_group_store_round_trips_through_the_state_file(tmp_path: Path) -> None:
    async with BotTester(Bot(label="Wika")) as tester:
        alice = tester.person("Alice")
        group = tester.group("Family", [alice])
        alice.leave(group)
        foreign = tester.group("Elsewhere", [alice], admin=tester.person("Other"))
        await tester.app.sync_groups()
        store = tester.app.groups
        assert foreign.group_id in store.held
        assert store.get(group.group_id).leaves

        keys = AccountKeys.generate()
        path = tmp_path / "state.json"
        write_state(str(path), keys, "device", "Wika", None, set(), groups=store.as_state())
        restored = GroupStore.from_state(json.loads(path.read_text())["groups"])

        assert restored.as_state() == store.as_state()
        assert restored.server_admin_account_id == tester.admin.account_id
        record = restored.get(group.group_id)
        assert record is not None and record.latest == group.document
        assert record.membership().members == ()
        assert restored.held[foreign.group_id] == foreign.document


def test_a_damaged_group_record_is_left_out() -> None:
    admin = AccountKeys.generate()
    document = sign_group_document(
        admin,
        GroupDocument(new_group_id(), 1, "", admin.account_id, "T", False, (admin.account_id,), None, 1),
    )
    good = GroupRecord(document.group_id, admin.account_id, [GroupRevisionRecord(document, 0)])
    state = {"groups": {document.group_id: good.as_state(), new_group_id(): {"revisions": "nope"}}}

    store = GroupStore.from_state(state)

    assert list(store.groups) == [document.group_id]
    assert GroupStore.from_state("garbage").groups == {}


@run_async
async def test_a_token_bot_never_writes_to_a_group() -> None:
    from tao_bot.app import TaoBotTokenApp

    app = TaoBotTokenApp.__new__(TaoBotTokenApp)
    with pytest.raises(GroupUnavailable):
        await app.deliver(new_group_id(), "hi")


@run_async
async def test_a_bot_without_groups_in_its_runtime_still_answers_direct_messages() -> None:
    bot = Bot(label="Echo")
    chats = heard(bot)
    async with BotTester(bot) as tester:
        alice = tester.person("Alice")
        replies = await alice.say("hi")
        assert replies.texts == ["Alice: hi"]
        assert chats[0].chat_id is None and not chats[0].is_group and chats[0].addressed_to_me
        assert isinstance(tester.app, TaoBotApp)
