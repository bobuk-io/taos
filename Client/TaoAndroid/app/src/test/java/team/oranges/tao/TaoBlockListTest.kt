package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * docs/client.md "Blocking and reporting" on Android (2.4): the block list kept sealed on the
 * device for one account, and what a blocked signer's envelopes and messages become.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoBlockListTest {
    private val me = "MyAccount0123456789abcdefghijklmnopqrstuvwxy"
    private val blockedPerson = "Blocked0123456789abcdefghijklmnopqrstuvwxyz"
    private val friend = "Friend0123456789abcdefghijklmnopqrstuvwxyzA"
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
    private val directory: File get() = ApplicationProvider.getApplicationContext<Context>().filesDir

    private fun envelope(sender: String, chatId: String? = null, delegatedBy: String? = null) =
        RemoteEnvelope("env-1", sender, "device", me, 1_800_000_000_000L, "nonce", "cipher", "sig", 7, delegatedBy, chatId)

    // MARK: Kept on the device

    @Test fun theListIsSealedAndReadBackForItsAccountOnly() {
        val file = TaoBlockList.file(directory).also(TaoBlockList::clear)
        assertNull("nothing kept yet", TaoBlockList.load(file, sealer, me))
        TaoBlockList.save(file, sealer, me, setOf(blockedPerson, friend))
        assertEquals(setOf(blockedPerson, friend), TaoBlockList.load(file, sealer, me))
        // Sealed: the ids are not in the file as text.
        assertFalse(String(file.readBytes(), Charsets.ISO_8859_1).contains(blockedPerson))
        // Another account on this device reads none of it.
        assertNull(TaoBlockList.load(file, sealer, friend))
        // Another store key (a wiped and reinstalled app) reads none of it either, and nothing throws.
        assertNull(TaoBlockList.load(file, TaoLocalSealer(TaoLocalSealer.randomKey()), me))
        // An empty list is kept as empty, not as "unknown".
        TaoBlockList.save(file, sealer, me, emptySet())
        assertEquals(emptySet<String>(), TaoBlockList.load(file, sealer, me))
        TaoBlockList.clear(file)
        assertNull(TaoBlockList.load(file, sealer, me))
    }

    @Test fun aFailedBlocksReadKeepsTheList() {
        // The repository's syncBlocks reads GET /v1/blocks first and keeps the list only from an answer:
        // a failure throws before anything is written, so what is kept still drops the blocked signer.
        val file = TaoBlockList.file(directory).also(TaoBlockList::clear)
        TaoBlockList.save(file, sealer, me, setOf(blockedPerson))
        val failedRead: () -> Set<String> = { throw TaoServerException(503, "unavailable", null) }
        val kept = try { failedRead().also { TaoBlockList.save(file, sealer, me, it) } } catch (_: TaoServerException) { null }
        assertNull(kept)
        val afterRestart = TaoBlockList.load(file, sealer, me) ?: emptySet()
        assertEquals(setOf(blockedPerson), afterRestart)
        assertTrue(TaoBlockList.drops(envelope(blockedPerson), me, afterRestart))
        TaoBlockList.clear(file)
    }

    @Test fun theJsonCarriesItsAccount() {
        val json = TaoBlockList.encode(me, setOf(friend, blockedPerson))
        assertEquals(setOf(friend, blockedPerson), TaoBlockList.decode(json, me))
        assertNull(TaoBlockList.decode(json, friend))
        assertNull(TaoBlockList.decode("not json", me))
    }

    // MARK: Incoming

    @Test fun aBlockedSignersDirectEnvelopeIsDroppedBeforeOpening() {
        val blocked = setOf(blockedPerson)
        // Direct: dropped (the inbox acknowledges a dropped envelope, as any it cannot open), never shown nor notified.
        assertTrue(TaoBlockList.drops(envelope(blockedPerson), me, blocked))
        // By its signer: a bot speaking for a blocked account is that account.
        assertTrue(TaoBlockList.drops(envelope("SomeBot0123456789", delegatedBy = blockedPerson), me, blocked))
        assertFalse(TaoBlockList.drops(envelope(blockedPerson, delegatedBy = friend), me, blocked))
        // Others and this account itself are never dropped, even if the list names it.
        assertFalse(TaoBlockList.drops(envelope(friend), me, blocked))
        assertFalse(TaoBlockList.drops(envelope(me), me, blocked + me))
        // We and group copies are kept, so threads hold.
        assertFalse(TaoBlockList.drops(envelope(blockedPerson, chatId = TaoWe.CHAT_ID), me, blocked))
        assertFalse(TaoBlockList.drops(envelope(blockedPerson, chatId = "grp_0123456789abcdefghijkl"), me, blocked))
    }

    // MARK: Outgoing

    @Test fun aReactionInWeOrAGroupIsNotSealedForABlockedMember() {
        val blocked = setOf(blockedPerson)
        val skipped = TaoBlockList.skipsOf(TaoWire.reaction("m1", "👍", true).getString("kind"), me, blocked + me)
        assertEquals("never this account itself", blocked, skipped)
        // An edit still goes to everyone, so what they already have stays right.
        assertTrue(TaoBlockList.skipsOf(TaoWire.edit("m1", "text").getString("kind"), me, blocked).isEmpty())
        assertTrue(TaoBlockList.skipsOf(null, me, blocked).isEmpty())
        // The broker names the blocked member missing: they are owed nothing, others still are.
        val we = TaoWeState(true, listOf(me, friend, blockedPerson).map { TaoWeMember(it, null, "e", "s") })
        assertEquals(listOf(friend), taoWeOwed(setOf(me) + skipped, setOf(friend, blockedPerson), we).map { it.accountId })
    }

    @Test fun aBlockedMembersGroupMessageIsCollapsedAndNotNotified() {
        val blocked = setOf(blockedPerson)
        val inWe = TaoMessage("w1", TaoWe.CHAT_ID, "spam", 1, 1, false, "received", authorId = blockedPerson)
        assertTrue(TaoBlockList.collapses(inWe, me, blocked))
        assertFalse(TaoBlockList.collapses(inWe.copy(authorId = friend), me, blocked))
        assertFalse(TaoBlockList.collapses(inWe.copy(outgoing = true, authorId = null), me, blocked))
        // A direct chat never collapses: its messages are dropped before they arrive.
        assertFalse(TaoBlockList.collapses(inWe.copy(contactId = blockedPerson, authorId = null), me, blocked))
        // The chat list's preview stays collapsed too.
        val summary = TaoChatSummary(TaoWe.contact(), inWe, unread = 1, typing = false)
        val words = TaoPreviewWords(photo = "Photo", video = "Video", voice = "Voice message", file = { "File · $it" },
            typing = "typing…", message = "Message", sayHello = "Say hello", botStart = "Bot")
        val preview = taoRowPreview(summary, words, author = { "Anna" },
            collapsed = { message -> "Message from a blocked person".takeIf { TaoBlockList.collapses(message, me, blocked) } })
        assertEquals("Anna: Message from a blocked person", preview.text)
        assertEquals("Anna: hi", taoRowPreview(summary.copy(lastMessage = inWe.copy(text = "hi", authorId = friend)), words,
            author = { "Anna" }, collapsed = { message -> "Message from a blocked person".takeIf { TaoBlockList.collapses(message, me, blocked) } }).text)
        // A push for a blocked account shows nothing, in any chat.
        assertTrue(TaoBlockList.isBlocked(blockedPerson, me, blocked))
        assertFalse(TaoBlockList.isBlocked(null, me, blocked))
    }
}
