package team.oranges.tao

import android.os.Build
import androidx.biometric.BiometricPrompt
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext

/**
 * What asks for the device owner first (docs/client.md "Confirming the device owner"): showing the account transfer code, erasing another device, reissuing the keys, deleting the
 * account, and replacing the account here with another (Android's sign-out).
 */
internal enum class TaoOwnerAction {
    TRANSFER_QR, ERASE_DEVICE, REISSUE_KEYS, DELETE_ACCOUNT, SIGN_OUT;

    /** The transfer code is shown; everything else is done. */
    val shows: Boolean get() = this == TRANSFER_QR
}

/**
 * "Confirm the device owner": BiometricPrompt with the screen lock as its fallback, right before the
 * action, whatever the app lock's interval says. True lets the action go on; a cancel, a failure or an
 * error is false. Tests bring their own; the repository's default refuses everything until
 * [MainActivity] puts the real one in.
 */
internal fun interface TaoOwnerCheck {
    suspend fun confirm(action: TaoOwnerAction): Boolean

    companion object {
        /** No activity to ask in: nothing goes on. */
        val DENY = TaoOwnerCheck { false }
    }
}

/** `block` only after the owner said yes; null when they did not. */
internal suspend fun <T> TaoOwnerCheck.guarded(action: TaoOwnerAction, block: suspend () -> T): T? =
    if (confirm(action)) block() else null

/**
 * The activity's owner check. Demo, tests and screenshots ([TaoAppLock.hermetic]) pass without a
 * prompt; a device without a screen lock asks "Show Anyway" / "Continue Anyway" instead
 * ([TaoOwnerCheckHost] draws it); any other device asks BiometricPrompt — the activity's one prompt,
 * shared with the app lock (an activity's BiometricPrompts share one callback), whose callback hands
 * its answer to [answered] first.
 */
internal class TaoActivityOwnerCheck(private val activity: FragmentActivity, private val prompt: BiometricPrompt) : TaoOwnerCheck {
    private var waiting: CompletableDeferred<Boolean>? = null

    /**
     * The shared prompt's answer: true when it was this check's — a success, or an error (a cancel, a
     * lockout, no hardware), which is never a yes. False leaves it to the app lock.
     */
    fun answered(success: Boolean): Boolean {
        val pending = waiting ?: return false
        waiting = null
        pending.complete(success)
        return true
    }

    /** The activity goes: a prompt still up answers no. */
    fun close() {
        answered(false)
    }

    private fun finish(result: Boolean) {
        answered(result)
    }

    override suspend fun confirm(action: TaoOwnerAction): Boolean = withContext(Dispatchers.Main) {
        if (TaoAppLock.hermetic) return@withContext true
        if (!TaoAppLock.deviceSecure(activity)) return@withContext TaoOwnerQuestions.ask(action)
        answered(false)
        val answer = CompletableDeferred<Boolean>().also { waiting = it }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(activity.getString(R.string.owner_check_title))
            .setSubtitle(activity.getString(R.string.owner_check_subtitle))
            .setAllowedAuthenticators(taoLockAuthenticators(Build.VERSION.SDK_INT))
            .build()
        try { prompt.authenticate(info) } catch (_: Exception) { finish(false) }
        answer.await()
    }
}

/** The question a device without a screen lock asks instead of the prompt: one at a time. */
internal object TaoOwnerQuestions {
    class Question(val action: TaoOwnerAction, val answer: CompletableDeferred<Boolean>)

    private val mutable = MutableStateFlow<Question?>(null)
    val current: StateFlow<Question?> = mutable.asStateFlow()

    suspend fun ask(action: TaoOwnerAction): Boolean {
        mutable.value?.answer?.complete(false)
        val question = Question(action, CompletableDeferred())
        mutable.value = question
        return try { question.answer.await() } finally { mutable.compareAndSet(question, null) }
    }

    fun answer(question: Question, yes: Boolean) {
        question.answer.complete(yes)
        mutable.compareAndSet(question, null)
    }
}

/**
 * docs/client-ui.md "Confirming the device owner": on a device without a screen lock, a warning with an
 * explicit "Show Anyway" (the transfer code) or "Continue Anyway" (the rest), and Cancel.
 */
@Composable
internal fun TaoOwnerCheckHost() {
    val question by TaoOwnerQuestions.current.collectAsState()
    val shown = question ?: return
    AlertDialog(
        onDismissRequest = { TaoOwnerQuestions.answer(shown, false) },
        title = { Text(stringResource(R.string.owner_check_no_lock_title)) },
        text = { Text(stringResource(R.string.owner_check_no_lock_message)) },
        confirmButton = { TextButton(onClick = { TaoOwnerQuestions.answer(shown, true) }) {
            Text(stringResource(if (shown.action.shows) R.string.owner_check_show_anyway else R.string.owner_check_continue_anyway),
                color = TaoTheme.colors.danger)
        } },
        dismissButton = { TextButton(onClick = { TaoOwnerQuestions.answer(shown, false) }) { Text(stringResource(R.string.cancel)) } }
    )
}
