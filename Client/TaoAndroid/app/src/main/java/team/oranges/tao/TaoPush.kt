package team.oranges.tao

import android.content.Context
import androidx.core.content.edit
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull

/** The Firebase app of this build (README "Push"): blank when it was built without one, and push is off. */
internal data class TaoFirebaseApp(val projectId: String, val appId: String, val apiKey: String, val senderId: String) {
    val configured: Boolean get() = listOf(projectId, appId, apiKey, senderId).none(String::isBlank)
}

/** An FCM token as the broker has it: for this device of this account on this server, with the extra pushes it accepts (docs/protocol.md "Push tags and extra pushes"). */
internal data class TaoPushRegistration(val serverUrl: String, val accountId: String, val deviceId: String, val token: String, val accepts: String = "",
    /** The account's own name in the pushes ([TaoAccountEntry.pushTag]); empty where the broker takes none. */
    val pushTag: String = "") {
    fun encode(): String = listOf(serverUrl, accountId, deviceId, token, accepts, pushTag).joinToString("\n")

    companion object {
        /** Null for what a build before `accepts` and the tag kept: the token is registered again, now with them. */
        fun decode(text: String?): TaoPushRegistration? = text?.split('\n')?.takeIf { it.size == 6 }
            ?.let { TaoPushRegistration(it[0], it[1], it[2], it[3], it[4], it[5]) }
    }
}

/**
 * Whether [wanted] goes to the broker now: only where it sends FCM (`fcm-push`), and when the token,
 * account, device or server changed since [last] — or to [confirm] it once a session in front, in
 * case the broker lost it.
 */
internal fun taoPushRegistrationDue(advertised: Boolean, wanted: TaoPushRegistration, last: TaoPushRegistration?, confirm: Boolean): Boolean =
    advertised && (wanted != last || confirm)

/**
 * An FCM message's data (docs/protocol.md "What a push carries"): who sent it, [messageId] the
 * message's transport id, [chatId] `we` for a We message, [notificationSound] the sender's sound
 * (docs/protocol.md "Notification sounds"; null when absent or not in the catalog). It carries no
 * text: the device writes the notification from what it decrypts (docs/client.md "Notification text
 * comes from the device").
 */
internal data class TaoPushMessage(
    val senderAccountId: String, val messageId: String? = null, val chatId: String? = null, val notificationSound: String? = null,
    /** It came for a muted chat (docs/protocol.md "Muted chats"): it wakes the app to sync, and shows nothing. */
    val muted: Boolean = false
) {
    /** The chat it is about, by the id the chats here go by. */
    val chat: String get() = chatId?.takeIf { it == TaoWe.CHAT_ID || TaoGroups.isGroupId(it) } ?: senderAccountId

    companion object {
        /** Null for anything but a message; a push without `kind` is one. A `preview` an older broker sent is ignored. */
        fun from(data: Map<String, String>): TaoPushMessage? {
            if ((data["kind"] ?: "message") != "message") return null
            val sender = data["sender_account_id"]?.takeIf(String::isNotBlank) ?: return null
            return TaoPushMessage(sender, data["message_id"]?.takeIf(String::isNotBlank), data["chat_id"]?.takeIf(String::isNotBlank),
                TaoNotificationSounds.parse(data["notification_sound"]), data["muted"] == "true")
        }
    }
}

/**
 * FCM push (docs/protocol.md "push-token"). The broker sends a data-only message when something
 * arrived for this device; the app then checks its inbox as the 15-minute worker does, so
 * notifications are still made from what was decrypted here. Push is off in a build without a
 * Firebase app and with brokers that do not advertise `fcm-push`; the worker stays either way, for
 * phones without Google Play services.
 */
internal class TaoPush(space: TaoAccountScope) {
    /** The token is the device's, one for all its accounts; what a broker was given of it is the account's. */
    private val device = TaoAccountScope.primary(space.context).preferences(PREFERENCES)
    private val preferences = space.preferences(PREFERENCES)

