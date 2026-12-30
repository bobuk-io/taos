package team.oranges.tao

import android.Manifest
import android.app.Application
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.camera2.CameraManager
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** What a push says of a ringing call (docs/protocol.md "Calls", FCM): never its invite. */
internal data class TaoCallPush(val callId: String, val callerAccountId: String, val callerName: String?, val ringExpiresAtMs: Long?) {
    /** `now` by the server's clock. A push that Google kept back too long rings nothing. */
    fun isCurrent(now: Long): Boolean = ringExpiresAtMs == null || now < ringExpiresAtMs

    companion object {
        fun from(data: Map<String, String>): TaoCallPush? {
            if (data["kind"] != "call") return null
            return TaoCallPush(data["call_id"]?.takeIf(String::isNotBlank) ?: return null, data["caller_account_id"]?.takeIf(String::isNotBlank) ?: return null,
                data["caller_display_name"]?.takeIf(String::isNotBlank), data["ring_expires_at_ms"]?.toLongOrNull())
        }
    }
}

/** Whether `state`'s account can call and be called now: not frozen, not off the network, not wiped. */
internal val TaoAppState.callAccountId: String? get() = accountId.takeIf { frozen == null && !offTheNetwork && wiped == null }

/**
 * The calls of the process: one engine for every account here ([attach]), what it needs of the phone, and what
 * the screens ask of it. Made with the first repository; it opens neither LiveKit, the microphone nor the camera
 * before there is a call.
 */
