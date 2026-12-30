package team.oranges.tao

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationChannelGroup
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.app.RemoteInput
import androidx.core.content.ContextCompat
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * What a chat's notification shows and opens at (docs/client-ui.md §3.8): its last `unread`
 * incoming messages in causal order — thread replies among them, as they count as unread too, so a
 * reply opens its thread. `messages`: the chat's roots and replies.
 */
internal fun taoNotificationRun(messages: List<TaoMessage>, unread: Int): List<TaoMessage> =
    messages.filter { !it.outgoing && !it.quiet }.takeLast(unread)

/** The words of docs/client.md "Notification text comes from the device", from this app's strings. */
internal data class TaoNotificationWords(
    val photo: String, val video: String, val voice: String, val file: String,
    val contact: (String) -> String, val location: String, val locationNamed: (String) -> String, val secret: String, val newMessage: String,
    val liveLocation: String = "📍 Live location"
) {
    companion object {
        fun of(context: Context) = TaoNotificationWords(
            context.getString(R.string.notif_photo), context.getString(R.string.notif_video), context.getString(R.string.notif_voice),
            context.getString(R.string.notif_file), { name -> context.getString(R.string.notif_contact, name) },
            context.getString(R.string.notif_location), { title -> context.getString(R.string.preview_location_named, title) },
            context.getString(R.string.notif_secret), context.getString(R.string.push_new_message),
            context.getString(R.string.notif_live_location))
    }
}

/** A message's text as a notification and a reply's quote show it: without its buttons, whitespace collapsed to single spaces. */
internal fun taoCompactText(text: String): String =
    TaoParsedMessage.parse(text).text.split(Regex("\\s+")).filter(String::isNotEmpty).joinToString(" ")

/** At most 180 characters: 177 and "..." for a longer one (docs/client.md "Notification text comes from the device"). */
private fun taoNotificationClip(text: String): String = if (text.length <= 180) text else text.take(177) + "..."

/**
 * The body of a notification for one stored message, by the table of docs/client.md "Notification
 * text comes from the device" — what senders used to put in `push_preview`, written here: the text,
 * Markdown stripped and whitespace collapsed; else a contact card, a location (its place's title, never
 * the fallback line, which says where), or the first attachment's kind; else "New message". Only messages
 * whose envelope verified are stored (docs/client.md "Message authenticity"), so none of this is forged.
 */
internal fun taoNotificationText(message: TaoMessage, words: TaoNotificationWords): String {
    message.location?.let { location ->
        if (location.live != null) return words.liveLocation
        return location.title?.trim()?.takeIf(String::isNotEmpty)?.let { words.locationNamed(taoNotificationClip(it)) } ?: words.location
    }
    val compact = taoCompactText(message.text)
    if (compact.isNotEmpty()) return taoNotificationClip(compact)
    message.contactCard?.let { card -> return words.contact(card.displayName.ifBlank { taoShortAccount(card.accountId) }) }
    return when (message.attachments.firstOrNull()?.let { if (it.kind == "file" && it.mimeType.startsWith("video/")) "video" else it.kind }) {
        null -> message.secretRequest?.prompt?.trim()?.takeIf(String::isNotEmpty)?.let(::taoNotificationClip) ?: words.newMessage
        "image" -> words.photo
        "audio" -> words.voice
        "video" -> words.video
        else -> words.file
    }
}

/**
 * A chat's notification as the engine sees it ([TaoChatEngine.chatNotification]): the chat, its unread
 * run ([taoNotificationRun]), whose sound it knocks with ([TaoChatEngine.notificationSender]) and, in
 * We and groups, the run's authors by account id, named as this device names them.
 */
internal data class TaoChatNotification(
    val contact: TaoContact, val unread: List<TaoMessage>, val sender: TaoContact?, val authors: Map<String, TaoContact> = emptyMap(),
    /** This account can write in the chat now: the notification offers Reply (docs/client.md "Acting on a notification"). */
    val canReply: Boolean = false
) {
    fun author(message: TaoMessage): TaoContact? = message.authorId?.let(authors::get)
}

/**
 * Local notifications for messages that arrived while the app was away. The inbox is checked when
 * an FCM push comes ([TaoPushService]) and by [TaoSyncWorker] every 15 minutes; the poll loop covers
 * the app in front. One notification per chat, replaced as its unread run grows. `account` is what it
 * asks of the account the notifications are for.
 */