    /**
     * The token FCM handed over last. FCM is asked again once per process, which catches a change
     * missed meanwhile; on a fresh install there is none until it answers. FCM now prefers
     * installation ids (`onRegistered`), sent to as `message.fid`; the broker sends to
     * `message.token`, so this is the registration token FCM still issues.
     */
    @Suppress("DEPRECATION")
    fun token(): String? {
        if (!started) return null
        if (!asked) {
            asked = true
            try { FirebaseMessaging.getInstance().token.addOnSuccessListener(::saveToken) } catch (_: Exception) { }
        }
        return device.getString(TOKEN, null)
    }

    fun saveToken(token: String) {
        device.edit { putString(TOKEN, token) }
    }

    /** What the broker was given last. */
    var registered: TaoPushRegistration?
        get() = TaoPushRegistration.decode(preferences.getString(REGISTERED, null))
        set(value) = preferences.edit {
            putString(REGISTERED, value?.encode())
        }

    companion object {
        const val PREFERENCES = "tao_push"
        private const val TOKEN = "token"
        private const val REGISTERED = "registered"
        private val firebase = TaoFirebaseApp(BuildConfig.FIREBASE_PROJECT_ID, BuildConfig.FIREBASE_APP_ID,
            BuildConfig.FIREBASE_API_KEY, BuildConfig.FIREBASE_SENDER_ID)
        @Volatile private var started = false
        @Volatile private var asked = false

        /** This build has a Firebase app: without one push is off and the app only polls. */
        val configured: Boolean get() = firebase.configured

        /** From TaoApplication: the manifest takes Firebase's own start away, which needs google-services.json. */
        fun start(context: Context) {
            if (!firebase.configured) return
            FirebaseApp.initializeApp(context, FirebaseOptions.Builder()
                .setProjectId(firebase.projectId)
                .setApplicationId(firebase.appId)
                .setApiKey(firebase.apiKey)
                .setGcmSenderId(firebase.senderId)
                .build())
            started = true
        }
    }
}

/** FCM's side: a new token goes to the broker at once, a message is fetched within FCM's time. */
class TaoPushService : FirebaseMessagingService() {
    @Suppress("OVERRIDE_DEPRECATION") // The registration token, see TaoPush.token.
    override fun onNewToken(token: String) {
        TaoPush(TaoAccountScope.primary(this)).saveToken(token)
        TaoSyncWorker.checkNow(this)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        val accounts = (application as TaoApplication).accounts
        // docs/client.md "Several accounts", "Whose push it is": the tag each account gave its own server.
        val tag = message.data["push_tag"]?.takeIf(String::isNotBlank)
        // docs/client.md "Remote wipe": erased here and now, within FCM's high-priority time, if it is for this device —
        // and ("Signed orders") only for an order that checks; any other says `push_wipe_unconfirmed`.
        TaoWipePush.from(message.data)?.let { wipe ->
            runBlocking { withTimeoutOrNull(WIPE_BUDGET_MS) { accounts.wipeFromPush(wipe, tag) } }
            return
        }
        // docs/client.md "System messages": read, then worded here; the neutral words when it cannot be read in time.
        TaoSystemPush.from(message.data)?.let { system ->
            runBlocking { accounts.systemPush(system, tag, SYNC_BUDGET_MS) }
            return
        }
        // docs/client.md "Calls": it rings here at once; the invite is read and checked while it does.
        TaoCallPush.from(message.data)?.let { call ->
            runBlocking { withTimeoutOrNull(WIPE_BUDGET_MS) { (application as TaoApplication).calls.push(accounts, call, tag) } }
            return
        }
        val push = TaoPushMessage.from(message.data) ?: return
        // In front this only kicks the poll loop; away it is the worker's inbox check, now.
        if (!runBlocking { accounts.messagePush(push, tag, SYNC_BUDGET_MS) }) TaoSyncWorker.checkNow(this)
    }

    private companion object {
        /** A high-priority message gets about 20 s before Android may stop the process; WorkManager has the rest. */
        const val SYNC_BUDGET_MS = 10_000L
        /** A wipe goes on past this in the app's own scope; the push only waits for it this long. */
        const val WIPE_BUDGET_MS = 15_000L
    }
}
