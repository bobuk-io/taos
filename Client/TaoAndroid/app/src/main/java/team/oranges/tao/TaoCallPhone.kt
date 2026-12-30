package team.oranges.tao

import android.Manifest
import android.annotation.SuppressLint
import android.app.Application
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.telecom.DisconnectCause
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * The phone's surface for a call (docs/client.md "Calls", "Android"): Telecom, the ringing and the running call's
 * notification, the foreground service that keeps the microphone and the camera, the ringback tone, and the
 * proximity sensor. Everything here goes with the call, however it ends ([settle] with an ended call or none).
 */
internal class TaoPhoneCalls(private val app: Application, private val center: TaoCallCenter) : TaoCallPlatform {
    private val engine get() = center.engine
    private val notifications = TaoCallNotifications(app)
    val audio = TaoCallAudio(app, center.scope) { held -> engine.setOnHold(held) }

    // Telecom

    /**
     * One call as Telecom has it. Telecom takes the call a moment (up to two seconds) before it hands over the
     * [control]: a call that ends in between is ended there as soon as it can be, or the phone would keep it, and
     * the sound of calls, for good.
     */
    private class Registration {
        var control: CallControlScope? = null
        var job: Job? = null
        private var cause: DisconnectCause? = null

        fun begin(control: CallControlScope): Boolean {
            this.control = control
            end(cause ?: return true)
            return false
        }

        fun end(cause: DisconnectCause) {
            this.cause = cause
            val control = control ?: return
            control.launch {
                runCatching { control.disconnect(cause) }
                job?.cancel()
            }
        }
    }
    private var telecom: Registration? = null
    private var last: Registration? = null
    private val control: CallControlScope? get() = telecom?.control

    @SuppressLint("MissingPermission")
    private fun register(session: TaoCallSession) {
        val registration = Registration()
        val previous = last
        telecom = registration
        last = registration
        registration.job = center.scope.launch {
            try {
                // Telecom refuses a second call while the one before is still on its way out.
                withTimeoutOrNull(TELECOM_WAIT_MS) { previous?.job?.join() }
                if (telecom !== registration) return@launch
                val manager = CallsManager(app)
                manager.registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE or CallsManager.CAPABILITY_SUPPORTS_VIDEO_CALLING)
                // Telecom shows its calls to cars, watches and assistants: it is not told who calls.
                val attributes = CallAttributesCompat("TaoS", Uri.fromParts("sip", "call@tao.invalid", null),
                    if (session.isOutgoing) CallAttributesCompat.DIRECTION_OUTGOING else CallAttributesCompat.DIRECTION_INCOMING,
                    CallAttributesCompat.CALL_TYPE_AUDIO_CALL, CallAttributesCompat.SUPPORTS_SET_INACTIVE)
                manager.addCall(attributes,
                    // A headset's button, a watch, a car: never the camera.
                    onAnswer = { if (engine.sessions.value?.id == session.id) center.scope.launch { engine.answer() } },
                    onDisconnect = { if (engine.sessions.value?.id == session.id) engine.hangUp() },
                    onSetActive = { engine.setOnHold(false) },
                    onSetInactive = { engine.setOnHold(true) }
                ) {
                    if (!registration.begin(this)) return@addCall
                    audio.follow(this)
                    launch { taoPhoneMutes(isMuted).collect { engine.setMuted(it) } }
                    // Answered while Telecom was still taking the call.
                    engine.sessions.value?.takeIf { it.id == session.id && it.wasAnswered }?.let { connect(it) }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // No Telecom on this device, or it refused: the call goes on without it.
            }
            registration.control = null
            if (telecom === registration && engine.sessions.value.let { it?.id == session.id && it.isLive }) audio.startFallback()
        }
    }

    private fun connect(session: TaoCallSession) {
        val control = control ?: return
        control.launch {
            runCatching { if (session.isOutgoing) control.setActive() else control.answer(CallAttributesCompat.CALL_TYPE_AUDIO_CALL) }
        }
    }

    override fun callDidStartOutgoing(session: TaoCallSession) {
        audio.end()
        register(session)
        TaoCallService.start(app)
        center.openScreen()
    }

    override fun callDidReceiveIncoming(session: TaoCallSession) {
        audio.end()
        register(session)
        TaoCallService.start(app)
        // The notification rings, over the lock screen with its full-screen intent. Without notifications only the app itself can.
        if (!notifications.canRing()) {
            if (center.isInFront) { ringer.start(); center.openScreen() }
        }
    }

    override fun callDidConnect(session: TaoCallSession) {
        ringer.stop()
        if (control != null) connect(session) else if (telecom?.job?.isActive != true) audio.startFallback()
    }

