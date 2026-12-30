package team.oranges.tao

import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class TaoBlobCacheTest {
    @Test fun defaultsNamespacesAgeLruAndPersistentPins() {
        val root = Files.createTempDirectory("tao-cache-test").toFile()
        var now = 1000L
        try {
            val cache = TaoBlobCache(root, "https://one/", "account", { now })
            assertEquals(TaoCacheSettings(), cache.settings())
            fun blob(id: Char): Pair<TaoBlobDescriptor, ByteArray> {
                val (bytes, key) = TaoBlobCrypto.encrypt(byteArrayOf(id.code.toByte()))
                return TaoBlobDescriptor(id.toString().repeat(32), key, TaoBlobCrypto.sha256(bytes), 1) to bytes
            }
            val (a, bytesA) = blob('a'); val (b, bytesB) = blob('b'); val (c, bytesC) = blob('c')
            cache.put(a, bytesA, pin = true)
            now++; cache.put(b, bytesB)
            now++; cache.put(c, bytesC)
            cache.setSettings(TaoCacheSettings(30, 29))
            assertNotNull(cache.read(a)); assertNull(cache.read(b)); assertNotNull(cache.read(c))
            assertNull(TaoBlobCache(root, "https://two", "account", { now }).read(a))
            assertNull(TaoBlobCache(root, "https://one", "other-account", { now }).read(a))
            val reopened = TaoBlobCache(root, "https://one", "account", { now })
            assertTrue(reopened.isPinned(a)); assertEquals(TaoCacheSettings(30, 29), reopened.settings())
            now += 31L * 86400000
            reopened.cleanup()
            assertNotNull(reopened.read(a)); assertNull(reopened.read(c))
            reopened.setSettings(TaoCacheSettings(0, 0))
            assertNotNull(reopened.read(a))
            reopened.pinCached(a, false)
            assertNull(reopened.read(a))
            assertThrows(IllegalStateException::class.java) { reopened.pinCached(b, true) }
            // Inline/unsent data has no descriptor and never enters this cache.
            val legacy = java.io.File(root, "legacy-only.bin").apply { writeBytes(byteArrayOf(42)) }
            reopened.cleanup(); assertTrue(legacy.exists())
        } finally { root.deleteRecursively() }
    }
    @Test fun aCachedFileIsDecryptedOnceAndAVerifiedPutIsNotDecryptedAgain() {
        val root = Files.createTempDirectory("tao-cache-open-test").toFile()
        try {
            val cache = TaoBlobCache(root, "https://one", "account")
            val plain = "a file".toByteArray()
            val (bytes, key) = TaoBlobCrypto.encrypt(plain)
            val blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(bytes), plain.size.toLong())
            cache.put(blob, bytes, verified = true)
            assertArrayEquals(plain, cache.open(blob))
            assertArrayEquals(bytes, cache.read(blob))
            // The caller vouches for a verified put; a read still checks what is on disk.
            cache.put(blob, ByteArray(bytes.size), verified = true)
            assertNull(cache.open(blob))
            assertNull(cache.read(blob))
            assertThrows(IllegalArgumentException::class.java) { cache.put(blob, bytes.copyOf(bytes.size + 1), verified = true) }
        } finally { root.deleteRecursively() }
    }
    @Test fun corruptedCacheRetriesAndNeverPinsInvalidBytes() {
        val root = Files.createTempDirectory("tao-cache-corrupt-test").toFile()
        try {
            val cache = TaoBlobCache(root, "https://one", "account")
            val (bytes, key) = TaoBlobCrypto.encrypt(byteArrayOf(1))
            val blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(bytes), 1)
            cache.put(blob, bytes)
            root.walk().single { it.extension == "enc" }.writeBytes(ByteArray(bytes.size))
            assertNull(cache.read(blob)); assertFalse(cache.isPinned(blob))
            assertThrows(IllegalArgumentException::class.java) { cache.put(blob, ByteArray(bytes.size), pin = true) }
            assertFalse(cache.isPinned(blob))
        } finally { root.deleteRecursively() }
    }

    @Test fun containsLooksOnlyAtTheFileAndItsSize() {
        val root = Files.createTempDirectory("tao-cache-contains-test").toFile()
        try {
            val cache = TaoBlobCache(root, "https://one", "account")
            val (bytes, key) = TaoBlobCrypto.encrypt(byteArrayOf(1, 2, 3))
            val blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(bytes), 3)
            assertFalse(cache.contains(blob))
            cache.put(blob, bytes)
            assertTrue(cache.contains(blob))
            root.walk().single { it.extension == "enc" }.writeBytes(ByteArray(5))
            assertFalse(cache.contains(blob))
        } finally { root.deleteRecursively() }
    }

    /** A video bubble's prefetch and the viewer opened on it share one download and its progress. */
    @Test fun aSecondRequestJoinsTheRunningTransfer() = runBlocking {
        val transfers = TaoFileTransfers(CoroutineScope(SupervisorJob() + Dispatchers.Default))
        val fetches = AtomicInteger()
        val release = CompletableDeferred<Unit>()
        val heard = mutableListOf<Long>()
        val fetch: suspend ((Long, Long) -> Unit) -> ByteArray = { report ->
            fetches.incrementAndGet()
            report(40, 100)
            release.await()
            report(100, 100)
            byteArrayOf(7)
        }
        val first = async(Dispatchers.Default) { transfers.join("file", null, fetch) }
        withTimeout(5000) { while (fetches.get() == 0) yield() }
        val second = async(Dispatchers.Default) { transfers.join("file", { done, _ -> synchronized(heard) { heard += done } }, fetch) }
        withTimeout(5000) { while (synchronized(heard) { heard.isEmpty() }) yield() }
        release.complete(Unit)
        assertArrayEquals(byteArrayOf(7), first.await())
        assertArrayEquals(byteArrayOf(7), second.await())
        assertEquals(1, fetches.get())
        assertEquals(40L, synchronized(heard) { heard.first() })
        assertEquals(0, transfers.running())
    }

    /** Scrolled past and never opened: the download stops instead of running on for nobody. */
    @Test fun aTransferNobodyWaitsForStops() = runBlocking {
        val transfers = TaoFileTransfers(CoroutineScope(SupervisorJob() + Dispatchers.Default), graceMs = 0)
        val started = CompletableDeferred<Unit>()
        val cancelled = CompletableDeferred<Unit>()
        val waiter = async(Dispatchers.Default) {
            transfers.join("file", null) {
                started.complete(Unit)
                try { awaitCancellation() } finally { cancelled.complete(Unit) }
            }
        }
        started.await()
        assertEquals(1, transfers.running())
        waiter.cancel()
        withTimeout(5000) { cancelled.await() }
        assertEquals(0, transfers.running())
    }

    /** The bubble leaves just before the viewer joins: within the grace the viewer gets the same download. */
    @Test fun aTransferLeftAloneBrieflyIsJoinedNotRestarted() = runBlocking {
        val transfers = TaoFileTransfers(CoroutineScope(SupervisorJob() + Dispatchers.Default), graceMs = 60_000)
        val fetches = AtomicInteger()
        val release = CompletableDeferred<Unit>()
        val fetch: suspend ((Long, Long) -> Unit) -> ByteArray = { report -> report(40, 100); fetches.incrementAndGet(); release.await(); byteArrayOf(9) }
        val bubble = async(Dispatchers.Default) { transfers.join("file", null, fetch) }
        withTimeout(5000) { while (fetches.get() == 0) yield() }
        bubble.cancel()
        // It hears how far the download is as it joins: only then may the download end.
        val joined = CompletableDeferred<Unit>()
        val viewer = async(Dispatchers.Default) { transfers.join("file", { _, _ -> joined.complete(Unit) }, fetch) }
        withTimeout(5000) { joined.await() }
        release.complete(Unit)
        assertArrayEquals(byteArrayOf(9), viewer.await())
        assertEquals(1, fetches.get())
    }
}