internal class TaoCallCenter(
    private val app: Application,
    devices: TaoPhoneDevices = TaoPhoneDevices(app)
) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val devices: TaoPhoneDevices = devices
    /** Instrumented tests put a tone and a drawing in the microphone's and the camera's place. */
    @Volatile var rooms: TaoCallRooms = TaoLiveKitRooms(app, scope)
    val engine = TaoCallEngine(scope, { key, events -> rooms.create(key, events) }, devices)
    val phone = TaoPhoneCalls(app, this)
    private val accounts = java.util.concurrent.CopyOnWriteArrayList<TaoRepository>()
    /** What runs for each account here, until it leaves. */
    private val attached = java.util.concurrent.ConcurrentHashMap<TaoRepository, Job>()
    private val inFront = MutableStateFlow(false)
    val isInFront: Boolean get() = inFront.value

    init {
        engine.platform = phone
        scope.launch {
            ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
                override fun onStart(owner: LifecycleOwner) { inFront.value = true }
                override fun onStop(owner: LifecycleOwner) { inFront.value = false }
            })
        }
        scope.launch { TaoAppLock.locked.collect { lockChanged() } }
        scope.launch { engine.sessions.collect(phone::settle) }
        scope.launch { engine.sessions.map { it != null && it.phase != TaoCallPhase.ENDED }.distinctUntilChanged().collect { TaoUpdater.callChanged(app, it) } }
        // Said in the app too: the call's own screen is gone in two seconds.
        scope.launch { engine.problem.collect { problem -> if (problem != null) accounts.firstNotNullOfOrNull { it.host }?.notice(taoCallProblemText(app, problem)) } }
    }

    /** `repository`'s account takes part in calls from here on. */
    fun attach(repository: TaoRepository) {
        val job = SupervisorJob(scope.coroutineContext[Job])
        attached[repository] = job
        accounts += repository
        val scope = CoroutineScope(scope.coroutineContext + job)
        val host = repository.callHost
        repository.onCalls = { calls -> scope.launch { engine.apply(host, calls) } }
        repository.onCallsEnd = { this.scope.launch { engine.endForAccount(host) } }
        repository.onCallMessage = object : TaoCallMessages {
            override fun judge(message: TaoMessage): Boolean? = if (engine.takesMessage(host, message)) engine.isOnScreen && showsMessages else null
            override fun show(message: TaoMessage) {
                val (tiles, hidden) = taoTiles(message, app.getString(R.string.preview_photo))
                scope.launch { engine.showMessage(host, TaoWalkieArtifact(message, tiles, hidden)) }
            }
        }
        scope.launch {
            // What a bot shows comes with the inbox, which nobody else reads while TaoS itself is behind the call's screen.
            engine.sessions.map { session ->
                session != null && session.accountId == host.callAccountId && host.callPeer(session.peerAccountId)?.isBot == true &&
                    (session.phase == TaoCallPhase.CONNECTING || session.phase == TaoCallPhase.TALKING)
            }.distinctUntilChanged().collectLatest { isWithBot ->
                while (isWithBot) {
                    delay(TaoCalls.WATCH_INTERVAL_MS)
                    if (!repository.isInFront) repository.syncInBackground()
                }
            }
        }
        val live = TaoCallLive(scope, repository::callSocket) { engine.applyOne(host, it) }
        job.invokeOnCompletion { this.scope.launch { live.setWanted(false) } }
        scope.launch {
            repository.state.map { it.callAccountId }.distinctUntilChanged().collect {
                engine.accountDidChange()
                lockChanged()
            }
        }
        scope.launch {
            combine(repository.state.map { state -> state.callAccountId?.takeIf { state.supportsCalls }?.let { "${state.serverUrl}\n$it" } }, inFront) { account, front ->
                account.takeIf { front && !TaoAppLock.hermetic }
            }.distinctUntilChanged().collect { account ->
                live.setWanted(false)
                live.setWanted(account != null)
            }
        }
    }

    /** `repository`'s account left this device: its call ends, and no other account's. */
    fun detach(repository: TaoRepository) {
        accounts -= repository
        attached.remove(repository)?.cancel()
        repository.onCalls = null
        repository.onCallMessage = null
        scope.launch { engine.endForAccount(repository.callHost) }
    }

    /** The other side's name, with the account of this device it calls when there are several: "Anna · Work". */
    fun title(session: TaoCallSession): String {
        val name = session.peerName.ifBlank { taoShortAccount(session.peerAccountId) }
        return repository(session)?.let { it.host?.nameShown(it.space.slot) }?.let { "$name · $it" } ?: name
    }

    /** `work` in the call's account, which another one may be shown instead of. */
    fun inItsAccount(repository: TaoRepository, work: suspend () -> Unit) {
        val host = repository.host
        if (host != null) host.showAnd(repository, work) else scope.launch { work() }
    }

    /** The app lock stands in front of TaoS: the call goes on behind it, its pictures do not. */
    val isLocked: Boolean get() = taoLockShown(TaoAppLock.locked.value, accounts.any { taoHasAccount(it.state.value) }, TaoAppLock.deviceSecure(app), TaoAppLock.hermetic)

    /** What the other side writes and shows stays behind the app lock and the phone's: also what it says, which reads like a message. */
    val showsMessages: Boolean get() = !isLocked && app.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != true

    /** Also asked by the call's screen when it comes: a phone gets its PIN, and with it the lock, without a word to this app. */
    fun lockChanged() = engine.pauseCamera(isLocked, TaoCallCameraPause.APP_LOCK)

    /** The account of this device that `session` is a call of. */
    fun repository(session: TaoCallSession): TaoRepository? = accounts.firstOrNull { it.state.value.accountId == session.accountId }

    /** The caller or the callee as the call's account knows them; a stranger is only a name. */
    fun contact(session: TaoCallSession): TaoContact =
        repository(session)?.state?.value?.contacts?.firstOrNull { it.accountId == session.peerAccountId }
            ?: TaoContact(session.peerAccountId, session.peerName, "", "", "person")

    /** The person tapped a call button in a chat of `repository`'s account. */
    fun place(repository: TaoRepository, accountId: String, video: Boolean) {
        if (engine.isBusy) { openScreen(); return }
        scope.launch { engine.call(repository.callHost, accountId, video) }
    }

    /** Voice call in the alert about the camera. */
    fun placeWithoutCamera(alert: TaoCallAlert.CameraPlacing) {
        engine.dismissAlert()
        accounts.firstOrNull { it.callHost.callAccountId == alert.from }?.let { place(it, alert.accountId, video = false) }
    }

    fun openScreen() {
        try { app.startActivity(TaoCallActivity.intent(app).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (_: RuntimeException) { }
    }

    /**
     * A push of `kind` `call`, for the account its tag names (docs/client.md "Whose push it is"). A tag nobody has rings
     * nothing. One without a tag that several accounts could have is for the one that knows the caller, or else for
     * whichever finds the call at its server.
     */
    suspend fun push(host: TaoAccountsHost, push: TaoCallPush, tag: String?) {
        val receivers = host.receivers(tag)
        val own = receivers.singleOrNull() ?: receivers.filter { it.openForCall(); it.knows(push.callerAccountId) }.singleOrNull()
        if (own != null) return push(own, push)
        // The poll hands the call over, and it rings from there.
        coroutineScope { receivers.forEach { launch { it.syncInBackground() } } }
    }

    /**
     * The account opens, the block list, the freeze and the ring's end are looked at, and
     * the phone rings; the invite is read meanwhile. Returns once the call is confirmed or over, so that the
     * process keeps the time a push gives it.
     */
    suspend fun push(repository: TaoRepository, push: TaoCallPush) {
        val now = repository.openForCall()
        withContext(Dispatchers.Main) {
            if (!push.isCurrent(now)) return@withContext
            // "Hide text in notifications": a name this device does not know is the push's word, and is not shown.
            val name = push.callerName.takeUnless { TaoNotificationPrivacy.hidesText(app) }
            if (!engine.ringFromPush(repository.callHost, push.callId, push.callerAccountId, name)) return@withContext
            withTimeoutOrNull(TaoCalls.PUSH_CONFIRM_MS) { engine.sessions.first { it?.id != push.callId || !it.isUnconfirmed || it.phase == TaoCallPhase.ENDED } }
        }
    }
}

/** The microphone, the camera and their permissions, asked through whichever screen of the app is in front. */
internal class TaoPhoneDevices(private val app: Context) : TaoCallDevices {
    private var asker: TaoCallAsker? = null

    fun use(asker: TaoCallAsker) { this.asker = asker }
    fun leave(asker: TaoCallAsker) { if (this.asker === asker) this.asker = null }

    private fun granted(permission: String) = ContextCompat.checkSelfPermission(app, permission) == PackageManager.PERMISSION_GRANTED
    override val isMicrophoneGranted: Boolean get() = granted(Manifest.permission.RECORD_AUDIO)
    override val canAsk: Boolean get() = asker != null && app.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != true
    override suspend fun requestMicrophone(): Boolean = request(Manifest.permission.RECORD_AUDIO)
    override suspend fun requestCamera(): Boolean = request(Manifest.permission.CAMERA)
    override val hasCamera: Boolean get() = app.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) &&
        try { app.getSystemService(CameraManager::class.java).cameraIdList.isNotEmpty() } catch (_: Exception) { false }

    private suspend fun request(permission: String): Boolean {
        if (granted(permission)) return true
        if (!canAsk) return false
        return asker?.ask(permission) == true
    }
}