internal class TaoNotifier(space: TaoAccountScope, private val account: Account = Account()) {
    private val context = space.context
    private val memory = space.notifications
    private val manager = NotificationManagerCompat.from(context)
    private val slot = space.slot

    /** The chat among all accounts' (docs/client.md "Several accounts"): its notification's tag, its shortcut, its request codes. */
    private fun key(chatId: String): String = taoNotificationKey(slot, chatId)

    /** The account behind the notifications: which it is, what it muted, and whether they carry actions. */
    class Account(
        val id: () -> String? = { null },
        /** docs/client.md "Muting a chat": asked at the moment a notification would go up. */
        val muted: (String) -> Boolean = { false },
        /** docs/client.md "Acting on a notification": Reply and Mark as Read, where the broker lists `chat-mute`. */
        val actions: () -> Boolean = { false },
        /** Its name, while this device has more than one: under each notification's text. */
        val name: () -> String? = { null },
        /** Now, by the account's server's clock. */
        val now: () -> Long = System::currentTimeMillis
    )

    /**
     * `quietly`: the notification is only brought up to date, without a sound. A muted chat's stays as it
     * is, and nothing new is said there (docs/client.md "Muting a chat").
     */
    fun show(notification: TaoChatNotification, quietly: Boolean = false) {
        val (contact, unread, sender) = notification
        if (unread.isEmpty() || !allowed() || (!quietly && account.muted(contact.accountId))) return
        val words = TaoNotificationWords.of(context)
        // Settings' "Hide message text in notifications": who wrote, not what.
        val hideText = TaoNotificationPrivacy.hidesText(context)
        val lines = unread.takeLast(5).map { message ->
            Line(notification.author(message) ?: contact, taoNotificationLine(message, words, hideText, author = null), taoTimestampMillis(message.sentAt))
        }
        val authorId = if (taoIsSharedChat(contact.accountId)) unread.last().authorId else contact.accountId
        // A tap opens the chat at the first of them (docs/client-ui.md §3.8).
        post(contact.accountId, builder(contact.accountId, TaoMessageRef.of(unread.first()), contact.displayName,
            taoNotificationLine(unread.last(), words, hideText, notification.author(unread.last())?.displayName),
            shown = unread.flatMap { listOfNotNull(it.messageId, it.transportMessageId) }, sound = soundOf(sender, authorId))
            .conversation(contact, lines)
            .acting(contact.accountId, notification.canReply, unread.singleOrNull()?.let(TaoMessageRef::of))
            .setNumber(unread.size)
            .setOnlyAlertOnce(quietly || !memory.mayKnock(contact.accountId)))
    }

