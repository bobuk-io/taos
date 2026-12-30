package team.oranges.tao

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.os.SystemClock

/**
 * A secret on the clipboard (docs/client.md "Secrets on the clipboard"): marked sensitive, so the
 * system's paste preview and keyboard suggestions do not show it, and taken off again after
 * [LIFETIME_MS] — if it is still the one TaoS put there. Android lets an app read the clipboard only
 * while it has the focus, so a check that cannot read waits for the next time TaoS has it.
 */
internal object TaoSecretClipboard {
    const val LIFETIME_MS = 60_000L
    /** Before API 33 the extra has no constant; the system reads the same key. */
    private const val IS_SENSITIVE = "android.content.extra.IS_SENSITIVE"

    /** The secret's digest (never the secret) and when it expires, on `elapsedRealtime()`. */
    private var pending: Pair<String, Long>? = null
    private val main = Handler(Looper.getMainLooper())

    fun copy(context: Context, label: String, text: String) {
        val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return
        val clip = ClipData.newPlainText(label, text)
        clip.description.extras = PersistableBundle().apply {
            putBoolean(if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else IS_SENSITIVE, true)
        }
        clipboard.setPrimaryClip(clip)
        val expires = SystemClock.elapsedRealtime() + LIFETIME_MS
        synchronized(this) { pending = digest(text) to expires }
        val appContext = context.applicationContext
        main.postDelayed({ check(appContext, focused = false) }, LIFETIME_MS + 100)
    }

    /** The 60 s are up, or TaoS has the focus again: the secret goes, if it is still there. */
    fun check(context: Context, focused: Boolean) {
        val (ours, expires) = synchronized(this) { pending } ?: return
        val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return
        val current = runCatching { clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString() }.getOrNull()
        when (taoSecretClipAction(ours, expires, SystemClock.elapsedRealtime(), current?.let(::digest), focused)) {
            TaoSecretClipAction.WAIT -> Unit
            TaoSecretClipAction.FORGET -> synchronized(this) { if (pending?.first == ours) pending = null }
            TaoSecretClipAction.CLEAR -> {
                if (Build.VERSION.SDK_INT >= 28) clipboard.clearPrimaryClip() else clipboard.setPrimaryClip(ClipData.newPlainText("", ""))
                synchronized(this) { if (pending?.first == ours) pending = null }
            }
        }
    }

    private fun digest(text: String): String = TaoBlobCrypto.sha256(text.toByteArray(Charsets.UTF_8))
}

internal enum class TaoSecretClipAction { WAIT, CLEAR, FORGET }

/**
 * What a check does: before the expiry, nothing; after it, the secret goes when the clipboard still
 * holds it. What it holds otherwise is someone else's — unless TaoS could not read it (no focus), and
 * then the next check decides.
 */
internal fun taoSecretClipAction(ours: String, expiresAt: Long, now: Long, currentDigest: String?, focused: Boolean): TaoSecretClipAction = when {
    now < expiresAt -> TaoSecretClipAction.WAIT
    currentDigest == ours -> TaoSecretClipAction.CLEAR
    currentDigest == null && !focused -> TaoSecretClipAction.WAIT
    else -> TaoSecretClipAction.FORGET
}
