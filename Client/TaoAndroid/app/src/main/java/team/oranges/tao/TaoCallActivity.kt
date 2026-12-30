package team.oranges.tao

import android.app.KeyguardManager
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Bundle
import android.util.Rational
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/**
 * The call's own screen, in a task of its own: over the lock screen when the phone is locked, over TaoS and other
 * apps else, and in picture in picture when it is left with a picture. It shows the call and nothing else of TaoS:
 * behind the app lock it shows no picture either, and the lock itself stays ([TaoCallCenter.isLocked]).
 */
internal class TaoCallActivity : ComponentActivity() {
    private val center: TaoCallCenter by lazy { (application as TaoApplication).calls }
    private val engine get() = center.engine
    private val inPicture = mutableStateOf(false)
    private val hidesName = mutableStateOf(false)
    private val locked = mutableStateOf(false)
    private val showsMessages = mutableStateOf(false)
    private var isShown = false
    private var pictures = false

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        // With the account opened by it, a process that comes back finds its call, or none.
        center.scope.launch { (application as TaoApplication).accounts.load() }
        val asker = TaoCallAsker(this, center.devices)
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() = leave()
        })
        setContent {
            TaoTheme(window) {
                val session by engine.sessions.collectAsState()
                session?.let { call ->
                    TaoCallScreen(call, center, isInPicture = inPicture.value, isLocked = locked.value, hidesName = hidesName.value,
                        showsMessages = showsMessages.value, onUnlock = ::unlock, onLeave = ::leave)
                }
                if (!inPicture.value) TaoCallAlerts(center)
            }
        }
        lifecycleScope.launch {
            engine.sessions.collect { session ->
                if (session == null) { finishAndRemoveTask(); return@collect }
                follow(session)
            }
        }
        lifecycleScope.launch { TaoAppLock.locked.collect { look() } }
        @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
        lifecycleScope.launch {
            engine.sessions.map { it?.peerPicture }.distinctUntilChanged().flatMapLatest { it?.size ?: flowOf(null) }.collect { engine.sessions.value?.let(::follow) }
        }
        if (savedInstanceState == null) act(intent)
        @Suppress("UNUSED_EXPRESSION") asker
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        act(intent)
    }

    /** Answer in the notification: a tap of the person, for the call it was shown for. */
    private fun act(intent: Intent) {
        val action = intent.action
        val callId = intent.getStringExtra(EXTRA_CALL)
        intent.action = null
        if (callId == null || engine.sessions.value?.id != callId) return
        if (action == ACTION_ANSWER || action == ACTION_ANSWER_VIDEO) center.scope.launch { engine.answer(withCamera = action == ACTION_ANSWER_VIDEO) }
    }

    override fun onStart() {
        TaoAppLock.cameBack()
        super.onStart()
        look()
        show(true)
        center.scope.launch { engine.retryMicrophone() }
    }

    override fun onResume() {
        super.onResume()
        look()
    }

    override fun onStop() {
        show(false)
        super.onStop()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // The keyguard went away over it.
        look()
        if (hasFocus) center.scope.launch { engine.retryMicrophone() }
    }

    /** The camera runs only while this screen, picture in picture included, is on show. */
    private fun show(shown: Boolean) {
        if (isShown == shown) return
        isShown = shown
        engine.pauseCamera(!shown, TaoCallCameraPause.BACKGROUND)
        engine.callScreenChanged(shown)
    }

    private fun look() {
        hidesName.value = taoLockScreenHidesNames(this)
        locked.value = center.isLocked
        showsMessages.value = center.showsMessages
        center.lockChanged()
        engine.sessions.value?.let(::follow)
    }

    private val supportsPictureInPicture by lazy { packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) }

    private fun follow(session: TaoCallSession) {
        pictures = session.showsVideo && !locked.value
        if (session.showsVideo) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (!supportsPictureInPicture) return
        try { setPictureInPictureParams(parameters(session)) } catch (_: IllegalStateException) { }
    }

    private fun parameters(session: TaoCallSession): PictureInPictureParams {
        val size = session.peerPicture?.size?.value
        val ratio = if (size == null || size.width == 0 || size.height == 0) Rational(3, 4)
            // Android takes nothing wider or taller than 2.39 : 1.
            else Rational((size.width * 1_000L / size.height).toInt().coerceIn(419, 2_390), 1_000)
        return PictureInPictureParams.Builder().setAspectRatio(ratio).setActions(listOf(
            action(if (session.isMuted) R.drawable.tao_call_mic_off else R.drawable.tao_call_mic, if (session.isMuted) R.string.call_unmute else R.string.call_mute,
                TaoCallNotifications.ACTION_MUTE, session.id, 10),
            action(R.drawable.tao_call_end, R.string.call_hang_up, TaoCallNotifications.ACTION_END, session.id, 11)
        )).apply { if (Build.VERSION.SDK_INT >= 31) { setAutoEnterEnabled(pictures && session.isLive); setSeamlessResizeEnabled(true) } }.build()
    }

    private fun action(icon: Int, title: Int, action: String, callId: String, request: Int): RemoteAction {
        val words = getString(title)
        return RemoteAction(Icon.createWithResource(this, icon), words, words, PendingIntent.getBroadcast(this, request,
            Intent(this, TaoCallReceiver::class.java).setAction(action).putExtra(EXTRA_CALL, callId), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // From Android 12 the system does it by itself.
        if (Build.VERSION.SDK_INT < 31) enterPicture()
    }

    private fun enterPicture(): Boolean {
        val session = engine.sessions.value?.takeIf { pictures && it.isLive && supportsPictureInPicture } ?: return false
        return try { enterPictureInPictureMode(parameters(session)) } catch (_: IllegalStateException) { false }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        inPicture.value = isInPictureInPictureMode
    }

    /** Back to TaoS, or to what was there before: the call goes on, small when it has a picture. */
    private fun leave() {
        val isPhoneLocked = getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == true
        if (isPhoneLocked) { moveTaskToBack(true); return }
        val small = enterPicture()
        startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        if (!small) moveTaskToBack(true)
    }

    /** The pictures wait behind the app lock: TaoS asks as it always does, and the call comes back after it. */
    private fun unlock() {
        if (center.isLocked) TaoAppLock.alsoWhenUnlocked { center.openScreen() }
        val open = { startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)) }
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (keyguard?.isKeyguardLocked != true) { open(); return }
        keyguard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() { open() }
        })
    }

    companion object {
        const val EXTRA_CALL = "team.oranges.tao.call"
        const val ACTION_ANSWER = "team.oranges.tao.CALL_ANSWER"
        const val ACTION_ANSWER_VIDEO = "team.oranges.tao.CALL_ANSWER_VIDEO"
        fun intent(context: Context) = Intent(context, TaoCallActivity::class.java)
    }
}
