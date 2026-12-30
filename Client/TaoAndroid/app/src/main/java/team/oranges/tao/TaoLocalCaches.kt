package team.oranges.tao

import android.app.Application
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.ProcessLifecycleOwner
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * The decrypted bytes TaoS writes to `cacheDir` (docs/client.md "Local store encryption", "Decrypted
 * temporary files"): what the camera, a video being prepared or a recording stages goes when it is
 * sent or cancelled, and at every start. The open files — plaintext a viewer plays, or one handed to
 * another app by Open…, Share… or Copy — live as short as the hand-off allows: a page of the media
 * viewer holds its file and deletes it when it closes; a file handed to another app, which reads it
 * when it pleases, is kept while TaoS is away for at most [OPEN_FILE_MAX_AGE_MS] and goes once TaoS
 * is back in front and it is older than [RETURN_GRACE_MS]; all of them go at every start, with the
 * account and with a wipe.
 */
internal object TaoLocalCaches {
    const val OPEN_FILES = "attachment-open"
    val STAGING = listOf("camera", "video-send", "voice")
    /** A file handed to another app, while TaoS is away: the other app's time to read it. */
    const val OPEN_FILE_MAX_AGE_MS = 10 * 60_000L
    /** Back in front: the hand-off is over, unless it was this moment ago. */
    const val RETURN_GRACE_MS = 60_000L

    /** The open files' folders a page of the media viewer plays now: no sweep takes them from under it. */
    private val held = ConcurrentHashMap.newKeySet<String>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var awaySweep: Job? = null

    /** The process's stop and start (docs/client.md "Decrypted temporary files"). */
    fun start(application: Application) {
        val cacheDir = application.cacheDir
        ProcessLifecycleOwner.get().lifecycle.addObserver(LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> {
                    scope.launch { sweepOpenFiles(cacheDir) }
                    awaySweep?.cancel()
                    // Away for long: what was handed out goes, while the process lives to do it.
                    awaySweep = scope.launch { delay(OPEN_FILE_MAX_AGE_MS + 1_000); sweepOpenFiles(cacheDir) }
                }
                Lifecycle.Event.ON_START -> {
                    awaySweep?.cancel()
                    awaySweep = null
                    scope.launch { sweepOpenFiles(cacheDir, maxAge = RETURN_GRACE_MS) }
                }
                else -> Unit
            }
        })
    }

    /** What an earlier process left: everything there from before `startedAt`, so nothing this one already wrote. */
    fun sweepAtStart(cacheDir: File, startedAt: Long) {
        (STAGING + OPEN_FILES).forEach { name ->
            File(cacheDir, name).listFiles()?.filter { it.lastModified() < startedAt }?.forEach { it.deleteRecursively() }
        }
    }

    /** The open files not written to for `maxAge` (one still being written stays), except the ones a viewer holds. */
    fun sweepOpenFiles(cacheDir: File, now: Long = System.currentTimeMillis(), maxAge: Long = OPEN_FILE_MAX_AGE_MS) {
        File(cacheDir, OPEN_FILES).listFiles()
            ?.filter { folder -> folder.absolutePath !in held && now - folder.walkBottomUp().maxOf(File::lastModified) > maxAge }
            ?.forEach { it.deleteRecursively() }
    }

    /** Every open file, held or not: the account went (docs/client.md "Deleting the account"). */
    fun clearOpenFiles(cacheDir: File) {
        held.clear()
        File(cacheDir, OPEN_FILES).deleteRecursively()
    }

    /** A viewer plays `file`: its folder stays until [release]. */
    fun hold(file: File) {
        file.parentFile?.let { held += it.absolutePath }
    }

    /** The viewer closed: its file's folder goes now. */
    fun release(file: File) {
        val folder = file.parentFile ?: return
        held -= folder.absolutePath
        folder.deleteRecursively()
    }
}
