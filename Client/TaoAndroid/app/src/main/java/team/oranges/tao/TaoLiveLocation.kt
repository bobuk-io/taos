package team.oranges.tao

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.util.Base64
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.location.LocationListenerCompat
import androidx.core.location.LocationManagerCompat
import androidx.core.location.LocationRequestCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date

/** One share this phone runs: the chat (and its name, for the notification), its live message, when it ends and the last update's seq. */
internal data class TaoLiveShare(val contactId: String, val contactName: String, val target: String, val until: Long, val seq: Long = 0) {
    fun toJson(): JSONObject = JSONObject().put("contact_id", contactId).put("contact_name", contactName).put("target", target)
        .put("until", until).put("seq", seq)

    companion object {
        fun fromJson(json: JSONObject): TaoLiveShare? {
            val contactId = json.optString("contact_id").takeIf(String::isNotEmpty) ?: return null
            val target = json.optString("target").takeIf(String::isNotEmpty) ?: return null
            return TaoLiveShare(contactId, json.optString("contact_name"), target, json.optLong("until"), json.optLong("seq"))
        }
    }
}

/**
 * The live locations this phone shares (docs/client.md "Live locations"). A share starts from a tap in
 * a chat, which starts [TaoLiveLocationService] — a foreground service of type `location`, so no
 * background location permission is needed. Each fix goes to every running share by
 * [TaoLiveLocation.shouldSend]; a share ends at its end time, on **Stop** (the card, the chat bar, the
 * notification), or when another device of the account stops it. The shares — ids, names and times,
 * no coordinates — are kept sealed per account ([TaoLiveShareStore]): a process that comes back
 * without its service (a restart, a reboot) cannot start it again from the background, so it stops
 * the shares it finds there.
 */
internal class TaoLiveSharing(space: TaoAccountScope, private val repository: TaoRepository) {
    private val context = space.context
    private val store = TaoLiveShareStore(space.preferences(TaoLiveShareStore.PREFERENCES)) { space.storeKey.sealer() }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lock = Any()
    private var accountId: String? = null
    private val shares = mutableListOf<TaoLiveShare>()
    private val lastSent = HashMap<String, Pair<TaoLocation, Long>>()
    private val sending = HashSet<String>()
    private val mutableActive = MutableStateFlow<List<TaoLiveShare>>(emptyList())
    /** The running shares, for the chat bar and the notification. */
    val active: StateFlow<List<TaoLiveShare>> = mutableActive.asStateFlow()

    /** Whether the service runs in this process now, and for this account too. */
    private val serviceRunning: Boolean get() = TaoLiveLocationService.sharing(this)

    fun isSharing(target: String): Boolean = synchronized(lock) { shares.any { it.target == target } }

    fun share(contactId: String, now: Long = System.currentTimeMillis()): TaoLiveShare? =
        active.value.lastOrNull { it.contactId == contactId && it.until > now }

    /** The account is open: shares a former process left behind without its service are stopped. */
    fun attach(accountId: String) {
        val stale = synchronized(lock) {
            if (this.accountId == accountId && (serviceRunning || shares.isNotEmpty())) return
            this.accountId = accountId
            shares.clear()
            lastSent.clear()
            // Read sealed, or once from the plaintext an earlier version kept; saved sealed again at once.
            val left = store.read(accountId)
            if (left.isNotEmpty() || store.hasPlaintext(accountId)) save() else publish()
            left
        }
        val now = System.currentTimeMillis()
        stale.filter { it.until > now }.forEach { share ->
            scope.launch { repository.queueLiveLocationStop(share.contactId, share.target, share.seq + 1, null) }
        }
    }

    fun start(share: TaoLiveShare, point: TaoLocation) {
        synchronized(lock) {
            shares.removeAll { it.target == share.target }
            shares += share
            lastSent[share.target] = point to System.currentTimeMillis()
            save()
        }
        TaoLiveLocationService.start(context)
    }

    /** **Stop Sharing**: the share ends now and its `stopped` goes out. */
    fun stop(target: String) {
        val (share, point) = synchronized(lock) {
            val share = shares.firstOrNull { it.target == target } ?: return
            shares.remove(share)
            val point = lastSent.remove(target)?.first
            save()
            share to point
        }
        scope.launch { repository.queueLiveLocationStop(share.contactId, share.target, share.seq + 1, point) }
        stopServiceIfIdle()
    }

    /** All of them (the notification's Stop). */
    fun stopAll() {
        synchronized(lock) { shares.map { it.target } }.forEach(::stop)
    }

    /** Another device of the account stopped it (its self-synced `stopped`), or its message went: it ends here without a word. */
    fun stoppedElsewhere(target: String) {
        synchronized(lock) {
            if (!shares.removeAll { it.target == target }) return
            lastSent.remove(target)
            save()
        }
        stopServiceIfIdle()
    }

