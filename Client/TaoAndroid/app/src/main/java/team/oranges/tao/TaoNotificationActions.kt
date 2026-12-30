package team.oranges.tao

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.annotation.VisibleForTesting
import androidx.core.app.RemoteInput
import androidx.work.BackoffPolicy
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * What the person did on a chat's notification (docs/client.md "Acting on a notification"), kept until it
 * is done. `id` is fixed when the action is received and is the reply's client message id, so doing it
 * again after the process died sends nothing twice. `lockDue` is the app lock's answer at that moment.
 */
internal data class TaoNotificationAction(
    val id: String, val kind: Kind, val accountId: String, val chatId: String, val text: String = "",
    /** The one message the notification showed, when it showed one: Mark as Read reads no further. */
    val only: TaoMessageRef? = null,
    val lockDue: Boolean = false, val at: Long = 0,
    /** Mark as Read, done here and still owed to the broker: how far, so that a later try reads nothing newer. */
    val readUpTo: Long? = null
) {
    enum class Kind { REPLY, READ }

    fun toJson(): JSONObject = JSONObject().put("id", id).put("kind", kind.name).put("account_id", accountId).put("chat_id", chatId).put("text", text)
        .put("lock_due", lockDue).put("at", at).putOpt("only_client", only?.clientMessageId).putOpt("only_transport", only?.transportMessageId)
        .putOpt("read_up_to", readUpTo)

    companion object {
        /** The reply's text in the notification's input. */
        const val REPLY_KEY = "taos.reply"
        private const val EXTRA_ACCOUNT = "team.oranges.tao.account"

        fun fromJson(json: JSONObject): TaoNotificationAction = TaoNotificationAction(json.getString("id"), Kind.valueOf(json.getString("kind")),
            json.getString("account_id"), json.getString("chat_id"), json.optString("text"),
            ref(json.optString("only_client").ifEmpty { null }, json.optString("only_transport").ifEmpty { null }),
            json.optBoolean("lock_due"), json.optLong("at"), if (json.has("read_up_to")) json.getLong("read_up_to") else null)

        private fun ref(client: String?, transport: String?) = if (client == null && transport == null) null else TaoMessageRef(client, transport)

        /** The broadcast an action sends, to this app's receiver only; its data sets one chat's apart from another's. */
        fun intent(context: Context, kind: Kind, slot: String, accountId: String, chatId: String, only: TaoMessageRef?): Intent =
            Intent(context, TaoNotificationActionReceiver::class.java).setAction("team.oranges.tao.${kind.name}")
                .setData(Uri.Builder().scheme("taos-notification").authority(accountId).appendPath(chatId).build())
                .putExtra(TaoNotifier.EXTRA_SLOT, slot).putExtra(EXTRA_ACCOUNT, accountId).putExtra(TaoNotifier.EXTRA_CHAT, chatId)
                .putExtra(TaoNotifier.EXTRA_MESSAGE, only?.clientMessageId).putExtra(TaoNotifier.EXTRA_TRANSPORT_MESSAGE, only?.transportMessageId)

        /** Null for a broadcast that is none, and for a reply with nothing in it. */
        fun from(intent: Intent, lockDue: Boolean, now: Long): TaoNotificationAction? {
            val kind = Kind.entries.firstOrNull { intent.action == "team.oranges.tao.${it.name}" } ?: return null
            val account = intent.getStringExtra(EXTRA_ACCOUNT) ?: return null
            val chat = intent.getStringExtra(TaoNotifier.EXTRA_CHAT) ?: return null
            val text = if (kind != Kind.REPLY) "" else RemoteInput.getResultsFromIntent(intent)?.getCharSequence(REPLY_KEY)?.toString()?.trim().orEmpty()
            return TaoNotificationAction(UUID.randomUUID().toString(), kind, account, chat, text,
                ref(intent.getStringExtra(TaoNotifier.EXTRA_MESSAGE), intent.getStringExtra(TaoNotifier.EXTRA_TRANSPORT_MESSAGE)), lockDue, now)
        }
    }
}

/** A draft with a reply that waits for the unlock: after what was there, on a line of its own. */
internal fun taoDraftWith(draft: String, reply: String): String = if (draft.isBlank()) reply else draft.trimEnd() + "\n" + reply

/**
 * The actions not done yet, each in a file of its own sealed under the store key: a reply is someone's
 * words. Written before the system is told the broadcast was handled, so a killed process loses none.
 */
