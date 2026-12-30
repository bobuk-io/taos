package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.nio.file.Files

/**
 * Big files in parts (docs/protocol.md "Big files in parts", `blob.parts`): the descriptor and its
 * checks, the parts each sealed and opened on their own under the file's one key, the cache asking
 * about every part, the `file_ids` hint, and the reads that take a picked file a part at a time.
 */
class TaoFilePartsTest {
    private val key = TaoBlobCrypto.encode(ByteArray(32) { 7 })
    private val digest = "a".repeat(64)
    private fun id(c: Char) = c.toString().repeat(32)

    @Test fun aFileInPartsDecodesByItsPartsAndEncodesTheFirstOneOnTop() {
        val json = JSONObject().put("key_b64", key).put("size_bytes", 67_108_846L)
            .put("file_id", id('f')).put("sha256", "b".repeat(64))
            .put("parts", JSONArray()
                .put(JSONObject().put("file_id", id('1')).put("sha256", digest).put("size_bytes", 67_108_864L))
                .put(JSONObject().put("file_id", id('2')).put("sha256", digest).put("size_bytes", 38L)))
        val blob = TaoBlobDescriptor.fromJson(json)
        blob.validate()
        // The parts decide: the first one names the file whatever the top said.
        assertEquals(id('1'), blob.fileId)
        assertEquals(digest, blob.sha256)
        assertEquals(listOf(id('1'), id('2')), blob.fileIds)
        assertEquals(67_108_864L + 38, blob.ciphertextBytes)
        assertEquals(listOf(TaoBlobCrypto.PART_PLAINTEXT_BYTES.toLong(), 10L), blob.partDescriptors().map { it.sizeBytes })
        assertTrue(blob.partDescriptors().all { it.parts == null && it.keyB64 == key })
        val encoded = blob.toJson()
        assertEquals(id('1'), encoded.getString("file_id"))
        assertEquals(digest, encoded.getString("sha256"))
        assertEquals(2, encoded.getJSONArray("parts").length())
        assertEquals(blob, TaoBlobDescriptor.fromJson(encoded))
        // An attachment carries it through its own JSON.
        val attachment = TaoAttachment("file", "big.bin", "application/octet-stream", blob = blob)
        assertEquals(blob, TaoAttachment.fromJson(attachment.toJson()).blob)
        // A descriptor without the top ids reads the same.
        val bare = JSONObject().put("key_b64", key).put("size_bytes", 10L)
            .put("parts", JSONArray().put(JSONObject().put("file_id", id('3')).put("sha256", digest).put("size_bytes", 38L)))
        assertEquals(id('3'), TaoBlobDescriptor.fromJson(bare).fileId)
    }

    @Test fun aSmallFileKeepsOneFileIdAndNoParts() {
        val blob = TaoBlobDescriptor(id('a'), key, digest, 3)
        assertFalse(blob.toJson().has("parts"))
        assertEquals(listOf(id('a')), blob.fileIds)
        assertEquals(listOf(blob), blob.partDescriptors())
        assertThrows(IllegalArgumentException::class.java) { blob.copy(sizeBytes = TaoBlobCrypto.PART_PLAINTEXT_BYTES + 1L).validate() }
    }

    @Test fun partsThatDoNotAddUpRepeatOrDisagreeAreRefused() {
        val part = TaoBlobPart(id('1'), digest, 38)
        fun blob(parts: List<TaoBlobPart>, size: Long, top: String = parts.firstOrNull()?.fileId ?: id('1')) =
            TaoBlobDescriptor(top, key, digest, size, parts)
        blob(listOf(part), 10).validate()
        for (bad in listOf(
            blob(emptyList(), 0), blob(listOf(part), 11), blob(listOf(part, part), 20), blob(listOf(part), 10, top = id('9')),
            blob(listOf(TaoBlobPart(id('1'), digest, 27)), -1),
            blob(listOf(TaoBlobPart(id('1'), digest, 64L * 1024 * 1024 + 1)), 64L * 1024 * 1024 - 27),
            blob(listOf(TaoBlobPart("ABC", digest, 38)), 10),
        )) assertThrows(IllegalArgumentException::class.java) { bad.validate() }
        assertThrows(Exception::class.java) {
            TaoBlobDescriptor.fromJson(JSONObject().put("key_b64", key).put("size_bytes", 0L).put("parts", JSONArray()))
        }
    }