    /** The account went (sign-out, transfer, wipe): everything stops here, nothing is sent. */
    fun reset() {
        synchronized(lock) {
            accountId?.let(store::remove)
            accountId = null
            shares.clear()
            lastSent.clear()
            publish()
        }
        TaoLiveLocationService.stopIfIdle(context)
    }

    /** The shares whose time came end, each with its `stopped`. */
    fun endExpired(now: Long = System.currentTimeMillis()) {
        synchronized(lock) { shares.filter { it.until <= now }.map { it.target } }.forEach(::stop)
    }

    /** A fix from the service: each share that should hear of it gets an update. */
    fun onFix(point: TaoLocation, now: Long = System.currentTimeMillis()) {
        endExpired(now)
        val due = synchronized(lock) {
            shares.filter { it.target !in sending }.mapNotNull { share ->
                val last = lastSent[share.target]
                if (!TaoLiveLocation.shouldSend(point, last?.first, last?.second, now)) return@mapNotNull null
                val next = share.copy(seq = share.seq + 1)
                shares[shares.indexOf(share)] = next
                lastSent[share.target] = point to now
                sending += share.target
                next
            }.also { if (it.isNotEmpty()) save() }
        }
        for (share in due) scope.launch {
            try { repository.sendLiveLocationUpdate(share.contactId, share.target, share.seq, point) }
            finally { synchronized(lock) { sending -= share.target } }
        }
    }

    private fun stopServiceIfIdle() {
        if (synchronized(lock) { shares.isEmpty() }) TaoLiveLocationService.stopIfIdle(context)
    }

    /** Under [lock]. */
    private fun publish() {
        mutableActive.value = shares.toList()
        TaoLiveLocationService.shares(this, shares.toList())
    }

    /** Under [lock]. */
    private fun save() {
        publish()
        val account = accountId ?: return
        store.write(account, shares)
    }
}

/**
 * The live shares of each account, sealed under the store key with the purpose
 * `live-location/<account>` (docs/client.md "Local store encryption") in
 * `SharedPreferences("tao_live_locations")`, which no backup takes and a wipe clears. Versions before
 * kept them as plain JSON under `shares.<account>`: read once from there, and gone with the first write.
 * A sealed value that does not open (a new store key after a wipe) is no shares.
 */
internal class TaoLiveShareStore(private val preferences: SharedPreferences, private val sealer: () -> TaoLocalSealer) {
    fun read(accountId: String): List<TaoLiveShare> {
        val sealed = preferences.getString(sealedKey(accountId), null)
        val text = if (sealed != null) {
            runCatching { sealer().open(purpose(accountId), Base64.decode(sealed, Base64.NO_WRAP)).toString(Charsets.UTF_8) }.getOrNull()
        } else {
            preferences.getString(legacyKey(accountId), null)
        } ?: return emptyList()
        val stored = runCatching { JSONArray(text) }.getOrNull() ?: return emptyList()
        return (0 until stored.length()).mapNotNull { stored.optJSONObject(it)?.let(TaoLiveShare::fromJson) }
    }

    /** An earlier version left its plaintext here. */
    fun hasPlaintext(accountId: String): Boolean = preferences.contains(legacyKey(accountId))

    /** Sealed, and the plaintext of an earlier version gone; a seal that fails keeps nothing rather than plaintext. */
    fun write(accountId: String, shares: List<TaoLiveShare>) {
        val plain = JSONArray(shares.map(TaoLiveShare::toJson)).toString().toByteArray(Charsets.UTF_8)
        val sealed = runCatching { Base64.encodeToString(sealer().seal(purpose(accountId), plain), Base64.NO_WRAP) }.getOrNull()
        preferences.edit().remove(legacyKey(accountId)).apply {
            if (sealed != null) putString(sealedKey(accountId), sealed) else remove(sealedKey(accountId))
        }.apply()
    }

    fun remove(accountId: String) {
        preferences.edit().remove(legacyKey(accountId)).remove(sealedKey(accountId)).apply()
    }

    companion object {
        const val PREFERENCES = "tao_live_locations"
        fun purpose(accountId: String) = "live-location/$accountId"
        private fun sealedKey(accountId: String) = "sealed.$accountId"
        private fun legacyKey(accountId: String) = "shares.$accountId"
    }
}

/**
 * The foreground service of a live location (type `location`): the platform's LocationManager — the
 * fused provider where Android has one, else GPS and the network, no Play services — a fix every 20 s
 * at most, each handed to [TaoLiveSharing.onFix], and the notification "Sharing your location — With
 * Wika until 18:40" with **Stop**. It ends itself when no share is left.
 */
