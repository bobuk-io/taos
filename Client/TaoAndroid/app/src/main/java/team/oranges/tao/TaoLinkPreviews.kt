package team.oranges.tao

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * The previews on disk (docs/client.md "Link previews", "The cache"): each under the SHA-256 of its
 * link, sealed for `link-preview/<hex>`, at most `maxBytes` with the least recently used going first.
 */
internal class TaoLinkPreviewCache(private val directory: File, private val sealer: () -> TaoLocalSealer, private val maxBytes: Long = MAX_BYTES,
                                   private val now: () -> Long = System::currentTimeMillis) {
    private fun key(url: String) = TaoBlobCrypto.sha256(url.toByteArray(Charsets.UTF_8))
    private fun file(key: String) = File(directory, "$key.${TaoLocalSealer.FILE_EXTENSION}")

    @Synchronized fun read(url: String): TaoLinkPreview? {
        val key = key(url)
        val file = file(key)
        if (!file.isFile) return null
        // One that does not open (another store key, a torn write) is of no use to anyone.
        val preview = try { TaoLinkPreview.decode(sealer().open(purpose(key), file.readBytes())).takeIf { it.url == url } } catch (_: Exception) { null }
        if (preview == null) file.delete() else file.setLastModified(now())
        return preview
    }

    @Synchronized fun write(preview: TaoLinkPreview) {
        val key = key(preview.url)
        try {
            directory.mkdirs()
            val temporary = File(directory, "$key.tmp")
            temporary.writeBytes(sealer().seal(purpose(key), preview.encode()))
            Files.move(temporary.toPath(), file(key).toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            file(key).setLastModified(now())
            trim()
        } catch (_: Exception) { /* A full disk or a Keystore that fails for now: the preview is in memory, and made again next time. */ }
    }

    @Synchronized fun clear() { directory.deleteRecursively() }

    private fun trim() {
        val files = directory.listFiles().orEmpty().sortedBy(File::lastModified)
        var total = files.sumOf(File::length)
        for (file in files) {
            if (total <= maxBytes) return
            val length = file.length()
            if (file.delete()) total -= length
        }
    }

    companion object {
        const val MAX_BYTES = 50L * 1024 * 1024
        fun purpose(key: String) = "link-preview/$key"
        /** Under `cacheDir`: a preview is only a copy of what the web says, and a wipe empties it with the rest. */
        fun directoryOf(cacheDir: File) = File(cacheDir, "link-previews")
    }
}

/**
 * The link previews of this run: in memory for the bubbles, behind them the sealed cache, behind it
 * the network, at most three fetches at a time (docs/client.md "Link previews"). Nothing is read or
 * fetched while `enabled` is false, and what a fetch brings after [clear] is dropped.
 */
internal class TaoLinkPreviews(
    private val cache: TaoLinkPreviewCache,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val now: () -> Long = System::currentTimeMillis,
    private val fetchImage: suspend (url: String) -> TaoLinkPicture? = { null },
    private val fetch: suspend (url: String, onPicture: () -> Unit) -> TaoLinkPreview
) {
    private class Fetch { lateinit var job: Job; var waiters = 0; @Volatile var pictureComing = false }

    private val shown = mutableStateMapOf<String, TaoLinkPreview>()
    private val order = LinkedHashSet<String>()
    private val running = HashMap<String, Fetch>()
    private val slots = Semaphore(MAX_FETCHES)
    private var generation = 0
    private val lock = Any()

    /** Previews may be made: the account's switch is on and its history was read here once. */
    var enabled by mutableStateOf(false)
        private set

    fun enable(on: Boolean) = synchronized(lock) { if (enabled != on) enabled = on }

    fun isEmpty(): Boolean = synchronized(lock) { shown.isEmpty() && running.isEmpty() }

    /** The preview of `url` when it is here; Compose sees it come. */
    fun get(url: String): TaoLinkPreview? = shown[url]

    /**
     * Makes `url`'s preview unless a fresh one is here, for as long as the caller waits: the last one
     * to leave (its bubble left the screen) stops the fetch, unless only the picture is left to come.
     */
    suspend fun load(url: String) {
        val fetch = synchronized(lock) {
            if (!enabled || shown[url]?.isFresh(now()) == true) return
            (running[url] ?: start(url)).also { it.waiters++ }
        }
        try { fetch.job.join() } finally {
            synchronized(lock) {
                fetch.waiters--
                if (fetch.waiters == 0 && !fetch.pictureComing && fetch.job.isActive) {
                    if (running[url] === fetch) running.remove(url)
                    fetch.job.cancel()
                }
            }
        }
    }

    private fun start(url: String): Fetch {
        val fetch = Fetch()
        val started = generation
        fetch.job = scope.launch(start = CoroutineStart.LAZY) {
            val kept = withContext(Dispatchers.IO) { cache.read(url) }?.takeIf { it.isFresh(now()) }
            val preview = kept ?: try { slots.withPermit { fetch(url) { fetch.pictureComing = true } } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { TaoLinkPreview(url, now(), failed = true) }
            // Under the lock, so a clear that comes now empties the file too, not just what was there before it.
            synchronized(lock) {
                if (generation != started) return@launch
                if (kept == null) cache.write(preview)
                show(preview)
            }
        }
        fetch.job.invokeOnCompletion { synchronized(lock) { if (running[url] === fetch) running.remove(url) } }
        running[url] = fetch
        fetch.job.start()
        return fetch
    }

    /** A remote markdown image the person tapped (docs/client.md "Inline images"): fetched here, kept in memory for the rest of the run. */
    suspend fun image(url: String): TaoLinkPicture? {
        val started = synchronized(lock) { generation }
        val picture = fetchImage(url) ?: return null
        return synchronized(lock) { if (generation == started) picture.also { TaoInlineImages.keep(url, it) } else null }
    }

    /** The composers' strips closed with ✕ (docs/client.md "Link previews", "Sending"): the link each showed. Another first link brings the strip back. */
    private val removed = mutableStateMapOf<TaoComposerKey, String>()

    fun remove(composer: TaoComposerKey, url: String) { removed[composer] = url }
    fun isRemoved(composer: TaoComposerKey, url: String): Boolean = removed[composer] == url
    /** Whether `text` goes from `composer` with `"link_preview": false`. */
    fun asksForNone(composer: TaoComposerKey, text: String): Boolean = removed[composer]?.let { it == TaoLinkCandidate.first(text) } ?: false
    /** The message went: the next one starts anew. */
    fun forgetRemoval(composer: TaoComposerKey) { removed.remove(composer) }

    private fun show(preview: TaoLinkPreview) {
        order.remove(preview.url)
        order.add(preview.url)
        shown[preview.url] = preview
        while (order.size > MAX_IN_MEMORY) order.first().let { order.remove(it); shown.remove(it) }
    }

    /** Forgets every preview, here and on disk: Clear Local History, the switch turned off, the account gone. */
    fun clear() {
        synchronized(lock) {
            generation++
            running.values.forEach { it.job.cancel() }
            running.clear()
            order.clear()
            shown.clear()
            removed.clear()
            cache.clear()
        }
        TaoInlineImages.forgetRemote()
    }

    companion object {
        const val MAX_FETCHES = 3
        const val MAX_IN_MEMORY = 200
    }
}
