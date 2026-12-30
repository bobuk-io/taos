package team.oranges.tao

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** Where a call's sound goes. */
internal enum class TaoCallRoute { EARPIECE, SPEAKER, WIRED, BLUETOOTH }

/** Which way the sound goes, without the phone (docs/client.md "Calls", "Video calls"). */
internal object TaoCallRoutes {
    /** Something the person put on or plugged in comes first; a call starts on the earpiece. */
    fun quiet(available: Set<TaoCallRoute>): TaoCallRoute? =
        listOf(TaoCallRoute.BLUETOOTH, TaoCallRoute.WIRED, TaoCallRoute.EARPIECE).firstOrNull(available::contains)

    /** What the Speaker button changes to. */
    fun toggled(now: TaoCallRoute?, available: Set<TaoCallRoute>): TaoCallRoute? =
        if (now == TaoCallRoute.SPEAKER) quiet(available) else TaoCallRoute.SPEAKER.takeIf(available::contains)

    /** A picture came: from the earpiece to the speaker, never from a headset. */
    fun forPicture(now: TaoCallRoute?, available: Set<TaoCallRoute>): TaoCallRoute? =
        TaoCallRoute.SPEAKER.takeIf { now == TaoCallRoute.EARPIECE && it in available }
}

/**
 * The sound of one call: through Telecom, which then owns the mode, the focus and the route, or — on a device
 * without Telecom, or where it refused the call — through `AudioManager`. LiveKit itself moves nothing.
 */
internal class TaoCallAudio(context: Context, private val scope: CoroutineScope, private val onHold: (Boolean) -> Unit) {
    private val manager = context.getSystemService(AudioManager::class.java)
    private val current = MutableStateFlow<TaoCallRoute?>(null)
    val route: StateFlow<TaoCallRoute?> = current.asStateFlow()
    private val available = MutableStateFlow<Set<TaoCallRoute>>(emptySet())
    val routes: StateFlow<Set<TaoCallRoute>> = available.asStateFlow()

    /** Wanted before the phone said what there is. */
    private var pending: TaoCallRoute? = null
    /** The speaker is chosen for the first picture only: what the person chooses after it stays. */
    private var didFollowPicture = false

    private var telecom: CallControlScope? = null
    private var endpoints: List<CallEndpointCompat> = emptyList()
    private var fallback: Fallback? = null

    fun request(route: TaoCallRoute) {
        if (available.value.isEmpty()) { pending = route; return }
        pending = null
        if (route !in available.value) return
        fallback?.let { it.use(route); return }
        val control = telecom ?: return
        val endpoint = endpoints.firstOrNull { it.taoRoute == route } ?: return
        scope.launch { runCatching { control.requestEndpointChange(endpoint) } }
    }

    fun toggleSpeaker() { TaoCallRoutes.toggled(current.value, available.value)?.let(::request) }

    fun pictureCame() {
        if (didFollowPicture) return
        if (current.value == null) { pending = TaoCallRoute.SPEAKER; return }
        didFollowPicture = true
        TaoCallRoutes.forPicture(current.value, available.value)?.let(::request)
    }

    /** Telecom took the call: its word on the endpoints from here on, until `control`'s scope ends. */
    fun follow(control: CallControlScope) {
        stopFallback()
        telecom = control
        control.launch { control.availableEndpoints.collect { list -> endpoints = list; settle(list.mapNotNullTo(HashSet()) { it.taoRoute }, current.value) } }
        control.launch { control.currentCallEndpoint.collect { settle(available.value, it.taoRoute) } }
    }

    fun startFallback() {
        if (telecom != null || fallback != null) return
        fallback = Fallback().also(Fallback::start)
    }

    fun end() {
        stopFallback()
        telecom = null
        endpoints = emptyList()
        pending = null
        didFollowPicture = false
        current.value = null
        available.value = emptySet()
    }