class TaoLiveLocationService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var listener: LocationListenerCompat? = null
    private var ticker: Job? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            everyone.value.keys.forEach(TaoLiveSharing::stopAll)
            return START_NOT_STICKY
        }
        if (!taoLocationGranted(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        channel()
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(everyone.value.values.flatten()),
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0)
        } catch (_: Exception) {
            // Started from the background, or without the permission at this moment: nothing can run.
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        requestUpdates()
        if (ticker == null) {
            ticker = scope.launch {
                everyone.collect { shares ->
                    if (shares.isEmpty()) stopSelf() else notify(shares.values.flatten())
                }
            }
            // A share's end comes even when no fix does (the phone lies still).
            scope.launch {
                while (isActive) {
                    delay(30_000)
                    everyone.value.keys.forEach { it.endExpired() }
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        listener?.let { LocationManagerCompat.removeUpdates(getSystemService(LocationManager::class.java), it) }
        listener = null
        running = false
        scope.cancel()
        super.onDestroy()
    }

    @SuppressLint("MissingPermission")
    private fun requestUpdates() {
        if (listener != null) return
        val manager = getSystemService(LocationManager::class.java) ?: return
        val precise = ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        val fused = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && LocationManagerCompat.hasProvider(manager, LocationManager.FUSED_PROVIDER)
        val providers = (if (fused) listOf(LocationManager.FUSED_PROVIDER)
            else listOfNotNull(LocationManager.GPS_PROVIDER.takeIf { precise }, LocationManager.NETWORK_PROVIDER))
            .filter { LocationManagerCompat.hasProvider(manager, it) }
        val request = LocationRequestCompat.Builder(INTERVAL_MS).setMinUpdateIntervalMillis(INTERVAL_MS / 2)
            .setQuality(if (precise) LocationRequestCompat.QUALITY_HIGH_ACCURACY else LocationRequestCompat.QUALITY_BALANCED_POWER_ACCURACY)
            .build()
        val listener = LocationListenerCompat { fix: Location -> everyone.value.keys.forEach { it.onFix(point(fix)) } }
        this.listener = listener
        val executor = ContextCompat.getMainExecutor(this)
        for (provider in providers) {
            try { LocationManagerCompat.requestLocationUpdates(manager, provider, request, executor, listener) } catch (_: Exception) {}
        }
    }

    private fun point(fix: Location): TaoLocation =
        TaoLocation.fix(fix.latitude, fix.longitude, fix.accuracy.takeIf { fix.hasAccuracy() }, fix.time).copy(
            headingDeg = fix.bearing.toDouble().takeIf { fix.hasBearing() && fix.hasSpeed() && fix.speed > 0.5f },
            speedMps = fix.speed.toDouble().takeIf { fix.hasSpeed() }
        )

    private fun channel() {
        val system = getSystemService(NotificationManager::class.java)
        if (system.getNotificationChannel(CHANNEL) == null) {
            system.createNotificationChannel(NotificationChannel(CHANNEL, getString(R.string.live_channel), NotificationManager.IMPORTANCE_LOW))
        }
    }

    private fun notify(shares: List<TaoLiveShare>) {
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(shares))
    }

    private fun notification(shares: List<TaoLiveShare>): Notification {
        val names = shares.map { it.contactName.ifBlank { taoShortAccount(it.contactId) } }.distinct().joinToString(", ")
        val until = shares.maxOfOrNull { it.until }?.let { DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(it)) }.orEmpty()
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 1, Intent(this, TaoLiveLocationService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.tao_notification_icon)
            .setContentTitle(getString(R.string.live_notification_title))
            .setContentText(getString(R.string.live_notification_text, names, until))
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .addAction(0, getString(R.string.live_stop), stop)
            .build()
    }

    companion object {
        private const val CHANNEL = "live-location"
        private const val NOTIFICATION_ID = 4_501
        private const val ACTION_STOP = "team.oranges.tao.LIVE_LOCATION_STOP"
        private const val INTERVAL_MS = 20_000L

        fun start(context: Context) {
            try { ContextCompat.startForegroundService(context, Intent(context, TaoLiveLocationService::class.java)) } catch (_: Exception) {}
        }

        /** Every account's running shares: one service, one notification, for the whole device. */
        private val everyone = MutableStateFlow<Map<TaoLiveSharing, List<TaoLiveShare>>>(emptyMap())
        @Volatile private var running = false

        internal fun sharing(account: TaoLiveSharing): Boolean = running && account in everyone.value

        internal fun shares(account: TaoLiveSharing, shares: List<TaoLiveShare>) =
            everyone.update { if (shares.isEmpty()) it - account else it + (account to shares) }

        /** One account has none left: the service ends when no other has. */
        fun stopIfIdle(context: Context) {
            if (everyone.value.isNotEmpty()) return
            context.stopService(Intent(context, TaoLiveLocationService::class.java))
        }
    }
}
