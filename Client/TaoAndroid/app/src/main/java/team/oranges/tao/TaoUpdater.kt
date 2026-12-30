package team.oranges.tao

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

private val BUILD_STAMP = Regex("\\d{14}")
private val SHA256_HEX = Regex("[0-9a-f]{64}")

/** A release on the download page, as `/download/android/latest` describes it (README "Updates"). */
internal data class TaoRelease(val version: String, val build: String, val size: Long, val sha256: String) {
    companion object {
        /** Null for anything but a complete description: a build stamp, a size and the file's SHA-256. */
        fun parse(json: String): TaoRelease? = runCatching {
            val fields = JSONObject(json)
            TaoRelease(fields.optString("version"), fields.getString("build"), fields.getLong("size"), fields.getString("sha256").lowercase())
        }.getOrNull()?.takeIf { BUILD_STAMP.matches(it.build) && it.size > 0 && SHA256_HEX.matches(it.sha256) }
    }
}

/** Whether a release built at [published] is later than this app's [own] build; both are UTC `yyyyMMddHHmmss`. */
internal fun taoUpdateDue(published: String, own: String): Boolean =
    BUILD_STAMP.matches(published) && BUILD_STAMP.matches(own) && published > own

/** What the updater is doing, for its Settings row. */
internal sealed interface TaoUpdateState {
    data object Idle : TaoUpdateState
    data object Checking : TaoUpdateState
    data object Current : TaoUpdateState
    data object Downloading : TaoUpdateState
    /** Downloaded and checked; it goes in when TaoS leaves the screen, or now when asked. */
    data class Ready(val release: TaoRelease) : TaoUpdateState
    data class Installing(val release: TaoRelease) : TaoUpdateState
    data object Failed : TaoUpdateState
}

/**
 * Updates for the APK handed out on a download page (README "Updates"). A release build knows
 * where it is published and the token that fetches it; it looks for a newer build every few hours,
 * downloads it, checks its size, SHA-256, package and signing key, and installs it with
 * PackageInstaller. From Android 12 TaoS may update itself without asking, once the person has let it
 * install apps; otherwise — and whenever Android asks anyway — the system's install prompt opens, at
 * once when TaoS is in front, else from a notification. A download found while TaoS is in front waits
 * until it leaves the screen, so an update never closes the app under someone typing, and until a call is over.
 */
internal object TaoUpdater {
    val enabled: Boolean
        get() = !BuildConfig.DEBUG && BUILD_STAMP.matches(BuildConfig.TAO_BUILD) &&
            BuildConfig.UPDATE_URL.isNotBlank() && BuildConfig.UPDATE_TOKEN.isNotBlank()

    private val mutableState = MutableStateFlow<TaoUpdateState>(TaoUpdateState.Idle)
    val state: StateFlow<TaoUpdateState> = mutableState.asStateFlow()

    /** MainActivity is started: an update found now waits for it to stop. */
    @Volatile var inFront = false
    /** A call is on, or rings: an install, which ends the process, waits for its end, whoever asked for it. */
    @Volatile var inCall = false
    private val lock = Mutex()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** Settings' check: what it finds goes in at once — the person asked, so Tao may close for it. */
    fun checkNow(context: Context) {
        scope.launch { run(context, install = true) }
    }

    /**
     * Looks for a newer release and downloads it; [install] puts it in at once (the person asked, or
     * TaoS is not in front). False when the download page could not be reached, to try again later.
     */
    suspend fun run(context: Context, install: Boolean): Boolean = lock.withLock {
        withContext(Dispatchers.IO) { runLocked(context.applicationContext, install) }
    }

    private fun runLocked(context: Context, install: Boolean): Boolean {
        mutableState.value = TaoUpdateState.Checking
        val release = runCatching { fetchLatest() }.getOrNull()
        if (release == null) {
            mutableState.value = TaoUpdateState.Failed
            return false
        }
        val folder = File(context.cacheDir, "updates").apply { mkdirs() }
        if (!taoUpdateDue(release.build, BuildConfig.TAO_BUILD)) {
            folder.listFiles()?.forEach(File::delete)
            mutableState.value = TaoUpdateState.Current
            return true
        }
        val apk = File(folder, "TaoS-${release.build}.apk")
        folder.listFiles()?.filter { it != apk }?.forEach(File::delete)
        if (!matches(apk, release)) {
            mutableState.value = TaoUpdateState.Downloading
            if (!runCatching { download(apk) }.getOrDefault(false) || !matches(apk, release)) {
                apk.delete()
                mutableState.value = TaoUpdateState.Failed
                return false
            }
        }
        if (!sameAppAndKey(context, apk)) {
            // Not an update of this app: nothing a later try would change, so it is not retried.
            apk.delete()
            mutableState.value = TaoUpdateState.Failed
            return true
        }
        mutableState.value = TaoUpdateState.Ready(release)
        if (install && !inCall) install(context, apk, release)
        return true
    }

    /** TaoS left the screen: a downloaded update goes in now. The call's own screen in its place is not away yet. */
    fun leftScreen(context: Context) {
        if (state.value is TaoUpdateState.Ready && !inCall) TaoUpdateWorker.installSoon(context)
    }

    /** What waited for the end of a call goes in, unless TaoS is in front. */
    fun callChanged(context: Context, on: Boolean) {
        if (inCall == on) return
        inCall = on
        if (!on && !inFront) leftScreen(context)
    }

    private fun connect(url: String): HttpURLConnection =
        (URI.create(url).toURL().openConnection() as HttpURLConnection).apply {
            connectTimeout = 15_000
            readTimeout = 60_000
            setRequestProperty("Authorization", "Bearer ${BuildConfig.UPDATE_TOKEN}")
        }