    override suspend fun callWillUse(session: TaoCallSession, microphone: Boolean, camera: Boolean) {
        usesMicrophone = usesMicrophone || microphone
        usesCamera = camera
        val ready = CompletableDeferred<Unit>()
        TaoCallService.promote(app, service, ready)
        // Without the service the devices still work while a screen of the app shows.
        withTimeoutOrNull(SERVICE_WAIT_MS) { ready.await() }
    }

    override fun callDidEnd(session: TaoCallSession) {
        ringer.stop()
        telecom?.end(DisconnectCause(when (session.outcome) {
            "declined" -> if (session.isOutgoing) DisconnectCause.REMOTE else DisconnectCause.REJECTED
            "missed" -> DisconnectCause.MISSED
            "answered", "answered_elsewhere", "busy" -> DisconnectCause.REMOTE
            else -> DisconnectCause.LOCAL
        }))
        telecom = null
        audio.end()
        usesMicrophone = false
        usesCamera = false
    }

    override fun callVideoDidChange(session: TaoCallSession) {
        if (session.hasPicture) audio.pictureCame()
        if (session.camera == TaoCallCameraState.OFF && usesCamera) {
            usesCamera = false
            service?.present()
        }
    }

    // The service and what it says

    var service: TaoCallService? = null
    var usesMicrophone = false
        private set
    var usesCamera = false
        private set

    fun notification(session: TaoCallSession): Notification = notifications.of(session, center.contact(session), center.title(session))
    fun forget() = notifications.clear()

    private var posted: Any? = null

    /** Follows the call: every change of the session comes here. */
    fun settle(session: TaoCallSession?) {
        ringback(session?.takeIf { it.isOutgoing && it.phase == TaoCallPhase.CALLING } != null)
        proximity(session != null && session.isLive && !session.showsVideo)
        val shown = session?.takeIf { it.phase != TaoCallPhase.ENDED }
        if (shown == null) {
            posted = null
            service?.finish()
            notifications.clear()
            return
        }
        // An insistent notification that is posted again starts its ring again: only when it says something new.
        val face = listOf(shown.id, center.title(shown), shown.isVideoInvite, TaoCallNotifications.rings(shown), shown.talkingSince)
        if (face != posted) { posted = face; service?.present() }
    }

    /** The service could not start (the app is in the background): its notification goes up on its own. */
    fun postWithoutService() {
        val session = engine.sessions.value?.takeIf { it.phase != TaoCallPhase.ENDED } ?: return
        notifications.post(notification(session))
    }

    // What is heard and seen on this phone

    private val ringer = Ringer()

    /** Only where the notification cannot ring: they are switched off for TaoS. */
    private inner class Ringer {
        private var ringtone: Ringtone? = null
        fun start() {
            if (ringtone != null) return
            ringtone = RingtoneManager.getRingtone(app, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE))?.apply {
                audioAttributes = ringtoneAttributes()
                isLooping = true
                runCatching { play() }
            }
        }
        fun stop() { ringtone?.let { runCatching { it.stop() } }; ringtone = null }
    }

    private var tone: MediaPlayer? = null

    /** What the caller hears while the other side rings, through the call's own output. */
    private fun ringback(on: Boolean) {
        if (on == (tone != null)) return
        if (!on) { tone?.let { runCatching { it.release() } }; tone = null; return }
        tone = try {
            MediaPlayer().apply {
                setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
                app.resources.openRawResourceFd(R.raw.tao_ringback).use { setDataSource(it.fileDescriptor, it.startOffset, it.length) }
                isLooping = true
                setVolume(RINGBACK_VOLUME, RINGBACK_VOLUME)
                prepare()
                start()
            }
        } catch (_: Exception) { null }
    }

    @Suppress("DEPRECATION")
    private val nearby: PowerManager.WakeLock? by lazy {
        app.getSystemService(PowerManager::class.java).takeIf { it.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK) }
            ?.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "tao:call")?.apply { setReferenceCounted(false) }
    }
    private var voiceOnly = false

    init { center.scope.launch { audio.route.collect { settleProximity() } } }

    /** The screen goes dark at the ear: with the sound on the earpiece and no picture. */
    private fun proximity(voice: Boolean) {
        if (voiceOnly == voice) return
        voiceOnly = voice
        settleProximity()
    }

    @SuppressLint("WakelockTimeout") // Released with the call, the first picture and the earpiece.
    private fun settleProximity() {
        val wanted = voiceOnly && audio.route.value == TaoCallRoute.EARPIECE
        runCatching {
            if (wanted) nearby?.takeUnless { it.isHeld }?.acquire()
            else if (nearby?.isHeld == true) nearby?.release(PowerManager.RELEASE_FLAG_WAIT_FOR_NO_PROXIMITY)
        }
    }

    private companion object {
        const val SERVICE_WAIT_MS = 2_000L
        const val TELECOM_WAIT_MS = 5_000L
        const val RINGBACK_VOLUME = 0.6f
    }
}