    private fun stopFallback() {
        fallback?.stop()
        fallback = null
    }

    private fun settle(routes: Set<TaoCallRoute>, now: TaoCallRoute?) {
        available.value = routes
        current.value = now
        val wanted = pending ?: return
        if (now == null || routes.isEmpty()) return
        pending = null
        // A picture came before the route was known: a headset keeps the sound.
        if (wanted == TaoCallRoute.SPEAKER) { if (!didFollowPicture) pictureCame() } else request(wanted)
    }

    private inner class Fallback {
        private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setOnAudioFocusChangeListener { change ->
                // A phone call, or another app's, took the sound.
                scope.launch { onHold(change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) }
            }.build()
        private val devices = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) = look()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) = look()
        }
        private var headset: TaoCallRoute? = null

        fun start() {
            manager.requestAudioFocus(focus)
            manager.mode = AudioManager.MODE_IN_COMMUNICATION
            // Calls at once with what there is.
            manager.registerAudioDeviceCallback(devices, Handler(Looper.getMainLooper()))
            look()
        }

        private fun look() {
            if (fallback !== this && fallback != null) return
            val routes = (if (Build.VERSION.SDK_INT >= 31) manager.availableCommunicationDevices
                else manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList()).mapNotNullTo(HashSet()) { taoRouteOf(it.type) }
            val worn = TaoCallRoutes.quiet(routes)?.takeIf { it != TaoCallRoute.EARPIECE }
            val now = current.value
            val next = when {
                now == null || now !in routes -> TaoCallRoutes.quiet(routes) ?: TaoCallRoute.SPEAKER
                // Something was just put on or plugged in.
                worn != null && worn != headset -> worn
                else -> now
            }
            headset = worn
            if (next != now) apply(next)
            settle(routes, next)
        }

        fun use(route: TaoCallRoute) { apply(route); settle(available.value, route) }

        @Suppress("DEPRECATION")
        private fun apply(route: TaoCallRoute) {
            if (Build.VERSION.SDK_INT >= 31) {
                manager.availableCommunicationDevices.firstOrNull { taoRouteOf(it.type) == route }?.let(manager::setCommunicationDevice)
                return
            }
            manager.isSpeakerphoneOn = route == TaoCallRoute.SPEAKER
            if (route == TaoCallRoute.BLUETOOTH) { manager.startBluetoothSco(); manager.isBluetoothScoOn = true }
            else if (manager.isBluetoothScoOn) { manager.isBluetoothScoOn = false; manager.stopBluetoothSco() }
        }

        @Suppress("DEPRECATION")
        fun stop() {
            manager.unregisterAudioDeviceCallback(devices)
            if (Build.VERSION.SDK_INT >= 31) manager.clearCommunicationDevice()
            else {
                if (manager.isBluetoothScoOn) { manager.isBluetoothScoOn = false; manager.stopBluetoothSco() }
                manager.isSpeakerphoneOn = false
            }
            manager.mode = AudioManager.MODE_NORMAL
            manager.abandonAudioFocusRequest(focus)
        }
    }
}

private val CallEndpointCompat.taoRoute: TaoCallRoute? get() = when (type) {
    CallEndpointCompat.TYPE_EARPIECE -> TaoCallRoute.EARPIECE
    CallEndpointCompat.TYPE_SPEAKER -> TaoCallRoute.SPEAKER
    CallEndpointCompat.TYPE_WIRED_HEADSET -> TaoCallRoute.WIRED
    CallEndpointCompat.TYPE_BLUETOOTH -> TaoCallRoute.BLUETOOTH
    else -> null
}

internal fun taoRouteOf(type: Int): TaoCallRoute? = when (type) {
    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> TaoCallRoute.EARPIECE
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> TaoCallRoute.SPEAKER
    AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_USB_HEADSET -> TaoCallRoute.WIRED
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_HEARING_AID -> TaoCallRoute.BLUETOOTH
    else -> null
}