    private fun fetchLatest(): TaoRelease? {
        val connection = connect(BuildConfig.UPDATE_URL.trimEnd('/') + "/latest")
        try {
            if (connection.responseCode != HttpURLConnection.HTTP_OK) return null
            return TaoRelease.parse(connection.inputStream.bufferedReader().use { it.readText() })
        } finally {
            connection.disconnect()
        }
    }

    private fun download(apk: File): Boolean {
        val partial = File(apk.path + ".part")
        val connection = connect(BuildConfig.UPDATE_URL)
        try {
            if (connection.responseCode != HttpURLConnection.HTTP_OK) return false
            connection.inputStream.use { input -> partial.outputStream().use { input.copyTo(it) } }
            return partial.renameTo(apk)
        } finally {
            connection.disconnect()
            partial.delete()
        }
    }

    private fun matches(apk: File, release: TaoRelease): Boolean {
        if (!apk.isFile || apk.length() != release.size) return false
        val digest = MessageDigest.getInstance("SHA-256")
        apk.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) } == release.sha256
    }

    /** This app, a later version of it, signed with the same key: Android would refuse anything else after the download. */
    private fun sameAppAndKey(context: Context, apk: File): Boolean {
        val manager = context.packageManager
        val archive = manager.getPackageArchiveInfo(apk.path, PackageManager.GET_SIGNING_CERTIFICATES) ?: return false
        val installed = manager.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        fun signers(info: PackageInfo) = info.signingInfo?.apkContentsSigners?.map { it.toCharsString() }?.toSet()
        val archiveSigners = signers(archive)
        return archive.packageName == context.packageName && archive.longVersionCode > installed.longVersionCode &&
            (archiveSigners == null || archiveSigners == signers(installed))
    }

    private fun install(context: Context, apk: File, release: TaoRelease) {
        mutableState.value = TaoUpdateState.Installing(release)
        val installer = context.packageManager.packageInstaller
        // An earlier session still waiting on the person is replaced by this one.
        installer.mySessions.forEach { runCatching { installer.abandonSession(it.sessionId) } }
        val parameters = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(apk.length())
            if (Build.VERSION.SDK_INT >= 31) setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = installer.createSession(parameters)
        installer.openSession(id).use { session ->
            session.openWrite("base.apk", 0, apk.length()).use { output ->
                apk.inputStream().use { it.copyTo(output) }
                session.fsync(output)
            }
            // Mutable: PackageInstaller adds the outcome to it.
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
            session.commit(PendingIntent.getBroadcast(context, id, Intent(context, TaoUpdateReceiver::class.java), flags).intentSender)
        }
    }

    /** Android wants the person to confirm: its prompt now when TaoS is in front, else a notification that opens it. */
    internal fun askToInstall(context: Context, prompt: Intent) {
        (state.value as? TaoUpdateState.Installing)?.let { mutableState.value = TaoUpdateState.Ready(it.release) }
        if (inFront) {
            context.startActivity(prompt.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val system = context.getSystemService(NotificationManager::class.java)
        if (system.getNotificationChannel(CHANNEL) == null) {
            system.createNotificationChannel(NotificationChannel(CHANNEL, context.getString(R.string.update_channel), NotificationManager.IMPORTANCE_DEFAULT))
        }
        val open = PendingIntent.getActivity(context, 0, prompt, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        NotificationManagerCompat.from(context).notify(NOTIFICATION_TAG, 1, NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.tao_notification_icon)
            .setContentTitle(context.getString(R.string.update_ready_title))
            .setContentText(context.getString(R.string.update_ready_text))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .build())
    }

    internal fun installFailed() {
        mutableState.value = TaoUpdateState.Failed
    }

    @Volatile private var retriedOnceAllowed = false

    /**
     * Android's prompt was closed without installing. When it was the one that let Tao install apps,
     * Android drops the install all the same (Android 15 does); now that Tao may install itself without
     * asking, it tries once more at once rather than in six hours.
     */
    internal fun installAborted(context: Context) {
        mutableState.value = TaoUpdateState.Failed
        if (Build.VERSION.SDK_INT >= 31 && !retriedOnceAllowed && context.packageManager.canRequestPackageInstalls()) {
            retriedOnceAllowed = true
            scope.launch { run(context, install = true) }
        }
    }

    private const val CHANNEL = "updates"
    private const val NOTIFICATION_TAG = "team.oranges.tao.update"
}

/** PackageInstaller's word on an install [TaoUpdater] started. */
class TaoUpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION ->
                IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)?.let { TaoUpdater.askToInstall(context, it) }
            // The new version replaces this process; there is nothing left to do here.
            PackageInstaller.STATUS_SUCCESS -> Unit
            PackageInstaller.STATUS_FAILURE_ABORTED -> TaoUpdater.installAborted(context)
            else -> TaoUpdater.installFailed()
        }
    }
}

/** Looks for an update every six hours, and installs one once TaoS has left the screen. */
class TaoUpdateWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result =
        if (TaoUpdater.run(applicationContext, install = !TaoUpdater.inFront)) Result.success() else Result.retry()

    companion object {
        private val online = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        fun schedule(context: Context) {
            if (!TaoUpdater.enabled) return
            val request = PeriodicWorkRequestBuilder<TaoUpdateWorker>(6, TimeUnit.HOURS).setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork("tao-update", ExistingPeriodicWorkPolicy.KEEP, request)
        }

        fun installSoon(context: Context) {
            val request = OneTimeWorkRequestBuilder<TaoUpdateWorker>().setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniqueWork("tao-update-now", ExistingWorkPolicy.REPLACE, request)
        }
    }
}