/** A screen that can show the permission prompts, while it is in front. Made in its `onCreate`. */
internal class TaoCallAsker(activity: ComponentActivity, devices: TaoPhoneDevices) {
    private var waiting: CompletableDeferred<Boolean>? = null
    private val launcher = activity.registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        waiting?.complete(granted)
        waiting = null
    }

    init {
        activity.lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) = devices.use(this@TaoCallAsker)
            override fun onStop(owner: LifecycleOwner) = devices.leave(this@TaoCallAsker)
            override fun onDestroy(owner: LifecycleOwner) { waiting?.complete(false); waiting = null }
        })
    }

    suspend fun ask(permission: String): Boolean {
        waiting?.complete(false)
        val answer = CompletableDeferred<Boolean>()
        waiting = answer
        try { launcher.launch(permission) } catch (_: RuntimeException) { waiting = null; return false }
        return answer.await()
    }
}

internal fun taoCallProblemText(context: Context, problem: TaoCallProblem): String = when (problem) {
    is TaoCallProblem.AlreadyRinging -> context.getString(R.string.call_already_ringing, problem.name)
    is TaoCallProblem.Blocked -> context.getString(R.string.blocked_by_peer, problem.name)
    TaoCallProblem.Frozen -> context.getString(R.string.frozen_peer)
    is TaoCallProblem.Encryption -> context.getString(R.string.call_encryption_failed, problem.state)
    is TaoCallProblem.Other -> problem.message
}
