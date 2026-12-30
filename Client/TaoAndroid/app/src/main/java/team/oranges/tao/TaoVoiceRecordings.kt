package team.oranges.tao

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * The recordings of the activity's screens, by composer. They outlive the activity when it is only
 * made again — the phone turned, the theme or the language changed — so what is being said goes on;
 * leaving the screen throws a recording away. Main thread.
 */
internal class TaoVoiceRecordings : ViewModel() {
    private val recordings = mutableMapOf<String, TaoVoiceRecording>()
    private val waiting = mutableMapOf<String, Job>()
    private val scope = MainScope()

    fun attach(key: String, make: () -> TaoVoiceRecording): TaoVoiceRecording {
        waiting.remove(key)?.cancel()
        return recordings.getOrPut(key, make)
    }

    /** The screen went. `returns`: only to be made again, and a screen that does not come back leaves no recording running unseen. */
    fun detach(key: String, returns: Boolean) {
        waiting.remove(key)?.cancel()
        if (!returns) return discard(key)
        waiting[key] = scope.launch { delay(RETURN_MS); waiting -= key; discard(key) }
    }

    private fun discard(key: String) { recordings.remove(key)?.dispose() }

    override fun onCleared() {
        scope.cancel()
        recordings.values.forEach { it.dispose() }
        recordings.clear()
    }

    companion object { const val RETURN_MS = 5_000L }
}

/** The recording of the composer named `key`, kept while the activity is made again ([TaoVoiceRecordings]). */
@Composable
internal fun rememberTaoVoiceRecording(key: String, onRecorded: suspend (ByteArray) -> Unit, onError: (String) -> Unit): TaoVoiceRecording {
    val context = LocalContext.current
    // By the view: the composition's own context may be one made for another language.
    val view = LocalView.current
    val activity = remember(view) { checkNotNull(view.context.componentActivity()) { "A recording needs an activity." } }
    val recordings = remember(activity) { ViewModelProvider(activity)[TaoVoiceRecordings::class.java] }
    val recording = remember(recordings, key) { recordings.attach(key) { TaoVoiceRecording(context) } }
    SideEffect {
        recording.onRecorded = onRecorded
        recording.onError = onError
    }
    DisposableEffect(recordings, key) { onDispose { recordings.detach(key, returns = (activity as Activity).isChangingConfigurations) } }
    return recording
}

private tailrec fun Context.componentActivity(): ComponentActivity? = when (this) {
    is ComponentActivity -> this
    is ContextWrapper -> baseContext.componentActivity()
    else -> null
}