internal class TaoNotificationActionStore(
    private val directory: File, private val sealer: () -> TaoLocalSealer
) {
    constructor(space: TaoAccountScope) : this(File(space.filesDir, DIRECTORY), { space.storeKey.sealer() })

    fun keep(action: TaoNotificationAction) {
        directory.mkdirs()
        val file = file(action)
        val whole = File(directory, "${file.name}.new")
        FileOutputStream(whole).use { out ->
            out.write(sealer().seal(PURPOSE, action.toJson().toString().toByteArray()))
            out.fd.sync()
        }
        check(whole.renameTo(file)) { "The notification's action could not be kept." }
    }

    /** In the order the person did them. One that does not open (a new store key) is nothing any more. */
    fun all(): List<TaoNotificationAction> = directory.listFiles { file -> file.name.endsWith(SUFFIX) }.orEmpty().sortedBy { it.name }.mapNotNull { file ->
        try {
            TaoNotificationAction.fromJson(JSONObject(sealer().open(PURPOSE, file.readBytes()).toString(Charsets.UTF_8)))
        } catch (_: TaoLocalStoreUnreadable) {
            file.delete(); null
        } catch (_: org.json.JSONException) {
            file.delete(); null
        }
    }

    fun done(action: TaoNotificationAction) { file(action).delete() }
    fun isEmpty(): Boolean = directory.list().isNullOrEmpty()

    private fun file(action: TaoNotificationAction) = File(directory, "%016d-%s%s".format(java.util.Locale.ROOT, action.at, action.id, SUFFIX))

    private companion object {
        const val DIRECTORY = "notification-actions"
        const val SUFFIX = ".action"
        const val PURPOSE = "notification/action"
    }
}

/** Reply and Mark as Read: kept first, then handed to [TaoNotificationActionWorker], which outlives this process. Not exported. */
class TaoNotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // Before Android 12 a notification has no way to ask for the phone's own unlock first: a locked phone counts as a due lock.
        val phoneLocked = Build.VERSION.SDK_INT < 31 && context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked == true
        val action = TaoNotificationAction.from(intent, phoneLocked || TaoAppLock.dueForAction(context), System.currentTimeMillis()) ?: return
        val handled = goAsync()
        thread(name = "tao-notification-action") {
            try { handle(context.applicationContext, action, intent.getStringExtra(TaoNotifier.EXTRA_SLOT) ?: TaoAccountScope.PRIMARY) } finally { handled.finish() }
        }
    }

    /** `start` hands what was kept to the system's job. */
    @VisibleForTesting
    internal fun handle(context: Context, action: TaoNotificationAction, slot: String, start: () -> Unit = { TaoNotificationActionWorker.start(context) }) {
        val space = TaoAccountScope.of(context, slot)
        // Its account left between the notification and the tap: nothing of it is made again.
        if (!TaoIdentityStore(space).hasIdentity()) return
        val notifier = TaoNotifier(space)
        if (action.kind == TaoNotificationAction.Kind.REPLY && action.text.isEmpty()) return notifier.restore(action.chatId)
        try {
            TaoNotificationActionStore(space).keep(action)
        } catch (_: Exception) {
            notifier.restore(action.chatId)
            if (action.kind == TaoNotificationAction.Kind.REPLY) notifier.showReplyNotice(action.chatId, null, TaoNotifier.ReplyNotice.NOT_SENT)
            return
        }
        // Before the job has the action: it may be done at once, and what it takes away must not come back.
        if (action.kind == TaoNotificationAction.Kind.REPLY) notifier.restore(action.chatId, settled = true)
        start()
    }
}

/** Does what [TaoNotificationActionStore] keeps, and again when the process died in the middle or the broker could not be told. */
class TaoNotificationActionWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result =
        if ((applicationContext as TaoApplication).accounts.performNotificationActions()) Result.success() else Result.retry()

    companion object {
        /**
         * Expedited from Android 12. Before it an expedited job needs a foreground service with a notification of
         * its own; an ordinary one runs at once there too, as the tap just brought the app to life.
         */
        fun start(context: Context) {
            val request = OneTimeWorkRequestBuilder<TaoNotificationActionWorker>()
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .apply { if (Build.VERSION.SDK_INT >= 31) setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST) }
                .build()
            // One of its own for each tap: one that waits to see its reply go does not hold up the next.
            WorkManager.getInstance(context).enqueueUniqueWork("tao-notification-action-${request.id}", ExistingWorkPolicy.KEEP, request)
        }

        /** At the app's start: an action kept by a process that died before it could hand it over. */
        fun resume(context: Context) {
            if (TaoAccountScope.onDisk(context).any { !TaoNotificationActionStore(it).isEmpty() }) start(context)
        }
    }
}