    /**
     * Reply and Mark as Read (docs/client.md "Acting on a notification"): Reply only where this account can
     * write now. `only`: the one message shown, when it shows one — Mark as Read reads no further than it.
     * From Android 12 the phone's own lock asks first; before it [TaoNotificationActionReceiver] looks.
     */
    private fun NotificationCompat.Builder.acting(chatId: String, canReply: Boolean, only: TaoMessageRef?): NotificationCompat.Builder {
        if (!account.actions()) return this
        val accountId = account.id() ?: return this
        fun action(kind: TaoNotificationAction.Kind, icon: Int, title: Int, mutable: Boolean) = NotificationCompat.Action.Builder(icon, context.getString(title),
            PendingIntent.getBroadcast(context, "$accountId\n${key(chatId)}".hashCode(), TaoNotificationAction.intent(context, kind, slot, accountId, chatId, only),
                PendingIntent.FLAG_UPDATE_CURRENT or if (!mutable) PendingIntent.FLAG_IMMUTABLE else if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0))
            .setAuthenticationRequired(true).setShowsUserInterface(false).setAllowGeneratedReplies(false)
        if (canReply) addAction(action(TaoNotificationAction.Kind.REPLY, R.drawable.tao_notification_icon, R.string.reply, mutable = true)
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
            .addRemoteInput(RemoteInput.Builder(TaoNotificationAction.REPLY_KEY).setLabel(context.getString(R.string.message_placeholder)).build()).build())
        return addAction(action(TaoNotificationAction.Kind.READ, R.drawable.tao_notification_icon, R.string.mark_as_read, mutable = false)
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_MARK_AS_READ).build())
    }

    /**
     * The chat's notification posted again as it is, without a sound: after a reply the system shows its
     * spinner until the notification changes, and one whose action did nothing stays as it was.
     * `settled`: returns once the system has it. It posts later than it is asked to, and a [clear] in between takes
     * away the old one only (seen on Android 9): the notification would come back.
     */
    fun restore(chatId: String, settled: Boolean = false) {
        val before = posted(chatId) ?: return
        val posted = before.notification
        posted.flags = posted.flags or Notification.FLAG_ONLY_ALERT_ONCE
        try { manager.notify(key(chatId), NOTIFICATION_ID, posted) } catch (_: SecurityException) { return }
        if (!settled) return
        val end = SystemClock.elapsedRealtime() + SETTLE_MS
        while (SystemClock.elapsedRealtime() < end && posted(chatId)?.postTime == before.postTime) Thread.sleep(10)
    }

    /**
     * A line about the person's own reply, beside the chat's notification and opening that chat: it waits
     * in the field until TaoS is unlocked, or it did not go (docs/client.md "Acting on a notification").
     */
    fun showReplyNotice(chatId: String, title: String?, notice: ReplyNotice) {
        if (!allowed()) return
        val builder = builder(chatId, null, title ?: context.getString(R.string.push_title), context.getString(notice.text), emptyList(),
            TaoNotificationSounds.choose(null, null, false), request = "${key(chatId)}\n${notice.id}".hashCode()).setOnlyAlertOnce(true)
        try { manager.notify(key(chatId), notice.id, builder.build()) } catch (_: SecurityException) { }
    }

    /** A message of the chat went out: a line that said one did not no longer holds. */
    fun clearNotSent(chatId: String) = manager.cancel(key(chatId), ReplyNotice.NOT_SENT.id)

    enum class ReplyNotice(val id: Int, val text: Int) { UNLOCK(2, R.string.unlock_to_reply), NOT_SENT(3, R.string.reply_not_sent) }

    /** One message of a notification: who wrote it, what it says, when. */
    private class Line(val from: TaoContact, val text: String, val at: Long)

    /**
     * The conversation style: the chat's face as the large icon, and each message with its author's
     * name and picture — in We and groups under the chat's title.
     */
    private fun NotificationCompat.Builder.conversation(chat: TaoContact, lines: List<Line>): NotificationCompat.Builder {
        val shared = taoIsSharedChat(chat.accountId)
        val faces = HashMap<String, Bitmap>()
        fun face(contact: TaoContact) = faces.getOrPut(contact.accountId) { TaoNotificationFace.of(context, contact) }
        val style = NotificationCompat.MessagingStyle(Person.Builder().setName(context.getString(R.string.reaction_you)).build())
            .setGroupConversation(shared)
        if (shared) style.setConversationTitle(chat.displayName)
        for (line in lines) {
            val person = Person.Builder().setKey(line.from.accountId).setName(line.from.displayName.ifBlank { taoShortAccount(line.from.accountId) })
                // Not `setBot`: Android shows no conversation, and no face, for a machine, and a bot's chat here is a chat like any other.
                .setIcon(IconCompat.createWithBitmap(face(line.from))).build()
            style.addMessage(line.text, line.at, person)
        }
        publishShortcut(chat, face(chat), style.messages.last().person.takeUnless { shared })
        return setStyle(style).setLargeIcon(face(chat)).setShortcutId(key(chat.accountId)).setWhen(lines.last().at).setShowWhen(true)
    }

    /**
     * From Android 11 the face stands beside a folded notification, and the chat among the shade's
     * conversations, only when the notification names a long-lived shortcut of the chat. A shortcut would
     * also name the chat on the launcher, to anyone holding the phone past the app lock; so it is there
     * only until the system has taken it for the posted notification ([hideShortcut]): from then on only
     * the system has it, until the chat is opened ([forgetShortcuts]).
     */
    private fun publishShortcut(chat: TaoContact, face: Bitmap, person: Person?) {
        if (Build.VERSION.SDK_INT < 30) return
        // The shade titles a conversation by its shortcut and shows no header text: with several accounts the title says whose it is.
        val name = chat.displayName.ifBlank { taoShortAccount(chat.accountId) }
        val label = account.name()?.let { "$name · $it" } ?: name
        val shown = "$label\n${chat.avatar?.data.hashCode()}"
        try {
            // The system counts how often a background app publishes: only a new chat, name or picture is a reason to.
            if (key(chat.accountId) in cached() && memory.published(chat.accountId) == shown) return
            ShortcutManagerCompat.pushDynamicShortcut(context, ShortcutInfoCompat.Builder(context, key(chat.accountId))
                .setShortLabel(label)
                .setIcon(IconCompat.createWithBitmap(face))
                .setLongLived(true)
                .setIntent(Intent(context, MainActivity::class.java).setAction(Intent.ACTION_VIEW).putExtra(EXTRA_SLOT, slot).putExtra(EXTRA_CHAT, chat.accountId))
                .also { builder -> person?.let(builder::setPerson) }
                .build())
            memory.publish(chat.accountId, shown)
        } catch (_: Exception) {
            // Too many updates, or the profile is locked: the notification shows without it.
        }
    }

    private fun cached(): List<String> = ShortcutManagerCompat.getShortcuts(context, ShortcutManagerCompat.FLAG_MATCH_CACHED).map { it.id }
        .filterNot { it.startsWith(TaoShareTargets.PREFIX) }

    /** What the system kept for `chatId`'s notifications, or for every chat's of this account. */
    private fun forgetShortcuts(chatId: String?) {
        if (Build.VERSION.SDK_INT < 30) return
        try {
            val kept = cached().filter { if (chatId == null) taoNotificationSlot(it) == slot else it == key(chatId) }
            if (kept.isNotEmpty()) ShortcutManagerCompat.removeLongLivedShortcuts(context, kept)
        } catch (_: Exception) {
        }
    }

    /** Takes the chat's shortcut off the launcher once the posted notification holds it, or could have. */
    private fun hideShortcut(chatId: String) {
        val id = key(chatId)
        if (Build.VERSION.SDK_INT < 30) return
        thread(isDaemon = true, name = "tao-shortcut") {
            try {
                if (ShortcutManagerCompat.getDynamicShortcuts(context).none { it.id == id }) return@thread
                val end = SystemClock.elapsedRealtime() + SHORTCUT_WAIT_MS
                while (id !in cached() && SystemClock.elapsedRealtime() < end) Thread.sleep(20)
                ShortcutManagerCompat.removeDynamicShortcuts(context, listOf(id))
            } catch (_: Exception) {
            }
        }
    }

    /** The chat's own notification while it is still up. */
    private fun posted(contactId: String): StatusBarNotification? =
        try { context.getSystemService(NotificationManager::class.java).activeNotifications } catch (_: Exception) { null }
            ?.firstOrNull { it.tag == key(contactId) && it.id == NOTIFICATION_ID }

    /**
     * A message deleted for both sides leaves the notification that shows it (docs/protocol.md
     * "Deleting Messages"): the chat's notification, when it names one of `deleted`, shows what is
     * still unread instead, without a sound — or goes when nothing is.
     */
    fun withdraw(notification: TaoChatNotification, deleted: Set<String>) {
        val posted = posted(notification.contact.accountId) ?: return
        if (posted.notification.extras.getStringArrayList(EXTRA_SHOWN).orEmpty().none(deleted::contains)) return
        if (notification.unread.isEmpty()) clear(notification.contact.accountId) else show(notification, quietly = true)
    }

    /**
     * A chat read further on another device (docs/protocol.md "Read State"): its notification goes
     * when nothing in it is unread any more, else — when one is still up — it shows only what is,
     * without a sound. One the person dismissed stays dismissed.
     */
    fun narrow(notification: TaoChatNotification) {
        if (notification.unread.isEmpty()) { clear(notification.contact.accountId); return }
        val posted = posted(notification.contact.accountId) ?: return
        val shown = notification.unread.flatMap { listOfNotNull(it.messageId, it.transportMessageId) }
        if (posted.notification.extras.getStringArrayList(EXTRA_SHOWN).orEmpty() == shown) return
        show(notification, quietly = true)
    }

    /**
     * A push whose message could not be fetched and decrypted in time (docs/client.md "Notification text
     * comes from the device", the table's last row): the sender's name as this device knows it, else
     * "TaoS", and "New message" — a push carries no text. The inbox check that fetches it replaces it
     * with the chat's own. `sender`: the sender as a contact of this device, when it is one — its
     * picture, and its sound, else the push's (docs/protocol.md "Notification sounds"). `canReply`: null for
     * a chat this device does not know, which offers no actions.
     */
    fun show(push: TaoPushMessage, senderName: String?, chatTitle: String? = null, sender: TaoContact? = null, canReply: Boolean? = null) {
        if (!allowed() || push.muted || account.muted(push.chat)) return
        // A We message is We's notification, the one its chat replaces (docs/client.md "We"); a group's is titled by the
        // group as this device knows it, its author before the text (docs/group-chats.md §5.5). A tap opens the chat.
        val chat = when {
            push.chatId == TaoWe.CHAT_ID -> TaoWe.contact()
            TaoGroups.isGroupId(push.chatId) -> TaoGroups.contact(push.chatId!!, chatTitle ?: context.getString(R.string.push_title))
            else -> null
        }
        val chatId = chat?.accountId ?: push.senderAccountId
        val text = context.getString(R.string.push_new_message)
        val sound = TaoNotificationSounds.choose(sender?.notificationSound, push.notificationSound, sender?.isBot == true)
        val builder = builder(chatId, push.messageId?.let { TaoMessageRef(null, it) },
            chat?.displayName ?: senderName ?: context.getString(R.string.push_title),
            if (chat != null && senderName != null) "$senderName: $text" else text, listOfNotNull(push.messageId), sound)
        // Someone this device does not know has neither a name nor a face to show.
        if (senderName != null) {
            val from = (sender ?: TaoContact(push.senderAccountId, senderName, "", "", "person")).copy(displayName = senderName)
            builder.conversation(chat ?: from, listOf(Line(from, text, account.now())))
        }
        if (canReply != null) builder.acting(chatId, canReply, push.messageId?.let { TaoMessageRef(null, it) })
        post(chatId, builder.setOnlyAlertOnce(!memory.mayKnock(chatId)))
    }

    /**
     * A `security` system message (docs/client.md "System messages", "Notifications"): `title` the
     * Server feed's, `text` the message's words — or "Message from the server" until it could be read
     * — on the messages channel, with the default sound. A tap opens the Server feed; the next one
     * replaces it.
     */
    fun showSystem(title: String, text: String) {
        if (!allowed()) return
        val feed = TaoSystemMessages.FEED_ID
        post(feed, builder(feed, null, title, text, emptyList(), TaoNotificationSounds.choose(null, null, false))
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setOnlyAlertOnce(!memory.mayKnock(feed)))
    }

    /** A push that names none of several accounts, whose message could not be fetched: "New message", opening the app. */
    fun showNeutral() {
        if (!allowed()) return
        post(NEUTRAL, builder(NEUTRAL, null, context.getString(R.string.push_title), context.getString(R.string.push_new_message), emptyList(),
            TaoNotificationSounds.choose(null, null, false)).setOnlyAlertOnce(!memory.mayKnock(NEUTRAL)))
    }

    /** A secret answered while the app was away: the chat's notification says so, never the secret (`notif_secret`). */
    fun showSecret(contact: TaoContact) {
        if (!allowed() || account.muted(contact.accountId)) return
        post(contact.accountId, builder(contact.accountId, null, contact.displayName, context.getString(R.string.notif_secret), emptyList(),
            soundOf(contact, contact.accountId))
            .conversation(contact, listOf(Line(contact, context.getString(R.string.notif_secret), account.now())))
            .setOnlyAlertOnce(!memory.mayKnock(contact.accountId)))
    }

    /** The sound of `sender` (the account `authorId`), else what a push said of `authorId`, else the default by kind. */
    private fun soundOf(sender: TaoContact?, authorId: String?): TaoNotificationSounds.Sound =
        TaoNotificationSounds.choose(sender?.notificationSound, authorId?.let { memory.pushSound(it) }, sender?.isBot == true)

    /**
     * `shown`: the ids of the messages it shows, kept in it so a deletion can find it ([withdraw]).
     * `sound`: the channel it goes to, one per sound (docs/client.md "Notifications").
     */
    private fun builder(
        contactId: String, at: TaoMessageRef?, title: String, text: String, shown: List<String>, sound: TaoNotificationSounds.Sound,
        /** Sets the tap's intent apart from the chat's other notifications'. */
        request: Int = key(contactId).hashCode()
    ): NotificationCompat.Builder {
        ensureChannel(sound)
        val open = PendingIntent.getActivity(
            context, request,
            Intent(context, MainActivity::class.java).putExtra(EXTRA_SLOT, slot).putExtra(EXTRA_CHAT, contactId)
                .putExtra(EXTRA_MESSAGE, at?.clientMessageId).putExtra(EXTRA_TRANSPORT_MESSAGE, at?.transportMessageId)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        // The lock screen shows that something arrived, not what.
        val public = NotificationCompat.Builder(context, sound.channelId)
            .setSmallIcon(R.drawable.tao_notification_icon)
            .setContentTitle(context.getString(R.string.notification_new_messages))
            .setColor(0xFF234B3A.toInt())
            .build()
        return NotificationCompat.Builder(context, sound.channelId)
            .setSmallIcon(R.drawable.tao_notification_icon)
            .setColor(0xFF234B3A.toInt())
            .setContentTitle(title)
            .setContentText(text)
            .setSubText(account.name())
            .setAutoCancel(true)
            .setContentIntent(open)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(public)
            .setGroup(key(GROUP))
            .addExtras(android.os.Bundle().apply { putStringArrayList(EXTRA_SHOWN, ArrayList(shown)) })
    }

    private fun post(contactId: String, builder: NotificationCompat.Builder) {
        try { manager.notify(key(contactId), NOTIFICATION_ID, builder.build()) } catch (_: SecurityException) { }
        hideShortcut(contactId)
    }

    fun clear(contactId: String) {
        manager.cancel(key(contactId), NOTIFICATION_ID)
        ReplyNotice.entries.forEach { manager.cancel(key(contactId), it.id) }
        forgetShortcuts(contactId)
    }

    /** Every chat's of this account: one that leaves this device takes its notifications with it, and no other's. */
    fun clearAll() {
        val shown = try { context.getSystemService(NotificationManager::class.java).activeNotifications } catch (_: Exception) { null }
        shown.orEmpty().filter { it.tag != null && taoNotificationSlot(it.tag) == slot }.forEach { manager.cancel(it.tag, it.id) }
        forgetShortcuts(null)
    }

    private fun allowed(): Boolean =
        Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    /**
     * The channel of [sound], `messages_<id>`, made the first time a message needs it (docs/client.md
     * "Notifications", "Who knocks how"): a channel's sound is fixed when it is made, so each sound has
     * its own, named after it, in the group "People" (Family, Friends) or "Bots"; the person may change
     * any of them in the system settings. The channels from before — the system sound's, then the one
     * wooden fish's (`messages_muyu`) — go.
     */
    private fun ensureChannel(sound: TaoNotificationSounds.Sound) {
        val system = context.getSystemService(NotificationManager::class.java)
        if (system.getNotificationChannel(sound.channelId) != null) return
        TaoNotificationSounds.OLD_CHANNELS.forEach(system::deleteNotificationChannel)
        val group = if (sound.forBots) CHANNEL_GROUP_BOTS else CHANNEL_GROUP_PEOPLE
        system.createNotificationChannelGroup(NotificationChannelGroup(group,
            context.getString(if (sound.forBots) R.string.notification_group_bots else R.string.notification_group_people)))
        val file = Uri.parse("android.resource://${context.packageName}/${sound.file}")
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        system.createNotificationChannel(
            NotificationChannel(sound.channelId, context.getString(sound.name), NotificationManager.IMPORTANCE_HIGH)
                .apply { setSound(file, attributes); this.group = group }
        )
    }

    companion object {
        /** Whose the chat is ([TaoAccountScope.slot]); an older build's notification has none, and is the primary account's. */
        const val EXTRA_SLOT = "team.oranges.tao.slot"
        const val EXTRA_CHAT = "team.oranges.tao.chat"
        const val EXTRA_MESSAGE = "team.oranges.tao.message"
        const val EXTRA_TRANSPORT_MESSAGE = "team.oranges.tao.transport_message"
        /** The messages a notification shows, by both of their ids. */
        private const val EXTRA_SHOWN = "team.oranges.tao.shown_messages"
        /** The channel groups of the sounds' channels (docs/client.md "Notifications"). */
        private const val CHANNEL_GROUP_PEOPLE = "people"
        private const val CHANNEL_GROUP_BOTS = "bots"
        /** The chat of [showNeutral], which is none: a tap only opens the app. */
        const val NEUTRAL = "team.oranges.tao.neutral"
        private const val GROUP = "team.oranges.tao.messages"
        private const val NOTIFICATION_ID = 1
        private const val SETTLE_MS = 1_000L

        /** How long the system may take to post a notification and keep its shortcut ([hideShortcut]). */
        private const val SHORTCUT_WAIT_MS = 2_000L
    }
}