private fun ringtoneAttributes() = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()

/** The ringing call's and the running call's notification: one of them at a time, under one id. */
internal class TaoCallNotifications(private val context: Context) {
    private val manager = NotificationManagerCompat.from(context)

    /** Whether a ringing call makes a sound through its notification. */
    fun canRing(): Boolean {
        channels()
        return (Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
            manager.areNotificationsEnabled() && manager.getNotificationChannel(RINGING)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun channels() {
        val system = context.getSystemService(NotificationManager::class.java)
        if (system.getNotificationChannel(RINGING) == null) {
            system.createNotificationChannel(NotificationChannel(RINGING, context.getString(R.string.call_channel), NotificationManager.IMPORTANCE_HIGH).apply {
                setSound(Settings.System.DEFAULT_RINGTONE_URI, ringtoneAttributes())
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 1_000, 1_000)
            })
        }
        if (system.getNotificationChannel(ONGOING) == null) {
            system.createNotificationChannel(NotificationChannel(ONGOING, context.getString(R.string.call_channel_ongoing), NotificationManager.IMPORTANCE_LOW))
        }
    }

    fun of(session: TaoCallSession, contact: TaoContact, title: String): Notification {
        channels()
        val rings = rings(session)
        val words = context.getString(when {
            rings || session.phase == TaoCallPhase.RINGING -> if (session.isVideoInvite) R.string.incoming_video_call else R.string.call_incoming
            session.phase == TaoCallPhase.CALLING -> R.string.call_calling
            session.phase == TaoCallPhase.TALKING -> R.string.call_encrypted
            else -> R.string.call_connecting
        })
        val person = Person.Builder().setName(title).setImportant(true)
            .setIcon(IconCompat.createWithBitmap(TaoNotificationFace.of(context, contact.copy(displayName = session.peerName)))).build()
        val open = activity(0, null, session.id)
        val end = PendingIntent.getBroadcast(context, 1, Intent(context, TaoCallReceiver::class.java).setAction(ACTION_END).putExtra(TaoCallActivity.EXTRA_CALL, session.id),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        // The lock screen says that somebody calls, not who, where the phone hides what notifications say.
        val public = NotificationCompat.Builder(context, if (rings) RINGING else ONGOING).setSmallIcon(R.drawable.tao_notification_icon)
            .setColor(0xFF234B3A.toInt()).setContentTitle(words).build()
        val builder = NotificationCompat.Builder(context, if (rings) RINGING else ONGOING)
            .setSmallIcon(R.drawable.tao_notification_icon).setColor(0xFF234B3A.toInt())
            .setContentTitle(title).setContentText(words).setContentIntent(open)
            .setCategory(NotificationCompat.CATEGORY_CALL).setOngoing(true).setLocalOnly(true)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE).setPublicVersion(public)
        if (rings) {
            builder.setPriority(NotificationCompat.PRIORITY_MAX).setFullScreenIntent(open, true)
                .setStyle(NotificationCompat.CallStyle.forIncomingCall(person, end, activity(2, TaoCallActivity.ACTION_ANSWER, session.id)).setIsVideo(session.isVideoInvite))
            if (session.isVideoInvite) builder.addAction(R.drawable.tao_call_camera, context.getString(R.string.answer_video), activity(3, TaoCallActivity.ACTION_ANSWER_VIDEO, session.id))
        } else {
            builder.setOnlyAlertOnce(true).setStyle(NotificationCompat.CallStyle.forOngoingCall(person, end))
            session.talkingSince?.let { builder.setUsesChronometer(true).setShowWhen(true).setWhen(System.currentTimeMillis() - (SystemClock.elapsedRealtime() - it)) }
        }
        return builder.build().apply { if (rings) flags = flags or Notification.FLAG_INSISTENT }
    }

    private fun activity(request: Int, action: String?, callId: String): PendingIntent = PendingIntent.getActivity(context, request,
        TaoCallActivity.intent(context).setAction(action).putExtra(TaoCallActivity.EXTRA_CALL, callId).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

    fun post(notification: Notification) { try { manager.notify(ID, notification) } catch (_: SecurityException) { } }
    fun clear() = manager.cancel(ID)

    companion object {
        const val RINGING = "calls"
        const val ONGOING = "call-ongoing"
        const val ID = 4_601
        const val ACTION_END = "team.oranges.tao.CALL_END"
        const val ACTION_MUTE = "team.oranges.tao.CALL_MUTE"

        /** Rings until the person said something, a call of a push that they took before its invite came included. */
        fun rings(session: TaoCallSession): Boolean = session.phase == TaoCallPhase.RINGING && !session.isAnswering

        /** From Android 14 only calling and alarm apps get the full screen by themselves. */
        fun canUseFullScreen(context: Context): Boolean =
            Build.VERSION.SDK_INT < 34 || context.getSystemService(NotificationManager::class.java).canUseFullScreenIntent()
    }
}

/** Whether the lock screen may name the caller: the phone hides what notifications say there, unless its owner lets it show. */
internal fun taoLockScreenHidesNames(context: Context): Boolean {
    if (context.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != true) return false
    return try { Settings.Secure.getInt(context.contentResolver, "lock_screen_allow_private_notifications") == 0 } catch (_: Exception) { true }
}

/** Decline and Hang Up in the notification, Mute and Hang Up in picture in picture. Not exported. */
internal class TaoCallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val engine = (context.applicationContext as TaoApplication).calls.engine
        val session = engine.sessions.value?.takeIf { it.id == intent.getStringExtra(TaoCallActivity.EXTRA_CALL) } ?: return
        when (intent.action) {
            TaoCallNotifications.ACTION_END -> engine.hangUp()
            TaoCallNotifications.ACTION_MUTE -> engine.setMuted(!session.isMuted)
        }
    }
}