    /**
     * A sender names the number of parts. More than [TaoBlobCrypto.MAX_PARTS] (500, about 31.25 GiB —
     * deleting a message lists at most 500 file ids) is an invalid attachment, however well they add up.
     */
    @Test fun moreThanFiveHundredPartsAreRefused() {
        fun blob(count: Int): TaoBlobDescriptor {
            val parts = (0 until count).map { TaoBlobPart(String.format("%032x", it + 1), digest, TaoBlobCrypto.MAX_ENCRYPTED_BYTES.toLong()) }
            return TaoBlobDescriptor(parts[0].fileId, key, digest, count.toLong() * TaoBlobCrypto.PART_PLAINTEXT_BYTES, parts)
        }
        assertEquals(500, TaoBlobCrypto.MAX_PARTS)
        blob(500).validate()
        for (count in listOf(501, 5000)) assertThrows(IllegalArgumentException::class.java) { blob(count).validate() }
        val json = blob(501).toJson()
        assertThrows(Exception::class.java) { TaoBlobDescriptor.fromJson(json).validate() }
        // The largest file a sender may put in parts.
        assertEquals(500L * TaoBlobCrypto.PART_PLAINTEXT_BYTES, TaoBlobCrypto.MAX_FILE_BYTES)
    }

    /** Joining parts allocates for the bytes that came, not for the size a descriptor claims. */
    @Test fun partsAreJoinedAsTheyComeNotByTheClaimedSize() {
        val joiner = TaoPartsJoiner(Int.MAX_VALUE - 8L)
        joiner.append(byteArrayOf(1, 2, 3))
        assertEquals(3, joiner.size)
        assertThrows(IllegalStateException::class.java) { joiner.result() }
        val exact = TaoPartsJoiner(5)
        exact.append(byteArrayOf(1, 2, 3)); exact.append(byteArrayOf(4, 5))
        assertArrayEquals(byteArrayOf(1, 2, 3, 4, 5), exact.result())
        assertThrows(IllegalStateException::class.java) { TaoPartsJoiner(2).append(byteArrayOf(1, 2, 3)) }
        // A file over what one array holds is refused before anything is read.
        assertThrows(IllegalArgumentException::class.java) { TaoPartsJoiner(TaoBlobCrypto.MAX_FILE_BYTES) }
    }

    /** `plaintext` sealed in parts of `size` under one key, as an upload would: the descriptor and each part's ciphertext. */
    private fun sealed(plaintext: ByteArray, size: Int): Pair<TaoBlobDescriptor, List<ByteArray>> {
        val raw = TaoBlobCrypto.newKey()
        val ciphertexts = (plaintext.indices step size).map { TaoBlobCrypto.seal(plaintext, it, minOf(size, plaintext.size - it), raw) }
        val parts = ciphertexts.mapIndexed { index, bytes -> TaoBlobDescriptor(('1' + index).toString().repeat(32), TaoBlobCrypto.encode(raw), TaoBlobCrypto.sha256(bytes), bytes.size - 28L) }
        return taoPartsDescriptor(parts, plaintext.size.toLong()) to ciphertexts
    }

    @Test fun eachPartOpensOnItsOwnUnderTheOneKeyAndTheyJoinInOrder() {
        val plaintext = ByteArray(250) { (it * 3).toByte() }
        val (blob, ciphertexts) = sealed(plaintext, 100)
        assertEquals(listOf(128L, 128L, 78L), blob.parts?.map { it.sizeBytes })
        val joined = blob.partDescriptors().zip(ciphertexts).flatMap { (part, bytes) -> TaoBlobCrypto.decrypt(part, bytes).toList() }
        assertArrayEquals(plaintext, joined.toByteArray())
        assertEquals(3, ciphertexts.map { it.copyOf(12).toList() }.toSet().size)
        // A part in another's place fails its own check; the whole descriptor is never opened at once.
        assertThrows(IllegalArgumentException::class.java) { TaoBlobCrypto.decrypt(blob.partDescriptors()[0], ciphertexts[1]) }
        assertThrows(IllegalArgumentException::class.java) { TaoBlobCrypto.decrypt(blob, ciphertexts[0]) }
    }