/** `chatId` among all accounts' chats: the primary account's as before spaces, another's with its slot. */
internal fun taoNotificationKey(slot: String, chatId: String): String = if (slot == TaoAccountScope.PRIMARY) chatId else "taos-$slot-$chatId"

/** Whose a [taoNotificationKey] is. */
internal fun taoNotificationSlot(key: String): String = NOTIFICATION_KEY.find(key)?.groupValues?.get(1) ?: TaoAccountScope.PRIMARY
private val NOTIFICATION_KEY = Regex("^taos-([a-z0-9]{16})-")

/** What one account's notifications remember in this process ([TaoAccountScope.notifications]). */
internal class TaoNotifierMemory {
    private val lastKnocks = HashMap<String, Long>()
    /** The chats' shortcuts this process published, by chat: the name and picture each has. */
    private val shortcuts = HashMap<String, String>()

    /**
     * The sounds the last pushes named, by sender (docs/protocol.md "A message, FCM"): a sender the
     * roster does not have a sound for yet — one who is not a contact, or an older roster — still
     * knocks with its own. A few dozen at most, the oldest forgotten first.
     */
    private val pushSounds = object : LinkedHashMap<String, String>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?) = size > PUSH_SOUNDS_KEPT
    }

    /** Keeps the sound [push] named for its sender, when it named one of the catalog's. */
    @Synchronized fun notePushSound(push: TaoPushMessage) { push.notificationSound?.let { pushSounds[push.senderAccountId] = it } }
    @Synchronized fun pushSound(accountId: String): String? = pushSounds[accountId]

    @Synchronized fun published(chatId: String): String? = shortcuts[chatId]
    @Synchronized fun publish(chatId: String, shown: String) { shortcuts[chatId] = shown }

    /** Whether the chat [contactId] may knock now, remembering it when it may. */
    @Synchronized fun mayKnock(contactId: String): Boolean {
        val now = SystemClock.elapsedRealtime()
        lastKnocks.values.removeAll { now - it >= KNOCK_INTERVAL_MS }
        if (contactId in lastKnocks) return false
        lastKnocks[contactId] = now
        return true
    }

    @Synchronized fun forget() { lastKnocks.clear(); shortcuts.clear(); pushSounds.clear() }

    private companion object {
        /** A chat knocks at most once in this long; the rest of a burst updates its notification silently (docs/client.md "Notifications"). */
        const val KNOCK_INTERVAL_MS = 3_000L
        const val PUSH_SOUNDS_KEPT = 64
    }
}

/** Checks the inbox while the app is away: new messages become notifications, queued ones are sent. */
class TaoSyncWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result =
        if ((applicationContext as TaoApplication).accounts.syncInBackground()) Result.success() else Result.retry()

    companion object {
        private val online = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        fun schedule(context: Context) {
            val request = PeriodicWorkRequestBuilder<TaoSyncWorker>(15, TimeUnit.MINUTES).setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork("tao-inbox", ExistingPeriodicWorkPolicy.KEEP, request)
        }

        /** A check as soon as there is a network: a push not fetched in time, a new FCM token. */
        fun checkNow(context: Context) = checkLater(context, "tao-inbox-now", 0L, ExistingWorkPolicy.KEEP)

        private fun checkLater(context: Context, name: String, delayMs: Long, policy: ExistingWorkPolicy) {
            val request = OneTimeWorkRequestBuilder<TaoSyncWorker>().setInitialDelay(delayMs, TimeUnit.MILLISECONDS).setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniqueWork(name, policy, request)
        }
    }
}