/**
 * Keeps a call alive with the app away: of type `phoneCall` while it rings, with `microphone` once the call is
 * taken, and `camera` while the person's camera is on. It ends with the call, and holds nothing itself.
 */
internal class TaoCallService : Service() {
    private val phone get() = (application as TaoApplication).calls.phone
    private val engine get() = (application as TaoApplication).calls.engine
    private var isFinished = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        phone.service = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        isFinished = false
        present()
        return START_NOT_STICKY
    }

    /** The notification and the types as they are now. */
    fun present() {
        val session = engine.sessions.value?.takeIf { it.phase != TaoCallPhase.ENDED }
        if (session == null) {
            // Android wants a notification from every service that was started in front, over or not.
            startAs(0, placeholder())
            finish()
            return
        }
        val notification = phone.notification(session)
        var types = CALL
        if (phone.usesMicrophone) types = types or MICROPHONE
        if (phone.usesCamera) types = types or CAMERA
        // In the background the microphone or the camera may be refused; the call itself is not.
        if (!startAs(types, notification) && !startAs(CALL or (types and MICROPHONE), notification) && !startAs(CALL, notification)) phone.postWithoutService()
        waiting.forEach { it.complete(Unit) }
        waiting.clear()
    }

    private fun startAs(types: Int, notification: Notification): Boolean = try {
        ServiceCompat.startForeground(this, TaoCallNotifications.ID, notification, if (types == 0 && Build.VERSION.SDK_INT >= 29) CALL else types)
        true
    } catch (_: Exception) {
        false
    }

    private fun placeholder(): Notification {
        TaoCallNotifications(this).channels()
        return NotificationCompat.Builder(this, TaoCallNotifications.ONGOING).setSmallIcon(R.drawable.tao_notification_icon)
            .setContentTitle(getString(R.string.call_ended)).build()
    }

    fun finish() {
        if (isFinished) return
        isFinished = true
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (phone.service === this) phone.service = null
        super.onDestroy()
    }

    companion object {
        private val CALL = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL else 0
        private val MICROPHONE = if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
        private val CAMERA = if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA else 0
        private val waiting = ArrayList<CompletableDeferred<Unit>>()

        fun start(context: Context) {
            try {
                ContextCompat.startForegroundService(context, Intent(context, TaoCallService::class.java))
            } catch (_: Exception) {
                (context.applicationContext as TaoApplication).calls.phone.postWithoutService()
            }
        }

        fun promote(context: Context, running: TaoCallService?, ready: CompletableDeferred<Unit>) {
            waiting += ready
            if (running != null && !running.isFinished) running.present() else start(context)
        }
    }
}

/**
 * What a headset or a car does to the microphone. Telecom says "not muted" of every call that begins, more than once:
 * that is nobody's word, and must not open a microphone the person has muted meanwhile.
 */
internal fun taoPhoneMutes(said: Flow<Boolean>): Flow<Boolean> = said.onStart { emit(false) }.distinctUntilChanged().drop(1)