    @Test fun theCacheAsksAboutEveryPartAndOpensTheWholeFile() {
        val root = Files.createTempDirectory("tao-parts-cache").toFile()
        try {
            val cache = TaoBlobCache(root, "https://one", "account")
            val plaintext = ByteArray(250) { it.toByte() }
            val (blob, ciphertexts) = sealed(plaintext, 100)
            val parts = blob.partDescriptors()
            cache.put(parts[0], ciphertexts[0]); cache.put(parts[1], ciphertexts[1])
            assertFalse(cache.contains(blob))
            assertNull(cache.open(blob))
            assertThrows(IllegalStateException::class.java) { cache.pinCached(blob, true) }
            cache.put(parts[2], ciphertexts[2])
            assertTrue(cache.contains(blob))
            assertArrayEquals(plaintext, cache.open(blob))
            cache.pinCached(blob, true)
            assertTrue(cache.isPinned(blob))
            assertTrue(parts.all(cache::isPinned))
            cache.pinCached(blob, false)
            assertFalse(cache.isPinned(blob))
            assertThrows(IllegalArgumentException::class.java) { cache.put(blob, ciphertexts[0]) }
            cache.remove(blob)
            assertTrue(parts.none(cache::contains))
        } finally { root.deleteRecursively() }
    }

    @Test fun theFileIdsHintNamesEveryPartInOrder() {
        val (blob, _) = sealed(ByteArray(250), 100)
        val small = TaoBlobDescriptor(id('c'), key, digest, 1)
        val payload = JSONObject().put("version", "v1").put("kind", "tao-silence-message").put("attachments", JSONArray()
            .put(TaoAttachment("file", "big.bin", "application/octet-stream", blob = blob).toJson())
            .put(TaoAttachment("image", "a.png", "image/png", blob = small).toJson()))
        assertEquals(blob.fileIds + id('c'), TaoWire.fileIds(payload))
        val deleted = TaoMessage("m-1", "peer", "", 1, 1, true, "sent",
            attachments = listOf(TaoAttachment("file", "big.bin", "application/octet-stream", blob = blob)))
        assertEquals(blob.fileIds, taoDeleteRequest("peer", listOf(deleted)).getJSONArray("file_ids").let { a -> (0 until a.length()).map(a::getString) })
    }

    /** A stream that hands out at most 5 bytes a read, as a provider's pipe may. */
    private fun trickle(bytes: ByteArray): InputStream = object : InputStream() {
        val inner = ByteArrayInputStream(bytes)
        override fun read(): Int = inner.read()
        override fun read(b: ByteArray, off: Int, len: Int): Int = inner.read(b, off, minOf(len, 5))
    }

    @Test fun aPickedFileIsReadAPartAtATime() {
        val bytes = ByteArray(23) { it.toByte() }
        // Without a size it grows as the bytes come, never past the limit.
        assertArrayEquals(bytes.copyOf(10), taoReadUpTo(trickle(bytes), 10, null))
        assertArrayEquals(bytes, taoReadUpTo(trickle(bytes), 64, null))
        // A size known up front is the array's, exactly, whether it is right, short or long.
        assertArrayEquals(bytes, taoReadUpTo(trickle(bytes), 64, 23))
        assertArrayEquals(bytes, taoReadUpTo(trickle(bytes), 64, 4))
        assertArrayEquals(bytes, taoReadUpTo(trickle(bytes), 64, 40))
        assertArrayEquals(ByteArray(0), taoReadUpTo(trickle(ByteArray(0)), 64, 0))
        val buffer = ByteArray(10)
        val input = trickle(bytes)
        assertEquals(10, taoReadFully(input, buffer))
        assertEquals(9, taoReadFully(input, buffer, 1))
        assertEquals(3, taoReadFully(input, buffer, 7))
        assertEquals(1, taoReadFully(input, buffer, 5))
        assertEquals(0, taoReadFully(input, buffer, 5))
    }
}
