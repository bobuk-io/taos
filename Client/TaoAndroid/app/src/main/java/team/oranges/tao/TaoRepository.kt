package team.oranges.tao

import android.content.Context
import android.os.Build
import androidx.compose.runtime.mutableStateMapOf
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.ChatRevision
import team.oranges.tao.core.CoreException
import team.oranges.tao.core.GroupDocument
import team.oranges.tao.core.GroupDocumentDecision
import team.oranges.tao.core.GroupLeave
import team.oranges.tao.core.MessageEnvelopeData
import team.oranges.tao.core.verifyEnvelopeSignatureData
import team.oranges.tao.core.PublicIdentity
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.TaoTransferJoin
import team.oranges.tao.core.TaoTransferOffer
import team.oranges.tao.core.normalizeServerOriginData
import team.oranges.tao.core.readTransferPayloadAt
import team.oranges.tao.core.transferV2IsLink
import team.oranges.tao.core.verifyKeyChainData
import java.util.UUID
import kotlin.coroutines.coroutineContext

/** A Mini App about to open; [botAccountId], when this device knows the app, is the bot it belongs to (its header's Report and Block). */
internal data class TaoMiniAppLaunch(val instanceId: String, val title: String, val url: String, val botAccountId: String? = null)

internal data class TaoMiniAppSummary(val instanceId: String, val title: String, val botAccountId: String, val createdAt: Long, val pinnedAt: Long?, val iconSha256: String? = null, val position: Long? = null) {
    companion object {
        fun fromJson(json: JSONObject) = TaoMiniAppSummary(json.getString("instance_id"), json.getString("title"), json.getString("bot_account_id"), json.getLong("created_at"), if (json.isNull("pinned_at")) null else json.getLong("pinned_at"), if (json.isNull("icon_sha256")) null else json.optString("icon_sha256").takeIf { it.isNotEmpty() }, if (json.has("position") && !json.isNull("position")) json.getLong("position") else null)
    }
}

/** One row of the chat list: its contact, last message, unread count, typing, pin, unsent draft and a bot's presence. */
internal data class TaoChatSummary(
    val contact: TaoContact,
    val lastMessage: TaoMessage?,
    val unread: Int,
    val typing: Boolean,
    val pinned: Boolean = false,
    val draft: String? = null,
    val online: Boolean = false
)

/** What came of opening a chat at a message ([TaoRepository.openChatAt]). */
internal sealed interface TaoReveal {
    /** On screen, or in the thread that opened for it. */
    data object Shown : TaoReveal
    /** Not here, and named by no transport id the history around it could be asked for with. */
    data object NotLoaded : TaoReveal
    /** Not here, not even in the history around it. */
    data object NotAvailable : TaoReveal
    data class Failed(val reason: String) : TaoReveal
}

internal data class TaoAppState(
    val serverUrl: String,
    /** Null until an account is created or imported here. */
    val accountId: String? = null,
    /** The saved account has been looked at; false only while the app starts. */
    val ready: Boolean = false,
    /** Our own profile name, as the server has it (sent to people in the IAM). */
    val ownName: String = "",
    /** Our own profile photo at display scale (docs/client-ui.md §4.16.1), sent with the IAM too. */
    val ownAvatar: TaoAttachment? = null,
    /** Our own video avatar, whose still is `ownAvatar` (docs/protocol.md "Video avatars"). */
    val ownAvatarVideo: TaoAvatarVideo? = null,
    /** This device's id (Settings › Account › Device ID). */
    val deviceId: String = "",
    /** The onboarding pages still ahead of the account (docs/client-ui.md §4.1 ③ ④); null once it is finished. */
    val onboarding: TaoOnboardingStage? = null,
    /** How far the first sync since launch has got (docs/client-ui.md §4.21). */
    val syncPhase: TaoSyncPhase = TaoSyncPhase.STARTING,
    val contacts: List<TaoContact> = emptyList(),
    /** People who asked to add this account and wait for an answer (docs/client.md "Contact Requests"). In memory only. */
    val contactRequests: List<TaoContact> = emptyList(),
    /** The requests whose Accept or Decline is on its way. */
    val answeringRequests: Set<String> = emptySet(),
    val chats: List<TaoChatSummary> = emptyList(),
    val openChatId: String? = null,
    val openMessages: List<TaoMessage> = emptyList(),
    /** The message the band is drawn above: the first of the run that was unread when the chat was opened, or the root of its reply. */
    val openBand: String? = null,
    /** That run began with a thread reply: the band reads "New Replies in a Thread". */
    val openBandIsThreadReply: Boolean = false,
    val openTyping: Boolean = false,
    /** Root `messageId` → its number of thread replies, for the open chat. */
    val replyCounts: Map<String, Int> = emptyMap(),
    /** Root `messageId` → when its newest reply was sent, for the open chat. */
    val lastReplyAt: Map<String, Long> = emptyMap(),
    /** The open chat's threads answered last, for the header's Threads list (docs/client-ui.md §4.7.2). */
    val recentThreads: List<TaoThreadActivity> = emptyList(),
    /** Root `messageId` → the replies that came into it unseen, for the open chat (docs/client-ui.md §4.7.6). */
    val threadNotices: Map<String, Int> = emptyMap(),
    /** The open chat's pinned messages, newest first (docs/client-ui.md §4.7.4). */
    val openPins: List<TaoPin> = emptyList(),
    /** Pin id → the message it names, roots and thread replies, when that message is here. */
    val pinnedMessages: Map<String, TaoMessage> = emptyMap(),
    /** The open bot chat's banner (docs/client-ui.md §4.7.5). */
    val openBanner: TaoBanner? = null,
    /** A message the open chat should scroll to and flash (docs/client-ui.md §4.7.6 "Scroll to a message"). */
    val scrollTarget: TaoScrollTarget? = null,
    /** The bots the server reports online (docs/client-ui.md §4.7.2): "Bot · online" and the presence dot. */
    val onlineBots: Set<String> = emptySet(),
    /** The open chat's photos, files and voice notes, newest first, while its Contact Info is on screen (docs/client-ui.md §4.15, G-16). */
    val sharedItems: Map<TaoSharedItemsKind, List<TaoSharedItem>> = emptyMap(),
    /** The bots allowed to post this account's own side of their chat (docs/protocol.md "Delegated Self-Sync"), as last asked. */
    val selfSyncDelegates: Set<String> = emptySet(),
    /** The bots whose Other Apps switch waits for the server. */
    val selfSyncPending: Set<String> = emptySet(),
    val openThread: TaoMessage? = null,
    val threadMessages: List<TaoMessage> = emptyList(),
    /** Reply `messageId` → the quote it shows, for the open chat and thread (docs/client.md "Replies"); a reply whose `reply_to` is ignored has none. */
    val openQuotes: Map<String, TaoQuote> = emptyMap(),
    /** Chats whose next message waits for the other side to accept this account. */
    val waitingFor: Set<String> = emptySet(),
    val online: Boolean = false,
    val historyLoaded: Boolean = false,
    /** docs/client.md "Account settings": Settings › Chats' two switches, on every device of the account. */
    val linkPreviews: Boolean = true,
    val youtubeInApp: Boolean = true,
    val status: String = "",
    val busy: Boolean = false,
    val incomingSecret: TaoIncomingSecret? = null,
    val answeredSecrets: Set<String> = emptySet(),
    val contactLink: String? = null,
    /** A `taos://invite` link opened before any account was set up: onboarding's Your Profile takes its server and code. */
    val pendingInvite: TaoInviteLink? = null,
    /** The broker would not create the account without a (good) invitation (docs/client.md "Registration by invitation"). */
    val inviteRefusal: TaoInviteRefusal? = null,
    /**
     * A transfer link or QR that asks first (docs/protocol.md "Account Transfer QR", "Confirmation"): it
     * would change the account, its keys or its server here, or it is a link opened with no account here.
     */
    val pendingAccountReplacement: TaoTransferQuestion? = null,
    /** A v2 transfer this device joined: the code it shows while the other device decides (docs/protocol.md "Account transfer v2"). */
    val transferV2Waiting: TaoTransferV2Waiting? = null,
    /** A contact link opened from outside or tapped in a message: adding its people waits for the person's yes. */
    val pendingContactBundle: TaoContactBundleQuestion? = null,
    /** What another app shared to Tao, waiting for a chat and then for that chat's composer (docs/client.md "Sharing into TaoS"). */
    val incomingShare: TaoIncomingShare? = null,
    /** The account here was deleted and left this device: onboarding's first page says so (docs/client.md "Deleting the account"). */
    val accountGone: TaoAccountGone? = null,
    /** This device was erased (docs/client.md "Remote wipe"): the wiped screen, until its Continue. */
    val wiped: TaoWipeMarker? = null,
    /**
     * Account keys are kept here but could not be opened (docs/client.md "An unreadable account"): an
     * error with Try Again — never "no account", so nothing offers to set one up over it, and the app lock stays.
     */
    val accountUnreadable: Boolean = false,
    /** The device lists this account and its keys are not here at all: nothing to try again, only to remove. */
    val accountDamaged: Boolean = false,
    /** The server admin switched this account off (docs/client.md "Frozen accounts"): the frozen notice, until a check says it is back. */
    val frozen: TaoFrozenNotice? = null,
    /**
     * docs/client.md "Key rotation": the keys were reissued on another device without this one; nothing goes out until the person decides.
     * "Signed orders": the same notice for a wipe or a deletion the broker gave without a signature (its `kind`).
     */
    val keysLeftOut: TaoKeysLeftOutNotice? = null,
    /** docs/client.md "Device request keys": another installation bound this device's id first; nothing goes out until the person moves it. */
    val deviceKeyBound: TaoDeviceKeyBoundNotice? = null,
    /** docs/client.md "Signed orders": the broker lists `signed-orders`, so a `key_rotated` needs its chain to be acted on. */
    val supportsSignedOrders: Boolean = false,
    /** docs/client-ui.md §4.22.14: the admin's question about an order or deletion waiting for its signature. */
    val orderQuestion: TaoOrderQuestion? = null,
    /** Contacts the roster, an account lookup or a `403 account_frozen` said are switched off; the next roster read decides again. */
    val frozenContacts: Set<String> = emptySet(),
    /** Settings › Delete Account… waits for the server. */
    val deletingAccount: Boolean = false,
    /** The launch seals a store kept before version 16; after a second the logo says so (docs/client.md "Local store encryption"). */
    val sealingStore: Boolean = false,
    val fileVault: TaoFileVaultConfig? = null,
    val fileVaultEnabled: Boolean = false,
    val fileVaultBusy: Boolean = false,
    val fileVaultShared: Int = 0,
    val fileVaultRetrying: Boolean = false,
    val supportsSavedMessages: Boolean = false,
    val supportsEncryptedFiles: Boolean = false,
    /**
     * `mini-apps`: the server runs Mini Apps, so the Apps tab is there, apps or none. Remembered from
     * the last time the server said so: the tab does not wait for the first sync, or for a network.
     */
    val supportsMiniApps: Boolean = false,
    val supportsMiniAppLaunchpad: Boolean = false,
    val supportsMiniAppIcons: Boolean = false,
    val supportsMiniAppOrder: Boolean = false,
    /** `ai-gateway`: the server answers `POST /v1/ai/complete`, so the menu offers Translate and Extract Tasks. */
    val supportsAIGateway: Boolean = false,
    /** `fcm-push`: the broker wakes this device through FCM, so it gets the device's token (TaoPush). */
    val supportsFcmPush: Boolean = false,
    /** `message-delete`: the broker deletes a message's copies, so the message menu offers Delete… (docs/client.md "Deleting Messages"). */
    val supportsMessageDelete: Boolean = false,
    /** The broker lists `device-wipe`, `blocks`, `reports` (docs/client.md "Remote wipe", "Blocking and reporting"). */
    val supportsDeviceWipe: Boolean = false,
    /** docs/client.md "Signing out": Sign Out… shows only with it. */
    val supportsSignOut: Boolean = false,
    val supportsBlocks: Boolean = false,
    val supportsReports: Boolean = false,
    /** `account-freeze` (docs/client.md "Frozen accounts"): Contact Info asks whether the contact is switched off. */
    val supportsAccountFreeze: Boolean = false,
    /** `key-rotation` (docs/client.md "Key rotation"): Devices offers Reissue Keys…, and Erase… is followed by a rotation. */
    val supportsKeyRotation: Boolean = false,
    /** The accounts this account blocks (docs/client.md "Blocking and reporting"). */
    val blocked: Set<String> = emptySet(),
    /** The broker holds this device's FCM token (Settings › Connection & Activity › Push). */
    val pushRegistered: Boolean = false,
    val miniApps: List<TaoMiniAppSummary> = emptyList(),
    /** This account is in We (docs/client.md "We"): its chat takes new messages. */
    val weMember: Boolean = false,
    /** docs/client.md "We's signed member list": the server admin's question before its device signs people into We. */
    val weSigning: TaoWeSigningQuestion? = null,
    /** Account id → the name of whoever wrote in We or a group: the members, contacts, and those who left. */
    val weNames: Map<String, String> = emptyMap(),
    /** The groups this account knows (docs/client.md "Groups"): its own, and for the server admin every group of the server. */
    val groups: Map<String, TaoGroupView> = emptyMap(),
    /** `GET /v1/groups` said `manager`: this account is the server admin, whose screens make and change groups. */
    val groupsManager: Boolean = false,
    /** The bot the broker offers for groups (`group_bot` of `GET /v1/server-info`), for the admin's New Group. */
    val groupBot: TaoGroupCandidate? = null,
    /** The open group's system lines (docs/group-chats.md §6.2), drawn among its messages — and We's (docs/client.md "We's signed member list"). */
    val openGroupEvents: List<TaoGroupEvent> = emptyList(),
    /** docs/protocol.md "Handing over to a new admin": this account, an earlier server admin, is asked before it hands its groups and We over. */
    val handOver: TaoHandOverQuestion? = null,
    /** docs/client.md "System messages": the Server feed — null until its first line, the server's or this device's own. */
    val systemFeed: TaoSystemFeed? = null,
    /** The Server feed is on screen. */
    val systemFeedOpen: Boolean = false,
    /** `chat-mute` (docs/client.md "Muting a chat"): the broker keeps which chats are muted, so they can be. */
    val supportsChatMute: Boolean = false,
    /** `push-tags`: the broker takes the extra pushes this app accepts. */
    val supportsPushTags: Boolean = false,
    /** The chats muted now, by id. */
    val muted: Map<String, TaoMute> = emptyMap(),
    /** `calls`, `calls-video` (docs/client.md "Calls"): the broker has calls, and they can have video. */
    val supportsCalls: Boolean = false,
    val supportsCallVideo: Boolean = false,
    /** The bots that said they take calls (`accepts_calls` of the last roster). */
    val callableBots: Set<String> = emptySet()
) {
    /** The chat offers a call to `contact`: a person, or a bot that takes calls, whom this account can write to. */
    fun canCall(contact: TaoContact): Boolean = supportsCalls && accountId != null && contact.accountId != accountId && contact.kind != "system" &&
        !taoIsSharedChat(contact.accountId) && contact.encryptionPublicKey.isNotEmpty() && canWrite(contact) &&
        TaoCalls.offersCall(contact.isBot, contact.accountId in callableBots)

    /** Video calls are for people only. */
    fun canVideoCall(contact: TaoContact): Boolean = supportsCallVideo && !contact.isBot && canCall(contact)

    /**
     * This account can write in `contact`'s chat now: a member of We or of a group that is not archived and whose
     * admin is the pinned one, no blocked or frozen contact, none whose key waits for a decision.
     */
    fun canWrite(contact: TaoContact): Boolean {
        if (contact.pendingKeys != null) return false
        if (contact.kind == TaoWe.KIND) return weMember
        val group = groups[contact.accountId]?.takeIf { contact.kind == TaoGroups.KIND }
        return (group == null || (group.writable && !group.foreignAdmin)) && contact.accountId !in blocked && contact.accountId !in frozenContacts
    }

    /** Left out of a rotation, or its id bound by another installation: the device stays off the network until the person decides. */
    val offTheNetwork: Boolean get() = keysLeftOut != null || deviceKeyBound != null
}

/** One account on one server, open on this device: what every chat operation works on. */
private class TaoSession(
    val identity: TaoIdentity,
    val own: PublicIdentity,
    val serverUrl: String,
    val deviceId: String,
    val store: TaoLocalStore,
    val engine: TaoChatEngine,
    val answeredSecrets: MutableSet<String>,
    memory: TaoAccountMemory,
    /** `403 device_wiped` from any of this session's requests (docs/client.md "Remote wipe"). */
    onDeviceWiped: (TaoWipeSignal) -> Unit = {},
    onSignedOut: () -> Unit = {},
    /** `403 account_frozen` from any of this session's requests, with the account it names (docs/client.md "Frozen accounts"). */
    onAccountFrozen: (TaoSession, String) -> Unit = { _, _ -> },
    /** `401 key_rotated` from any of this session's requests, with the chain beside it (docs/client.md "Key rotation", "Signed orders"). */
    onKeyRotated: (TaoSession, org.json.JSONArray?) -> Unit = { _, _ -> }
) {
    val accountId: String get() = own.accountId
    val server = TaoServerClient(serverUrl, identity, deviceId, memory, onDeviceWiped = onDeviceWiped, onSignedOut = onSignedOut, onAccountFrozen = { onAccountFrozen(this, it) })
        .also { client ->
            client.onKeyRotated = { chain -> onKeyRotated(this, chain) }
            // docs/client.md "Device request keys": the next pass renews the certificate before anything else.
            client.onCertificateStale = { recertify = true }
        }
    /** docs/client.md "Signed orders": when the broker was last asked about an unconfirmed order (ms). */
    @Volatile var orderCheckedAt = 0L
    /** The groups revision the admin's unsigned orders were last read at (docs/client.md "Signed orders"); -1: not yet. */
    @Volatile var unsignedOrdersRevision = -1L
    /** This device's key went to the broker this session (docs/client.md "Key rotation"). */
    @Volatile var deviceKeyRegistered = false
    /**
     * Opened with keys taken from a package (docs/client.md "Device request keys"): the first request is
     * the certificate under the new generation — a bound device's stale one would be refused everywhere else.
     */
    @Volatile var recertify = false
    var registered = false
    /** When our own account is read next (docs/client.md "Profile Publishing"); zero: in the next pass. */
    @Volatile var profileDueAt = 0L
    /** The open chat's pins or banner did not come: asked again after a pass that got through. */
    @Volatile var chatMetadataDue = false
    @Volatile var chatMetadataAt = 0L
    var historyLoaded = false
    /** When the roster was pulled; zero makes it due. */
    @Volatile var rosterAt = 0L
    /** Zero when the contact requests are due: at start, back in front, on a manual refresh, back online. */
    @Volatile var requestsAt = 0L
    var capabilitiesAt = 0L
    /** The account's name in its pushes ([TaoAccountEntry.pushTag]). */
    @Volatile var pushTag = ""
    /** The FCM token went to the broker once in front this session (`registerPush`). */
    var pushConfirmed = false
    /** An imported account: its first roster decides whether onboarding has anything left to do (docs/client-ui.md §4.1 ②). */
    var finishOnboardingWithRoster = false
    var pushRetryAt = 0L
    /** Secret requests whose answer is on its way to the broker (docs/protocol.md "Secret Requests"). */
    val answeringSecrets: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Contacts this session asked for an accepted subscription already. */
    val subscribed: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Read by `publish` on the engine thread while the outbox changes it. */
    val waiting: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Receipts for what arrived while the app was away, sent when the person opens that chat. Engine thread. */
    val deferredReceipts = HashMap<String, MutableList<String>>()
    /** Each composer as it was left; the screens write it, the store gets it in batches (`saveComposers`). */
    val composers = java.util.concurrent.ConcurrentHashMap<TaoComposerKey, TaoComposerState>()
    val unsavedComposers: MutableSet<TaoComposerKey> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** The composers whose Send is running: a second one waits for the first to end. */
    val sending: MutableSet<TaoComposerKey> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    @Volatile var composerSave: Job? = null
    /** Each chat's pins and bot banner as the server last gave them (docs/client-ui.md §4.7.4–4.7.5); memory only. */
    val pins = java.util.concurrent.ConcurrentHashMap<String, List<TaoPin>>()
    val banners = java.util.concurrent.ConcurrentHashMap<String, TaoBanner>()
    /** The bots online at the last presence poll, and how many poll cycles ago that was. */
    @Volatile var onlineBots: Set<String> = emptySet()
    var presenceCycles = 0
    /** Where the person left each chat's timeline, for this session (docs/client-ui.md §4.7.6 "Open position"). */
    val readingPositions = java.util.concurrent.ConcurrentHashMap<String, TaoReadingPosition>()
    /** The long messages whose whole text is shown, by message id, for this session (docs/client-ui.md §4.9.2). */
    val openTexts = mutableStateMapOf<String, Unit>()
    /** Contact Info's Other Apps switches (docs/protocol.md "Delegated Self-Sync"): the bots granted, and the ones being changed. */
    @Volatile var selfSyncDelegates: Set<String> = emptySet()
    /** docs/client.md "Account settings": the account's entries as merged here, and whether a change has not gone yet. */
    @Volatile var accountSettings: Map<String, TaoSettingEntry> = emptyMap()
    @Volatile var accountSettingsPending = false
    /** This device read the account's history once since the account arrived on it: no link preview is made before that. */
    @Volatile var historyRead = false
    val selfSyncPending: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** A roster, an account looked up or an IAM may have named a video avatar this device lacks. */
    @Volatile var avatarVideosDue = true
    /** Video avatars that could not be fetched this session, by digest: asked for again at the next launch. */
    val avatarVideoFailures: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Settings › Delete Account… asked the server to delete this account. */
    @Volatile var deleting = false
    /** We as the broker last listed it (docs/client.md "We"), kept in the store for sealing copies offline. */
    @Volatile var we: TaoWeState = TaoWeState.OUTSIDE
    /** The broker answered `GET /v1/we` with 404: it has no We, and is not asked again this session. */
    @Volatile var weUnsupported = false
    /** The broker lists `we-signed`: nothing is sealed to We's members until a signed list is applied (docs/client.md "We's signed member list"). */
    @Volatile var weSigned = false
    /** docs/client.md "We's signed member list": the question the admin put off, not asked again until the list changes. */
    @Volatile var weSigningDeclined: String? = null
    /** A signed list or a decision already in the Activity log this session. */
    val weRefusals: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** `GET /v1/we` said `hand_over`: this account signed We's list as an earlier server admin. */
    @Volatile var weHandOver = false
    /** docs/protocol.md "Handing over to a new admin": the question put off, not asked again this session unless what waits changes. */
    @Volatile var handOverDeclined: String? = null
    /** The own key bundle was looked at this session (docs/client.md "Key pinning and the safety code", step 4). */
    @Volatile var keyBundleChecked = false
    /** The broker answered `GET /v1/groups` with 404: it has no groups, and is not asked again this session. */
    @Volatile var groupsUnsupported = false
    /** The groups were read once this session, before history (docs/group-chats.md §6.2). */
    @Volatile var groupsSynced = false
    /** docs/client.md "Retired keys": the groups and We this account administers were signed again under its current key this session. */
    @Volatile var groupsSignedAgain = false
    /** `group_bot` of `GET /v1/server-info`: the bot the admin may put in a group. */
    @Volatile var groupBot: TaoGroupCandidate? = null
    /** Groups whose document was refused this session, by id and decision: logged once. */
    val groupRefusals: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** The names the account lookup gave people who wrote in We and are on neither the list nor the roster. */
    val weLookedUp = java.util.concurrent.ConcurrentHashMap<String, String>()
    /** Contact cards' pictures as the server gave them this session (empty: the account has none). */
    val cardAvatars = java.util.concurrent.ConcurrentHashMap<String, java.util.Optional<TaoAttachment>>()
    /** The map styles (docs/protocol.md "Maps") and when the server is asked again: kept for a day, memory only. */
    @Volatile var mapStyles: TaoMapStyles? = null
    @Volatile var mapStylesDue = 0L
    val mapStylesMutex = Mutex()
    /** `read-state` (docs/protocol.md "Read State"): whether the broker keeps the account's read state; null until it said. */
    @Volatile var readStateSupported: Boolean? = null
    /** Startup step 1a ran for this session: the broker's capabilities and `public_url` were read. */
    @Volatile var serverInfoRead = false
    /** The read state was fetched once this session, as the protocol asks after a start. */
    @Volatile var readStateFetched = false
    /** The short wait before owed reads go to the broker, coalescing a burst of them. */
    @Volatile var readFlush: Job? = null
    /** The read-state failure the Activity log has, so a broker that keeps failing is not logged every poll. */
    @Volatile var readStateError: String? = null
    /** docs/client.md "System messages": the Server feed as the store keeps it, read at the start; changed under [systemMutex]. */
    @Volatile var systemFeed = TaoStoredSystemFeed(emptyList(), 0L, null)
    /** `system-messages` in `GET /v1/server-info`; null until it said. */
    @Volatile var systemSupported: Boolean? = null
    /** The messages were read once after this start (docs/client.md "System messages", "Keeping up"). */
    @Volatile var systemSynced = false
    /** The read mark the broker last answered with: a higher one here is still owed to it. */
    @Volatile var systemReadReported = 0L
    val systemMutex = Mutex()
    /** docs/client.md "Muting a chat": the muted chats as the store keeps them, read at the start; changed under [mutesMutex]. */
    @Volatile var mutes = TaoMutes()
    /** The mutes were read once after this start. */
    @Volatile var mutesFetched = false
    /** The failure the Activity log has, so a broker that keeps failing is not logged every poll. */
    @Volatile var mutesError: String? = null
    val mutesMutex = Mutex()
    /** Waits for the nearest end of a mute, to take its bell away. */
    @Volatile var muteTimer: Job? = null
    @Volatile var closed = false
}

/** What one engine block did to the outbox, committed with the engine's changes. */
private class TaoCommit {
    val sent = mutableListOf<String>()
    val queued = mutableListOf<TaoOutboxEntry>()
    /** Publish even when no persisted state changed (the open chat, typing). */
    var publish = false
}

private enum class TaoDelivery { SENT, WAITING, DROPPED, LATER }

/**
 * The account on this device and its chats (docs/client.md): the session that talks to the broker,
 * the chat engine every envelope goes through, and the store it persists to. Envelopes are polled
 * while the app is in front, as the Apple clients do, and history is replayed once per launch.
 */
internal class TaoRepository(val space: TaoAccountScope, private val accounts: TaoAccountRegistry? = null, linkFetcher: TaoLinkFetcher = TaoLinkFetcher(), private val beforeOpenScopedStore: suspend (String) -> Unit = {}) {
    private val appContext = space.context
    private val identityStore = TaoIdentityStore(space)
    private val memory = space.memory
    /** The account's video avatars, for the screens ([LocalTaoAvatarVideos]). */
    val avatarVideos: TaoAvatarVideoFiles get() = space.avatarVideos

    /** Now, by the clock of the account's server (docs/protocol.md "The device's clock"). */
    fun nowMillis(): Long = memory.clock.nowMillis()

    init {
        // docs/protocol.md "Retired keys": a chain for this account that does not continue the held one is a line in the Activity log.
        memory.keyChains.onConflict = { accountId -> if (accountId == session?.accountId) log(appContext.getString(R.string.activity_own_chain_conflict)) }
    }
    /** docs/client.md "Signed orders": an unconfirmed order per account, and the pinned server admin. */
    private val orderStore = TaoOrderStore(space)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val fileTransfers = TaoFileTransfers(scope)
    /** docs/client.md "Link previews": made on this device, for the bubbles on screen and the open draft. */
    val linkPreviews = TaoLinkPreviews(TaoLinkPreviewCache(TaoLinkPreviewCache.directoryOf(space.cacheDir), { space.storeKey.sealer() }),
        fetchImage = linkFetcher::tappedImage, fetch = linkFetcher::preview)
    /** Every read and write of the chats runs here, one at a time, in order. */
    @OptIn(ExperimentalCoroutinesApi::class)
    private val engineThread = Dispatchers.IO.limitedParallelism(1)
    /** Installs a session: bootstrap, import and account creation never interleave. */
    private val gate = Mutex()
    private val syncMutex = Mutex()
    private val outboxMutex = Mutex()
    /** A refresh of the contact requests and an answer to one never interleave. */
    private val requestsMutex = Mutex()
    /** Reads going to the broker and its read state being applied never interleave (docs/protocol.md "Read State"). */
    private val readMutex = Mutex()
    @Volatile private var session: TaoSession? = null
    private var bootstrapped = false
    private var loopJob: Job? = null
    private val kicks = Channel<Unit>(Channel.CONFLATED)
    /** On screen: this account is the one shown, and the app is in front. */
    private val foreground = MutableStateFlow(false)
    /** How often the loop asks the server while the app is in front; 0 while it is away ([TaoPresence]). */
    private val pollEvery = MutableStateFlow(0L)
    @Volatile private var openChatId: String? = null
    /** The open thread's root by its `messageId`: also the `thread_root_id` its replies go out with, as on the Apple clients. */
    @Volatile private var openThreadRootId: String? = null
    @Volatile private var scrollTarget: TaoScrollTarget? = null
    private val scrollSerial = java.util.concurrent.atomic.AtomicLong()
    /** The chat whose Contact Info is on screen: its shared items go out with the state. */
    @Volatile private var infoContactId: String? = null
    /** Asks for the device owner before the transfer code, Erase…, Reissue Keys…, Delete Account and Replace; [MainActivity] puts its own in, and none refuses. */
    @Volatile var ownerCheck: TaoOwnerCheck = TaoOwnerCheck.DENY
    /** The device's accounts, when this one is among them ([TaoAccountsHost]). */
    @Volatile var host: TaoRepositoryHost? = null

    private val mutableState = MutableStateFlow(TaoAppState(serverUrl = identityStore.serverUrl().orEmpty()))
    val state: StateFlow<TaoAppState> = mutableState.asStateFlow()
    private val mutableEvents = MutableSharedFlow<String>(extraBufferCapacity = 16)
    /** One-off notices for the person: a failed send, a contact added. */
    val events: SharedFlow<String> = mutableEvents.asSharedFlow()
    /** What happened, newest first, for Settings › Connection & Activity: every notice and status line (docs/client-ui.md §4.21). */
    val activity = TaoActivityLog()
    private val mutableArrivals = MutableSharedFlow<TaoMessage>(extraBufferCapacity = 16)
    /**
     * What contacts send while the app is in front, as it arrives — a new message, or a stream the
     * moment it is complete — for the walkie to play or speak (docs/client-ui.md §4.12). Never history.
     */
    val arrivals: SharedFlow<TaoMessage> = mutableArrivals.asSharedFlow()
    /** Voice notes to text on this phone (Settings › Audio, docs/client-ui.md §4.16.1). */
    val speech = TaoSpeechTranscriber(appContext)

    private val identity: TaoIdentity? get() = session?.identity
    private val notifier = TaoNotifier(space, TaoNotifier.Account(
        id = { session?.accountId },
        name = { host?.nameShown(space.slot) },
        muted = { chat -> session?.mutes?.silences(chat, memory.clock.nowMillis()) == true },
        actions = { session?.mutes?.supported == true },
        now = memory.clock::nowMillis))
    private val push = TaoPush(space)
    private val vaultRoot = java.io.File(space.filesDir, "file-vault")
    private val vaultScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var vaultJob: Job? = null
    private var lastVaultRefresh = 0L
    private var lastVaultDiscovery = 0L
    @Volatile private var vaultSetting = false
    private val blobRoot = java.io.File(space.filesDir, "encrypted-files")
    private val blobCaches = mutableMapOf<String, TaoBlobCache>()
    private val vaultMutex = Mutex()
    private val iconMutex = Mutex()
    private val iconCache = android.util.LruCache<String, ByteArray>(256)
    private val avatarVideoMutex = Mutex()

    /**
     * Runs a person's action in the repository's scope: leaving the screen that started it (a
     * finished onboarding, a closed chat, a rotation) must not cancel it halfway — a session half
     * installed, a message encrypted but never queued.
     */
    private suspend fun <T> detached(block: suspend () -> T): T = scope.async { block() }.await()

    // MARK: The account

    suspend fun initialize(): Unit = detached { bootstrap() }

    private suspend fun bootstrap() {
        // The video avatars on disk are listed once, off the main thread, before any screen asks.
        withContext(Dispatchers.IO) { space.avatarVideos }
        gate.withLock {
            if (bootstrapped) return
            var candidate: TaoIdentity? = null
            try {
                identityStore.migrateServerAddress()
                val serverUrl = identityStore.serverUrl()
                candidate = withContext(Dispatchers.IO) { identityStore.loadIdentity() }
                val own = candidate?.publicIdentity()
                if (candidate == null || own == null) {
                    // An account the device lists and whose keys are not here is a damaged one, never an empty device.
                    check(accounts?.read()?.get(space.slot) == null) { appContext.getString(R.string.space_damaged) }
                    bootstrapped = true
                    mutableState.update { it.copy(serverUrl = serverUrl.orEmpty(), ready = true, busy = false, wiped = TaoWipeMarker.read(appContext)) }
                    return
                }
                val next = openAccount(candidate, own, checkNotNull(serverUrl) { "No server address is stored for the account." }, claimLegacy = true)
                candidate = null
                install(next)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                // Keys that are here but do not open are an error to retry, not an empty device.
                val unreadable = runCatching { identityStore.hasIdentity() || accounts?.read()?.get(space.slot) != null }.getOrDefault(true)
                mutableState.update { it.copy(ready = true, busy = false, accountUnreadable = unreadable, accountDamaged = unreadable && !identityStore.hasIdentity(), status = error.message ?: "Could not load the saved account.") }
            } finally {
                candidate?.close()
            }
        }
    }

    /**
     * A new account whose first device is this one (docs/protocol.md "Accounts"), named on onboarding's
     * profile page; its photo, if one was chosen there, is published once the account exists. Onboarding
     * goes on with Add Your People (docs/client-ui.md §4.1 ④).
     */
    suspend fun createAccount(
        serverUrl: String, displayName: String, avatar: TaoAttachment? = null, avatarVideo: TaoAvatarVideo? = null, inviteCode: String? = null
    ): Unit = detached { createAccountNow(serverUrl, displayName, avatar, avatarVideo, inviteCode) }

    private suspend fun createAccountNow(
        serverUrl: String, displayName: String, avatar: TaoAttachment?, avatarVideo: TaoAvatarVideo?, inviteCode: String?
    ) {
        val name = displayName.trim()
        try {
            // The server an invitation named, as an origin (docs/client.md "The server's address").
            val url = TaoServerAddress.normalize(serverUrl) ?: throw IllegalArgumentException(appContext.getString(R.string.invite_https_only))
            gate.withLock {
                mutableState.update { it.copy(busy = true, status = appContext.getString(R.string.status_creating_account)) }
                claimPreviousLegacy()
                val created = withContext(Dispatchers.Default) { TaoIdentity.generate() }
                try {
                    // docs/client.md "Registration by invitation": the code goes along, outside the signature.
                    TaoServerClient.registerAccount(url, taoRegistrationWithInvite(created.registrationJson(name.ifEmpty { null }), inviteCode))
                } catch (error: Exception) {
                    created.close(); throw error
                }
                val accountId = created.publicIdentity().accountId
                if (name.isNotEmpty()) identityStore.saveProfileName(accountId, name)
                identityStore.saveOnboardingStage(accountId, TaoOnboardingStage.PEOPLE)
                adopt(url, created)
                mutableState.update { it.copy(inviteRefusal = null, pendingInvite = null) }
            }
            if (avatar != null && name.isNotEmpty()) updateProfileNow(name, TaoAvatarChange.Set(avatar, avatarVideo))
        } catch (error: CancellationException) {
            throw error
        } catch (error: TaoServerException) {
            val refusal = TaoInviteRefusal.of(error)
            mutableState.update {
                it.copy(busy = false, inviteRefusal = refusal ?: it.inviteRefusal,
                    status = refusal?.let { r -> appContext.getString(r.message) } ?: error.message ?: appContext.getString(R.string.status_account_failed))
            }
        } catch (error: Exception) {
            mutableState.update { it.copy(busy = false, status = error.message ?: appContext.getString(R.string.status_account_failed)) }
        }
    }

    /** `GET /v1/invites/{code}` before the code is spent on the account: why it will not do, or null when it will. */
    suspend fun checkInvite(serverUrl: String, code: String): String? = withContext(Dispatchers.IO) {
        val url = serverUrl.trim().trimEnd('/')
        try {
            if (TaoServerClient.lookUpInvite(url, code.trim()).valid) null else appContext.getString(R.string.invite_invalid)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: TaoServerException) {
            if (error.status == 429) appContext.getString(R.string.invite_rate_limited)
            else appContext.getString(R.string.invite_check_failed, TaoInviteLink.displayHost(url), error.code ?: "HTTP ${error.status}")
        } catch (error: Exception) {
            appContext.getString(R.string.invite_check_failed, TaoInviteLink.displayHost(url), error.message.orEmpty())
        }
    }

    /** Onboarding took the invitation link's server and code. */
    fun consumePendingInvite() {
        mutableState.update { it.copy(pendingInvite = null) }
    }

    /** The person changed the code the broker refused: the refusal no longer speaks for the field. */
    fun clearInviteRefusal() {
        if (mutableState.value.inviteRefusal != null) mutableState.update { it.copy(inviteRefusal = null) }
    }

    suspend fun importAccount(transferPayload: String): Unit = detached { importAccountNow(transferPayload) }

    /**
     * Makes the account of a transfer link this device's, on the server the link names (docs/client.md
     * "The server's address": a transfer brings the account and its address together), replacing any
     * account here — whose history stays in its own store. Onboarding's profile page follows unless the
     * first roster brings contacts (docs/client-ui.md §4.1 ②, §4.18). Returns why it failed, or null.
     */
    private suspend fun importAccountNow(transferPayload: String): String? {
        try {
            gate.withLock {
                mutableState.update { it.copy(busy = true, status = appContext.getString(R.string.status_importing_account)) }
                val (url, imported) = withContext(Dispatchers.IO) {
                    val payload = transferPayload.trim()
                    // Its ten minutes by the corrected clock (docs/protocol.md "The device's clock").
                    val now = memory.clock.nowSeconds().toULong()
                    val url = TaoServerAddress.normalize(readTransferPayloadAt(payload, now).serverUrl) ?: throw TaoTransferNoServer()
                    url to TaoIdentity.importTransferQrAt(payload, now)
                }
                try { claimPreviousLegacy() } catch (error: Throwable) { imported.close(); throw error }
                identityStore.saveOnboardingStage(imported.publicIdentity().accountId, TaoOnboardingStage.PROFILE)
                adopt(url, imported, transferred = true)
            }
            return null
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            // docs/protocol.md "Account Transfer QR": a code past its ten minutes, or one from an older TaoS, says so.
            val reason = taoTransferFailure(appContext, error)
            mutableState.update { it.copy(busy = false, status = reason) }
            return reason
        }
    }

    /**
     * Settings › Use an Existing Account… (docs/client-ui.md §4.18), and a transfer link the person
     * agreed to: the account here is replaced at once, its notifications cleared. A failure is said.
     */
    suspend fun replaceAccount(transferPayload: String): Unit = detached {
        mutableState.update { it.copy(pendingAccountReplacement = null) }
        val previous = session?.accountId
        val known = setOf(appContext.getString(R.string.transfer_expired), appContext.getString(R.string.transfer_no_server))
        when (val failure = importAccountNow(transferPayload)) {
            null -> if (previous != null && previous != session?.accountId) notifier.clearAll()
            in known -> emit(failure)
            else -> emit(appContext.getString(R.string.event_transfer_failed, failure))
        }
    }

    /**
     * A transfer code scanned, or read from a photo or a file, on this phone: with none here it imports
     * at once; with an account here it goes through the same check as an opened link.
     */
    suspend fun importScannedTransfer(transferPayload: String) = readTransfer(transferPayload, viaLink = false)

    /** A transfer link pasted into onboarding's import page: asked about as an opened link is. */
    suspend fun importTransferLink(transferPayload: String) = readTransfer(transferPayload, viaLink = true)

    /** A v2 invitation (`taos://link-device`) goes through the rendezvous first; a v1 code is read at once. */
    private suspend fun readTransfer(transferPayload: String, viaLink: Boolean) {
        if (transferV2IsLink(transferPayload)) receiveTransferV2(transferPayload, viaLink) else checkTransfer(transferPayload, viaLink)
    }

    /**
     * docs/protocol.md "Account Transfer QR" ("Confirmation"): the payload is read first, so a broken,
     * expired or serverless one — or a reissued account's without a key chain that holds — fails at once.
     * Then one that would change the account, its keys or its server here waits for the answer, and so
     * does a link (`viaLink`) on a phone with no account; the scanner on an empty phone, or the same keys
     * on the same server, import without a question (docs/client-ui.md §4.18).
     */
    suspend fun checkTransfer(transferPayload: String, viaLink: Boolean) {
        val incoming = try {
            withContext(Dispatchers.IO) {
                val info = readTransferPayloadAt(transferPayload.trim(), memory.clock.nowSeconds().toULong())
                val server = TaoServerAddress.normalize(info.serverUrl) ?: throw TaoTransferNoServer()
                TaoTransferIncoming(info.accountId, info.signingPublicKey, server)
            }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            emit(
                if (taoTransferExpired(error) || taoTransferNoServer(error)) taoTransferFailure(appContext, error)
                else appContext.getString(R.string.event_transfer_failed, taoTransferFailure(appContext, error))
            )
            return
        }
        // docs/client.md "Several accounts", "Adding one": an account that is here already is opened, not added twice.
        if (host?.takesTransfer(this, incoming.accountId, transferPayload, viaLink) == true) return
        val current = session
        val here = current?.let { TaoTransferHere(it.accountId, it.identity.publicIdentity().signingPublicKey, it.serverUrl) }
        val confirmation = taoTransferConfirmation(here, incoming, viaLink) ?: return replaceAccount(transferPayload)
        val question = TaoTransferQuestion(
            link = transferPayload,
            confirmation = confirmation,
            currentName = current?.let { mutableState.value.ownName.ifBlank { taoShortAccount(it.accountId) } },
            incomingAccountId = incoming.accountId,
            serverUrl = incoming.serverUrl,
            currentServerUrl = current?.serverUrl.orEmpty(),
        )
        mutableState.update { it.copy(pendingAccountReplacement = question) }
    }

    /** Replace on the question above: the account here goes, so the device owner confirms it first (docs/client.md "Confirming the device owner"). */
    suspend fun confirmAccountReplacement(transferPayload: String) {
        mutableState.update { it.copy(pendingAccountReplacement = null) }
        if (!ownerCheck.confirm(TaoOwnerAction.SIGN_OUT)) return
        replaceAccount(transferPayload)
    }

    /** The transfer link waiting for a yes was declined. */
    fun dismissAccountReplacement() {
        mutableState.update { it.copy(pendingAccountReplacement = null) }
    }

    // MARK: Sharing into Tao (docs/client.md "Sharing into TaoS")

    private val shareSerial = java.util.concurrent.atomic.AtomicLong()

    /**
     * Another app's share: its files copied out now, while the read grant lasts — as many as one
     * message carries — then it waits for a chat: `target` when one was picked in the share sheet, else Send to asks.
     * A newer share takes the place of one still waiting. Returns whether there is something to share.
     */
    suspend fun receiveShare(shared: TaoShareIntent, target: String? = null): Boolean {
        val now = java.util.Date()
        val plan = taoPastePlan(shared.uris, TAO_MAX_ATTACHMENTS)
        var failed = 0
        val files = plan.taken.mapIndexedNotNull { index, uri ->
            try { taoPrepareShared(appContext, uri, index, now) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failed++; null }
        }
        if (files.isEmpty() && shared.text == null) {
            emit(appContext.getString(R.string.share_unreadable))
            return false
        }
        val share = TaoIncomingShare(shareSerial.incrementAndGet(), files, shared.text, plan.refused, failed, target)
        mutableState.getAndUpdate { it.copy(incomingShare = share) }.incomingShare?.let(::discardShare)
        return true
    }

    /** The Send to picker was closed without a chat: what was copied out is deleted. */
    fun cancelShare() {
        mutableState.getAndUpdate { it.copy(incomingShare = null) }.incomingShare?.let(::discardShare)
    }

    /** The picker's answer: the chat opens, and its screen takes the share into its composer ([takeShare]). */
    suspend fun shareTo(contactId: String) {
        mutableState.update { state -> state.copy(incomingShare = state.incomingShare?.copy(target = contactId)) }
        openChat(contactId)
    }

    /** The chat picked in the share sheet cannot be written to any more: Send to asks for another. */
    fun askShareTarget() = mutableState.update { state -> state.copy(incomingShare = state.incomingShare?.copy(target = null)) }

    /** The share waiting for `contactId`'s composer, handed over once; what it could not bring is said. */
    fun takeShare(contactId: String): TaoIncomingShare? {
        val share = mutableState.getAndUpdate { state ->
            if (state.incomingShare?.target == contactId) state.copy(incomingShare = null) else state
        }.incomingShare?.takeIf { it.target == contactId } ?: return null
        if (share.refused > 0) emit(appContext.getString(R.string.attachments_limit))
        if (share.failed > 0) emit(appContext.getString(R.string.share_unreadable))
        return share
    }

    private fun discardShare(share: TaoIncomingShare) {
        share.files.forEach { TaoCameraPhotos.discard(appContext, it) }
    }

    /**
     * Settings › Delete Account… (docs/client.md "Deleting the account"): the server deletes the account
     * — a 410 says it is gone already — and then it leaves this device. Any other failure changes nothing
     * here and is said.
     */
    suspend fun deleteAccount() {
        // docs/client.md "Confirming the device owner": asked first, whatever the app lock's interval says.
        if (!ownerCheck.confirm(TaoOwnerAction.DELETE_ACCOUNT)) return
        deleteAccountConfirmed()
    }

    private suspend fun deleteAccountConfirmed(): Unit = detached {
        val current = session ?: return@detached
        if (current.deleting) return@detached
        current.deleting = true
        mutableState.update { it.copy(deletingAccount = true) }
        try {
            try {
                current.server.deleteAccount()
            } catch (error: TaoServerException) {
                if (!taoAccountDeleted(error)) throw error
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            current.deleting = false
            if (session === current) mutableState.update { it.copy(deletingAccount = false) }
            val reason = (error as? TaoServerException)?.code ?: error.message ?: appContext.getString(R.string.status_offline)
            emit(appContext.getString(R.string.account_deletion_failed, reason))
            return@detached
        }
        leaveAccount(current, TaoAccountGone.DELETED_HERE)
    }

    /**
     * The account is gone from the server, so it leaves this device too: its keys, its store, its
     * cached files, its notifications. Onboarding starts over and says why; the server URL and the
     * device's id stay. Nothing registers the account again — its keys are no longer here.
     */
    private suspend fun leaveAccount(gone: TaoSession, reason: TaoAccountGone) {
        val name = host?.nameOf(space.slot).orEmpty()
        gate.withLock {
            if (session !== gone) return
            onCallsEnd?.invoke()
            loopJob?.cancel()
            vaultJob?.cancel(); lastVaultRefresh = 0L; lastVaultDiscovery = 0L
            openChatId = null; openThreadRootId = null; scrollTarget = null; infoContactId = null
            val url = gone.serverUrl
            val accountId = gone.accountId
            val vaults = mutableState.value.fileVault?.accountId
            withContext(engineThread) {
                gone.closed = true
                gone.store.close()
                session = null
                liveSharing.reset()
            }
            gone.composers.values.forEach { composer -> composer.staged.forEach { TaoCameraPhotos.discard(appContext, it) } }
            gone.identity.close()
            try {
                withContext(Dispatchers.IO) {
                    // The keys first: whatever fails after them, no relaunch finds the account.
                    identityStore.forgetAccount(accountId)
                    accounts?.update { it.without(space.slot) }
                    TaoBlockList.clear(blockListFile)
                    orderStore.clearUnconfirmed(accountId)
                    if (push.registered?.accountId == accountId) push.registered = null
                    val ledger = vaultDeviceState(url, accountId, gone.deviceId).snapshot()
                    val vaultIds = setOfNotNull(vaults, ledger.optJSONObject("desired")?.optString("vault"), ledger.optString("backfill_vault"))
                        .filter(String::isNotEmpty)
                    synchronized(this@TaoRepository) { blobCaches.remove("$url\n$accountId") }
                    taoAccountFiles(space.database(url, accountId), blobRoot, vaultRoot, url, accountId, gone.deviceId, vaultIds)
                        .forEach { it.deleteRecursively() }
                    // The video avatars kept here were its contacts' and its own: no account names them now.
                    // (A sync still running stops at the closed session.)
                    space.avatarVideos.retain(emptySet())
                    linkPreviews.enable(false)
                    linkPreviews.clear()
                    // Its decrypted open files too (docs/client.md "Decrypted temporary files").
                    TaoLocalCaches.clearOpenFiles(appContext.cacheDir)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // The account is gone either way; what could not be cleared is said in the Activity log.
                activity.append(error.message ?: error.toString())
            }
            notifier.clearAll()
            iconCache.evictAll()
            // Asked to delete it here, the person hears that, even when a poll saw the 410 first.
            val why = if (gone.deleting) TaoAccountGone.DELETED_HERE else reason
            mutableState.value = TaoAppState(serverUrl = url, ready = true, deviceId = gone.deviceId, accountGone = why)
            activity.append(appContext.getString(R.string.activity_account_deleted))
            host?.left(this, if (why == TaoAccountGone.DELETED_HERE) TaoLeaving.DELETED_HERE else TaoLeaving.DELETED_ELSEWHERE, name)
        }
    }

    /** The current user's legacy history is claimed BEFORE credentials or the server change. */
    private suspend fun claimPreviousLegacy() {
        val previousIdentity = identity ?: withContext(Dispatchers.IO) {
            try { identityStore.loadIdentity() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null } // Unreadable old credentials cannot prove legacy ownership.
        }
        try {
            val previous = previousIdentity?.publicIdentity()
            val previousServer = identityStore.serverUrl()
            withContext(Dispatchers.IO) {
                if (previous == null || previousServer == null) space.preserveUnclaimedDatabase()
                else space.claimLegacyDatabase(previousServer, previous.accountId)
            }
        } finally {
            if (previousIdentity !== identity) previousIdentity?.close()
        }
    }

    /** Makes `incoming` this device's account on `url`; under the gate. `transferred`: it came with a transfer link. */
    private suspend fun adopt(url: String, arriving: TaoIdentity, transferred: Boolean = false) {
        var next: TaoSession? = null
        var installed = false
        // docs/client.md "Key rotation", "Device request keys": a new or moved account gets this device's own
        // keys — its device key and its request key — before it is stored.
        val incoming = if (arriving.hasDeviceKey() && arriving.hasRequestKey()) arriving else arriving.withRequestKey().also { arriving.close() }
        try {
            val own = incoming.publicIdentity()
            next = openAccount(incoming, own, url, claimLegacy = false)
            next.finishOnboardingWithRoster = transferred
            withContext(Dispatchers.IO) { identityStore.saveIdentity(incoming) }
            // docs/client.md "Account settings": what changed while the account was not here is known once its history is read again.
            next.historyRead = false
            identityStore.saveAccountSettings(own.accountId, TaoAccountSettings.encode(next.accountSettings, next.accountSettingsPending))
            identityStore.saveServerUrl(url)
            install(next)
            installed = true
        } finally {
            if (!installed) { next?.store?.close(); incoming.close() }
        }
    }

    /**
     * The account's store and its session. A store whose sealed values do not open — the store key
     * was lost or made anew (docs/client.md "Local store encryption", the missing-key table) — is
     * deleted and made again, empty: the first sync rebuilds it from the server as after Clear Local
     * History (roster, then history); what was only here — sends on their way, drafts — is lost.
     */
    private suspend fun openAccount(identity: TaoIdentity, own: PublicIdentity, serverUrl: String, claimLegacy: Boolean): TaoSession {
        val store = openScopedStore(own.accountId, serverUrl, claimLegacy)
        try {
            return openSession(identity, own, serverUrl, store)
        } catch (unreadable: TaoLocalStoreUnreadable) {
            store.close()
            withContext(Dispatchers.IO) {
                val database = space.database(serverUrl, own.accountId)
                (listOf(database) + listOf("-journal", "-wal", "-shm").map { java.io.File(database.path + it) }).forEach { it.delete() }
            }
            activity.append(appContext.getString(R.string.local_store_rebuilt))
        } catch (error: Throwable) {
            store.close()
            throw error
        }
        val rebuilt = openScopedStore(own.accountId, serverUrl, claimLegacy = false)
        try { return openSession(identity, own, serverUrl, rebuilt) } catch (error: Throwable) { rebuilt.close(); throw error }
    }

    private suspend fun openScopedStore(accountId: String, serverUrl: String, claimLegacy: Boolean) = withContext(Dispatchers.IO) {
        beforeOpenScopedStore(accountId)
        if (claimLegacy) space.claimLegacyDatabase(serverUrl, accountId)
        // The one-time sealing of an older store shows under the launch's logo (docs/client.md "Local store encryption").
        val replacement = TaoLocalStore(appContext, space.database(serverUrl, accountId).path,
            space.storeKey.sealer(), onSealing = { mutableState.update { it.copy(sealingStore = true) } })
        try { replacement.writableDatabase; replacement } catch (error: Exception) { replacement.close(); throw error }
    }

    private suspend fun openSession(identity: TaoIdentity, own: PublicIdentity, serverUrl: String, store: TaoLocalStore): TaoSession =
        withContext(Dispatchers.IO) {
            val stored = store.loadChats()
            val engine = TaoChatEngine(own.accountId, memory.keyChains).apply {
                callLine = this@TaoRepository::callLine
                isSeenInCall = { onCallMessage?.judge(it) == true }
                load(stored.contacts, stored.messages, stored.unread, stored.firstUnread, stored.appliedDeltas, stored.edits, stored.pinned, stored.threadNotices,
                    stored.deletions, stored.readMarks, stored.readStateRevision, stored.groups, stored.memberPins, stored.groupMeta, stored.sharedHold)
                upsertContact(TaoContact(own.accountId, appContext.getString(R.string.saved_messages), own.encryptionPublicKey, own.signingPublicKey, "system"))
                // A group's chat is there from the store, before any network (docs/client.md "Groups").
                applyGroupChats()
            }
            // Every sealed value is read once here — the messages above, the outbox and the composers below — so one
            // that does not open stops the launch here (openAccount) rather than a later sync.
            store.forEachOutbox { }
            TaoSession(identity, own, serverUrl, identityStore.deviceId(), store, engine, store.answeredSecrets().toMutableSet(), memory, ::deviceWiped, ::signedOut, ::accountFrozen,
                ::keyRotated).apply {
                systemFeed = store.systemFeed()
                mutes = store.mutes()
                TaoAccountSettings.decode(identityStore.accountSettings(own.accountId)).let { (entries, pending, read) ->
                    accountSettings = entries
                    accountSettingsPending = pending
                    historyRead = read
                    engine.selfSyncDelegates = TaoAccountSettings.delegates(entries)
                }
                val members = store.weMembers()
                we = TaoWeState(members.any { it.accountId == own.accountId }, members, document = stored.groupMeta.weDocument)
                // What the server last said, until it says more (docs/client-ui.md §4.7.4).
                store.chatMetadata().forEach { (contactId, metadata) ->
                    pins[contactId] = metadata.pins
                    metadata.banner?.let { banners[contactId] = it }
                }
                // A camera photo swept since it was staged is no longer there to send.
                store.composers().forEach { (key, composer) ->
                    composers[key] = composer.copy(staged = composer.staged.filterNot { file ->
                        file.uri.takeIf { it.scheme == "file" }?.path?.let { !java.io.File(it).exists() } == true
                    })
                }
            }
        }

    /** Replaces the session; the previous one is closed on the engine thread, between two of its blocks. */
    private suspend fun install(next: TaoSession) {
        val previous = session
        if (previous != null && previous.accountId != next.accountId) onCallsEnd?.invoke()
        previous?.let { saveComposers(it) }
        loopJob?.cancel()
        vaultJob?.cancel(); lastVaultRefresh = 0L; lastVaultDiscovery = 0L
        openChatId = null; openThreadRootId = null; scrollTarget = null; systemFeedOpen = false
        mutableComposerSends.value = emptyMap()
        withContext(engineThread) {
            previous?.let { it.closed = true; it.store.close() }
            session = next
            next.engine.isForeground = foreground.value
            // Another device of the account stopped a share this phone runs (docs/client.md "Live locations").
            next.engine.onOwnLiveLocationStopped = liveSharing::stoppedElsewhere
        }
        if (previous != null && previous.accountId != next.accountId) { liveSharing.reset(); linkPreviews.clear() }
        applyLinkPreviews(next)
        liveSharing.attach(next.accountId)
        // docs/client.md "Retired keys": when this device learned of each chain record, kept with the account (memory only when hermetic).
        if (previous?.accountId != next.accountId) memory.keyChains.markStore = if (TaoAppLock.hermetic) null else identityStore.chainMarks(next.accountId)
        previous?.identity?.close()
        bootstrapped = true
        // The first time an account opens here writes the list; what did not open never touches it (docs/client.md "Several accounts").
        next.pushTag = try {
            accounts?.update { it.opened(space.slot, next.serverUrl, next.accountId, next.deviceId) }?.get(space.slot)?.pushTag.orEmpty()
        } catch (error: Exception) {
            activity.append(error.message ?: error.toString()); ""
        }
        orderQuestions.clear()
        // docs/client.md "Signed orders": an order nobody signed stops the account across launches as a left-out device does.
        val leftOut = if (TaoAppLock.hermetic) null else identityStore.keysLeftOut(next.accountId) ?: orderStore.unconfirmed(next.accountId)
        // docs/client.md "Device request keys": a device whose id another installation took stays off the network across launches too.
        val idTaken = if (TaoAppLock.hermetic) null else identityStore.deviceKeyBound(next.accountId)
        next.server.stopped = leftOut != null || idTaken != null
        mutableState.value = TaoAppState(
            serverUrl = next.serverUrl, accountId = next.accountId, ready = true,
            ownName = identityStore.profileName(next.accountId).orEmpty(), ownAvatar = identityStore.profileAvatar(next.accountId),
            ownAvatarVideo = identityStore.profileAvatarVideo(next.accountId),
            deviceId = next.deviceId, onboarding = identityStore.onboardingStage(next.accountId),
            supportsMiniApps = identityStore.miniAppsAdvertised(next.accountId),
            // docs/client.md "Blocking and reporting": the kept list, before the first inbox poll.
            blocked = keptBlocked(next.accountId),
            // docs/client.md "Frozen accounts": the remembered freeze shows before any network answer.
            frozen = if (TaoAppLock.hermetic) null else identityStore.frozen(next.accountId),
            // docs/client.md "Key rotation": a device left out stays off the network across launches.
            keysLeftOut = leftOut,
            deviceKeyBound = idTaken,
            pushRegistered = push.registered?.let { it.serverUrl == next.serverUrl && it.accountId == next.accountId && it.deviceId == next.deviceId } == true,
            answeredSecrets = next.answeredSecrets.toSet(),
            linkPreviews = TaoAccountSettings.isOn(next.accountSettings, TaoAccountSettings.LINK_PREVIEWS),
            youtubeInApp = TaoAccountSettings.isOn(next.accountSettings, TaoAccountSettings.YOUTUBE_IN_APP),
            systemFeed = systemFeedView(next),
            supportsChatMute = next.mutes.supported,
            // The same broker and account opened again (new keys): what it said holds until it says more.
            supportsCalls = previous?.accountId == next.accountId && mutableState.value.supportsCalls,
            supportsCallVideo = previous?.accountId == next.accountId && mutableState.value.supportsCallVideo,
            callableBots = if (previous?.accountId == next.accountId) mutableState.value.callableBots else emptySet()
        )
        publishMutes(next)
        activity.append(appContext.getString(R.string.activity_starting))
        chats(next) { it.publish = true }
        startLoop(next)
    }

    // MARK: The chats on screen

    /** TaoS itself, not only a call's screen, is in front and shows this account: the poll loop runs. */
    val isInFront: Boolean get() = foreground.value

    fun setForeground(value: Boolean) = setPresence(if (value) TaoPresence.SHOWN else TaoPresence.AWAY)

    /** Whether the app is in front and this account the one it shows: only then is a chat read and nothing notified. */
    fun setPresence(presence: TaoPresence) {
        val value = presence == TaoPresence.SHOWN
        val changed = foreground.value != value
        foreground.value = value
        pollEvery.value = presence.pollMillis
        if (presence == TaoPresence.BEHIND) kicks.trySend(Unit)
        if (!changed) return
        val current = session ?: return
        scope.launch {
            if (!value) saveComposers(current)
            chats(current) { commit ->
                isForeground = value
                if (value) activeChatId?.let { chat ->
                    markChatRead(chat)
                    current.deferredReceipts.remove(chat)?.let { queueReceipts(current, chat, it, commit) }
                }
                commit.publish = true
            }
        }
        if (value) {
            current.requestsAt = 0L
            kicks.trySend(Unit)
        }
    }

    suspend fun openChat(contactId: String): Unit = detached { openChatNow(contactId) }

    private suspend fun openChatNow(contactId: String) {
        val current = session ?: return
        if (openChatId != null && openChatId != contactId) saveComposers(current)
        if (scrollTarget?.contactId != contactId) scrollTarget = null
        openChatId = contactId
        systemFeedOpen = false
        notifier.clear(contactId)
        openThreadRootId = null
        chats(current) { commit ->
            activeChatId = contactId
            activeThreadRootId = null
            markChatRead(contactId)
            current.deferredReceipts.remove(contactId)?.let { queueReceipts(current, contactId, it, commit) }
            commit.publish = true
        }
        flushSoon(current)
        scope.launch { syncChatMetadata(current, contactId) }
    }

    suspend fun closeChat(): Unit = detached { closeChatNow() }

    private suspend fun closeChatNow() {
        val current = session ?: return
        val leaving = openChatId ?: return
        openChatId = null
        openThreadRootId = null
        scrollTarget = null
        chats(current) { commit ->
            activeChatId = null
            activeThreadRootId = null
            leaveChat(leaving)
            commit.publish = true
        }
        saveComposers(current)
    }

    suspend fun openThread(root: TaoMessage): Unit = detached { openThreadNow(root) }

    private suspend fun openThreadNow(root: TaoMessage) {
        val current = session ?: return
        if (root.threadRootId != null) return
        openThreadRootId = root.messageId
        chats(current) { commit ->
            // Opening a thread is reading it (docs/client-ui.md §4.11): its notice is served.
            activeThreadRootId = root.messageId
            clearThreadNotice(root.contactId, root.messageId)
            commit.publish = true
        }
    }

    /**
     * The "New Replies in a Thread" pill (docs/client-ui.md §4.7.6): the thread whose newest unseen
     * reply is latest opens, its notice served.
     */
    suspend fun jumpToThreadNotice(): Unit = detached {
        val current = session ?: return@detached
        val chat = openChatId ?: return@detached
        chats(current) { takeFreshestThreadNotice(chat) }?.let { openThreadNow(it) }
    }

    suspend fun closeThread(): Unit = detached { closeThreadNow() }

    private suspend fun closeThreadNow() {
        val current = session ?: return
        openThreadRootId = null
        chats(current) { commit -> activeThreadRootId = null; commit.publish = true }
        saveComposers(current)
    }

    /**
     * The one way to open a chat at one of its messages (docs/client-ui.md §3.8, §4.7.4): a pin, a
     * search result, a notification. A message not here yet comes with the history around it, when
     * its transport id is known; a thread reply opens its thread. The timeline then scrolls to the
     * message and flashes it. A chat the person has left meanwhile is not opened again.
     */
    suspend fun openChatAt(contactId: String, ref: TaoMessageRef): TaoReveal = detached { openChatAtNow(contactId, ref) }

    private suspend fun openChatAtNow(contactId: String, ref: TaoMessageRef): TaoReveal {
        val current = session ?: return TaoReveal.NotAvailable
        if (openChatId != contactId) openChatNow(contactId)
        val message = chats(current) { locate(contactId, ref) } ?: run {
            val transport = ref.transportMessageId ?: return TaoReveal.NotLoaded
            try {
                val window = current.server.historyAround(transport)
                val opened = openAll(current, taoReplayOrder(window), fromHistory = true)
                chats(current) {
                    for ((envelope, payload, plaintext) in opened) if (payload != null) ingest(envelope, payload, live = false, plaintext = plaintext)
                    locate(contactId, ref)
                }.also { settleSharedCopies(current) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                return TaoReveal.Failed(error.message ?: error.toString())
            }
        } ?: return TaoReveal.NotAvailable
        if (openChatId != contactId) return TaoReveal.Shown
        val root = if (message.threadRootId == null) null else chats(current) { threadRoot(contactId, message) } ?: return TaoReveal.NotAvailable
        // The words looked for may be in its hidden part (docs/client-ui.md §4.9.2).
        setTextOpen(message.messageId, true)
        // The target goes out with the thread it is in: the screen never positions the timeline in between.
        scrollTarget = TaoScrollTarget(contactId, message.messageId, scrollSerial.incrementAndGet())
        when {
            root == null && openThreadRootId != null -> closeThreadNow()
            root != null && openThreadRootId != root.messageId -> openThreadNow(root)
            else -> chats(current) { it.publish = true }
        }
        return TaoReveal.Shown
    }

    /**
     * A tap on a reply's quote (docs/client.md "Replies", "Showing"): the quoted message is scrolled to
     * and flashes — in its thread when it is a reply there, staying in the open thread when it is of
     * it. One not in the local history (or known deleted) is said in the snackbar; history is not fetched.
     */
    suspend fun showQuoted(reply: TaoMessage): Unit = detached {
        val current = session ?: return@detached
        val contactId = reply.contactId
        val found = chats(current) {
            val original = quote(reply)?.original ?: return@chats null
            original to (if (original.threadRootId == null) null else threadRoot(contactId, original))
        }
        val (original, root) = found ?: return@detached emit(appContext.getString(R.string.reply_not_found))
        if (original.threadRootId != null && root == null) return@detached emit(appContext.getString(R.string.reply_not_found))
        if (openChatId != contactId) return@detached
        val openRoot = openThreadRootId
        val inOpenThread = openRoot != null && (original.messageId == openRoot || root?.messageId == openRoot)
        setTextOpen(original.messageId, true)
        scrollTarget = TaoScrollTarget(contactId, original.messageId, scrollSerial.incrementAndGet())
        when {
            inOpenThread -> chats(current) { it.publish = true }
            root != null -> openThreadNow(root)
            openRoot != null -> closeThreadNow()
            else -> chats(current) { it.publish = true }
        }
    }

    /**
     * The `reply_to` of a message sent from a composer that quotes `replyToId` (docs/client.md
     * "Replies", "The snapshot"): null when that message is gone, still streaming, or — for a send into
     * the thread `threadRootId` — not of that thread.
     */
    private suspend fun replySnapshot(session: TaoSession, contactId: String, threadRootId: String?, replyToId: String?): TaoReplyTo? {
        val id = replyToId ?: return null
        return chats(session) {
            val quoted = message(contactId, id)?.takeIf(::taoCanQuote) ?: return@chats null
            if (threadRootId != null && !taoInThread(quoted, threadRootId) { threadRoot(contactId, it) }) return@chats null
            taoReplySnapshot(quoted, taoMessageAuthor(quoted, session.accountId))
        }
    }

    /** The open chat scrolled to its target: a second publish must not scroll there again. */
    fun consumeScrollTarget(target: TaoScrollTarget) {
        if (scrollTarget?.serial != target.serial) return
        scrollTarget = null
        mutableState.update { if (it.scrollTarget?.serial == target.serial) it.copy(scrollTarget = null) else it }
    }

    /**
     * A tapped notification (docs/client-ui.md §3.8): its chat, at its message when it names one. A
     * sender not among the contacts yet is waited for while they sync, ten seconds at most; then the
     * person stays on Chats and is told so.
     */
    suspend fun openFromNotification(contactId: String, ref: TaoMessageRef) {
        // A system message's (docs/client.md "System messages", "Notifications"): the Server feed.
        if (contactId == TaoSystemMessages.FEED_ID) { openSystemFeed(); return }
        val known = withTimeoutOrNull(NOTIFICATION_SENDER_WAIT_MS) { state.first { it.contacts.any { contact -> contact.accountId == contactId } } }
        when {
            known == null -> notify(appContext.getString(R.string.notification_sender_syncing))
            ref.clientMessageId == null && ref.transportMessageId == null -> openChat(contactId)
            else -> openChatAt(contactId, ref)
        }
    }

    /** Contact Info is on screen for `contactId` (docs/client-ui.md §4.15): the state carries its chat's shared items meanwhile. */
    fun showContactInfo(contactId: String) {
        infoContactId = contactId
        session?.let { current -> scope.launch { chats(current) { it.publish = true } } }
    }

    fun hideContactInfo(contactId: String) {
        if (infoContactId != contactId) return
        infoContactId = null
        session?.let { current -> scope.launch { chats(current) { it.publish = true } } }
    }

    /**
     * Every message of a chat that carries a photo or a video, roots and thread replies, in causal
     * order: what the media viewer pages over (docs/client-ui.md §7.2 G-24).
     */
    suspend fun mediaMessages(contactId: String): List<TaoMessage> {
        val current = session ?: return emptyList()
        return chats(current) { allMessages(contactId).filter { message -> message.attachments.any(::taoIsMedia) } }.orEmpty()
    }

    /** Where the person left a chat's timeline this session (docs/client-ui.md §4.7.6 "Open position"). */
    fun readingPosition(contactId: String): TaoReadingPosition? = session?.readingPositions?.get(contactId)

    fun setReadingPosition(contactId: String, position: TaoReadingPosition) {
        session?.readingPositions?.put(contactId, position)
    }

    /** Whether a long message shows its whole text (docs/client-ui.md §4.9.2); read by its row, which follows it. */
    fun isTextOpen(messageId: String): Boolean = session?.openTexts?.containsKey(messageId) == true

    fun setTextOpen(messageId: String, open: Boolean) {
        val texts = session?.openTexts ?: return
        if (open) texts[messageId] = Unit else texts.remove(messageId)
    }

    /**
     * Pull to refresh (docs/client-ui.md §4.3.1): one synchronization now — the contact requests
     * with it — said as "Up to date" or "N new messages". A failure shows as Offline, as the poll
     * loop's does.
     */
    suspend fun refresh(): Unit = detached { refreshNow() }

    private suspend fun refreshNow() {
        val current = session ?: return
        if (mutableState.value.offTheNetwork) return
        if (mutableState.value.frozen != null) { checkFreeze(current, userInitiated = true); return }
        current.requestsAt = 0L
        val received = try {
            syncMutex.withLock { syncOnce(current) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            reportOffline(current, error)
            return
        }
        if (session === current) emit(
            if (received == 0) appContext.getString(R.string.refresh_up_to_date)
            else appContext.resources.getQuantityString(R.plurals.refresh_new_messages, received, received)
        )
    }

    // MARK: The chat list's own actions

    /** Pin Chat / Unpin Chat (docs/client-ui.md §7.2 G-04): this device only, kept across launches. */
    suspend fun setChatPinned(contactId: String, pinned: Boolean): Unit = detached {
        session?.let { current -> chats(current) { setChatPinned(contactId, pinned) } }
    }

    /** Mark as Unread (G-08): the badge comes back, with at least 1, until the chat is opened or read. */
    suspend fun markChatUnread(contactId: String): Unit = detached {
        session?.let { current -> chats(current) { markChatUnread(contactId) } }
    }

    /** Mark as Read from the chat list: what opening the chat does to its count and its notification. */
    suspend fun markChatRead(contactId: String): Unit = detached {
        notifier.clear(contactId)
        session?.let { current -> chats(current) { markChatRead(contactId) } }
    }

    // MARK: Composers

    /** A chat's composer (`threadRootId` null) or one of its threads', as it was left. */
    fun composer(contactId: String, threadRootId: String? = null): TaoComposerState =
        session?.composers?.get(TaoComposerKey(contactId, threadRootId)) ?: TaoComposerState()

    /**
     * Changes a composer, from the screen or from a send that ended, and returns it as it is then: each
     * change is made to what the other left, so neither undoes the other. The store gets it at most
     * every two seconds while it changes, and at once when its chat is left or the app goes to the
     * background — never per keystroke.
     */
    fun updateComposer(contactId: String, threadRootId: String?, transform: (TaoComposerState) -> TaoComposerState): TaoComposerState {
        val current = session ?: return transform(TaoComposerState())
        return updateComposer(current, TaoComposerKey(contactId, threadRootId), transform)
    }

    private fun updateComposer(session: TaoSession, key: TaoComposerKey, transform: (TaoComposerState) -> TaoComposerState): TaoComposerState {
        var before: TaoComposerState? = null
        val after = session.composers.compute(key) { _, kept ->
            before = kept ?: TaoComposerState()
            transform(before!!).takeUnless { it.isEmpty }
        } ?: TaoComposerState()
        if (before == after) return after
        session.unsavedComposers += key
        if (session.composerSave?.isActive != true) session.composerSave = scope.launch {
            delay(COMPOSER_SAVE_MS)
            saveComposers(session)
        }
        return after
    }

    private val mutableComposerSends = MutableStateFlow<Map<TaoComposerKey, TaoComposerSend>>(emptyMap())
    /** What each composer's Send is doing, or how it failed; a composer that is not there does nothing. */
    val composerSends: StateFlow<Map<TaoComposerKey, TaoComposerSend>> = mutableComposerSends.asStateFlow()
    private val mutableComposerRevision = MutableStateFlow(0L)
    /** Grows whenever the repository itself changed a composer: the screen that shows it reads it again. */
    val composerRevision: StateFlow<Long> = mutableComposerRevision.asStateFlow()

    private fun updateSend(session: TaoSession, key: TaoComposerKey, transform: (TaoComposerSend) -> TaoComposerSend) {
        if (session !== this.session) return
        mutableComposerSends.update { sends ->
            val next = transform(sends[key] ?: TaoComposerSend())
            if (next.isIdle) sends - key else sends + (key to next)
        }
    }

    /** The person has read why a composer's Send failed. */
    fun dismissSendFailure(contactId: String, threadRootId: String?) {
        session?.let { updateSend(it, TaoComposerKey(contactId, threadRootId)) { send -> send.copy(failure = null) } }
    }

    /** Said over the composer it happened in, and at once when another chat, or none, is on screen. */
    private fun sendFailed(session: TaoSession, key: TaoComposerKey, reason: String) {
        if (session !== this.session) return
        updateSend(session, key) { it.copy(failure = reason) }
        if (openChatId == key.contactId) log(reason) else emit(reason)
    }

    /** The repository's own change to a composer: written at once, and shown where the composer is on screen. */
    private suspend fun settleComposer(session: TaoSession, key: TaoComposerKey, transform: (TaoComposerState) -> TaoComposerState) {
        updateComposer(session, key, transform)
        mutableComposerRevision.update { it + 1 }
        saveComposers(session)
    }

    /** Writes the composers changed since the last write, and republishes the chat list's drafts. */
    private suspend fun saveComposers(session: TaoSession) {
        val keys = session.unsavedComposers.toList()
        if (keys.isEmpty()) return
        session.unsavedComposers.removeAll(keys.toSet())
        chats(session) { commit ->
            session.store.saveComposers(keys.associateWith { session.composers[it] })
            commit.publish = true
        }
    }

    fun dismissSecret() {
        mutableState.update { it.copy(incomingSecret = null) }
    }

    fun dismissContactLink() {
        mutableState.update { it.copy(contactLink = null) }
    }

    /** Runs `block` on the engine thread while `session` is current, then persists and publishes what it changed. */
    private suspend fun <T> chats(session: TaoSession, block: TaoChatEngine.(TaoCommit) -> T): T? = withContext(engineThread) {
        if (session.closed) return@withContext null
        val commit = TaoCommit()
        val result = session.engine.block(commit)
        val changes = session.engine.drainChanges()
        // docs/client.md "Key pinning and the safety code": a key held aside is a notice, refused keys a line.
        for (notice in session.engine.drainKeyNotices()) {
            if (notice.unsigned) notify(appContext.getString(R.string.key_unsigned_toast, notice.displayName))
            else if (notice.refusedReason == null) notify(appContext.getString(R.string.event_key_changed, notice.displayName))
            else log(appContext.getString(R.string.activity_keys_refused, notice.displayName, notice.refusedReason))
        }
        session.store.commit(changes, commit.sent, commit.queued)
        session.engine.compact(changes.messages)
        changes.removedContacts.forEach { session.pins.remove(it); session.banners.remove(it) }
        // A removed contact's composers go with its chat (the store dropped their rows).
        for (removed in changes.removedContacts) session.composers.keys.filter { it.contactId == removed }.forEach { key ->
            session.composers.remove(key)?.staged?.forEach { TaoCameraPhotos.discard(appContext, it) }
        }
        if (changes.removedMessages.isNotEmpty()) session.engine.forgetDeleted(session, changes.removedMessages)
        if (!changes.isEmpty || commit.publish) publish(session)
        // A chat read here, or marked unread: the broker hears of it shortly (docs/protocol.md "Read State").
        if (session.engine.readReportsDue) {
            session.engine.readReportsDue = false
            scheduleReadReports(session)
        }
        result
    }

    /**
     * What this device keeps of messages deleted for both sides beyond their rows (docs/protocol.md
     * "Deleting Messages"): the thread one rooted, when it is open; their cached files; the pins on
     * them; the notification that shows them. On the engine thread.
     */
    private fun TaoChatEngine.forgetDeleted(session: TaoSession, removed: List<TaoMessage>) {
        val gone = removed.mapTo(HashSet()) { it.messageId }
        if (openThreadRootId?.let(gone::contains) == true && removed.any { it.contactId == openChatId }) {
            openThreadRootId = null
            activeThreadRootId = null
        }
        val blobs = removed.flatMap { message -> message.attachments.mapNotNull { it.blob } }
        if (blobs.isNotEmpty()) scope.launch {
            val cache = blobCache(session.serverUrl, session.accountId)
            blobs.forEach { blob -> try { cache.remove(blob) } catch (_: Exception) { } }
        }
        val authors = if (removed.any { taoIsSharedChat(it.contactId) }) groupAuthorNames(session) else emptyMap()
        for ((contactId, messages) in removed.groupBy { it.contactId }) {
            // We and groups have no pins.
            if (!taoIsSharedChat(contactId)) scope.launch { unpinDeleted(session, contactId, messages) }
            val contact = contact(contactId) ?: continue
            if (messages.all { it.outgoing }) continue
            val run = taoNotificationRun(allMessages(contactId), unreadCount(contactId))
            notifier.withdraw(chatNotification(contact, run, authors, mutableState.value.canWrite(contact)), messages.flatMapTo(HashSet()) { listOfNotNull(it.messageId, it.transportMessageId) })
        }
    }

    /** A pin on a deleted message is for the account that has it to take down (docs/protocol.md "Deleting Messages"). */
    private suspend fun unpinDeleted(session: TaoSession, contactId: String, removed: List<TaoMessage>) {
        try {
            val pins = session.server.chatPins(contactId)
            val stale = pins.filter { pin -> removed.any(pin.ref::matches) }
            stale.forEach { session.server.unpinMessage(contactId, it.pinId) }
            session.pins[contactId] = pins - stale.toSet()
            saveChatMetadata(session, contactId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            log(appContext.getString(R.string.activity_unpin_deleted_failed, error.message ?: ""))
        }
    }

    /** On the engine thread: the state the screens draw. */
    private fun publish(session: TaoSession) {
        if (session !== this.session) return
        val engine = session.engine
        val open = openChatId
        val online = session.onlineBots
        val chats = engine.chatOrder().map { contact ->
            val id = contact.accountId
            TaoChatSummary(contact, engine.lastMessage(id), engine.unreadCount(id), engine.isTyping(id), engine.isPinned(id),
                session.composers[TaoComposerKey(id)]?.draft, contact.isBot && id in online)
        }
        val replyCounts = open?.let(engine::replyCounts).orEmpty()
        val recentThreads = open?.let { engine.recentThreads(it) }.orEmpty()
        val threadRoot = openThreadRootId
        val thread = if (open != null && threadRoot != null) engine.threadMessages(open, threadRoot) else emptyList()
        val band = open?.let(engine::unreadBandAnchor)
        val pins = open?.let { taoPinnedOrder(session.pins[it].orEmpty()) }.orEmpty()
        val target = scrollTarget?.takeIf { it.contactId == open }
        val shared = if (open != null && infoContactId == open) taoSharedItems(engine.allMessages(open)) else emptyMap()
        val groups = taoGroupViews(engine, session.accountId)
        val groupNames = engine.groups.all.flatMap { record -> record.names.entries }.associate { it.key to it.value }
        val openGroup = open?.let(engine.groups::record)
        val openMessages = open?.let(engine::messages).orEmpty()
        val quotes = (openMessages + thread).filter { it.replyTo != null }
            .mapNotNull { reply -> engine.quote(reply)?.let { reply.messageId to it } }.toMap()
        mutableState.update { state ->
            state.copy(
                contacts = engine.contacts,
                chats = chats,
                openChatId = open,
                openMessages = openMessages,
                openBand = band?.first,
                openBandIsThreadReply = band?.second ?: false,
                openTyping = open?.let(engine::isTyping) ?: false,
                replyCounts = replyCounts,
                lastReplyAt = open?.let(engine::lastReplyTimes).orEmpty(),
                recentThreads = recentThreads,
                threadNotices = open?.let(engine::threadNotices).orEmpty(),
                openThread = thread.firstOrNull { it.messageId == threadRoot },
                threadMessages = thread,
                openQuotes = quotes,
                openPins = pins,
                pinnedMessages = if (open == null) emptyMap() else pins.mapNotNull { pin -> engine.locate(open, pin.ref)?.let { pin.pinId to it } }.toMap(),
                openBanner = open?.let(session.banners::get),
                scrollTarget = target,
                onlineBots = online,
                sharedItems = shared,
                selfSyncDelegates = session.selfSyncDelegates,
                selfSyncPending = session.selfSyncPending.toSet(),
                waitingFor = session.waiting.toSet(),
                historyLoaded = session.historyLoaded,
                weMember = session.we.member,
                weNames = groupNames + taoWeAuthorNames(session.we.members, engine.contacts, session.weLookedUp),
                groups = groups,
                groupsManager = engine.groups.meta.manager,
                groupBot = session.groupBot,
                systemFeedOpen = systemFeedOpen,
                openGroupEvents = taoOpenChatEvents(engine, open, openGroup, groupNames + taoWeAuthorNames(session.we.members, engine.contacts, session.weLookedUp))
            )
        }
    }

    // MARK: Synchronization

    private fun startLoop(session: TaoSession) {
        loopJob?.cancel()
        loopJob = scope.launch {
            var failures = 0
            while (isActive && !session.closed) {
                pollEvery.first { it > 0 }
                // docs/client.md "Key rotation": a device left out sends and asks nothing until the person decides.
                // "Signed orders": an unconfirmed order asks again, with one request, at launch and once a day.
                val stoppedBy = mutableState.value.keysLeftOut
                if (stoppedBy != null) {
                    if (stoppedBy.unconfirmed && session === this@TaoRepository.session) {
                        val due = session.orderCheckedAt + TaoSignedOrders.RECHECK_MS - System.currentTimeMillis()
                        if (due <= 0) recheckOrder(session) else withTimeoutOrNull(due) { kicks.receive() }
                    } else kicks.receive()
                    continue
                }
                // docs/client.md "Device request keys": a device whose id another installation took waits for the person.
                if (mutableState.value.deviceKeyBound != null) {
                    kicks.receive()
                    continue
                }
                // docs/client.md "Frozen accounts": while the notice is up only the check runs — now, and
                // every 5 minutes or sooner when kicked (the foreground, Check Again).
                if (mutableState.value.frozen != null && session === this@TaoRepository.session) {
                    checkFreeze(session, userInitiated = false)
                    if (mutableState.value.frozen != null) withTimeoutOrNull(TAO_FREEZE_CHECK_MS) { kicks.receive() }
                    continue
                }
                val succeeded = try {
                    syncMutex.withLock { syncOnce(session) }
                    true
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    reportOffline(session, error)
                    false
                }
                if (succeeded && failures > 0) session.requestsAt = 0L // Back online: requests may have come meanwhile.
                if (succeeded) retryChatMetadata(session, returned = failures > 0)
                // Bot presence every third cycle, as on iOS: cheap, but not free.
                if (succeeded && ++session.presenceCycles >= PRESENCE_EVERY_CYCLES) {
                    session.presenceCycles = 0
                    refreshBotPresence(session)
                }
                failures = if (succeeded) 0 else failures + 1
                val wait = if (succeeded) maxOf(pollEvery.value, POLL_INTERVAL_MS) else minOf(MAX_BACKOFF_MS, 2_000L shl minOf(failures, 4))
                withTimeoutOrNull(wait) { kicks.receive() }
                // Another network: the pauses grow from the start again.
                if (networkReturned.getAndSet(false)) failures = minOf(failures, 1)
            }
        }
    }

    private val networkReturned = java.util.concurrent.atomic.AtomicBoolean()

    /** The phone has a network again, or another one ([TaoNetworkWatch]): the poll loop tries now instead of waiting out its pause. */
    fun networkReturned() {
        networkReturned.set(true)
        kicks.trySend(Unit)
    }

    /**
     * The inbox while the app is away (`TaoSyncWorker`): new messages become notifications and
     * queued ones go out. History is replayed only by the poll loop, never in the background.
     */
    suspend fun syncInBackground(): Boolean = detached {
        bootstrap()
        val current = session ?: return@detached true
        if (foreground.value) { kicks.trySend(Unit); return@detached true } // The poll loop has it.
        if (mutableState.value.frozen != null) return@detached true // Frozen: nothing to sync until it is back.
        if (mutableState.value.offTheNetwork) return@detached true // Left out of a rotation, or the id taken: off the network.
        try {
            syncMutex.withLock { syncOnce(current, replayHistory = false) }
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (taoAccountDeleted(error)) {
                accountGone(current, error)
                true
            } else false
        }
    }

    private fun reportOffline(session: TaoSession, error: Exception) {
        // Deleted on another device or by the server admin: the account leaves this one too, on a signed deletion.
        if (taoAccountDeleted(error)) {
            scope.launch { accountGone(session, error) }
            return
        }
        // Stopped for an unconfirmed order or a left-out device: the notice or its status says why.
        if (error is TaoNetworkStoppedException) return
        // Frozen: the notice says it, not the connection line.
        if (taoAccountFrozen(error) != null && mutableState.value.frozen != null) return
        if (session === this.session) {
            val reason = error.message ?: appContext.getString(R.string.status_offline)
            mutableState.update { it.copy(online = false, status = reason) }
            activity.append(appContext.getString(if (session.historyLoaded) R.string.activity_inbox_failed else R.string.activity_startup_failed, reason))
        }
    }

    /** The first sync's phase (docs/client-ui.md §4.21), in the Activity log as it moves on. */
    private fun setSyncPhase(session: TaoSession, phase: TaoSyncPhase) {
        if (session !== this.session || mutableState.value.syncPhase == phase) return
        mutableState.update { it.copy(syncPhase = phase) }
        activity.append(appContext.getString(when (phase) {
            TaoSyncPhase.STARTING -> R.string.activity_starting
            TaoSyncPhase.CONTACTS -> R.string.activity_syncing_contacts
            TaoSyncPhase.HISTORY -> R.string.activity_syncing_history
            TaoSyncPhase.READY -> R.string.activity_ready
        }))
    }

    /** One pass: roster, inbox, history once, outbox. Returns how many new messages the inbox brought. */
    private suspend fun syncOnce(session: TaoSession, replayHistory: Boolean = true): Int {
        val server = session.server
        if (session.recertify) {
            registerDeviceKey(session)
            if (mutableState.value.offTheNetwork) return 0
            // Nothing else goes until it is through: the pass ends as offline, and the next one tries again.
            check(session.deviceKeyRegistered) { "This device's certificate could not be renewed." }
            session.recertify = false
        }
        if (!session.registered) {
            try {
                server.registerDevice(deviceLabel())
            } catch (taken: TaoDeviceKeyBoundException) {
                deviceKeyTaken(session)
                throw taken
            }
            session.registered = true
        }
        // Startup step 1a (docs/client.md "Startup Sequence"): what the broker offers, and where it says it lives.
        // One that cannot say waits for the next pass; one that moved ends this pass, which goes on at the new address.
        if (!session.serverInfoRead) {
            val moving = try { readServerInfo(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { false }
            if (moving) return 0
        }
        if (!session.deviceKeyRegistered && (mutableState.value.supportsKeyRotation || server.supportsDeviceKeysV2)) registerDeviceKey(session)
        // docs/client.md "System messages": read once after the start, then whenever the inbox names more; never in the chats' way.
        if (!session.systemSynced) try { syncSystemMessages(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        val now = System.currentTimeMillis()
        val firstPass = replayHistory && !session.historyLoaded
        if (now - session.rosterAt >= ROSTER_INTERVAL_MS) {
            if (firstPass) setSyncPhase(session, TaoSyncPhase.CONTACTS)
            syncRoster(session)
            syncWe(session)
            // Step 4a: the block list, after the roster; one the broker cannot give waits for the next round.
            try { syncBlocks(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
            session.rosterAt = now
        }
        // docs/group-chats.md §6.2: the groups before history, which would meet their chat ids unknown otherwise.
        if (!session.groupsSynced) {
            syncGroups(session)
            session.groupsSynced = true
        }
        // docs/client.md "Retired keys": at every start — a rotation or a package opens a new session — what this
        // account administers under a retired key is signed again. A failure waits for the next start.
        if (!session.groupsSignedAgain) {
            session.groupsSignedAgain = true
            try { signGroupsAgain(session) } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { log(appContext.getString(R.string.activity_group_sign_again_failed, taoFailureText(error))) }
        }
        if (now >= session.profileDueAt) {
            // Our own name and picture never hold up the chats.
            session.profileDueAt = now + PROFILE_RETRY_MS
            try { loadOwnProfile(session); session.profileDueAt = now + PROFILE_INTERVAL_MS }
            catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        }
        // Live first: what arrived while the app was away counts as unread.
        val received = pollInbox(session)
        // After the roster, which says whose requests are answered without asking; never in the background.
        if (foreground.value && now - session.requestsAt >= CONTACT_REQUESTS_INTERVAL_MS) {
            session.requestsAt = now
            scope.launch { refreshContactRequests(session) }
        }
        if (firstPass) {
            setSyncPhase(session, TaoSyncPhase.HISTORY)
            replayHistory(session)
            session.historyLoaded = true
            noteHistoryRead(session)
            setSyncPhase(session, TaoSyncPhase.READY)
            // What history brought into the chat on screen is read as well.
            chats(session) { it.publish = true; noteVisibleChatRead() }
        }
        // A change of the account's settings that a killed app left out of the outbox.
        if (session.accountSettingsPending) queueAccountSettings(session, session.accountSettings)
        flushOutbox(session)
        chats(session) { it.publish = sweepTyping() }
        if (now - session.capabilitiesAt >= CAPABILITIES_INTERVAL_MS) {
            session.capabilitiesAt = now
            // Discovery is optional on older brokers and must not block chat synchronization.
            try { refreshMiniApps() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        }
        // Like discovery, a failure here waits for the next pass and never blocks the chats.
        try { registerPush(session, now) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        if (session.avatarVideosDue) {
            session.avatarVideosDue = false
            scope.launch { syncAvatarVideos(session) }
        }
        kickFileVault()
        // docs/client.md "The clock": a clock that is still off says so in the Server feed, at most once a day.
        try { noteClockSkew(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        publishMutes(session) // One that ended while the phone slept, or by a corrected clock.
        if (session === this.session) mutableState.update { it.copy(online = true, status = "") }
        return received
    }

    /** The broker gets this install's FCM token where it sends FCM, when the token, account or device changed. */
    private suspend fun registerPush(session: TaoSession, now: Long) {
        if (session !== this.session || now < session.pushRetryAt) return
        val token = push.token() ?: return
        val wanted = TaoPushRegistration(session.serverUrl, session.accountId, session.deviceId, token,
            accepts = if (mutableState.value.supportsPushTags) TAO_PUSH_ACCEPTS else "",
            pushTag = if (mutableState.value.supportsPushTags) session.pushTag else "")
        val inFront = foreground.value
        if (!taoPushRegistrationDue(mutableState.value.supportsFcmPush, wanted, push.registered, inFront && !session.pushConfirmed)) return
        session.pushRetryAt = now + PUSH_RETRY_MS // A refused token is not offered again every poll.
        try {
            session.server.registerPushToken(token, appContext.packageName, wanted.accepts, wanted.pushTag)
        } catch (error: Exception) {
            if (error !is CancellationException) activity.append(appContext.getString(R.string.activity_push_failed, error.message ?: ""))
            throw error
        }
        session.pushRetryAt = 0L
        push.registered = wanted
        if (inFront) session.pushConfirmed = true
        if (session === this.session) mutableState.update { it.copy(pushRegistered = true) }
        activity.append(appContext.getString(R.string.activity_push_ready))
    }

    private suspend fun syncRoster(session: TaoSession) {
        val roster = session.server.roster()
        // docs/client.md "Frozen accounts": the roster says who is switched off now.
        val frozen = taoFrozenContacts(roster.contacts)
        if (session === this.session && mutableState.value.frozenContacts != frozen) mutableState.update { it.copy(frozenContacts = frozen) }
        val callable = roster.contacts.filter { it.acceptsCalls == true }.mapTo(HashSet()) { it.accountId }
        if (session === this.session && mutableState.value.callableBots != callable) mutableState.update { it.copy(callableBots = callable) }
        val contacts = chats(session) {
            applyRoster(roster.contacts.map(RemoteContact::toContact), roster.removed)
            taoContactCount(contacts, session.accountId)
        } ?: return
        session.avatarVideosDue = true
        // An account that arrived with its people needs no onboarding (docs/client-ui.md §4.1 ②): its first roster says so.
        // One made here by an invitation never: its roster holds the inviter from the start (taoRosterFinishesOnboarding).
        val arrivedByTransfer = session.finishOnboardingWithRoster
        session.finishOnboardingWithRoster = false
        val stage = if (arrivedByTransfer) identityStore.onboardingStage(session.accountId) else null
        if (taoRosterFinishesOnboarding(arrivedByTransfer, contacts, stage)) {
            setOnboardingStage(session, null)
            emit(appContext.getString(R.string.event_account_imported))
        }
    }

    /**
     * Who is in We (docs/client.md "We"), kept in the store so a message can be sealed offline. A
     * broker without We answers 404 and is not asked again this session. Returns the list as it is now.
     */
    private suspend fun syncWe(session: TaoSession, signs: Boolean = true): TaoWeState {
        if (session.weUnsupported) return session.we
        val answer = try {
            session.server.we()
        } catch (error: TaoServerException) {
            if (error.status != 404) throw error
            session.weUnsupported = true
            TaoWeAnswer(TaoWeState.OUTSIDE)
        }
        val fresh = applyWeAnswer(session, answer)
        val strangers = chats(session) { commit ->
            session.store.saveWeMembers(fresh.members)
            applyWeMembership(fresh.member)
            commit.publish = true
            val known = taoWeAuthorNames(fresh.members, contacts, session.weLookedUp).keys
            allMessages(TaoWe.CHAT_ID).mapNotNullTo(HashSet()) { it.authorId?.takeIf { author -> author !in known } } +
                // The people We's signed lists named, for the lines its chat draws.
                groups.meta.weRevisions.flatMap { it.document.members }.filter { it !in known && it != session.accountId }
        }.orEmpty()
        // Whoever wrote in We, or a signed list named, and has left it since is named by the account lookup, once a session.
        if (strangers.isNotEmpty()) scope.launch {
            for (accountId in strangers.take(WE_LOOKUPS_PER_SYNC)) {
                val name = try { session.server.profile(accountId).name }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { null }
                session.weLookedUp[accountId] = name ?: taoShortAccount(accountId)
            }
            chats(session) { it.publish = true }
        }
        if (answer.manager && signs) planWeSigning(session, answer)
        else if (!answer.manager && mutableState.value.weSigning != null) mutableState.update { it.copy(weSigning = null) }
        session.weHandOver = answer.handOver
        planHandOver(session)
        return fresh
    }

    // MARK: We's signed member list (docs/client.md "We's signed member list")

    /**
     * The list the admin signed, checked by the group rules against the one applied here ([taoCheckWe])
     * and kept with the groups' state; We's state then seals only to it. The admin's key is the
     * broker's hint, which the check binds to the account id (or its chain), or a lookup.
     */
    private suspend fun applyWeAnswer(session: TaoSession, answer: TaoWeAnswer): TaoWeState {
        val (applied, knownChain) = chats(session) { _ -> groups.meta.weDocument to groups.meta.weRevisions } ?: (null to emptyList())
        // The chain of signed lists (`GET /v1/we/revisions`), read when the list is new here or this device holds none of it yet:
        // the authors of We's copies and its lines go by it, and a hand-over is proven by it.
        val document = answer.document
        val chain: List<team.oranges.tao.core.GroupRevisionRecord>? = if (document != null && document.groupId == TaoWe.CHAT_ID &&
            (document != applied || knownChain.none { it.document == document })) {
            try { session.server.weRevisions() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        } else null
        // Signers' keys: the broker's hint for the admin, this account's own, and a lookup for the others the chain names.
        val signers = (listOfNotNull(document?.adminAccountId, applied?.adminAccountId) + chain.orEmpty().map { it.document.adminAccountId })
            .toSet() - session.accountId - setOfNotNull(answer.admin?.accountId)
        val looked = HashMap<String, String>()
        for (signer in signers) lookUpSigningKey(session, signer)?.let { looked[signer] = it }
        fun keyOf(accountId: String): TaoSignerKey? {
            val signing = when (accountId) {
                session.accountId -> session.own.signingPublicKey
                else -> looked[accountId] ?: answer.admin?.takeIf { it.accountId == accountId }?.signingPublicKey?.takeIf(String::isNotEmpty)
            } ?: return null
            return TaoSignerKey(signing, memory.keyChains.chain(accountId)?.first.orEmpty())
        }
        // A list that does not verify under the broker's hint is checked once more after a fresh lookup of its
        // admin, who may have reissued its keys (docs/group-chats.md §6.9, as the Apple clients do).
        val signer = document?.adminAccountId
        if (signer != null && signer != session.accountId && signer !in looked) {
            val first = chats(session) { _ ->
                taoCheckWe(groups.core, answer, groups.meta.weDocument, groups.meta.pinFor(signer), ::keyOf, chain = { chain }, knows = groups.meta::knows).decision
            }
            if (first == GroupDocumentDecision.INVALID) lookUpSigningKey(session, signer)?.let { looked[signer] = it }
        }
        val checked = chats(session) { _ ->
            val meta = groups.meta
            val checked = taoCheckWe(groups.core, answer, meta.weDocument, document?.let { meta.pinFor(it.adminAccountId) } ?: meta.serverAdmin,
                ::keyOf, chain = { chain }, knows = meta::knows)
            val current = checked.document
            // The chain up to the applied list: the one the check proved, else the one read now, checked; the known one kept.
            val fresh = checked.chain ?: if (current != null && chain != null) taoCheckedChain(groups.core, TaoWe.CHAT_ID, current,
                chain.map { if (it.document == current && it.afterSequence == 0L) team.oranges.tao.core.GroupRevisionRecord(it.document, answer.afterSequence) else it }
                    .ifEmpty { listOf(team.oranges.tao.core.GroupRevisionRecord(current, answer.afterSequence)) }, ::keyOf) else null
            val revisions = if (current == null) meta.weRevisions else (meta.weRevisions + fresh.orEmpty())
                .associateBy { it.document.revision }.values.filter { it.document.revision <= current.revision }.sortedBy { it.document.revision }
            // Rule 3: the admin of the first signed list (or group) seen on this server pins the next ones; a hand-over moves the pin.
            var next = meta.copy(serverAdmin = meta.serverAdmin ?: (fresh?.firstOrNull()?.document ?: current)?.adminAccountId,
                weDocument = current, weRevisions = revisions, weServerAdmin = answer.admin?.accountId ?: meta.weServerAdmin)
            if (checked.decision == GroupDocumentDecision.HAND_OVER) next = next.following(revisions)
            if (next != meta) groups.setMeta(next)
            // docs/group-chats.md §4.2: We's members and its admin are pinned like a group's — in the shared pin
            // store unless they are contacts; another key than the pinned one is held aside.
            answer.admin?.let { pinMember(it.offered()) }
            for (member in answer.state.copy(document = checked.document, refused = checked.refused).sealable()) {
                if (member.encryptionPublicKey.isNotEmpty()) pinMember(member.offered())
            }
            checked
        } ?: return session.we
        val decision = checked.decision
        if (decision != null && decision != GroupDocumentDecision.APPLY && decision != GroupDocumentDecision.SAME &&
            decision != GroupDocumentDecision.HAND_OVER && session.weRefusals.add("${answer.document?.revision}:$decision")) {
            log(appContext.getString(R.string.activity_we_list_refused, answer.document?.revision ?: 0L, decision.name.lowercase()))
        }
        val state = answer.state.copy(document = checked.document, refused = checked.refused)
        session.we = state
        return state
    }

    /** Server Admin's list against the signed one: removals are signed at once, additions after the admin's yes. */
    private suspend fun planWeSigning(session: TaoSession, answer: TaoWeAnswer) {
        val list = answer.list ?: return
        val core = chats(session) { _ -> groups.core } ?: return
        when (val plan = taoWeSigningPlan(core, list, session.we.document, session.accountId)) {
            TaoWePlan.None -> mutableState.update { it.copy(weSigning = null) }
            is TaoWePlan.Sign -> {
                mutableState.update { it.copy(weSigning = null) }
                signWe(session, plan.document)
            }
            is TaoWePlan.Ask -> if (session.weSigningDeclined != plan.question.id) mutableState.update { it.copy(weSigning = plan.question) }
        }
    }

    private val weSigningMutex = Mutex()

    /**
     * Signs and sends the next list of We. When another device of the admin signed first (409), We is
     * read again and what is still owed is signed — unless that now adds someone the admin was not asked about.
     */
    private suspend fun signWe(session: TaoSession, document: GroupDocument) = weSigningMutex.withLock {
        var next = document
        repeat(2) { attempt ->
            try {
                val signed = session.identity.signGroupDocument(next)
                applyWeAnswer(session, session.server.putWeDocument(signed))
                log(appContext.getString(R.string.activity_we_list_signed, signed.revision))
                return@withLock
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (attempt > 0 || (error as? TaoServerException)?.status != 409) {
                    emit(appContext.getString(R.string.we_sign_failed, (error as? TaoServerException)?.code ?: error.message ?: error.toString()))
                    return@withLock
                }
                val answer = session.server.we()
                applyWeAnswer(session, answer)
                val core = chats(session) { _ -> groups.core } ?: return@withLock
                when (val plan = taoWeSigningPlan(core, answer.list.orEmpty(), session.we.document, session.accountId)) {
                    TaoWePlan.None -> return@withLock
                    is TaoWePlan.Sign -> next = plan.document
                    is TaoWePlan.Ask -> if (plan.question.document.members == next.members) next = plan.question.document else {
                        mutableState.update { it.copy(weSigning = plan.question) }
                        return@withLock
                    }
                }
            }
        }
    }

    /** Sign: the admin said yes to the question. */
    fun confirmWeSigning() {
        val question = mutableState.value.weSigning ?: return
        mutableState.update { it.copy(weSigning = null) }
        val current = session ?: return
        scope.launch { signWe(current, question.document) }
    }

    /** Not Now: not asked again until the list changes. */
    fun declineWeSigning() {
        val question = mutableState.value.weSigning ?: return
        session?.weSigningDeclined = question.id
        mutableState.update { it.copy(weSigning = null) }
    }

    // MARK: Handing over to a new admin (docs/protocol.md "Handing over to a new admin")

    /**
     * What this account, an earlier server admin, still has to hand over — the groups `GET /v1/groups` lists in `hand_over` whose
     * latest revision it signed, and We when `GET /v1/we` says `hand_over` — asked once; Not Now puts it off until what waits changes.
     */
    private suspend fun planHandOver(session: TaoSession) {
        val question = chats(session) { _ ->
            val meta = groups.meta
            val newAdmin = meta.admin?.accountId ?: meta.weServerAdmin
            if (newAdmin == null || newAdmin == session.accountId) return@chats null
            val records = meta.handOver.mapNotNull(groups::record).filter { record ->
                record.adminAccountId == session.accountId && taoGroupHandOver(groups.core, record, groups.membership(record), newAdmin) != null
            }.sortedBy { it.title.lowercase() }
            val we = session.weHandOver && meta.weDocument?.adminAccountId == session.accountId
            if (records.isEmpty() && !we) null
            else TaoHandOverQuestion(newAdmin, meta.admin?.displayName, records.map { it.groupId }, records.map { it.title }, we)
        }
        mutableState.update { state ->
            state.copy(handOver = question?.takeIf { it.id != session.handOverDeclined })
        }
    }

    /** Hand Over: the previous admin said yes. */
    fun confirmHandOver() {
        val question = mutableState.value.handOver ?: return
        mutableState.update { it.copy(handOver = null) }
        val current = session ?: return
        scope.launch { handOver(current, question) }
    }

    /** Not Now. */
    fun declineHandOver() {
        val question = mutableState.value.handOver ?: return
        session?.handOverDeclined = question.id
        mutableState.update { it.copy(handOver = null) }
    }

    /** Signs and sends the hand-over of each group and of We the question names, then reads both again. */
    private suspend fun handOver(session: TaoSession, question: TaoHandOverQuestion) {
        var failure: String? = null
        for (groupId in question.groups) {
            val prepared = chats(session) { _ ->
                groups.record(groupId)?.let { record ->
                    taoGroupHandOver(groups.core, record, groups.membership(record), question.newAdmin)?.let { it to record.document }
                }
            } ?: continue
            try {
                session.server.putGroup(session.identity.signHandOver(prepared.first, prepared.second))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                failure = (error as? TaoServerException)?.code ?: error.message ?: error.toString()
            }
        }
        if (question.we) {
            val prepared = chats(session) { _ ->
                groups.meta.weDocument?.let { applied -> taoWeHandOver(groups.core, applied, session.we, question.newAdmin) to applied }
            }
            if (prepared != null) try {
                applyWeAnswer(session, session.server.putWeDocument(session.identity.signHandOver(prepared.first, prepared.second)))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                failure = (error as? TaoServerException)?.code ?: error.message ?: error.toString()
            }
        }
        try { syncGroups(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        if (failure != null) emit(appContext.getString(R.string.hand_over_failed, failure))
        else log(appContext.getString(R.string.activity_handed_over, question.adminLine()))
    }

    /** One at a time: publishing our profile, and taking what another device published. */
    private val profileMutex = Mutex()

    /**
     * Our own account as the server has it (docs/client.md "Profile Publishing"), when this device
     * connects and now and then in front: what was chosen here and has not reached it is sent, and
     * then whatever differs was changed on another device and is taken. So a transferred account
     * arrives as itself (docs/client-ui.md §4.18).
     */
    private suspend fun loadOwnProfile(session: TaoSession) {
        ensureKeyBundle(session)
        profileMutex.withLock {
            if (identityStore.ownProfile(session.accountId).isUnpublished) try {
                publishProfile(session)
            } catch (error: TaoServerException) {
                if (!error.isPermanent) throw error
                // Refused for good: the broker's profile is ours again.
                emit(appContext.getString(R.string.event_profile_failed, taoFailureText(error)))
                keepProfile(session, identityStore.ownProfile(session.accountId).copy(nameUnpublished = false, avatarUnpublished = false))
            }
            val remote = session.server.profile(session.accountId)
            val own = identityStore.ownProfile(session.accountId)
            val adopted = withContext(Dispatchers.Default) { taoAdoptProfile(own, remote, TaoProfileAvatar::displayScale) }
            if (adopted == own) return@withLock
            keepProfile(session, adopted)
            // The server's video goes with the server's still; its file is fetched like a contact's.
            if (adopted.video != null && adopted.video != own.video) session.avatarVideosDue = true
        }
    }

    private fun keepProfile(session: TaoSession, profile: TaoOwnProfile) {
        identityStore.saveOwnProfile(session.accountId, profile)
        if (session === this.session) mutableState.update { it.copy(ownName = profile.name.orEmpty(), ownAvatar = profile.avatar, ownAvatarVideo = profile.video) }
    }

    /**
     * docs/client.md "Key pinning and the safety code", step 4: an account registered before the bundle
     * existed sends its checkable signature once a session until the broker shows it. An older broker has
     * no such route; nothing else depends on the answer.
     */
    private suspend fun ensureKeyBundle(session: TaoSession) {
        if (session.keyBundleChecked) return
        session.keyBundleChecked = true
        try {
            if (session.server.account(session.accountId).keyBundle != null) return
            session.server.updateAccountKeys(TaoKeyBundle.fromCore(session.identity.keyBundle(null)))
            log(appContext.getString(R.string.activity_key_bundle_published))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            log(appContext.getString(R.string.activity_key_bundle_failed, error.message ?: error.javaClass.simpleName))
        }
    }

    // MARK: Key pinning and the safety code (docs/client.md)

    /** **Accept new key** for a contact whose offered key was held aside. */
    suspend fun acceptPendingKeys(contactId: String): Unit = detached {
        val current = session ?: return@detached
        val accepted = chats(current) { acceptPendingKeys(contactId) } ?: return@detached
        notify(appContext.getString(R.string.event_key_accepted, accepted.displayName))
        // Copies held for this account in groups go now (docs/group-chats.md §4.2).
        flushSoon(current)
    }

    /** OK on the chat's "reissued their keys" footnote (docs/client.md "Key rotation"). */
    suspend fun dismissKeysReissued(contactId: String): Unit = detached {
        val current = session ?: return@detached
        chats(current) { dismissKeysReissued(contactId) }
    }

    /** **Mark as verified** after comparing the safety code, or unmark. */
    suspend fun setKeysVerified(contactId: String, verified: Boolean): Unit = detached {
        val current = session ?: return@detached
        chats(current) { setKeysVerified(contactId, verified) }
    }

    /** The 60 digits of this account's and the contact's pinned keys (docs/protocol.md "Safety code"); null without keys. */
    fun safetyCode(contactId: String): String? {
        val current = session ?: return null
        val contact = mutableState.value.contacts.firstOrNull { it.accountId == contactId } ?: return null
        if (contact.signingPublicKey.isEmpty() || contact.encryptionPublicKey.isEmpty()) return null
        return taoSafetyCode(current.own.signingPublicKey, current.own.encryptionPublicKey, contact.signingPublicKey, contact.encryptionPublicKey)
    }

    /** The Baukode of Contact Info: `taos://safety-code/{own}/{contact}/{digits}`. */
    fun safetyCodeLink(contactId: String): String? {
        val current = session ?: return null
        return safetyCode(contactId)?.let { TaoKeyPinning.link(current.accountId, contactId, it) }
    }

    /** Returns how many new messages arrived from contacts. */
    private suspend fun pollInbox(session: TaoSession): Int {
        val response = session.server.inbox()
        if (session === this.session) onCalls?.invoke(response.calls)
        // docs/client.md "Key rotation": the admin erased or removed a device of this account.
        if (response.keyRotationDue) reissueKeysWhenDue(session)
        // Before the messages: one read on another device already counts no unread and raises no notification.
        syncReadState(session, response.readStateRevision)
        // Before the messages too: the first one after a mute set on another device already shows nothing.
        syncMutes(session, response.mutesRevision)
        // docs/protocol.md "When groups change": a group changed — or a copy names one this device does not know.
        val groupsBehind = (response.groupsRevision ?: 0L) > (withContext(engineThread) { session.engine.groups.meta.revision })
        if (groupsBehind) {
            syncGroups(session)
            // docs/protocol.md "We's signed member list": the same signal says We's signed list (or, for the admin, Server Admin's list) changed.
            try { syncWe(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        }
        // docs/protocol.md "System messages": the account's newest is past what this device has.
        if ((response.systemRevision ?: 0L) > TaoSystemMessages.newestId(session.systemFeed.messages)) {
            try { syncSystemMessages(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        }
        val inbox = response.items
        if (inbox.isEmpty()) return 0
        val opened = openAll(session, inbox.map { it.envelope }, fromHistory = false)
        if (!groupsBehind && unknownGroups(session, opened)) syncGroups(session)
        // A live sender the roster does not know yet is looked up and added first (docs/client.md).
        val unknown = withContext(engineThread) {
            opened.mapNotNull { (envelope, payload) ->
                envelope.senderAccountId.takeIf { payload != null && session.engine.needsDiscovery(envelope, payload) }
            }.distinct()
        }
        val undiscovered = HashSet<String>()
        val unknownSenders = HashSet<String>()
        for (accountId in unknown) {
            try { discover(session, accountId) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                // An account the broker says is not there (or an id that is no account id) never will be:
                // its envelopes are acknowledged and dropped. Anything else is retried on the next poll, unacknowledged.
                if (taoSenderIsGone(error)) unknownSenders += accountId else undiscovered += accountId
            }
        }
        val handled = mutableListOf<String>()
        var received = 0
        val receipts = LinkedHashMap<String, MutableList<String>>()
        val seenInCall = LinkedHashMap<String, MutableList<String>>()
        var secret: TaoIncomingSecret? = null
        var secretFrom: String? = null
        val away = !foreground.value
        val notifications = mutableListOf<TaoChatNotification>()
        val sounding = mutableListOf<TaoMessage>()
        val inCall = mutableListOf<TaoMessage>()
        val notes = mutableListOf<TaoUntranscribedNote>()
        var settled: List<String> = emptyList()
        chats(session) {
            val arrived = LinkedHashSet<String>()
            val readElsewhere = LinkedHashSet<String>()
            val blocked = mutableState.value.blocked
            for ((envelope, payload, plaintext) in opened) {
                if (envelope.senderAccountId in undiscovered) continue
                handled += envelope.messageId
                if (payload == null) continue
                if (envelope.senderAccountId in unknownSenders) {
                    log(appContext.getString(R.string.activity_unknown_sender_dropped, envelope.messageId, taoShortAccount(envelope.senderAccountId)))
                    continue
                }
                if (payload is TaoPayload.Iam) session.avatarVideosDue = true
                when (val result = ingest(envelope, payload, live = true, plaintext = plaintext)) {
                    is TaoIngestResult.Received -> {
                        val isSeenInCall = result.message?.let { it.inCallId != null && onCallMessage?.judge(it) == true } == true
                        result.readReceipt?.let { (if (isSeenInCall) seenInCall else receipts).getOrPut(envelope.senderAccountId) { mutableListOf() } += it }
                        if (result.message != null) received++
                        // A blocked member's message in We or a group is kept, collapsed, and never notified.
                        result.message?.takeIf { !it.outgoing && !it.quiet && !TaoBlockList.collapses(it, session.accountId, blocked) }?.let { message ->
                            // One the account read on another device already is no news (docs/protocol.md "Read State").
                            // What a bot shows in a call raises nothing: it is on the call's screen (docs/protocol.md "Messages in a call").
                            if (isReadElsewhere(message)) readElsewhere += message.contactId
                            else if (message.inCallId == null || onCallMessage?.judge(message) == null) arrived += message.contactId
                        }
                        result.message?.let { message ->
                            if (!TaoBlockList.collapses(message, session.accountId, blocked)) sounding += message
                            if (message.inCallId != null) inCall += message
                            notes += taoUntranscribedNotes(message)
                        }
                    }
                    is TaoIngestResult.Finished -> {
                        sounding += result.message
                        if (result.message.inCallId != null) inCall += result.message
                    }
                    is TaoIngestResult.Secret -> { secret = result.secret; secretFrom = envelope.senderAccountId }
                    else -> Unit
                }
            }
            // Away, each chat that got something shows its unread run in one notification.
            val authors = if (away && arrived.any(::taoIsSharedChat)) groupAuthorNames(session) else emptyMap()
            if (away) for (contactId in arrived) {
                val contact = contact(contactId) ?: continue
                val unread = unreadCount(contactId)
                if (unread > 0) taoNotificationRun(allMessages(contactId).filterNot { TaoBlockList.collapses(it, session.accountId, blocked) }, unread).let { run ->
                    notifications += chatNotification(contact, run, authors, mutableState.value.canWrite(contact))
                }
            }
            // A push may have put one up for what turned out read elsewhere: with nothing unread, it goes.
            settled = readElsewhere.filter { it !in arrived && unreadCount(it) == 0 }
        }
        settled.forEach(notifier::clear)
        notifications.forEach { notifier.show(it) }
        if (session === this.session) inCall.forEach { message -> onCallMessage?.show(message.copy(attachments = message.attachments.map(TaoAttachment::compacted))) }
        if (!away) {
            // Inline bytes leave memory once stored: what goes out names them, as the chats do.
            sounding.forEach { message -> mutableArrivals.tryEmit(message.copy(attachments = message.attachments.map(TaoAttachment::compacted))) }
            // A note that came without a transcript gets one made here, as on iOS — in front only: the recognizer
            // checks the microphone permission, which an app in the background may not use.
            if (notes.isNotEmpty() && speech.canTranscribe()) scope.launch { notes.forEach { transcribeIncoming(session, it) } }
        }
        session.server.acknowledge(handled)
        settleSharedCopies(session)
        if (seenInCall.isNotEmpty()) chats(session) { commit -> seenInCall.forEach { (contactId, ids) -> queueReceipts(session, contactId, ids, commit) } }
        // Read receipts go when the person can see the messages (as on iOS); away, they wait for the chat.
        if (receipts.isNotEmpty()) chats(session) { commit ->
            for ((contactId, ids) in receipts) {
                if (away) session.deferredReceipts.getOrPut(contactId) { mutableListOf() } += ids
                else queueReceipts(session, contactId, ids, commit)
            }
        }
        secret?.let { shown -> if (session === this.session) mutableState.update { it.copy(incomingSecret = shown) } }
        // Away, a secret answered says so in the chat's notification — never the secret (docs/client.md "Notifications").
        if (away && secret != null) secretFrom?.let { from -> withContext(engineThread) { session.engine.contact(from) }?.let(notifier::showSecret) }
        return received
    }

    /** The note's transcript, when the recognizer finds words in it, goes into the chat. */
    private suspend fun transcribeIncoming(session: TaoSession, note: TaoUntranscribedNote) {
        val transcript = transcribe(TaoBlobCrypto.decode(note.data)) ?: return
        chats(session) { setTranscript(note.contactId, note.messageId, note.index, transcript) }
    }

    /** The words of a voice note, or null — without words, or with no recognizer to ask; a failure goes to the Activity log only. */
    private suspend fun transcribe(audio: ByteArray): String? = try {
        speech.transcribe(audio)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        log(appContext.getString(R.string.activity_transcription_failed, error.message ?: error.javaClass.simpleName))
        null
    } finally {
        audio.fill(0)
    }

    private suspend fun replayHistory(session: TaoSession) {
        val history = session.server.history()
        val opened = openAll(session, taoReplayOrder(history), fromHistory = true)
        if (unknownGroups(session, opened)) syncGroups(session)
        chats(session) {
            for ((envelope, payload, plaintext) in opened) if (payload != null) ingest(envelope, payload, live = false, plaintext = plaintext)
        }
        settleSharedCopies(session)
    }

    /**
     * docs/protocol.md "The chat's revision in a payload": the group and We copies the last ingest did not show go to the
     * Activity log, and when one named a member list this device has not applied (or contradicted the one it has), the
     * groups and We are read again — which judges the held copies anew. A failure waits for the next poll.
     */
    private suspend fun settleSharedCopies(session: TaoSession) {
        val (due, drops) = chats(session) { _ ->
            val due = membersDue.also { membersDue = false }
            val drops = drainSharedDrops()
            val names = if (drops.isEmpty()) emptyMap() else groupAuthorNames(session)
            due to drops.map { drop ->
                val chat = if (drop.chatId == TaoWe.CHAT_ID) TaoWe.NAME else groups.record(drop.chatId)?.title ?: drop.chatId
                Triple(drop.kind, chat, names[drop.authorAccountId] ?: contact(drop.authorAccountId)?.displayName ?: taoShortAccount(drop.authorAccountId))
            }
        } ?: return
        for ((kind, chat, author) in drops) log(appContext.getString(when (kind) {
            TaoSharedDrop.Kind.HELD -> R.string.activity_shared_copy_held
            TaoSharedDrop.Kind.MISMATCH -> R.string.activity_shared_copy_mismatch
            TaoSharedDrop.Kind.NOT_MEMBER -> R.string.activity_shared_copy_not_member
            TaoSharedDrop.Kind.REMOVED -> R.string.activity_shared_copy_removed
            TaoSharedDrop.Kind.OUTDATED -> R.string.activity_shared_copy_outdated
        }, chat, author))
        if (!due) return
        try { syncGroups(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        try { syncWe(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
    }

    // MARK: Read state across devices

    /** `read-state` in `GET /v1/server-info`: asked once a session, then kept fresh with the other capabilities. */
    private suspend fun readStateSupported(session: TaoSession): Boolean =
        session.readStateSupported ?: ("read-state" in session.server.miniAppCapabilities()).also { session.readStateSupported = it }

    /**
     * The account's read state (docs/protocol.md "Read State"), at each inbox poll: the reads owed go
     * first — their rows come back with them — then `GET /v1/read-state`, once after the start and
     * whenever the inbox names a revision other than the one applied. A failure waits for the next
     * poll and never holds up the chats.
     */
    private suspend fun syncReadState(session: TaoSession, revision: Long?) {
        try {
            if (!readStateSupported(session)) return
            readMutex.withLock {
                sendReadReports(session)
                val applied = chats(session) { readStateRevision } ?: return@withLock
                if (session.readStateFetched && (revision ?: 0L) == applied) return@withLock
                val state = session.server.readState()
                session.readStateFetched = true
                applyReadState(session) { applyReadRows(state.rows, state.revision) }
            }
            session.readStateError = null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            noteReadStateFailure(session, error)
        }
    }

    /** Owed reads go after a short wait, so that a burst — a chat read as messages keep coming — is one report. */
    private fun scheduleReadReports(session: TaoSession) {
        if (session.readFlush?.isActive == true) return
        session.readFlush = scope.launch {
            delay(READ_REPORT_DELAY_MS)
            try {
                if (session.closed || !readStateSupported(session)) return@launch
                readMutex.withLock { sendReadReports(session) }
                session.readStateError = null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                noteReadStateFailure(session, error) // Still owed: the next inbox poll sends them.
            }
        }
    }

    /**
     * Every read owed now, one `PUT /v1/chats/{peer}/read` each, under [readMutex]. A broker that
     * cannot be reached, or cannot answer now, stops it, keeping them all owed for the next poll; a report the
     * broker refuses for good (404 for a peer it does not know, 400 for a body it will not take)
     * is dropped, as on the Apple clients, and the others still go. Reads owed while these went go too.
     */
    private suspend fun sendReadReports(session: TaoSession) {
        repeat(READ_REPORT_PASSES) {
            val reports = chats(session) { pendingReadReports() }.orEmpty()
            if (reports.isEmpty()) return
            for (report in reports) {
                val row = try {
                    session.server.reportRead(report)
                } catch (error: TaoServerException) {
                    if (!error.isPermanent) throw error
                    log(appContext.getString(R.string.activity_read_state_failed, error.message ?: error.status.toString()))
                    null
                }
                applyReadState(session) { acknowledgeReadReport(report, row) }
            }
        }
    }

    // MARK: Muted chats (docs/client.md "Muting a chat")

    /** Whether the broker lists `chat-mute`: without it nothing is muted, and a list kept from before silences nothing. */
    private suspend fun noteMuteSupport(session: TaoSession, supported: Boolean) {
        if (session.mutes.supported != supported) session.mutesMutex.withLock { keepMutes(session, session.mutes.copy(supported = supported)) }
        if (session === this.session) mutableState.update { it.copy(supportsChatMute = supported) }
    }

    /**
     * `GET /v1/mutes`, once after the start and whenever the inbox names a revision other than the one applied;
     * its answer replaces the list. A failure keeps the old list and waits for the next poll.
     */
    private suspend fun syncMutes(session: TaoSession, revision: Long?) {
        if (!session.mutes.supported || (session.mutesFetched && (revision ?: 0L) == session.mutes.revision)) return
        try {
            session.mutesMutex.withLock { readMutes(session) }
            session.mutesError = null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            val reason = taoFailureText(error)
            if (session.mutesError == reason) return
            session.mutesError = reason
            log(appContext.getString(R.string.activity_mutes_failed, reason))
        }
    }

    /** Under [TaoSession.mutesMutex]. */
    private suspend fun readMutes(session: TaoSession) {
        val answer = session.server.mutes()
        session.mutesFetched = true
        keepMutes(session, answer.copy(supported = session.mutes.supported))
    }

    /** `next` is the list now: in the store, then on screen. Under [TaoSession.mutesMutex]. */
    private suspend fun keepMutes(session: TaoSession, next: TaoMutes) {
        if (next != session.mutes) withContext(engineThread) {
            if (session.closed) return@withContext
            session.mutes = next
            session.store.saveMutes(next)
        }
        publishMutes(session)
    }

    /** The mutes in force go on screen, and a timer waits for the nearest end to take its bell away. */
    private fun publishMutes(session: TaoSession, shown: TaoMutes = session.mutes) {
        if (session !== this.session) return
        val now = memory.clock.nowMillis()
        val muted = shown.inForce(now)
        if (mutableState.value.muted != muted) mutableState.update { it.copy(muted = muted) }
        session.muteTimer?.cancel()
        val end = shown.nextEnd(now) ?: return
        session.muteTimer = scope.launch {
            delay(end - now)
            if (!session.closed) publishMutes(session)
        }
    }

    /**
     * Mute and Unmute (`choice` null) of a chat, on every device of the account: shown at once, taken back with
     * `mute_failed` when the broker did not take it. A setting, not a message: it never waits in the outbox.
     */
    suspend fun setMute(chatId: String, choice: TaoMuteChoice?): Unit = detached {
        val current = session ?: return@detached
        current.mutesMutex.withLock {
            val before = current.mutes
            if (!before.supported) return@withLock
            val until = choice?.until(memory.clock.nowMillis())
            publishMutes(current, before.with(chatId, choice?.let { TaoMute(until) }))
            try {
                val answer = if (choice == null) current.server.unmuteChat(chatId) else current.server.muteChat(chatId, until)
                keepMutes(current, before.with(chatId, answer.mute).copy(revision = answer.revision))
                // Something else changed as well: the whole list is read, now or — when that fails — at the next poll.
                if (answer.revision > before.revision + 1) try { readMutes(current) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {
                    current.mutesFetched = false
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                publishMutes(current)
                emit(appContext.getString(R.string.mute_failed, taoFailureText(error)))
            }
        }
    }

    // MARK: Acting on a notification (docs/client.md "Acting on a notification")

    /**
     * A push whose message could not be fetched in time: the neutral notification, unless the sender is blocked
     * or the chat muted. Reply and Mark as Read come with it for a chat this device knows.
     */
    fun showUnfetched(push: TaoPushMessage) {
        val state = state.value
        // docs/client.md "Blocking and reporting": nothing shows for someone this account blocked, in any chat.
        if (TaoBlockList.isBlocked(push.senderAccountId, state.accountId, state.blocked)) return
        val contact = state.contacts.firstOrNull { it.accountId == push.senderAccountId }
        val name = state.weNames[push.senderAccountId] ?: contact?.displayName
        // A group's title is the one this device checked (docs/group-chats.md §5.5): the push names no title.
        notifier.show(push, name, push.chatId?.let { chat -> state.groups[chat]?.title }, contact,
            canReply = state.contacts.firstOrNull { it.accountId == push.chat }?.let(state::canWrite))
    }

    private val actionStore by lazy { TaoNotificationActionStore(space) }
    /** Two workers never do one action at the same time. */
    private val actionsMutex = Mutex()

    /**
     * Does every action [TaoNotificationActionStore] keeps, in order, then sees the replies go: one refused for
     * good, or still waiting after [REPLY_WAIT_MS], says so in its chat. False when something is left to try
     * again: the account did not open, or the broker could not be told of a read.
     */
    suspend fun performNotificationActions(): Boolean = detached {
        bootstrap()
        val replies = mutableListOf<TaoNotificationAction>()
        val complete = actionsMutex.withLock {
            val current = session
            // Keys that did not open now (docs/client.md "An unreadable account") may open later; no account at all is nobody's action.
            if (current == null && state.value.accountUnreadable) return@withLock false
            var complete = true
            for (action in actionStore.all()) {
                // The account left, was replaced or is frozen: nothing is done in its name.
                if (current == null || action.accountId != current.accountId || state.value.frozen != null) { actionStore.done(action); continue }
                when (action.kind) {
                    TaoNotificationAction.Kind.REPLY -> { if (reply(current, action)) replies += action; actionStore.done(action) }
                    TaoNotificationAction.Kind.READ -> if (markRead(current, action)) actionStore.done(action) else complete = false
                }
            }
            complete
        }
        val current = session
        if (current != null && replies.isNotEmpty()) awaitReplies(current, replies)
        complete
    }

    /**
     * The reply as an ordinary message of the chat (never a quote, never in a thread), under the id the action got
     * when it came: once it is in the chat, doing it again adds nothing. True when it is on its way. While the
     * lock is due, or in a chat that takes no message now, the text waits in the chat's field instead.
     */
    private suspend fun reply(session: TaoSession, action: TaoNotificationAction): Boolean {
        val chat = action.chatId
        // A push may have come before its sender was known here.
        if (chats(session) { contact(chat) } == null) syncForAction()
        val contact = chats(session) { contact(chat) }
        if (chats(session) { message(chat, action.id) != null || isDeleted(chat, action.id, session.accountId) } == true) return true
        val problem = when {
            action.lockDue -> TaoNotifier.ReplyNotice.UNLOCK
            contact != null && !state.value.offTheNetwork && state.value.canWrite(contact) &&
                send(chat, action.text, emptyList(), threadRootId = null, clientMessageId = action.id) -> null
            else -> TaoNotifier.ReplyNotice.NOT_SENT
        }
        if (problem != null) {
            settleComposer(session, TaoComposerKey(chat)) { composer ->
                // An edit in progress keeps its field; the draft it interrupted takes the text.
                if (composer.isEditing) composer.copy(preEditText = taoDraftWith(composer.preEditText.orEmpty(), action.text))
                else composer.copy(text = taoDraftWith(composer.text, action.text))
            }
            notifier.showReplyNotice(chat, contact?.let { chatName(chat, it) }, problem)
            return false
        }
        // Writing in a chat reads it.
        chats(session) { commit ->
            markChatRead(chat)
            session.deferredReceipts.remove(chat)?.let { queueReceipts(session, chat, it, commit) }
        }
        notifier.clear(chat)
        return true
    }

    /**
     * Mark as Read: what this device holds of the chat, or no further than the one message the notification
     * showed; the inbox is asked first, as the process may have started for this. False while the broker could
     * not be told: the action is kept, with how far it read, for the next try.
     */
    private suspend fun markRead(session: TaoSession, action: TaoNotificationAction): Boolean {
        val chat = action.chatId
        if (action.lockDue) { notifier.restore(chat); return true }
        if (state.value.offTheNetwork) return true
        if (action.readUpTo == null) syncForAction()
        var upTo = action.readUpTo
        applyReadState(session) {
            val held = allMessages(chat)
            val shown = action.only?.let { ref -> held.firstOrNull(ref::matches)?.serverSequence }
            val position = upTo ?: shown ?: taoReadPosition(held)
            upTo = position
            if (position == null) emptyList() else if (taoUnreadAbove(held, position) > 0) markChatReadUpTo(chat, position)
            else { val unread = unreadCount(chat); markChatRead(chat); if (unread > 0) listOf(TaoReadDrop(chat, 0)) else emptyList() }
        }
        val read = upTo
        chats(session) { commit ->
            val (seen, later) = session.deferredReceipts.remove(chat).orEmpty()
                .partition { id -> read == null || (message(chat, id)?.serverSequence ?: 0L) <= read }
            if (later.isNotEmpty()) session.deferredReceipts[chat] = later.toMutableList()
            queueReceipts(session, chat, seen, commit)
        }
        if (chats(session) { unreadCount(chat) } == 0) notifier.clear(chat)
        flushSoon(session)
        return try {
            if (readStateSupported(session)) readMutex.withLock { sendReadReports(session) }
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // Past a day nobody waits for it; a process that stays up reports with its polls anyway.
            if (System.currentTimeMillis() - action.at < ACTION_KEPT_MS) {
                actionStore.keep(action.copy(readUpTo = read))
                false
            } else true
        }
    }

    /** One pass of the inbox for an action, within its time; without a network the action goes on with what is here. */
    private suspend fun syncForAction() {
        withTimeoutOrNull(ACTION_SYNC_MS) { syncInBackground() }
    }

    private suspend fun awaitReplies(session: TaoSession, replies: List<TaoNotificationAction>) {
        var waiting = replies
        withTimeoutOrNull(REPLY_WAIT_MS) {
            syncInBackground()
            while (waiting.isNotEmpty() && !session.closed) {
                waiting = waiting.filter { reply ->
                    when (chats(session) { message(reply.chatId, reply.id)?.status }) {
                        "pending" -> true
                        // Refused for good (docs/client.md "Being blocked", "Frozen accounts" among it): the chat has it, with Retry.
                        "failed", TAO_STATUS_BLOCKED, TAO_STATUS_FROZEN -> { replyNotSent(session, reply); false }
                        else -> false
                    }
                }
                if (waiting.isNotEmpty()) delay(200)
            }
        }
        if (waiting.isEmpty() || session.closed) return
        waiting.forEach { replyNotSent(session, it) }
        TaoSyncWorker.checkNow(appContext) // Queued all the same: it goes with the next network.
    }

    private suspend fun replyNotSent(session: TaoSession, reply: TaoNotificationAction) =
        notifier.showReplyNotice(reply.chatId, chats(session) { contact(reply.chatId) }?.let { chatName(reply.chatId, it) }, TaoNotifier.ReplyNotice.NOT_SENT)

    /**
     * Applies read-state rows on the engine thread, then brings each notification of a chat whose
     * count dropped in line: it goes once the chat is read to the end, else shows what is still unread.
     */
    private suspend fun applyReadState(session: TaoSession, rows: TaoChatEngine.() -> List<TaoReadDrop>) {
        val narrowed = chats(session) {
            val drops = rows()
            val authors = if (drops.any { taoIsSharedChat(it.contactId) }) groupAuthorNames(session) else emptyMap()
            drops.mapNotNull { drop ->
                contact(drop.contactId)?.let { contact ->
                    taoNotificationRun(allMessages(drop.contactId), drop.unread).let { run -> chatNotification(contact, run, authors, mutableState.value.canWrite(contact)) }
                }
            }
        } ?: return
        narrowed.forEach(notifier::narrow)
    }

    private fun noteReadStateFailure(session: TaoSession, error: Exception) {
        val reason = error.message ?: error.javaClass.simpleName
        if (session.readStateError == reason) return
        session.readStateError = reason
        log(appContext.getString(R.string.activity_read_state_failed, reason))
    }

    /**
     * The bots online now (docs/client-ui.md §4.7.2, G-12): `GET /v1/presence` for each bot of the
     * roster; one that cannot be asked counts as offline. People have no presence.
     */
    private suspend fun refreshBotPresence(session: TaoSession) {
        val bots = chats(session) { contacts.filter(TaoContact::isBot).map(TaoContact::accountId) } ?: return
        val online = bots.filterTo(HashSet()) { id ->
            try { session.server.presence(id) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { false }
        }
        if (online == session.onlineBots) return
        session.onlineBots = online
        chats(session) { it.publish = true }
    }

    // MARK: Delegated self-sync

    /**
     * Contact Info's Other Apps switch as the server holds it (`GET /v1/delegations`), asked each
     * time a bot's page opens. A failure keeps what was known; opening a page is no action to report.
     */
    suspend fun refreshSelfSyncDelegations(): Unit = detached {
        val current = session ?: return@detached
        val granted = try { current.server.selfSyncDelegates() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { activity.append(appContext.getString(R.string.activity_delegations_failed, error.message ?: "")); return@detached }
        // docs/client.md "Delegated Self-Sync": on only where this account's own list has the grant too; a grant the broker
        // no longer lists leaves the list (the safe direction), while one only the broker lists stays off until switched on here.
        val local = TaoAccountSettings.delegates(current.accountSettings)
        for (gone in local - granted - current.selfSyncPending) changeAccountSetting(current, TaoAccountSettings.delegateKey(gone), false)
        val merged = taoMergedDelegates(granted intersect local, current.selfSyncDelegates, current.selfSyncPending)
        if (merged == current.selfSyncDelegates) return@detached
        current.selfSyncDelegates = merged
        chats(current) { it.publish = true }
    }

    /**
     * The Other Apps switch (docs/client-ui.md §4.15): it flips at once and stays disabled until the
     * server answers the `PUT` or `DELETE`; a failure flips it back and says why.
     */
    suspend fun setSelfSyncDelegation(contactId: String, enabled: Boolean): Unit = detached {
        val current = session ?: return@detached
        val contact = chats(current) { contact(contactId) } ?: return@detached
        if (!contact.isBot || contactId in current.selfSyncPending || (contactId in current.selfSyncDelegates) == enabled) return@detached
        fun show(granted: Boolean) {
            current.selfSyncDelegates = if (granted) current.selfSyncDelegates + contactId else current.selfSyncDelegates - contactId
        }
        current.selfSyncPending += contactId
        show(enabled)
        chats(current) { it.publish = true }
        try {
            current.server.setSelfSyncDelegation(contactId, enabled)
            // The grant goes into the account's own list, which its other devices learn through the settings self-sync.
            changeAccountSetting(current, TaoAccountSettings.delegateKey(contactId), enabled)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            show(!enabled)
            emit(appContext.getString(R.string.event_other_apps_failed, error.message ?: ""))
        } finally {
            current.selfSyncPending -= contactId
            chats(current) { it.publish = true }
        }
    }

    // MARK: Pins and banners

    /**
     * The chat's pins and, for a bot, its banner, as the server has them now (iOS
     * `syncChatMetadata`): asked each time the chat opens. What could not be asked is not "none": the last known ones
     * stay, and the open chat's are asked again once the server answers ([retryChatMetadata]).
     */
    private suspend fun syncChatMetadata(session: TaoSession, contactId: String) {
        if (taoIsSharedChat(contactId)) return // No pins or banner in We or a group.
        val contact = chats(session) { contact(contactId) } ?: return
        syncPins(session, contactId)
        if (contact.isBot) syncBanner(session, contact) else session.banners.remove(contactId)
        saveChatMetadata(session, contactId)
    }

    /** What is known of the chat's pins and banner now goes to the screen and, sealed, into the store: the next launch may have no server to ask. */
    private suspend fun saveChatMetadata(session: TaoSession, contactId: String) {
        chats(session) { commit ->
            if (contact(contactId) != null) session.store.saveChatMetadata(contactId, TaoChatMetadata(session.pins[contactId].orEmpty(), session.banners[contactId]))
            commit.publish = true
        }
    }

    private suspend fun syncPins(session: TaoSession, contactId: String) {
        try { session.pins[contactId] = session.server.chatPins(contactId) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) { if (!metadataFailed(session, error)) session.pins.remove(contactId) }
    }

    /** Whether the server only did not answer, so that what is shown stays; a refusal (a broker without pins, a chat gone) is an answer: there are none. */
    private fun metadataFailed(session: TaoSession, error: Exception): Boolean {
        if ((error as? TaoServerException)?.isPermanent == true) return false
        session.chatMetadataDue = true
        return true
    }

    /** After a pass that got through: the open chat's pins and banner, when the last try failed; `returned` does not wait out the pause between tries. */
    private fun retryChatMetadata(session: TaoSession, returned: Boolean) {
        val open = openChatId ?: return
        val now = System.currentTimeMillis()
        if (!session.chatMetadataDue || (!returned && now - session.chatMetadataAt < CHAT_METADATA_RETRY_MS)) return
        session.chatMetadataDue = false
        session.chatMetadataAt = now
        scope.launch { syncChatMetadata(session, open) }
    }

    /** The banner decrypted like a message; a file grant in its place leaves the last one shown. */
    private suspend fun syncBanner(session: TaoSession, contact: TaoContact) {
        val id = contact.accountId
        val banner = try { session.server.chatBanner(id) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { if (!metadataFailed(session, error)) session.banners.remove(id); return }
        if (banner == null) { session.banners.remove(id); return }
        val (envelope, updatedAt) = banner
        // docs/client.md "Message authenticity": a banner is the bot's, or it is nothing.
        when (val payload = openAll(session, listOf(envelope), fromHistory = true).firstOrNull()?.payload) {
            TaoPayload.FileGrant -> Unit
            is TaoPayload.Message -> session.banners[id] = TaoBanner(payload.text, envelope.messageId, taoTimestampMillis(updatedAt))
            else -> session.banners.remove(id)
        }
    }

    /** Pin / Unpin from the message menu (docs/client-ui.md §4.7.4): not optimistic — the bar changes when the server says so. */
    suspend fun togglePin(message: TaoMessage): Unit = detached {
        val current = session ?: return@detached
        val pin = current.pins[message.contactId].orEmpty().firstOrNull { it.ref.matches(message) }
        if (pin != null) return@detached removePin(current, message.contactId, pin)
        changePin(current, message.contactId, R.string.event_pinned) {
            val added = current.server.pinMessage(message.contactId, TaoMessageRef.of(message))
            ({ pins -> pins.filterNot { it.pinId == added.pinId } + added })
        }
    }

    /** Unpin from the pinned bar: by the pin itself, so a message not loaded here can be unpinned too. */
    suspend fun unpin(contactId: String, pin: TaoPin): Unit = detached {
        val current = session ?: return@detached
        removePin(current, contactId, pin)
    }

    private suspend fun removePin(session: TaoSession, contactId: String, pin: TaoPin) = changePin(session, contactId, R.string.event_unpinned) {
        session.server.unpinMessage(contactId, pin.pinId)
        ({ pins -> pins.filterNot { it.pinId == pin.pinId } })
    }

    /** `change` asks the server and returns what that did to the pins; `done` or the failure is said, then the pins are read as the server has them. */
    private suspend fun changePin(session: TaoSession, contactId: String, done: Int, change: suspend () -> (List<TaoPin>) -> List<TaoPin>) {
        try {
            // Kept from the answer itself: the reading below may fail.
            val applied = change()
            session.pins.compute(contactId) { _, pins -> applied(pins.orEmpty()) }
            emit(appContext.getString(done))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_pin_failed, error.message ?: ""))
        }
        syncPins(session, contactId)
        saveChatMetadata(session, contactId)
    }

    /** The pinned bar's jump (docs/client-ui.md §4.7.4), its failures said in the pin's words. */
    suspend fun jumpToPin(contactId: String, pin: TaoPin) {
        when (val reveal = openChatAt(contactId, pin.ref)) {
            TaoReveal.Shown -> Unit
            TaoReveal.NotLoaded -> emit(appContext.getString(R.string.event_pin_not_loaded))
            TaoReveal.NotAvailable -> emit(appContext.getString(R.string.event_pin_not_available))
            is TaoReveal.Failed -> emit(appContext.getString(R.string.event_pin_jump_failed, reveal.reason))
        }
    }

    /**
     * A banner's button (docs/protocol.md "Bot Chat Banners"): an ordinary button reply to the bot,
     * `suppress`ed and never a bubble or a copy here — then the banner as the bot has it now.
     */
    suspend fun pressBannerButton(contactId: String, button: TaoMessageButton): Unit = detached {
        val current = session ?: return@detached
        val text = button.messageText.trim()
        val contact = chats(current) { contact(contactId) }
        if (text.isEmpty() || contact == null) return@detached
        try {
            val envelope = seal(current, contact, TaoWire.messagePayload(text, UUID.randomUUID().toString(), button = button), SUPPRESS)
            if (contactId !in current.subscribed) {
                current.server.requestSubscription(contactId)
                current.subscribed += contactId
            }
            sendAccepted(current, contactId, envelope)
            val before = current.banners[contactId]
            syncBanner(current, contact)
            // A bot answers a moment after the press reaches it: one more look if the first was too early.
            if (current.banners[contactId] == before) { delay(BANNER_RETRY_MS); syncBanner(current, contact) }
            saveChatMetadata(current, contactId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_button_failed, error.message ?: ""))
        }
    }

    /** Envelopes from this account's own chats, as the inbox or history hold them; for tests and tools. */
    internal suspend fun ingestEnvelopes(envelopes: List<RemoteEnvelope>, live: Boolean) {
        val current = session ?: return
        val opened = openAll(current, envelopes, fromHistory = !live)
        chats(current) { for ((envelope, payload, plaintext) in opened) if (payload != null) ingest(envelope, payload, live, plaintext = plaintext) }
    }

    // MARK: Message authenticity (docs/client.md)

    /** Signing keys the broker gave for accounts outside the roster, by account id. */
    private val fetchedSigningKeys = java.util.concurrent.ConcurrentHashMap<String, String>()
    /** Signers whose envelope failed the check this session; each gets one notice. */
    private val reportedUnverifiedSigners: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    /**
     * The signing keys of the envelopes' signers, by account id: this account's, the roster's, We's
     * and ones fetched before, then the broker's for the rest. A signer the broker cannot name either
     * is left out.
     */
    private suspend fun signingKeys(session: TaoSession, envelopes: List<RemoteEnvelope>): Map<String, String> {
        val signers = envelopes.map(TaoEnvelopeVerification::signer).distinct()
        val keys = HashMap<String, String>()
        withContext(engineThread) {
            for (signer in signers) {
                val known = if (signer == session.accountId) session.own.signingPublicKey
                else session.engine.contact(signer)?.signingPublicKey?.takeIf { it.isNotEmpty() }
                    ?: session.we.members.firstOrNull { it.accountId == signer }?.signingPublicKey?.takeIf { it.isNotEmpty() }
                    // A group member's pinned key (docs/group-chats.md §4.3).
                    ?: session.engine.groups.pin(signer)?.signingPublicKey?.takeIf { it.isNotEmpty() }
                    ?: fetchedSigningKeys[signer]
                // docs/client.md "Key rotation": a key that does not name its account needs the chain, which a lookup brings.
                if (known != null && !memory.keyChains.needsLookup(signer, known)) keys[signer] = known
            }
        }
        for (signer in signers) {
            if (signer in keys) continue
            try {
                val key = session.server.account(signer).signingPublicKey.takeIf { it.isNotEmpty() } ?: continue
                fetchedSigningKeys[signer] = key
                keys[signer] = key
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // No key: the policy decides what an unchecked envelope is worth.
            }
        }
        return keys
    }

    /**
     * Asks the broker about `signer` whatever key is held here. The answer's chain is registered as it is read, and only
     * when it continues the one held, so a key pinned here then verifies what the account signs with its newer one. Keys
     * that are not the held one make the roster due, which brings the contact's new encryption key and the note in its chat.
     */
    private suspend fun lookUpSigner(session: TaoSession, signer: String, held: String?): TaoEnvelopeVerification.Lookup = try {
        val key = session.server.account(signer).signingPublicKey
        if (key.isNotEmpty()) fetchedSigningKeys[signer] = key
        if (key != held) session.rosterAt = 0L
        TaoEnvelopeVerification.Lookup.ANSWERED
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        if (taoSenderIsGone(error)) TaoEnvelopeVerification.Lookup.GONE else TaoEnvelopeVerification.Lookup.UNREACHABLE
    }

    /** What the check makes of each envelope, in order, a failed one checked again after asking the broker about its signer. */
    private suspend fun checkAll(session: TaoSession, envelopes: List<RemoteEnvelope>, fromHistory: Boolean): List<TaoEnvelopeVerification.Outcome> {
        val keys = signingKeys(session, envelopes)
        fun check(envelope: RemoteEnvelope) =
            TaoEnvelopeVerification.check(envelope, keys[TaoEnvelopeVerification.signer(envelope)], memory.keyChains, fromHistory)
        return withContext(Dispatchers.Default) {
            TaoEnvelopeVerification.settle(envelopes.map { it to check(it) }, session.accountId, fromHistory,
                lookUp = { lookUpSigner(session, it, keys[it]) }, recheck = { check(it) })
        }
    }

    /**
     * The envelopes checked (docs/client.md "Message authenticity") and opened, in order. A null
     * payload stands for an envelope to acknowledge and forget — one this account cannot open, or
     * one the policy drops; an envelope the policy wants checked later is left out, so an inbox poll
     * does not acknowledge it. A failed check is a line in the Activity log and, once a session per
     * signer, a notice. `fromHistory`: a stored page, not the inbox — only there is a v1 envelope from
     * before the flag day taken (docs/protocol.md "Envelope v1, read only").
     */
    private suspend fun openAll(session: TaoSession, all: List<RemoteEnvelope>, fromHistory: Boolean): List<TaoOpened> {
        if (all.isEmpty()) return emptyList()
        // docs/client.md "Blocking and reporting": a direct envelope a blocked account signed is acknowledged and
        // dropped unopened — on the inbox, history and history-around alike; never looked up, shown or notified.
        val blocked = mutableState.value.blocked
        val (dropped, envelopes) = all.partition { TaoBlockList.drops(it, session.accountId, blocked) }
        dropped.forEach { log(appContext.getString(R.string.activity_blocked_dropped, it.messageId, taoShortAccount(TaoEnvelopeVerification.signer(it)))) }
        if (envelopes.isEmpty()) return dropped.map { TaoOpened(it, null, null) }
        val outcomes = checkAll(session, envelopes, fromHistory)
        val checked = withContext(Dispatchers.Default) {
            envelopes.zip(outcomes).map { (envelope, outcome) ->
                val plaintext = when (TaoEnvelopeVerification.disposition(outcome)) {
                    TaoEnvelopeVerification.Disposition.TAKE -> open(session, envelope)
                    TaoEnvelopeVerification.Disposition.DROP_ACKED, TaoEnvelopeVerification.Disposition.RETRY_LATER -> null
                }
                Triple(envelope, outcome, plaintext)
            }
        }
        val failed = checked.filter { it.second is TaoEnvelopeVerification.Outcome.Failed }
        if (failed.isNotEmpty()) {
            val names = withContext(engineThread) {
                failed.map { TaoEnvelopeVerification.signer(it.first) }.distinct()
                    .associateWith { session.engine.contact(it)?.displayName ?: taoShortAccount(it) }
            }
            for ((envelope, outcome, _) in failed) {
                val signer = TaoEnvelopeVerification.signer(envelope)
                val name = names[signer] ?: taoShortAccount(signer)
                log(appContext.getString(R.string.activity_envelope_unverified, envelope.messageId, name,
                    (outcome as TaoEnvelopeVerification.Outcome.Failed).reason))
                if (reportedUnverifiedSigners.add(signer)) notify(appContext.getString(R.string.event_envelope_unverified, name))
            }
        }
        // docs/client.md "Account settings": the account's own settings first, so a grant earlier in the page counts for the rest.
        applyAccountSettings(session, checked.mapNotNull { (envelope, _, opened) -> (opened?.second as? TaoPayload.Settings)?.let { envelope to it } })
        val taken = checked.mapNotNull { (envelope, outcome, opened) ->
            if (TaoEnvelopeVerification.disposition(outcome) == TaoEnvelopeVerification.Disposition.RETRY_LATER) null
            else TaoOpened(envelope, opened?.second, opened?.first)
        }
        if (dropped.isEmpty()) return taken
        // In the order they came: the inbox acknowledges and the history applies them as listed.
        val byEnvelope = (dropped.map { TaoOpened(it, null, null) } + taken).associateBy { it.envelope }
        return all.mapNotNull(byEnvelope::get)
    }

    /**
     * `tao-silence-settings` from this account to itself — never a delegate's copy — merged entry by entry
     * (docs/protocol.md "Account Settings"); anyone else's is dropped. The delegations it grants take effect at once.
     */
    private fun applyAccountSettings(session: TaoSession, settings: List<Pair<RemoteEnvelope, TaoPayload.Settings>>) {
        if (settings.isEmpty()) return
        synchronized(session) {
            var entries = session.accountSettings
            for ((envelope, payload) in settings) {
                if (envelope.senderAccountId != session.accountId || envelope.recipientAccountId != session.accountId || envelope.delegatedBy != null) continue
                entries = TaoAccountSettings.merge(entries, payload.settings, envelope.senderDeviceId)
            }
            if (entries == session.accountSettings) return
            keepAccountSettings(session, entries, session.accountSettingsPending)
        }
    }

    private fun keepAccountSettings(session: TaoSession, entries: Map<String, TaoSettingEntry>, pending: Boolean) {
        session.accountSettings = entries
        session.accountSettingsPending = pending
        session.engine.selfSyncDelegates = TaoAccountSettings.delegates(entries)
        if (!session.closed) identityStore.saveAccountSettings(session.accountId, TaoAccountSettings.encode(entries, pending, session.historyRead))
        applyLinkPreviews(session)
    }

    /** The two switches as the entries say now, for the screens; previews turned off, here or on another device, leave nothing behind. */
    private fun applyLinkPreviews(session: TaoSession) {
        if (session.closed || session !== this.session) return
        val previews = TaoAccountSettings.isOn(session.accountSettings, TaoAccountSettings.LINK_PREVIEWS)
        val youtube = TaoAccountSettings.isOn(session.accountSettings, TaoAccountSettings.YOUTUBE_IN_APP)
        mutableState.update { if (it.linkPreviews == previews && it.youtubeInApp == youtube) it else it.copy(linkPreviews = previews, youtubeInApp = youtube) }
        val wasEnabled = linkPreviews.enabled
        linkPreviews.enable(previews && session.historyRead)
        if (!previews && (wasEnabled || !linkPreviews.isEmpty())) linkPreviews.clear()
    }

    /** docs/client.md "Account settings": the history is read, so what it said of the switch and of each message is known. */
    private fun noteHistoryRead(session: TaoSession) = synchronized(session) {
        if (!session.historyRead) {
            session.historyRead = true
            keepAccountSettings(session, session.accountSettings, session.accountSettingsPending)
        }
    }

    /** Settings › Chats: Link Previews and Play YouTube in TaoS, for every device of the account (docs/client-ui.md §4.16.1). */
    suspend fun setAccountSwitch(key: String, on: Boolean): Unit = detached {
        require(key == TaoAccountSettings.LINK_PREVIEWS || key == TaoAccountSettings.YOUTUBE_IN_APP)
        val current = session ?: return@detached
        if (TaoAccountSettings.isOn(current.accountSettings, key) != on) changeAccountSetting(current, key, on)
    }

    /**
     * A person's change of the account's settings (docs/client.md "Account settings"): kept, then every entry sent to the
     * account's other devices through the outbox — a change made offline still arrives.
     */
    private suspend fun changeAccountSetting(session: TaoSession, key: String, value: Boolean) {
        val entries = synchronized(session) {
            val next = TaoAccountSettings.set(session.accountSettings, key, value, session.deviceId)
            keepAccountSettings(session, next, pending = true)
            next
        }
        queueAccountSettings(session, entries)
        flushSoon(session)
    }

    private suspend fun queueAccountSettings(session: TaoSession, entries: Map<String, TaoSettingEntry>) {
        chats(session) { commit ->
            commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), session.accountId, TaoOutboxEntry.SYNC,
                sealToSelf(session, TaoAccountSettings.payload(entries)).toString())
        } ?: return
        synchronized(session) { if (session.accountSettings == entries) keepAccountSettings(session, entries, pending = false) }
    }

    /**
     * The decrypted payload, or null for an envelope this account cannot open (it never will). The core
     * opens a v2 envelope with its header as AAD, a stored v1 one the old way (docs/protocol.md "Envelope v2").
     */
    private fun open(session: TaoSession, envelope: RemoteEnvelope): Pair<String, TaoPayload>? =
        try {
            session.identity.decryptEnvelope(with(TaoEnvelopeVerification) { envelope.toCore() }).let { it to TaoWire.decode(it) }
        } catch (_: Exception) {
            null
        }

    private fun TaoChatEngine.queueReceipts(session: TaoSession, contactId: String, ids: List<String>, commit: TaoCommit) {
        val contact = contact(contactId) ?: return
        // docs/client.md "Blocking and reporting": a blocked account gets no read receipts.
        if (ids.isEmpty() || contact.pendingKeys != null || TaoBlockList.isBlocked(contactId, session.accountId, mutableState.value.blocked)) return
        commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), contactId, TaoOutboxEntry.DIRECT,
            seal(session, contact, TaoWire.readReceipt(ids.distinct()), SUPPRESS).toString())
    }

    private suspend fun discover(session: TaoSession, accountId: String) {
        val remote = session.server.account(accountId)
        session.server.addRosterContact(accountId)
        chats(session) { upsertContact(remote.toContact()) }
        session.avatarVideosDue = true
    }

    /**
     * Fetches the video avatars the contacts and this account name and this device lacks
     * (docs/client.md): each once per digest, checked against it — a failure waits for the next
     * launch — then drops the files no one here names any more.
     */
    private suspend fun syncAvatarVideos(session: TaoSession) = avatarVideoMutex.withLock {
        val contacts = chats(session) { contacts.mapNotNull { contact -> contact.avatarVideo?.let { contact.accountId to it } } } ?: return@withLock
        val named = contacts + listOfNotNull(identityStore.profileAvatarVideo(session.accountId)?.let { session.accountId to it })
        val files = space.avatarVideos
        withContext(Dispatchers.IO) {
            for ((accountId, video) in named) {
                if (files.has(video) || video.sha256 in session.avatarVideoFailures || session.closed) continue
                try { files.store(video, session.server.avatarVideo(accountId, video)) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) {
                    session.avatarVideoFailures += video.sha256
                    log(appContext.getString(R.string.activity_avatar_video_failed, error.message ?: error.javaClass.simpleName))
                }
            }
            if (session === this@TaoRepository.session) files.retain(named.mapTo(HashSet()) { it.second.sha256 })
        }
    }

    /**
     * A contact's video avatar for a tap on its small avatar (TaoAvatarTaps): fetched now when this
     * device lacks it — a tap tries again after a failure. True once its file is here.
     */
    suspend fun fetchAvatarVideo(accountId: String, video: TaoAvatarVideo): Boolean {
        val current = session ?: return false
        val files = space.avatarVideos
        if (files.has(video)) return true
        return avatarVideoMutex.withLock {
            if (files.has(video)) return@withLock true
            try {
                withContext(Dispatchers.IO) { files.store(video, current.server.avatarVideo(accountId, video)) }
                current.avatarVideoFailures -= video.sha256
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                log(appContext.getString(R.string.activity_avatar_video_failed, error.message ?: error.javaClass.simpleName))
                false
            }
        }
    }

    // MARK: Sending

    /** `replyToId`: the message the composer quotes (docs/client.md "Replies"). */
    suspend fun sendMessage(text: String, replyToId: String? = null, noLinkPreview: Boolean = false): Unit = detached { sendMessageNow(text, replyToId, noLinkPreview) }

    private suspend fun sendMessageNow(text: String, replyToId: String?, noLinkPreview: Boolean) {
        val current = session ?: return
        val contactId = openChatId ?: return
        val threadRootId = openThreadRootId
        send(contactId, text, emptyList(), threadRootId = threadRootId, replyTo = replySnapshot(current, contactId, threadRootId, replyToId),
            noLinkPreview = noLinkPreview)
    }

    /**
     * A location (docs/protocol.md "Locations") into the open chat or thread, like any message: the
     * point, and its fallback line in this phone's language for clients and bots that do not read it.
     */
    suspend fun sendLocation(location: TaoLocation, recipientAccountId: String? = openChatId, replyToId: String? = null): Unit = detached {
        val current = session ?: return@detached
        val contactId = recipientAccountId ?: return@detached
        val point = location.forwarded()
        val threadRootId = openThreadRootId.takeIf { contactId == openChatId }
        send(contactId, locationText(point), emptyList(), threadRootId = threadRootId, location = point,
            replyTo = replySnapshot(current, contactId, threadRootId, replyToId))
    }

    private fun locationText(location: TaoLocation) =
        location.fallbackText(appContext.getString(R.string.live_fallback)) { appContext.getString(R.string.location_accuracy, it) }

    // MARK: Live locations (docs/protocol.md "Live locations", docs/client.md "Live locations")

    /** The live locations this phone shares, and the foreground service that keeps them going. */
    val liveSharing = TaoLiveSharing(space, this)

    /** A live location goes to a direct chat with a person or a bot only: not Saved Messages, not We, not a thread. */
    fun canShareLiveLocation(contactId: String?): Boolean {
        val current = session ?: return false
        return contactId != null && !taoIsSharedChat(contactId) && contactId != current.accountId
    }

    /** Starts sharing this phone's position with `contactId` for `periodMs`: the start goes as a location message, the service sends the moves. */
    suspend fun startLiveLocation(location: TaoLocation, periodMs: Long, contactId: String, contactName: String): Unit = detached {
        if (!canShareLiveLocation(contactId)) return@detached
        val until = (location.capturedAt ?: System.currentTimeMillis()) + periodMs
        val start = location.forwarded().copy(live = TaoLiveLocation(until), headingDeg = location.headingDeg, speedMps = location.speedMps)
        val clientMessageId = UUID.randomUUID().toString()
        send(contactId, locationText(start), emptyList(), threadRootId = null, clientMessageId = clientMessageId, location = start)
        liveSharing.start(TaoLiveShare(contactId, contactName, clientMessageId, until), start)
    }

    /** The account's own share in a chat that is live now, whichever device runs it. */
    suspend fun ownLiveLocation(contactId: String): TaoMessage? {
        val current = session ?: return null
        return chats(current) { ownLiveLocation(contactId) }
    }

    /**
     * **Stop Sharing** on a card or the chat bar: this phone stops its own share; one another device runs
     * is ended from here with a `stopped` to the peer and to this account's other devices.
     */
    suspend fun stopLiveLocation(message: TaoMessage): Unit = detached {
        val location = message.location ?: return@detached
        if (!message.outgoing || !location.isLive()) return@detached
        if (liveSharing.isSharing(message.messageId)) return@detached liveSharing.stop(message.messageId)
        queueLiveLocationStop(message.contactId, message.messageId, (location.live?.seq ?: 0) + 1, null)
    }

    /**
     * One move of a share this phone runs, sent at once and never queued: on a failure the next one carries a
     * newer point (docs/client.md "Live locations"). The own card moves with it. False when it did not go.
     */
    internal suspend fun sendLiveLocationUpdate(contactId: String, target: String, seq: Long, point: TaoLocation): Boolean = detached {
        val current = session ?: return@detached false
        val update = TaoLocationUpdate(target, seq, false, point)
        val envelope = chats(current) { commit ->
            applyLiveLocation(contactId, update, current.accountId)
            commit.publish = true
            val contact = contact(contactId) ?: return@chats null
            if (contact.pendingKeys != null) return@chats null
            seal(current, contact, update.toJson(), SUPPRESS)
        } ?: return@detached false
        try { sendAccepted(current, contactId, envelope); true } catch (_: Exception) { false }
    }

    /** The stop of a share, through the outbox like a reaction — to the peer, then a self-sync copy — and on this phone's card. */
    internal suspend fun queueLiveLocationStop(contactId: String, target: String, seq: Long, point: TaoLocation?) {
        val current = session ?: return
        val update = TaoLocationUpdate(target, seq, true, point)
        chats(current) { commit ->
            applyLiveLocation(contactId, update, current.accountId)
            queueUpdate(current, contactId, update.toJson(), commit)
        }
        flushSoon(current)
    }

    /**
     * The styles maps are drawn with (docs/protocol.md "Maps"), when the server has them: asked once
     * a day, an hour after it had none, a minute after it could not say. Never logged — they may carry a key.
     */
    suspend fun mapStyles(): TaoMapStyles? {
        val current = session ?: return null
        if (System.currentTimeMillis() < current.mapStylesDue) return current.mapStyles
        return current.mapStylesMutex.withLock {
            val now = System.currentTimeMillis()
            if (now < current.mapStylesDue) return@withLock current.mapStyles
            try {
                current.mapStyles = if ("maps" in current.server.miniAppCapabilities()) current.server.mapsConfig() else null
                current.mapStylesDue = now + if (current.mapStyles == null) MAP_ABSENT_MS else MAP_STYLES_MS
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Styles are never kept past their day, even when the server cannot be asked.
                current.mapStyles = null
                current.mapStylesDue = now + MAP_RETRY_MS
            }
            current.mapStyles
        }
    }

    /** The map styles already at hand, without asking: a card drawn again shows its map at once. */
    fun mapStylesNow(): TaoMapStyles? = session?.takeIf { System.currentTimeMillis() < it.mapStylesDue }?.mapStyles

    /**
     * A We message (docs/client.md "We", protocol "Message features in We"): one payload — text,
     * files uploaded once as We files, a thread reply, a forward, a contact card — sealed and signed
     * for every member on the list, our own account included, all of it queued as one outbox entry
     * so that a retry sends the very same copies.
     */
    private suspend fun sendWe(
        text: String,
        attachments: List<TaoAttachment> = emptyList(),
        threadRootId: String? = null,
        forwardedFrom: TaoForwardOrigin? = null,
        contactCard: TaoContactCard? = null,
        clientMessageId: String = UUID.randomUUID().toString(),
        location: TaoLocation? = null,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false
    ): Boolean {
        val current = session ?: return false
        val clean = text.trim()
        if (clean.isEmpty() && attachments.isEmpty() && contactCard == null && location == null) return false
        val we = current.we
        if (!we.member) {
            emit(appContext.getString(R.string.we_not_member))
            return false
        }
        // docs/client.md "We's signed member list": never on the broker's word once a signed list was refused.
        if (we.sendingStopped) {
            emit(appContext.getString(R.string.we_not_signed))
            return false
        }
        val payload = TaoWire.weMessagePayload(clean, clientMessageId, attachments, threadRootId, forwardedFrom, contactCard, location, replyTo, noLinkPreview)
        // docs/client.md "We's signed member list": no signed list applied yet — the message waits in the outbox, sealed once one is.
        val unknown = we.membershipUnknown(current.weSigned)
        // docs/group-chats.md §4.2: to the keys pinned here; a member whose key is held aside gets no copy.
        val (targets, revision) = if (unknown) emptyList<TaoWeMember>() to null
            else chats(current) { taoWeSealTargets(we.sealable(current.weSigned), current.accountId) { keysOf(it) } to groups.weChatRevision() } ?: return false
        val copies = if (unknown) emptyList() else withContext(Dispatchers.Default) { sealWe(current, targets, payload, announce = true, revision) }
        val own = copies.firstOrNull { it.getString("recipient_account_id") == current.accountId }
        chats(current) { commit ->
            if (contact(TaoWe.CHAT_ID) == null) upsertContact(TaoWe.contact())
            if (message(TaoWe.CHAT_ID, clientMessageId) == null) {
                addOutgoing(TaoMessage(clientMessageId, TaoWe.CHAT_ID, clean, System.currentTimeMillis(), null, true, "pending",
                    attachments = attachments, transportMessageId = own?.getString("message_id"), threadRootId = threadRootId,
                    forwardedFrom = forwardedFrom, contactCard = contactCard, location = location, replyTo = replyTo, noLinkPreview = noLinkPreview))
            } else {
                requeue(TaoWe.CHAT_ID, clientMessageId, attachments)
            }
            commit.queued += TaoOutboxEntry(clientMessageId, TaoWe.CHAT_ID, TaoOutboxEntry.WE, taoWeOutboxCopies(JSONArray(copies)), payload.toString(), clean)
        } ?: return false
        if (unknown) emit(appContext.getString(R.string.we_membership_unknown))
        flushSoon(current)
        return true
    }

    /**
     * One copy per member: ours never announced, the others' with no preview (docs/protocol.md
     * "We") — and none of them announced for a reaction, an edit or a tombstone (`announce` false).
     */
    /** We members whose keys are their own (docs/client.md "Key pinning and the safety code"): a copy is never sealed to a key that fails its bundle check. */
    private val reportedUntrustedWeMembers = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private fun trustedWeMembers(members: List<TaoWeMember>): List<TaoWeMember> = members.filter { member ->
        val outcome = TaoKeyCheck.core(memory.keyChains).check(member.accountId, member.signingPublicKey, member.encryptionPublicKey, member.keyBundle)
        val trusted = outcome == TaoKeyCheck.Outcome.VERIFIED || outcome == TaoKeyCheck.Outcome.UNBOUND || member.signingPublicKey.isEmpty()
        if (!trusted && reportedUntrustedWeMembers.add(member.accountId)) {
            log(appContext.getString(R.string.activity_we_member_keys_refused, member.displayName ?: taoShortAccount(member.accountId)))
        }
        trusted
    }

    /**
     * `revision`: We's applied signed list, which every copy names (docs/protocol.md "The chat's revision in a payload");
     * none before the first.
     */
    private fun sealWe(session: TaoSession, members: List<TaoWeMember>, unstamped: JSONObject, announce: Boolean, revision: ChatRevision?): List<JSONObject> {
        val payload = TaoWire.stamped(unstamped, revision)
        val plaintext = payload.toString()
        // docs/client.md "Frozen accounts": a frozen member gets no copy — the broker would refuse it.
        return trustedWeMembers(members).filterNot { it.frozen }.map { member ->
            // docs/protocol.md "Envelope v2": every copy names We, signed and in the AAD.
            if (member.accountId == session.accountId) sealToSelf(session, payload, plaintext, chatId = TaoWe.CHAT_ID)
            else envelope(session, member.accountId, member.encryptionPublicKey, payload, if (announce) "notify" else SUPPRESS,
                plaintext = plaintext, chatId = TaoWe.CHAT_ID)
        }
    }

    /**
     * Send for a composer with something in its tray (docs/client.md "Attachments"): the messages
     * [taoStagedMessages] makes of it, `text` the field's. The whole of it is the repository's — the
     * videos prepared, the files uploaded, the composer emptied of what went — so leaving the chat or
     * turning the phone neither stops it nor leaves a tray behind that would send it again; a second
     * Send while one runs does nothing. What does not go stays in the composer, and the reason is said
     * over it ([composerSends]).
     */
    suspend fun sendComposer(contactId: String, threadRootId: String?, text: String, noLinkPreview: Boolean = false): Unit = detached {
        val current = session ?: return@detached
        val key = TaoComposerKey(contactId, threadRootId)
        if (!current.sending.add(key)) return@detached
        updateSend(current, key) { TaoComposerSend(sending = true) }
        try {
            sendComposerNow(current, key, text, noLinkPreview)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: TaoServerUnreachable) {
            sendFailed(current, key, appContext.getString(R.string.files_kept_offline))
        } catch (error: Exception) {
            sendFailed(current, key, appContext.getString(R.string.file_send_failed, taoFailureText(error)))
        } finally {
            current.sending -= key
            updateSend(current, key) { it.copy(sending = false, preparing = null) }
        }
    }

    private suspend fun sendComposerNow(session: TaoSession, key: TaoComposerKey, text: String, noLinkPreview: Boolean) {
        for (message in taoStagedMessages(composer(key.contactId, key.threadRootId).staged, text)) {
            check(session === this.session) { "Account changed while preparing attachment" }
            val replyToId = composer(key.contactId, key.threadRootId).replyToId
            val outgoing = mutableListOf<TaoOutgoingFile>()
            val queued = try {
                message.files.forEach { outgoing += outgoingFile(session, key, it) }
                sendFilesNow(outgoing, message.text, key.contactId, key.threadRootId, voiceFallback = message.files.singleOrNull()?.recording == true, replyToId,
                    noLinkPreview = noLinkPreview && message.text.isNotBlank())
            } finally { outgoing.forEach { it.release() } }
            if (!queued) return
            settleComposer(session, key) { it.afterSending(message.files, message.text, replyToId) }
            if (message.text.isNotBlank()) linkPreviews.forgetRemoval(key)
            message.files.forEach { TaoCameraPhotos.discard(appContext, it) }
        }
    }

    /**
     * One staged file on its way out. A video goes as the MP4 made of it (docs/protocol.md "Video
     * attachments"), each in its turn, whatever its size — a big one in parts; one that cannot be made
     * goes as the file it is.
     */
    private suspend fun outgoingFile(session: TaoSession, key: TaoComposerKey, file: TaoPickedFile): TaoOutgoingFile {
        if (file.recording) return TaoOutgoingFile.recording(space.keptRecordings, file)
        if (!file.mimeType.startsWith("video/")) return TaoOutgoingFile.picked(appContext, file)
        fun progress(percent: Int?) = updateSend(session, key) { it.copy(preparing = percent?.let { TaoVideoProgress(file.uri, it) }) }
        return try {
            progress(0)
            TaoOutgoingFile.video(TaoVideos.prepare(appContext, file, ::progress))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.video_sent_as_file, error.message.orEmpty()))
            TaoOutgoingFile.picked(appContext, file)
        } finally { progress(null) }
    }

    /**
     * A voice note just recorded, into a chat or a thread. A short one that cannot be uploaded goes
     * inside its message through the outbox ([TaoInlineLimit.VOICE_FALLBACK]). One that cannot go
     * either way is not lost: it waits in that composer's tray, sealed, and Send tries it again.
     * Returns why it was kept there, or null when it is on its way. The bytes are copied first: the
     * caller may wipe its own array while the upload still runs.
     */
    suspend fun sendVoiceNote(contactId: String, threadRootId: String?, audio: ByteArray, replyToId: String? = null): String? {
        val owned = audio.copyOf()
        return detached { try { sendVoiceNoteNow(TaoComposerKey(contactId, threadRootId), owned, replyToId) } finally { owned.fill(0) } }
    }

    private suspend fun sendVoiceNoteNow(key: TaoComposerKey, audio: ByteArray, replyToId: String?): String? {
        val current = session ?: error("Import your Tao account first.")
        val filename = "voice-${taoFileTimestamp()}.m4a"
        val reason = try {
            val file = TaoOutgoingFile(TaoAttachment("audio", filename, VOICE_MIME_TYPE), { audio.copyOf() })
            if (sendFilesNow(listOf(file), "", key.contactId, key.threadRootId, voiceFallback = true, replyToId)) return null
            null // Refused here, and already said.
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            taoFailureText(error)
        }
        val kept = withContext(Dispatchers.IO) { space.keptRecordings.keep(audio, filename, VOICE_MIME_TYPE) }
        settleComposer(current, key) { it.keepRecording(kept, replyToId) }
        val said = if (reason == null) appContext.getString(R.string.voice_kept) else appContext.getString(R.string.voice_kept_reason, reason)
        sendFailed(current, key, said)
        return said
    }

    /** How a file for `contactId` goes, by what the broker lists now ([taoFileRoute]). */
    private suspend fun fileRoute(session: TaoSession, contactId: String): TaoFileRoute = taoFileRoute(contactId) { session.server.miniAppCapabilities() }

    /** [fileRoute] for a file with no way around a broker that did not answer. */
    private suspend fun fileUploadMode(session: TaoSession, contactId: String): TaoFileUploadMode? = when (val route = fileRoute(session, contactId)) {
        is TaoFileRoute.Upload -> route.mode
        TaoFileRoute.Inline -> null
        is TaoFileRoute.Unknown -> throw TaoServerUnreachable(appContext.getString(R.string.server_unreachable), route.cause)
    }

    /**
     * One message carrying every file of `files`, in their order (docs/protocol.md `attachments`),
     * `text` its caption. Each file's `template` is its attachment as it goes out but for its bytes,
     * which become its blob, or its `data` without `encrypted-files`. The files go up one after
     * another, so only one of them is in memory at a time, and its bytes are wiped before the next is
     * read. A file that cannot be read or uploaded fails the whole message, and nothing is sent.
     * `voiceFallback`: a voice note no longer than [TaoInlineLimit.VOICE_FALLBACK] goes inside the
     * message when it cannot be uploaded. Returns [send]'s answer.
     */
    private suspend fun sendFilesNow(files: List<TaoOutgoingFile>, text: String, contactId: String, threadRootId: String?,
                                     voiceFallback: Boolean, replyToId: String?, noLinkPreview: Boolean = false): Boolean = coroutineScope {
        val current = session ?: error("Import your Tao account first.")
        val server = current.server
        // No answer from the broker: only a short voice note has another way, inside its message through the outbox.
        var unreachable: TaoServerUnreachable? = null
        val uploadMode = if (files.isEmpty()) null else try { fileUploadMode(current, contactId) } catch (error: TaoServerUnreachable) {
            if (!voiceFallback) throw error
            unreachable = error
            null
        }
        var inlineRoom = if (unreachable == null) TaoInlineLimit.WITHOUT_ENCRYPTED_FILES else TaoInlineLimit.VOICE_FALLBACK
        val uploaded = files.map { file ->
            val template = file.template
            val stream = file.stream
            if (uploadMode != null && stream != null && template.kind != "audio") {
                // Read a part at a time as it goes up: a file of any size, never whole in memory (docs/protocol.md "Big files in parts").
                val blob = withContext(Dispatchers.IO) {
                    val (input, size) = stream()
                    input.use { server.uploadFile(contactId, it, size, uploadMode) { blob, ciphertext -> blobCache(current.serverUrl, current.accountId).put(blob, ciphertext, verified = true) } }
                }
                return@map template.copy(blob = blob) to null
            }
            val bytes = file.read()
            try {
                // A voice note goes with its transcript (docs/protocol.md: an audio attachment's `description`), made
                // on the phone while it uploads, as iOS makes it before sending. It works on its own copy.
                val transcript = if (template.kind == "audio") bytes.copyOf().let { audio -> async { transcribe(audio) } } else null
                val attachment = if (uploadMode == null) {
                    inlineRoom -= bytes.size
                    if (inlineRoom < 0) throw unreachable ?: TaoInlineTooLarge(appContext.getString(R.string.inline_too_large))
                    template.copy(data = TaoBlobCrypto.encode(bytes))
                } else try {
                    // What we send we can show and play again without downloading it back. A We file goes up once, for every member.
                    val blob = withContext(Dispatchers.IO) {
                        server.uploadFile(contactId, bytes, uploadMode) { blob, ciphertext -> blobCache(current.serverUrl, current.accountId).put(blob, ciphertext, verified = true) }
                    }
                    template.copy(blob = blob)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    if (!voiceFallback || bytes.size > TaoInlineLimit.VOICE_FALLBACK) throw error
                    template.copy(data = TaoBlobCrypto.encode(bytes))
                }
                attachment to transcript
            } finally { bytes.fill(0) }
        }
        val attachments = uploaded.map { (attachment, transcript) -> attachment.copy(description = transcript?.await() ?: attachment.description) }
        check(session === current) { "Account changed while preparing attachment" }
        send(contactId, text, attachments, threadRootId, replyTo = replySnapshot(current, contactId, threadRootId, replyToId), noLinkPreview = noLinkPreview)
    }

    /**
     * A copy of `message` in another chat (docs/client-ui.md G-21): an ordinary message that names
     * its first author in `forwarded_from`, never in a thread. Its files are fetched and uploaded
     * again for the new recipient — or as We files — who could not open the original's.
     */
    suspend fun forwardMessage(message: TaoMessage, contactId: String): Unit = detached { forwardMessageNow(message, contactId) }

    private suspend fun forwardMessageNow(message: TaoMessage, contactId: String) {
        val current = session ?: return
        if (!taoCanForward(message)) return
        val (contact, origin) = chats(current) { contact(contactId) to forwardOrigin(current, message) } ?: return
        if (contact == null && contactId != TaoWe.CHAT_ID) return
        if (contactId == TaoWe.CHAT_ID && !current.we.member) return emit(appContext.getString(R.string.we_not_member))
        if (TaoGroups.isGroupId(contactId) && !groupWritable(current, contactId)) return emit(appContext.getString(R.string.group_read_only))
        try {
            val uploadMode = if (message.attachments.isEmpty()) null else fileUploadMode(current, contactId)
            var inlineRoom = TaoInlineLimit.WITHOUT_ENCRYPTED_FILES
            val attachments = message.attachments.map { attachment ->
                if (uploadMode != null && attachment.blob?.parts != null) {
                    // A file in parts goes through a file on disk, a part at a time both ways.
                    val plain = attachmentOpenFile(message, attachment)
                    return@map try {
                        attachment.copy(data = "", storedSize = null, blob = withContext(Dispatchers.IO) {
                            plain.inputStream().use { input ->
                                current.server.uploadFile(contactId, input, plain.length(), uploadMode) { blob, ciphertext -> blobCache(current.serverUrl, current.accountId).put(blob, ciphertext, verified = true) }
                            }
                        })
                    } finally { plain.parentFile?.deleteRecursively() }
                }
                val bytes = attachmentBytes(message, attachment)
                try {
                    if (uploadMode == null) {
                        inlineRoom -= bytes.size
                        if (inlineRoom < 0) throw TaoInlineTooLarge(appContext.getString(R.string.inline_too_large))
                        attachment.copy(data = TaoBlobCrypto.encode(bytes), blob = null, storedSize = null)
                    }
                    else attachment.copy(data = "", storedSize = null, blob = withContext(Dispatchers.IO) {
                        current.server.uploadFile(contactId, bytes, uploadMode) { blob, ciphertext -> blobCache(current.serverUrl, current.accountId).put(blob, ciphertext, verified = true) }
                    })
                } finally { bytes.fill(0) }
            }
            check(session === current) { "Account changed while forwarding" }
            // A location's fallback line is said again in this phone's words: it goes from us now. A live one goes as its point.
            val location = message.location?.forwarded()
            send(contactId, location?.let(::locationText) ?: message.text, attachments, threadRootId = null, forwardedFrom = origin,
                contactCard = message.contactCard, location = location, noLinkPreview = message.noLinkPreview)
            emit(appContext.getString(R.string.event_forwarded, chatName(contactId, contact)))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_forward_failed, error.message ?: ""))
        }
    }

    /** What a toast calls a chat: Saved Messages in this language, We by its name, a contact by theirs. */
    private fun chatName(contactId: String, contact: TaoContact?): String = when {
        contactId == TaoWe.CHAT_ID -> TaoWe.NAME
        contact?.kind == "system" -> appContext.getString(R.string.saved_messages)
        else -> contact?.displayName ?: taoShortAccount(contactId)
    }

    /**
     * Who a copy names: a copy of a copy keeps the first author; otherwise the writer, by this
     * device's name for them — in We the member who wrote it.
     */
    private fun TaoChatEngine.forwardOrigin(session: TaoSession, message: TaoMessage): TaoForwardOrigin? {
        message.forwardedFrom?.let { return it }
        if (message.outgoing) return TaoForwardOrigin(session.accountId,
            identityStore.profileName(session.accountId)?.takeIf(String::isNotBlank) ?: taoShortAccount(session.accountId))
        message.authorId?.let { author ->
            return TaoForwardOrigin(author, groupAuthorNames(session)[author] ?: taoShortAccount(author))
        }
        return contact(message.contactId)?.let { TaoForwardOrigin(it.accountId, it.displayName) }
    }

    /** A bot button (docs/client-ui.md §4.8.8): the chat shows `chatText`, the bot receives `messageText`. */
    suspend fun pressButton(message: TaoMessage, button: TaoMessageButton): Unit = detached { pressButtonNow(message, button) }

    private suspend fun pressButtonNow(message: TaoMessage, button: TaoMessageButton) {
        val current = session ?: return
        if (button.chatText.isBlank() || button.messageText.isBlank()) return
        val spent = chats(current) { useButtons(message.contactId, message.messageId) } ?: false
        if (!spent) return
        send(message.contactId, button.messageText.trim(), emptyList(), message.threadRootId, button = button, shownText = button.chatText.trim())
    }

    /** Queues a message; false when it was refused here, which was said, or its chat or account is gone. */
    private suspend fun send(
        contactId: String,
        text: String,
        attachments: List<TaoAttachment>,
        threadRootId: String?,
        button: TaoMessageButton? = null,
        shownText: String? = null,
        clientMessageId: String = UUID.randomUUID().toString(),
        forwardedFrom: TaoForwardOrigin? = null,
        contactCard: TaoContactCard? = null,
        location: TaoLocation? = null,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false,
        call: TaoCallRecord? = null
    ): Boolean {
        // We goes by its own route, with no buttons (docs/client.md "We"); a group by its own too.
        if (contactId == TaoWe.CHAT_ID) return sendWe(text, attachments, threadRootId, forwardedFrom, contactCard, clientMessageId, location, replyTo, noLinkPreview)
        if (TaoGroups.isGroupId(contactId)) return sendGroup(contactId, text, attachments, threadRootId, forwardedFrom, contactCard, clientMessageId, location, replyTo, noLinkPreview)
        val current = session ?: return false
        val clean = text.trim()
        if (clean.isEmpty() && attachments.isEmpty() && contactCard == null && location == null) return false
        val queued = chats(current) { commit ->
            val contact = contact(contactId) ?: return@chats false
            // docs/client.md "Key pinning and the safety code": nothing is sealed to a key held aside.
            if (contact.pendingKeys != null) {
                notify(appContext.getString(if (contact.pendingKeys.unsigned) R.string.key_unsigned_footnote else R.string.event_key_changed_paused, contact.displayName))
                return@chats false
            }
            val saved = contactId == current.accountId
            val payload = TaoWire.messagePayload(clean, clientMessageId, attachments, threadRootId, button, forwardedFrom,
                syncRecipientAccountId = if (saved) current.accountId else null, contact = contactCard, location = location, replyTo = replyTo, noLinkPreview = noLinkPreview,
                call = call)
            if (!saved) introduceIfNeeded(current, contact, commit)
            // No push_preview (docs/protocol.md "What a push carries"): the receiver writes its notification itself.
            val envelope = seal(current, contact, payload,
                if (saved) SUPPRESS else call?.let { if (it.isMissedByCallee) "notify" else SUPPRESS })
            if (message(contactId, clientMessageId) == null) {
                addOutgoing(TaoMessage(clientMessageId, contactId, shownText ?: clean, System.currentTimeMillis(), null, true, "pending",
                    attachments = attachments, transportMessageId = envelope.getString("message_id"), threadRootId = threadRootId,
                    forwardedFrom = forwardedFrom, contactCard = contactCard, location = location, replyTo = replyTo, noLinkPreview = noLinkPreview,
                    call = call))
            } else {
                requeue(contactId, clientMessageId, attachments)
            }
            commit.queued += TaoOutboxEntry(clientMessageId, contactId, if (saved) TaoOutboxEntry.SAVED else TaoOutboxEntry.MESSAGE,
                envelope.toString(), payload.toString(), shownText ?: clean)
            true
        } ?: false
        if (queued) flushSoon(current)
        return queued
    }

    /** A message the broker refused, sent again under its own id. */
    suspend fun retry(message: TaoMessage): Unit = detached { retryNow(message) }

    private suspend fun retryNow(message: TaoMessage) {
        val current = session ?: return
        if (!message.outgoing || message.status != "failed") return
        // Memory holds only a marker for inline bytes: the message goes again with what the store kept.
        val stored = if (message.attachments.none(TaoAttachment::isStoredInline)) message.attachments
            else withContext(engineThread) { current.store.attachments(message.contactId, message.messageId) }
        val attachments = try { withoutLargeInline(current, message.contactId, stored) } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return emit(appContext.getString(R.string.file_send_failed, taoFailureText(error)))
        }
        send(message.contactId, message.call?.fallbackText ?: message.text, attachments, message.threadRootId, clientMessageId = message.messageId,
            forwardedFrom = message.forwardedFrom, contactCard = message.contactCard, location = message.location, replyTo = message.replyTo,
            noLinkPreview = message.noLinkPreview, call = message.call)
    }

    /**
     * `attachments` for another try: bytes inside the message past what may go there now (a version
     * without [TaoInlineLimit] put files of any size in it) are uploaded, where the broker takes files.
     */
    private suspend fun withoutLargeInline(session: TaoSession, contactId: String, attachments: List<TaoAttachment>): List<TaoAttachment> {
        // Four characters of base64 are three bytes.
        fun inlineBytes(attachment: TaoAttachment) = if (attachment.blob == null) attachment.data.length / 4L * 3 else 0L
        val total = attachments.sumOf(::inlineBytes)
        if (total <= TaoInlineLimit.VOICE_FALLBACK) return attachments
        val mode = fileUploadMode(session, contactId)
        if (mode == null) {
            if (total > TaoInlineLimit.WITHOUT_ENCRYPTED_FILES) throw TaoInlineTooLarge(appContext.getString(R.string.inline_too_large))
            return attachments
        }
        return attachments.map { attachment ->
            if (inlineBytes(attachment) == 0L) return@map attachment
            withContext(Dispatchers.IO) {
                val bytes = TaoBlobCrypto.decode(attachment.data)
                try {
                    attachment.copy(data = "", storedSize = null, blob = session.server.uploadFile(contactId, bytes, mode) { blob, ciphertext ->
                        blobCache(session.serverUrl, session.accountId).put(blob, ciphertext, verified = true)
                    })
                } finally { bytes.fill(0) }
            }
        }
    }

    /**
     * A person learns our name and picture before our first message (docs/protocol.md IAM), as
     * the Mac does: once per contact, and again when the profile changes.
     */
    private fun TaoChatEngine.introduceIfNeeded(session: TaoSession, contact: TaoContact, commit: TaoCommit) {
        if (contact.kind != "person" || contact.iamSent || contact.pendingKeys != null) return
        val name = identityStore.profileName(session.accountId)?.takeIf(String::isNotBlank) ?: return
        val iam = TaoWire.iam(name, identityStore.profileAvatar(session.accountId), identityStore.profileAvatarVideo(session.accountId))
        commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), contact.accountId, TaoOutboxEntry.DIRECT,
            seal(session, contact, iam, SUPPRESS).toString())
        markIamSent(contact.accountId)
    }

    suspend fun toggleReaction(message: TaoMessage, emoji: String): Unit = detached { toggleReactionNow(message, emoji) }

    private suspend fun toggleReactionNow(message: TaoMessage, emoji: String) {
        val current = session ?: return
        // We read-only, once out of it, and a group one cannot write to: nothing goes there.
        if (message.contactId == TaoWe.CHAT_ID && !current.we.member) return
        if (TaoGroups.isGroupId(message.contactId) && !groupWritable(current, message.contactId)) return
        // docs/client.md "Blocking and reporting": no reaction goes to a blocked account.
        if (TaoBlockList.isBlocked(message.contactId, current.accountId, mutableState.value.blocked)) return
        chats(current) { commit ->
            // docs/protocol.md: kept here by the same reacted_at it is sent with.
            val now = System.currentTimeMillis()
            val add = toggleReaction(message.contactId, message.messageId, emoji, now) ?: return@chats
            queueUpdate(current, message.contactId, TaoWire.reaction(message.messageId, emoji, add, now = now), commit)
        }
        flushSoon(current)
    }

    suspend fun editMessage(message: TaoMessage, text: String): Unit = detached { editMessageNow(message, text) }

    private suspend fun editMessageNow(message: TaoMessage, text: String) {
        val current = session ?: return
        val clean = text.trim()
        if (!message.outgoing || clean.isEmpty() || clean == message.text) return
        chats(current) { commit ->
            // docs/protocol.md: kept here by the same edited_at it is sent with.
            val now = System.currentTimeMillis()
            queueUpdate(current, message.contactId, TaoWire.edit(message.messageId, clean, now = now), commit) ?: return@chats
            editOwnMessage(message.contactId, message.messageId, clean, now)
        }
        flushSoon(current)
    }

    /**
     * Delete… (docs/client.md "Deleting Messages"): for both sides, always — a thread's root with the
     * whole thread. The messages go from here at once; a send the broker never took is only taken back
     * out of the outbox. The rest queue the tombstone, naming the root and the replies known here, and
     * the broker's deletion, which retry until the broker accepts them.
     */
    suspend fun deleteMessage(message: TaoMessage): Unit = detached { deleteMessageNow(message) }

    private suspend fun deleteMessageNow(message: TaoMessage) {
        val current = session ?: return
        val contactId = message.contactId
        chats(current) { commit ->
            val target = message(contactId, message.messageId) ?: return@chats
            // In We only one's own, and only while one is in it; in a group only one's own, while one is a member.
            if (contactId == TaoWe.CHAT_ID && (!target.outgoing || !current.we.member)) return@chats
            if (TaoGroups.isGroupId(contactId) && (!target.outgoing || groups.record(contactId)?.let { it.member && !it.left } != true)) return@chats
            // A deleted live location of this phone's own ends its share (docs/client.md "Live locations").
            if (liveSharing.isSharing(target.messageId)) liveSharing.stoppedElsewhere(target.messageId)
            val (unsent, sent) = deleteMessages(contactId, listOf(target.messageId)).partition { it.outgoing && it.status != "sent" }
            unsent.forEach { commit.sent += it.messageId }
            if (sent.isNotEmpty()) queueDeletion(current, contactId, sent, commit)
        }
        flushSoon(current)
    }

    /**
     * The two halves of a deletion, queued behind whatever the chat still has to send: the tombstone
     * — to the contact with its self-sync copy to follow, only that copy in Saved Messages, a copy
     * for every member in We — then `POST /v1/messages/delete` for the copies the broker keeps.
     */
    private fun TaoChatEngine.queueDeletion(session: TaoSession, contactId: String, targets: List<TaoMessage>, commit: TaoCommit) {
        targets.chunked(TaoWire.MAX_DELETE_TARGETS).forEach { chunk ->
            queueUpdate(session, contactId, TaoWire.delete(chunk.map { it.messageId }), commit) ?: return
            // In We a chunk of only other members' replies leaves the broker nothing to be asked: our root's thread takes them.
            val request = taoDeleteRequest(contactId, chunk).takeIf { it.length() > 1 } ?: return@forEach
            commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), contactId, TaoOutboxEntry.DELETE, request.toString())
        }
    }

    /** docs/client.md "Blocking and reporting": the members of We or a group this update is not sealed for. */
    private fun blockedSkips(session: TaoSession, payload: JSONObject?): Set<String> =
        TaoBlockList.skipsOf(payload?.optString("kind"), session.accountId, mutableState.value.blocked)

    /**
     * A reaction, an edit or a tombstone: to the contact with its self-sync copy to follow; in Saved
     * Messages only the copy, which is what every device of the account reads; in We a copy for
     * every member, none of them announced (docs/protocol.md "Message features in We").
     */
    private fun TaoChatEngine.queueUpdate(session: TaoSession, contactId: String, payload: JSONObject, commit: TaoCommit): TaoOutboxEntry? {
        val contact = contact(contactId) ?: return null
        if (TaoGroups.isGroupId(contactId)) return queueGroupUpdate(session, contactId, payload, commit)
        val entry = when (contactId) {
            TaoWe.CHAT_ID -> {
                val we = session.we.takeIf { it.member && !it.sendingStopped && !it.membershipUnknown(session.weSigned) } ?: return null
                val change = payload.put("chat", TaoWe.CHAT_ID)
                val skipped = blockedSkips(session, change)
                TaoOutboxEntry(UUID.randomUUID().toString(), contactId, TaoOutboxEntry.WE_CONTROL,
                    taoWeOutboxCopies(JSONArray(sealWe(session, taoWeSealTargets(we.sealable(session.weSigned).filter { it.accountId !in skipped }, session.accountId) { keysOf(it) }, change,
                        announce = false, groups.weChatRevision()))), change.toString())
            }
            session.accountId -> TaoOutboxEntry(UUID.randomUUID().toString(), contactId, TaoOutboxEntry.SYNC,
                sealToSelf(session, JSONObject(payload.toString()).put("sync_recipient_account_id", contactId)).toString())
            else -> TaoOutboxEntry(UUID.randomUUID().toString(), contactId, TaoOutboxEntry.CONTROL,
                seal(session, contact, payload, SUPPRESS).toString(), payload.toString())
        }
        commit.queued += entry
        return entry
    }

    // MARK: Groups (docs/client.md "Groups", docs/group-chats.md §6.2)

    /** One reading of the groups at a time: the poll loop's, a send's, an admin's change. */
    private val groupsMutex = Mutex()

    /** `GET /v1/accounts/{id}`'s signing key — the lookup also registers the account's key chain; null when it cannot be had. */
    private suspend fun lookUpSigningKey(session: TaoSession, accountId: String): String? =
        try { session.server.account(accountId).signingPublicKey.takeIf(String::isNotEmpty) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }

    /** Account id → name for whoever writes in We or a group: the groups' names, then We's list, contacts and lookups. */
    private fun TaoChatEngine.groupAuthorNames(session: TaoSession): Map<String, String> =
        groups.all.flatMap { it.names.entries }.associate { it.key to it.value } + taoWeAuthorNames(session.we.members, contacts, session.weLookedUp)

    /** Whether this account may write to a group now: a member, not archived, under an admin it accepted. */
    private suspend fun groupWritable(session: TaoSession, groupId: String): Boolean =
        chats(session) { groups.record(groupId)?.writable } == true

    /** Whether opened copies name a group this device does not know: the groups are read before they are taken. */
    private suspend fun unknownGroups(session: TaoSession, opened: List<TaoOpened>): Boolean {
        val named = opened.mapNotNullTo(HashSet()) { (envelope, payload) ->
            envelope.chatId?.takeIf { payload != null && TaoWe.route(envelope.chatId, payload) == TaoWe.Route.GROUP }
        }
        if (named.isEmpty()) return false
        return withContext(engineThread) { named.any { session.engine.groups.record(it) == null } }
    }

    /**
     * `GET /v1/groups` and what this device makes of it (docs/group-chats.md §4.1, §6.2): each group's
     * document checked against the one applied here — its admin's signature, the group's admin and the
     * server's admin pinned, revisions only growing — and, for a group seen for the first time or changed,
     * its whole chain from `…/revisions`, every revision under the same admin's key and every leave
     * under its leaver's. Members' keys go to the pins. A broker without groups (404) is not asked again
     * this session; any other failure fails the sync, as the history must not start without them. The
     * admin's device then tidies its groups: whoever left or was deleted goes in a revision of its own.
     */
    private suspend fun syncGroups(session: TaoSession, tidy: Boolean = true) {
        if (session.groupsUnsupported || session.closed) return
        val answer = groupsMutex.withLock {
            val answer = try {
                session.server.groups()
            } catch (error: TaoServerException) {
                if (error.status != 404) throw error
                session.groupsUnsupported = true
                return
            }
            val applied = withContext(engineThread) { session.engine.groups.all.associateBy { it.groupId } }
            val chains = HashMap<String, TaoGroupChain>()
            for (wire in answer.groups) {
                if (!taoGroupNeedsChain(wire, applied[wire.groupId])) continue
                try { chains[wire.groupId] = session.server.groupRevisions(wire.groupId) }
                catch (error: TaoServerException) { if (error.status != 404) throw error }
            }
            // Signers' keys: the broker's hint, which the checks bind to each account (or its chain); a leaver it names no more is looked up.
            val hinted = HashMap<String, TaoGroupMember>()
            answer.admin?.let { hinted[it.accountId] = it }
            answer.groups.forEach { wire -> wire.members.forEach { hinted[it.accountId] = it } }
            // docs/protocol.md "Handing over to a new admin": the previous admin of a group handed over, and every admin its chain names.
            val admins = answer.groups.mapNotNullTo(HashSet()) { wire -> applied[wire.groupId]?.adminAccountId } +
                chains.values.flatMap { chain -> chain.revisions.map { it.document.adminAccountId } }
            val leavers = answer.groups.flatMapTo(HashSet()) { wire -> wire.leaves.map { it.accountId } } +
                chains.values.flatMap { chain -> chain.leaves.map { it.statement.accountId } } + admins
            // A leave whose signer cannot be named is not taken.
            val looked = HashMap<String, String>()
            for (accountId in leavers - hinted.keys - session.accountId) lookUpSigningKey(session, accountId)?.let { looked[accountId] = it }
            fun keyOf(accountId: String): TaoSignerKey? {
                val signing = when (accountId) {
                    session.accountId -> session.own.signingPublicKey
                    else -> looked[accountId] ?: hinted[accountId]?.signingPublicKey?.takeIf(String::isNotEmpty)
                } ?: return null
                return TaoSignerKey(signing, memory.keyChains.chain(accountId)?.first.orEmpty())
            }
            fun TaoChatEngine.check(wires: List<TaoGroupWire>, commit: TaoCommit): List<Pair<TaoGroupWire, GroupDocumentDecision>> {
                val refused = mutableListOf<Pair<TaoGroupWire, GroupDocumentDecision>>()
                var meta = groups.meta
                for (wire in wires) {
                    val record = groups.record(wire.groupId)
                    when (val outcome = taoCheckGroup(groups.core, session.accountId, wire, chains[wire.groupId], record,
                        meta.pinFor(wire.document.adminAccountId), meta, ::keyOf)) {
                        is TaoGroupOutcome.Applied -> {
                            groups.put(outcome.record)
                            // Rule 3: the admin of the first group seen on this server is the one the next groups are judged by;
                            // a hand-over from that admin moves the pin to the new one.
                            if (meta.serverAdmin == null && !outcome.record.foreignAdmin) {
                                meta = meta.copy(serverAdmin = outcome.chain.firstOrNull()?.document?.adminAccountId ?: outcome.record.adminAccountId)
                            }
                            meta = meta.following(outcome.chain)
                        }
                        is TaoGroupOutcome.Refused -> refused += wire to outcome.decision
                    }
                    for (member in wire.members) pinMember(member.offered())
                }
                // docs/client.md "Signed orders": a device with no pin yet pins the admin its first GET /v1/groups names.
                groups.setMeta(meta.copy(serverAdmin = meta.serverAdmin ?: answer.admin?.accountId?.takeIf(String::isNotEmpty),
                    revision = maxOf(answer.revision, groups.meta.revision),
                    manager = answer.manager, admin = answer.admin, handOver = answer.handOver))
                orderStore.savePinnedAdmin(session.accountId, groups.meta.serverAdmin)
                applyGroupChats()
                commit.publish = true
                return refused
            }
            val refused = taoCheckGroupsWithLookup(answer.groups, session.accountId,
                check = { wires -> chats(session) { commit -> check(wires, commit) }.orEmpty() },
                lookUp = { admin -> lookUpSigningKey(session, admin)?.also { looked[admin] = it } != null })
            for ((wire, decision) in refused) {
                if (session.groupRefusals.add("${wire.groupId}:${wire.document.revision}:$decision")) {
                    log(appContext.getString(R.string.activity_group_refused, wire.document.title, decision.name.lowercase()))
                }
            }
            answer
        }
        // Copies held for a member whose key is accepted now, or who left, are settled by the next flush.
        flushSoon(session)
        planHandOver(session)
        if (tidy && answer.manager) tidyGroups(session)
        // docs/client.md "Signed orders": the admin's unsigned orders, at launch and whenever the groups revision changes.
        if (session.unsignedOrdersRevision != answer.revision && askUnsignedOrders(session, answer.admin?.accountId)) {
            session.unsignedOrdersRevision = answer.revision
        }
    }

    /**
     * The admin's device after a sync (docs/group-chats.md §6.2): each group it manages where a member
     * left by statement against the latest revision, or an account is gone, gets the next revision
     * without them, quietly. A failure waits for the next sync.
     */
    private suspend fun tidyGroups(session: TaoSession) {
        val due = chats(session) {
            groups.all.filter { it.adminAccountId == session.accountId && !it.foreignAdmin }.mapNotNull { record -> taoGroupTidy(record)?.let { record.groupId to it } }
        }.orEmpty()
        for ((groupId, gone) in due) {
            try {
                changeGroup(session, groupId) { document ->
                    document.copy(members = document.members - gone, botAccountId = document.botAccountId?.takeUnless { it in gone })
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                log(appContext.getString(R.string.activity_group_tidy_failed, error.message ?: error.javaClass.simpleName))
            }
        }
    }

    /** A group's members as the screens show them, its own state and the admin's controls (docs/group-chats.md §6.3). */
    private fun taoGroupViews(engine: TaoChatEngine, ownAccountId: String): Map<String, TaoGroupView> =
        engine.groups.all.associate { record ->
            val membership = try { engine.groups.membership(record) } catch (_: LinkageError) { null }
            val people = membership?.members ?: record.document.members
            val bot = membership?.botAccountId
            fun name(accountId: String) = record.names[accountId] ?: engine.contact(accountId)?.takeIf { it.kind == "person" || it.kind == "bot" }?.displayName
                ?: taoShortAccount(accountId)
            val members = (listOfNotNull(bot) + people.sortedBy { name(it).lowercase() }).map { accountId ->
                val keys = engine.keysOf(accountId)
                TaoGroupMemberView(accountId, if (accountId == ownAccountId) name(accountId) else name(accountId), isBot = accountId == bot,
                    isSelf = accountId == ownAccountId, keyChanged = keys?.pendingKeys != null, verified = keys?.keysVerifiedAt != null,
                    verifiedAt = keys?.keysVerifiedAt,
                    isContact = engine.contact(accountId)?.let { it.kind == "person" || it.kind == "bot" } == true, frozen = accountId in record.frozen)
            }
            val pinnedAdmin = engine.groups.meta.serverAdmin
            record.groupId to TaoGroupView(
                groupId = record.groupId, title = record.title, archived = record.archived, member = record.member && !record.left,
                writable = record.writable, foreignAdmin = record.foreignAdmin, adminAccountId = record.adminAccountId,
                adminName = name(record.adminAccountId), pinnedAdminName = pinnedAdmin?.takeIf { it != record.adminAccountId }?.let(::name),
                botAccountId = bot, members = members, revision = record.document.revision,
                manageable = engine.groups.meta.manager && record.adminAccountId == ownAccountId && !record.foreignAdmin,
                hasChat = engine.contact(record.groupId) != null,
                frozen = engine.groups.meta.admin?.accountId?.let { it != record.adminAccountId } == true,
                serverAdminName = engine.groups.meta.admin?.let { it.displayName ?: name(it.accountId) })
        }

    /**
     * The lines the open chat draws (docs/group-chats.md §6.2, docs/client.md "We's signed member list"): a group's from its chain,
     * We's from its signed lists, and the frozen line at the end while the server's admin did not sign it (docs/protocol.md
     * "Handing over to a new admin").
     */
    private fun taoOpenChatEvents(engine: TaoChatEngine, open: String?, record: TaoGroupRecord?, names: Map<String, String>): List<TaoGroupEvent> {
        val meta = engine.groups.meta
        val serverAdmin = meta.admin
        if (open == TaoWe.CHAT_ID) {
            val name = { accountId: String -> names[accountId] ?: taoShortAccount(accountId) }
            // docs/protocol.md "The chat's revision in a payload": the lines for copies not shown, and one while a message waits.
            val events = (taoWeEvents(meta.weRevisions, name) + engine.groups.shared.events(TaoWe.CHAT_ID, name)).sortedBy { it.afterSequence }
            val document = meta.weDocument
            val admin = meta.weServerAdmin
            return if (meta.weFrozen && document != null && admin != null) {
                events + taoFrozenEvent(true, serverAdmin?.takeIf { it.accountId == admin }?.displayName ?: name(admin), name(document.adminAccountId))
            } else events
        }
        record ?: return emptyList()
        val events = (taoGroupEvents(record) + engine.groups.shared.events(record.groupId) { names[it] ?: record.name(it) }).sortedBy { it.afterSequence }
        return if (serverAdmin != null && serverAdmin.accountId != record.adminAccountId) {
            events + taoFrozenEvent(false, serverAdmin.displayName ?: record.name(serverAdmin.accountId), record.name(record.adminAccountId))
        } else events
    }

    /**
     * A group message (docs/client.md "Groups", docs/protocol.md "Writing to a group"): one payload —
     * text, files uploaded once as the group's, a thread reply, a forward, a contact card, a location —
     * addressed to whoever its `@Name` tokens and its thread name, sealed for every person of the
     * checked document (our own account included) and, when it is addressed to the bot, for the bot with
     * the history package. A member whose key changed gets its copy once the key is accepted.
     */
    private suspend fun sendGroup(
        groupId: String,
        text: String,
        attachments: List<TaoAttachment>,
        threadRootId: String?,
        forwardedFrom: TaoForwardOrigin?,
        contactCard: TaoContactCard?,
        clientMessageId: String,
        location: TaoLocation?,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false
    ): Boolean {
        val current = session ?: return false
        val clean = text.trim()
        if (clean.isEmpty() && attachments.isEmpty() && contactCard == null && location == null) return false
        val planned = chats(current) {
            val record = groups.record(groupId)?.takeIf { it.writable } ?: return@chats null
            val membership = groups.membership(record)
            val bot = membership.botAccountId
            // The bot first, then the people: whose `@Name` the text holds.
            val candidates = (listOfNotNull(bot) + membership.members).filter { it != current.accountId }
                .map { it to (record.names[it] ?: keysOf(it)?.displayName ?: taoShortAccount(it)) }
            val root = threadRootId?.let { id -> allMessages(groupId).firstOrNull { it.threadRootId == null && (it.messageId == id || it.transportMessageId == id) } }
            // docs/client.md "Replies", "Groups": quoting the bot addresses it, as an `@` would.
            val mentioned = taoGroupReplyMentions(taoGroupMentions(clean, candidates), replyTo, bot)
            val addressed = groups.core.addressedTo(current.accountId, mentioned, bot, root?.groupRef(current.accountId))
            val payload = TaoWire.groupMessagePayload(groupId, clean, clientMessageId, addressed, attachments, threadRootId, forwardedFrom, contactCard, location, replyTo, noLinkPreview)
            val forBot = groups.core.sealsForBot(TaoWire.MESSAGE, addressed, bot, null)
            // docs/group-chats.md §7.1: the bot's copy carries what it has not seen since it was last addressed.
            val botPayload = if (!forBot) null else JSONObject(payload.toString())
                .put("history", taoGroupBotHistory(groups.core, current.accountId, allMessages(groupId).filter { it.messageId != clientMessageId }, bot))
            Triple(planGroupCopies(current, record, groups.core.recipients(membership, current.accountId, forBot), payload, botPayload, announce = true),
                payload, addressed)
        }
        if (planned == null) { emit(appContext.getString(R.string.group_read_only)); return false }
        val (plan, payload, addressed) = planned
        val copies = withContext(Dispatchers.Default) { sealGroupCopies(current, plan) }
        val own = copies.firstOrNull { it.getString("recipient_account_id") == current.accountId }
        chats(current) { commit ->
            if (message(groupId, clientMessageId) == null) {
                addOutgoing(TaoMessage(clientMessageId, groupId, clean, System.currentTimeMillis(), null, true, "pending",
                    attachments = attachments, transportMessageId = own?.getString("message_id"), threadRootId = threadRootId,
                    forwardedFrom = forwardedFrom, contactCard = contactCard, location = location, addressedTo = addressed, replyTo = replyTo,
                    noLinkPreview = noLinkPreview))
            } else {
                requeue(groupId, clientMessageId, attachments)
            }
            commit.queued += TaoOutboxEntry(clientMessageId, groupId, TaoOutboxEntry.GROUP, taoWeOutboxCopies(JSONArray(copies)), payload.toString(), clean)
            commit.queued += heldEntries(groupId, clientMessageId, plan, plan.payload)
        } ?: return false
        flushSoon(current)
        return true
    }

    /** Who a group payload is sealed for, with the keys pinned here: the copies to make now and the members whose copy waits. */
    private class TaoGroupPlan(
        val groupId: String,
        /** Account id → its pinned encryption key; ours is sealed to ourselves. */
        val targets: List<Pair<String, String>>,
        /** Members whose key changed: their copy waits for Accept New Key. */
        val held: List<String>,
        val payload: JSONObject,
        val botPayload: JSONObject?,
        val bot: String?,
        val announce: Boolean
    )

    /**
     * On the engine thread: each recipient's pinned key — none for a frozen member (the broker would
     * refuse its copy), none for one this device has no key for (logged), and a member whose key waits
     * for Accept New Key is held.
     */
    private fun TaoChatEngine.planGroupCopies(session: TaoSession, record: TaoGroupRecord, recipients: List<String>, payload: JSONObject,
                                              botPayload: JSONObject?, announce: Boolean): TaoGroupPlan {
        val targets = mutableListOf<Pair<String, String>>()
        val held = mutableListOf<String>()
        for (accountId in recipients) {
            if (accountId in record.frozen) continue
            if (accountId == session.accountId) { targets += accountId to session.own.encryptionPublicKey; continue }
            val keys = keysOf(accountId)
            when {
                keys == null || keys.encryptionPublicKey.isEmpty() -> log(appContext.getString(R.string.activity_group_member_no_key, record.name(accountId)))
                keys.pendingKeys != null -> held += accountId
                else -> targets += accountId to keys.encryptionPublicKey
            }
        }
        // docs/protocol.md "The chat's revision in a payload": every copy names the revision this device applied, as it is now.
        val revision = groups.chatRevision(record.groupId)
        return TaoGroupPlan(record.groupId, targets, held, TaoWire.stamped(payload, revision), botPayload?.let { TaoWire.stamped(it, revision) },
            record.botAccountId, announce)
    }

    /** The copies of a plan, each signed and naming the group (docs/protocol.md "Envelope v2"); the bot's from its own payload. */
    private fun sealGroupCopies(session: TaoSession, plan: TaoGroupPlan): List<JSONObject> {
        val plaintext = plan.payload.toString()
        val botText = plan.botPayload?.toString()
        return plan.targets.map { (accountId, key) ->
            when {
                accountId == session.accountId -> sealToSelf(session, plan.payload, plaintext, chatId = plan.groupId)
                accountId == plan.bot && plan.botPayload != null && botText != null ->
                    envelope(session, accountId, key, plan.botPayload, if (plan.announce) "notify" else SUPPRESS, plaintext = botText, chatId = plan.groupId)
                else -> envelope(session, accountId, key, plan.payload, if (plan.announce) "notify" else SUPPRESS, plaintext = plaintext, chatId = plan.groupId)
            }
        }
    }

    /** One outbox entry per held member: it waits on its own, so the group's later messages go meanwhile. */
    private fun heldEntries(groupId: String, id: String, plan: TaoGroupPlan, payload: JSONObject): List<TaoOutboxEntry> = plan.held.map { accountId ->
        TaoOutboxEntry("$id:$accountId", "$groupId:$accountId", TaoOutboxEntry.GROUP_HELD,
            JSONObject().put("group_id", groupId).put("account_id", accountId).put("announce", plan.announce).toString(),
            (if (accountId == plan.bot) plan.botPayload ?: payload else payload).toString())
    }

    /**
     * A reaction, an edit or a tombstone in a group (docs/protocol.md "Group payloads"): a copy for every
     * person of the document, none of them announced, and for the bot only by `sealsForBot` — a
     * reaction to its message or to one addressed to it, an edit of one addressed to it, any delete.
     */
    private fun TaoChatEngine.queueGroupUpdate(session: TaoSession, groupId: String, payload: JSONObject, commit: TaoCommit): TaoOutboxEntry? {
        val record = groups.record(groupId)?.takeIf { it.member && !it.left && !it.archived && !it.foreignAdmin } ?: return null
        val change = payload.put("chat", groupId)
        val membership = groups.membership(record)
        val targetId = change.optString("target_client_message_id").takeIf(String::isNotEmpty)
        val target = targetId?.let { id -> allMessages(groupId).firstOrNull { it.messageId == id || it.transportMessageId == id } }
        val forBot = groups.core.sealsForBot(change.optString("kind"), emptyList(), membership.botAccountId, target?.groupRef(session.accountId))
        val skipped = blockedSkips(session, change)
        val plan = planGroupCopies(session, record, groups.core.recipients(membership, session.accountId, forBot).filter { it !in skipped }, change, null, announce = false)
        val entry = TaoOutboxEntry(UUID.randomUUID().toString(), groupId, TaoOutboxEntry.GROUP_CONTROL,
            taoWeOutboxCopies(JSONArray(sealGroupCopies(session, plan))), change.toString())
        commit.queued += entry
        commit.queued += heldEntries(groupId, entry.id, plan, plan.payload)
        return entry
    }

    /**
     * A group message's copies (docs/protocol.md "Writing to a group"): sent together. A person the
     * broker says got none — the group changed — gets one sealed now, after the group is read and
     * checked again, if the document lists it; the entry keeps every copy, so a retry sends exactly
     * what was sent. Sent once every person of the document has a copy, but those whose key waits.
     */
    private suspend fun deliverGroup(session: TaoSession, entry: TaoOutboxEntry) {
        val control = entry.role == TaoOutboxEntry.GROUP_CONTROL
        val groupId = entry.contactId
        var copies = signedNow(session, JSONObject(entry.envelopeJson).getJSONArray("copies"))
        var round = 0
        while (true) {
            val result = session.server.sendGroup(groupId, copies)
            // A copy refused for someone no longer in the group: the group is read again, so the next send knows.
            if (result.rejected.isNotEmpty() && result.missing.isEmpty()) scope.launch {
                try { syncGroups(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
            }
            val owed = if (result.missing.isEmpty() || ++round >= TaoGroups.SEND_ROUNDS) null else {
                syncGroups(session)
                val payload = entry.payloadJson?.let(::JSONObject) ?: return
                chats(session) {
                    val record = groups.record(groupId)?.takeIf { it.member && !it.left } ?: return@chats null
                    val owed = taoGroupOwed(result.missing, groups.membership(record), taoWeRecipients(copies) + blockedSkips(session, payload))
                    if (owed.isEmpty()) null else planGroupCopies(session, record, owed, payload, null, announce = !control)
                }
            }
            if (owed == null) {
                val own = result.accepted.firstOrNull { it.recipientAccountId == session.accountId } ?: result.accepted.firstOrNull()
                chats(session) { commit ->
                    commit.sent += entry.id
                    if (control) return@chats
                    val ownCopy = (0 until copies.length()).map { copies.getJSONObject(it) }.firstOrNull { it.optString("recipient_account_id") == session.accountId }
                    if (!deleteDelivered(session, entry, ownCopy ?: JSONObject().put("message_id", own?.messageId), commit))
                        markSent(groupId, entry.id, own?.messageId, own?.serverSequence)
                }
                return
            }
            val more = withContext(Dispatchers.Default) { sealGroupCopies(session, owed) }
            copies = JSONArray((0 until copies.length()).map { copies.getJSONObject(it) } + more)
            val grown = entry.copy(envelopeJson = taoWeOutboxCopies(copies))
            chats(session) { commit -> commit.queued += grown; commit.queued += heldEntries(groupId, entry.id, owed, owed.payload) }
        }
    }

    /**
     * A copy held for one member (docs/group-chats.md §4.2): it waits while the member's key does, goes
     * once the key is accepted — sealed now, to the accepted key — and is dropped when the member is no
     * longer in the group or the group is gone from here.
     */
    private suspend fun deliverHeld(session: TaoSession, entry: TaoOutboxEntry): TaoDelivery {
        val info = JSONObject(entry.envelopeJson)
        val groupId = info.optString("group_id")
        val accountId = info.optString("account_id")
        val payload = entry.payloadJson?.let(::JSONObject)
        val plan = chats(session) { commit ->
            val record = groups.record(groupId)
            val keys = keysOf(accountId)
            when {
                payload == null || record == null || record.left || !record.member || record.archived -> { commit.sent += entry.id; null }
                accountId !in groups.membership(record).members && accountId != record.botAccountId -> { commit.sent += entry.id; null }
                keys == null -> { commit.sent += entry.id; null }
                keys.pendingKeys != null -> TaoDelivery.WAITING
                else -> groups.chatRevision(groupId).let { revision ->
                    TaoGroupPlan(groupId, listOf(accountId to keys.encryptionPublicKey), emptyList(), TaoWire.stamped(payload, revision),
                        TaoWire.stamped(payload, revision).takeIf { accountId == record.botAccountId }, record.botAccountId, info.optBoolean("announce", true))
                }
            }
        }
        when (plan) {
            null -> return TaoDelivery.DROPPED
            TaoDelivery.WAITING -> return TaoDelivery.WAITING
            is TaoGroupPlan -> {
                val copies = withContext(Dispatchers.Default) { sealGroupCopies(session, plan) }
                try {
                    session.server.sendGroup(groupId, JSONArray(copies))
                } catch (error: TaoServerException) {
                    if (!error.isPermanent) throw error
                    log(appContext.getString(R.string.activity_group_held_failed, error.code ?: error.status.toString()))
                }
                chats(session) { commit -> commit.sent += entry.id }
                return TaoDelivery.SENT
            }
            else -> return TaoDelivery.DROPPED
        }
    }

    /**
     * Leave Group… (docs/client.md "Groups"): this account's statement against the latest revision it
     * knows, signed here and sent; the broker answers a stale revision with 409, and the statement is
     * signed again against the group read anew. The group's own admin does not leave it. The chat then goes from this device (the account's
     * other devices see the statement at their next sync) and nothing more is sent there.
     */
    suspend fun leaveGroup(groupId: String): Boolean = detached {
        val current = session ?: return@detached false
        val title = chats(current) { groups.record(groupId)?.title } ?: return@detached false
        try {
            var attempt = 0
            var statement: GroupLeave
            while (true) {
                val record = chats(current) { groups.record(groupId) } ?: return@detached false
                if (record.adminAccountId == current.accountId) return@detached false
                val signed = current.identity.signGroupLeave(groupId, record.document.revision, System.currentTimeMillis())
                try { current.server.leaveGroup(signed); statement = signed; break }
                catch (error: TaoServerException) {
                    if (error.status != 409 || ++attempt >= TaoGroups.SEND_ROUNDS) throw error
                    syncGroups(current, tidy = false)
                }
            }
            chats(current) { commit ->
                groups.record(groupId)?.let { groups.put(it.copy(left = true, member = false, leaves = it.leaves + statement)) }
                applyGroupChats()
                // What was still to go there goes nowhere now.
                current.store.outboxHeads().filter { it.contactId == groupId || it.contactId.startsWith("$groupId:") }.forEach { commit.sent += it.id }
                commit.publish = true
            }
            notifier.clear(groupId)
            if (openChatId == groupId) closeChatNow()
            emit(appContext.getString(R.string.group_left, title))
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.group_leave_failed, (error as? TaoServerException)?.code ?: error.message ?: error.toString()))
            false
        }
    }

    /** Accept Admin (docs/group-chats.md §4.1, rule 3): this group's admin is taken, after the person compared the safety code. */
    suspend fun acceptGroupAdmin(groupId: String): Unit = detached {
        val current = session ?: return@detached
        chats(current) { commit ->
            groups.record(groupId)?.takeIf { it.foreignAdmin }?.let { groups.put(it.copy(foreignAdmin = false)) }
            commit.publish = true
        }
    }

    /** Accept New Key for a group member (docs/group-chats.md §4.2): its held copies go now. */
    suspend fun acceptMemberKeys(accountId: String): Unit = detached {
        val current = session ?: return@detached
        val accepted = chats(current) { acceptMemberKeys(accountId) } ?: return@detached
        notify(appContext.getString(R.string.event_key_accepted, accepted.displayName))
        flushSoon(current)
    }

    /** Mark as Verified for a group member, from its card. */
    suspend fun setMemberVerified(accountId: String, verified: Boolean): Unit = detached {
        val current = session ?: return@detached
        chats(current) { commit -> setMemberVerified(accountId, verified); commit.publish = true }
    }

    /** The 60 digits with a group member (docs/protocol.md "Safety code"), from its pinned keys; null without keys. */
    suspend fun memberSafetyCode(accountId: String): String? {
        val current = session ?: return null
        val keys = chats(current) { keysOf(accountId) } ?: return null
        if (keys.signingPublicKey.isEmpty() || keys.encryptionPublicKey.isEmpty()) return null
        return taoSafetyCode(current.own.signingPublicKey, current.own.encryptionPublicKey, keys.signingPublicKey, keys.encryptionPublicKey)
    }

    /** The Baukode of a member's card: `taos://safety-code/{own}/{member}/{digits}`. */
    suspend fun memberSafetyCodeLink(accountId: String): String? {
        val current = session ?: return null
        return memberSafetyCode(accountId)?.let { TaoKeyPinning.link(current.accountId, accountId, it) }
    }

    // MARK: The admin's screens (docs/group-chats.md §6.4)

    /** The people the server admin may put in a group: the server's own, its guests, and the group bot. */
    suspend fun groupCandidates(): List<TaoGroupCandidate> {
        val current = session ?: return emptyList()
        // The snapshot's mark, and the roster's for a broker whose snapshot does not say yet (docs/client.md "Technical accounts").
        val technical = taoTechnicalIds(mutableState.value.contacts)
        return current.server.groupCandidates().filter { it.accountId !in technical }
    }

    /**
     * New Group: revision 1, its id from the CSPRNG, signed by this account (the server admin) and sent.
     * Returns the group's id, or null after a failure, which a toast says.
     */
    suspend fun createGroup(title: String, members: Set<String>, bot: String?): String? = detached {
        val current = session ?: return@detached null
        try {
            val core = withContext(engineThread) { current.engine.groups.core }
            val document = GroupDocument(core.newGroupId(), 1, "", current.accountId, title.trim(), false, members.sorted(), bot,
                System.currentTimeMillis(), "")
            val signed = current.identity.signGroupDocument(document)
            current.server.putGroup(signed)
            syncGroups(current, tidy = false)
            signed.groupId
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.group_create_failed, (error as? TaoServerException)?.code ?: error.message ?: error.toString()))
            null
        }
    }

    suspend fun renameGroup(groupId: String, title: String): Boolean = adminChange(groupId) { it.copy(title = title.trim()) }

    suspend fun addGroupMembers(groupId: String, people: Set<String>, bot: String? = null): Boolean =
        adminChange(groupId) { it.copy(members = (it.members + people).distinct().sorted(), botAccountId = bot ?: it.botAccountId) }

    suspend fun removeGroupMember(groupId: String, accountId: String): Boolean =
        adminChange(groupId) { it.copy(members = it.members - accountId, botAccountId = it.botAccountId?.takeUnless { bot -> bot == accountId }) }

    suspend fun setGroupArchived(groupId: String, archived: Boolean): Boolean = adminChange(groupId) { it.copy(archived = archived) }

    private suspend fun adminChange(groupId: String, change: (GroupDocument) -> GroupDocument): Boolean = detached {
        val current = session ?: return@detached false
        try {
            changeGroup(current, groupId, change)
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.group_change_failed, (error as? TaoServerException)?.code ?: error.message ?: error.toString()))
            false
        }
    }

    /**
     * docs/client.md "Retired keys": each group and We whose latest revision this account administers but signed with a key
     * that is no longer its current one gets the next revision with the same content — members less those who left against
     * it and deleted accounts — signed with the current key, without a question. A `409` reads it again and tries once more;
     * any other failure waits for the next start.
     */
    private suspend fun signGroupsAgain(session: TaoSession) {
        if (session.closed) return
        val ownKey = TaoSignerKey(session.own.signingPublicKey, memory.keyChains.chain(session.accountId)?.first.orEmpty())
        fun due(core: TaoGroupCore, document: GroupDocument?) =
            document != null && document.adminAccountId == session.accountId && !taoUnderCurrentKey(core, document, ownKey)
        val groupIds = chats(session) { groups.all.filter { due(groups.core, it.document) }.map { it.groupId } }.orEmpty()
        var sent = false
        for (groupId in groupIds) {
            for (attempt in 0 until 2) {
                val prepared = chats(session) {
                    groups.record(groupId)?.takeIf { due(groups.core, it.document) }?.let { record -> taoGroupSignAgainMembers(record, groups.membership(record)) }
                } ?: break
                try {
                    session.server.putGroup(session.identity.signGroupAgain(prepared.first, System.currentTimeMillis(), prepared.second))
                    sent = true
                    log(appContext.getString(R.string.activity_group_signed_again, prepared.first.title))
                    break
                } catch (error: TaoServerException) {
                    if (error.status != 409 || attempt > 0) throw error
                    syncGroups(session, tidy = false)
                }
            }
        }
        if (sent) syncGroups(session, tidy = false)
        if (session.weUnsupported) return
        for (attempt in 0 until 2) {
            val prepared = chats(session) { _ ->
                groups.meta.weDocument?.takeIf { due(groups.core, it) }?.let { applied -> applied to taoWeSignAgainMembers(applied, session.we) }
            } ?: return
            try {
                val signed = session.identity.signGroupAgain(prepared.first, System.currentTimeMillis(), prepared.second)
                applyWeAnswer(session, session.server.putWeDocument(signed))
                log(appContext.getString(R.string.activity_we_list_signed, signed.revision))
                return
            } catch (error: TaoServerException) {
                if (error.status != 409 || attempt > 0) throw error
                syncWe(session, signs = false)
            }
        }
    }

    /**
     * The next revision of a group the admin manages, signed and sent (docs/protocol.md "Changing a
     * group"): someone who left against the latest revision and is listed again is named in `readd`.
     * Another edit that came first (409) has the group read again and the change made over it; the
     * groups are read once it is taken.
     */
    private suspend fun changeGroup(session: TaoSession, groupId: String, change: (GroupDocument) -> GroupDocument) {
        var attempt = 0
        while (true) {
            val (core, record) = chats(session) { groups.core to groups.record(groupId) } ?: return
            record ?: error("group not found")
            val next = taoNextGroupRevision(core, record.document, change = change)
            val signed = session.identity.signGroupDocument(next)
            val readd = record.leaves.filter { it.revision == record.document.revision }.map { it.accountId }.filter { it in signed.members }
            try {
                session.server.putGroup(signed, readd)
                break
            } catch (error: TaoServerException) {
                if (error.status != 409 || error.code == "group exists" || ++attempt >= TaoGroups.SEND_ROUNDS) throw error
                syncGroups(session, tidy = false)
            }
        }
        syncGroups(session, tidy = false)
    }

    // MARK: Contact cards

    /**
     * Share Contact… (docs/client-ui.md §4.15): `contactId`'s card goes to the chat `chatId` at once
     * — a contact's, Saved Messages or We — and the toast says so.
     */
    suspend fun shareContact(contactId: String, chatId: String): Unit = detached {
        val current = session ?: return@detached
        val (shared, target) = chats(current) { contact(contactId) to contact(chatId) } ?: return@detached
        if (shared == null || shared.kind == "system" || shared.kind == TaoWe.KIND || shared.kind == TaoGroups.KIND ||
            (target == null && chatId != TaoWe.CHAT_ID)) return@detached
        if (chatId == TaoWe.CHAT_ID && !current.we.member) return@detached emit(appContext.getString(R.string.we_not_member))
        if (TaoGroups.isGroupId(chatId) && !groupWritable(current, chatId)) return@detached emit(appContext.getString(R.string.group_read_only))
        send(chatId, "", emptyList(), threadRootId = null, contactCard = TaoContactCard.of(shared))
        emit(appContext.getString(R.string.event_contact_shared, shared.displayName, chatName(chatId, target)))
    }

    /**
     * A contact card's Add (docs/protocol.md "Contact Cards"): nothing unless the server's keys for
     * the account are the card's; then what adding by account id does — the roster entry, with the
     * card's kind when it has one, and the subscription request. Returns whether it was added.
     */
    suspend fun addFromCard(card: TaoContactCard): Boolean = detached { addFromCardNow(card) }

    private suspend fun addFromCardNow(card: TaoContactCard): Boolean {
        val current = session ?: return false
        if (card.accountId == current.accountId) return false
        val name = card.displayName.ifBlank { taoShortAccount(card.accountId) }
        return try {
            val remote = current.server.account(card.accountId)
            if (!taoSameKey(remote.signingPublicKey, card.signingPublicKey) || !taoSameKey(remote.encryptionPublicKey, card.encryptionPublicKey)) {
                emit(appContext.getString(R.string.event_card_keys_mismatch, name))
                return false
            }
            current.server.addRosterContact(card.accountId, card.kind)
            if (card.accountId !in current.subscribed) {
                try { current.server.requestSubscription(card.accountId); current.subscribed += card.accountId }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { } // Asked again before the first send.
            }
            chats(current) {
                val added = remote.toContact().let { if (card.kind != null) it.copy(kind = card.kind) else it }
                upsertContact(added.copy(iamSent = contact(card.accountId)?.iamSent ?: false))
            }
            current.avatarVideosDue = true
            try { syncRoster(current); current.rosterAt = System.currentTimeMillis() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { activity.append(appContext.getString(R.string.activity_roster_failed, error.message ?: "")) }
            emit(appContext.getString(R.string.event_card_added, name))
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_contact_failed, error.message ?: ""))
            false
        }
    }

    /**
     * A contact card's picture (docs/protocol.md "Contact Cards"): a contact's own, else the
     * account's public one, asked for once a session. Null while there is none.
     */
    suspend fun cardAvatar(accountId: String): TaoAttachment? {
        val current = session ?: return null
        mutableState.value.contacts.firstOrNull { it.accountId == accountId }?.avatar?.let { return it }
        current.cardAvatars[accountId]?.let { return it.orElse(null) }
        val avatar = try {
            current.server.publicAvatar(accountId)?.let { (type, bytes) -> TaoAttachment("image", "avatar", type, TaoBlobCrypto.encode(bytes)) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return null // Asked again when the card is drawn again.
        }
        current.cardAvatars[accountId] = java.util.Optional.ofNullable(avatar)
        return avatar
    }

    /** docs/protocol.md "Secret Requests": to the requester only, no copy, nothing stored but the request id. */
    suspend fun answerSecret(message: TaoMessage, secret: String): Unit = detached { answerSecretNow(message, secret) }

    private suspend fun answerSecretNow(message: TaoMessage, secret: String) {
        val current = session ?: return
        val request = message.secretRequest ?: return
        // One answer per request: not again once answered, nor while one is on its way.
        if (secret.isEmpty() || request.requestId in current.answeredSecrets || !current.answeringSecrets.add(request.requestId)) return
        try {
            // Sent now, never through the outbox: the secret is stored nowhere, and the request is marked answered
            // only once the broker took the answer — a failure leaves it unanswered, to try again.
            val envelope = chats(current) {
                contact(message.contactId)?.let { contact -> contact.accountId to seal(current, contact, TaoWire.secretResponse(request.requestId, secret), "notify") }
            } ?: return
            sendAccepted(current, envelope.first, envelope.second)
            withContext(engineThread) {
                current.store.markSecretAnswered(request.requestId)
                current.answeredSecrets += request.requestId
            }
            if (session === current) mutableState.update { it.copy(answeredSecrets = current.answeredSecrets.toSet()) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_message_not_sent, (error as? TaoServerException)?.let { it.code ?: it.status.toString() }
                ?: error.message ?: error.javaClass.simpleName))
        } finally {
            current.answeringSecrets -= request.requestId
        }
    }

    private fun flushSoon(session: TaoSession) {
        scope.launch {
            try { flushOutbox(session) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { kicks.trySend(Unit) } // The poll loop retries and reports.
        }
    }

    /**
     * Sends the outbox in order, per chat: a chat whose next envelope waits (the contact has not
     * accepted us yet) holds its later envelopes, the others go on. Network errors stop the pass.
     */
    private suspend fun flushOutbox(session: TaoSession) = outboxMutex.withLock {
        repeat(MAX_FLUSH_PASSES) {
            val entries = withContext(engineThread) { if (session.closed) emptyList() else session.store.outboxHeads() }
            if (entries.isEmpty()) {
                if (session.waiting.isNotEmpty()) { session.waiting.clear(); chats(session) { it.publish = true } }
                return@withLock
            }
            val held = HashSet<String>()
            var delivered = 0
            for (head in entries) {
                if (session.closed) return@withLock
                if (head.contactId in held) continue
                // Read in its turn, so one entry at a time is in memory: it may carry a whole file. Gone meanwhile: nothing to send.
                val entry = withContext(engineThread) { if (session.closed) null else session.store.outboxEntry(head.id) } ?: continue
                when (deliver(session, entry)) {
                    TaoDelivery.SENT -> delivered++
                    TaoDelivery.WAITING -> held += entry.contactId
                    TaoDelivery.DROPPED, TaoDelivery.LATER -> Unit
                }
            }
            if (session.waiting.retainAll(held) or session.waiting.addAll(held)) chats(session) { it.publish = true }
            if (delivered == 0) return@withLock
        }
    }

    private suspend fun deliver(session: TaoSession, entry: TaoOutboxEntry): TaoDelivery {
        val server = session.server
        // docs/client.md "Retired keys": signed again with the current key when the device took new keys since.
        val envelope = signedNow(session, JSONObject(entry.envelopeJson))
        val role = if (entry.role == TaoOutboxEntry.MESSAGE && entry.contactId == session.accountId) TaoOutboxEntry.SAVED else entry.role
        // Deleted since this pass read the outbox, before its turn came: it never goes.
        if (role == TaoOutboxEntry.MESSAGE || role == TaoOutboxEntry.SAVED || role == TaoOutboxEntry.WE || role == TaoOutboxEntry.GROUP) {
            if (chats(session) { isDeleted(entry.contactId, entry.id, session.accountId) } != false) return TaoDelivery.DROPPED
        }
        // A copy held for a member whose key changed goes once the key is accepted (docs/group-chats.md §4.2).
        if (role == TaoOutboxEntry.GROUP_HELD) return deliverHeld(session, entry)
        try {
            when (role) {
                TaoOutboxEntry.WE, TaoOutboxEntry.WE_CONTROL -> deliverWe(session, weCopiesReady(session, entry) ?: return TaoDelivery.LATER)
                TaoOutboxEntry.GROUP, TaoOutboxEntry.GROUP_CONTROL -> deliverGroup(session, entry)
                TaoOutboxEntry.DELETE -> {
                    val answer = server.deleteMessages(envelope)
                    chats(session) { it.sent += entry.id }
                    answer.optJSONArray("refused_client_message_ids")?.takeIf { it.length() > 0 }?.let { refused ->
                        log(appContext.getString(R.string.activity_delete_refused, refused.length()))
                    }
                }
                TaoOutboxEntry.SYNC -> {
                    server.sendEnvelope(envelope)
                    chats(session) { it.sent += entry.id }
                }
                TaoOutboxEntry.SAVED -> {
                    val sequence = server.sendSavedEnvelope(envelope)
                    chats(session) { commit ->
                        commit.sent += entry.id
                        if (!deleteDelivered(session, entry, envelope, commit)) markSent(entry.contactId, entry.id, envelope.optString("message_id").ifEmpty { null }, sequence)
                    }
                    noteLocalSavedFileVault(entry, session.identity)
                }
                else -> {
                    if (entry.contactId !in session.subscribed) {
                        server.requestSubscription(entry.contactId)
                        session.subscribed += entry.contactId
                    }
                    val sequence = sendAccepted(session, entry.contactId, envelope)
                    chats(session) { commit ->
                        commit.sent += entry.id
                        if (role == TaoOutboxEntry.MESSAGE && deleteDelivered(session, entry, envelope, commit)) return@chats
                        if (role == TaoOutboxEntry.MESSAGE) markSent(entry.contactId, entry.id, envelope.optString("message_id").ifEmpty { null }, sequence)
                        val payload = entry.payloadJson?.let(::JSONObject)
                            ?: if (role == TaoOutboxEntry.MESSAGE) TaoWire.messagePayload(entry.text, entry.id) else null
                        if (payload != null && role != TaoOutboxEntry.DIRECT) {
                            val copy = TaoWire.selfSyncCopy(payload, entry.contactId, if (role == TaoOutboxEntry.MESSAGE) sequence else null)
                            commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), entry.contactId, TaoOutboxEntry.SYNC,
                                sealToSelf(session, copy).toString())
                        }
                    }
                }
            }
            if (role in SHOWN_ROLES) notifier.clearNotSent(entry.contactId)
            return TaoDelivery.SENT
        } catch (error: TaoServerException) {
            if (error.isSubscriptionRequired) {
                session.subscribed -= entry.contactId
                return TaoDelivery.WAITING
            }
            // docs/client.md "Frozen accounts": this account frozen — the entry stays and goes once it is back.
            val frozen = taoAccountFrozen(error)
            if (frozen != null && taoFrozenContact(frozen, session.accountId) == null) throw error
            if (!error.isPermanent) throw error
            val shown = role == TaoOutboxEntry.MESSAGE || role == TaoOutboxEntry.SAVED || role == TaoOutboxEntry.WE || role == TaoOutboxEntry.GROUP
            // The recipient frozen: final like a block — out of the outbox, marked, never retried.
            if (frozen != null) {
                chats(session) { commit ->
                    commit.sent += entry.id
                    if (shown) setStatus(entry.contactId, entry.id, TAO_STATUS_FROZEN)
                }
                if (shown) emit(appContext.getString(R.string.frozen_peer))
                return TaoDelivery.DROPPED
            }
            // docs/client.md "Being blocked": final — out of the outbox, marked, never retried.
            if (error.isBlocked) {
                val name = chats(session) { commit ->
                    commit.sent += entry.id
                    if (shown) setStatus(entry.contactId, entry.id, TAO_STATUS_BLOCKED)
                    contact(entry.contactId)?.displayName
                } ?: taoShortAccount(entry.contactId)
                if (shown) emit(appContext.getString(R.string.blocked_by_peer, name))
                return TaoDelivery.DROPPED
            }
            chats(session) { commit ->
                commit.sent += entry.id
                if (shown) setStatus(entry.contactId, entry.id, "failed")
            }
            if (shown) emit(appContext.getString(R.string.event_message_not_sent, error.code ?: error.status.toString()))
            else if (role == TaoOutboxEntry.DELETE) log(appContext.getString(R.string.activity_delete_failed, error.code ?: error.status.toString()))
            // Refused from We: the list is read again, so the chat says so.
            if ((role == TaoOutboxEntry.WE || role == TaoOutboxEntry.WE_CONTROL) && error.status == 403) scope.launch {
                try { syncWe(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
            }
            // Refused by a group (left, removed, archived): the groups are read again, so the chat says so.
            if ((role == TaoOutboxEntry.GROUP || role == TaoOutboxEntry.GROUP_CONTROL) && (error.status == 403 || error.status == 404)) scope.launch {
                try { syncGroups(session) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
            }
            return TaoDelivery.DROPPED
        }
    }

    /**
     * A We message queued while who is in We was unknown (docs/client.md "We's signed member list") has no copies yet:
     * the list is read again and, once a signed one is applied, the copies are sealed and kept in the entry. Null while
     * it is still unknown — the entry waits for a later pass.
     */
    private suspend fun weCopiesReady(session: TaoSession, entry: TaoOutboxEntry): TaoOutboxEntry? {
        val copies = JSONObject(entry.envelopeJson).optJSONArray("copies")
        if (copies != null && copies.length() > 0) return entry
        val fresh = syncWe(session)
        if (!fresh.member || fresh.sendingStopped || fresh.membershipUnknown(session.weSigned)) return null
        val payload = entry.payloadJson?.let(::JSONObject) ?: TaoWire.weMessagePayload(entry.text, entry.id)
        val skipped = blockedSkips(session, payload)
        val (targets, revision) = chats(session) { taoWeSealTargets(fresh.sealable(session.weSigned).filter { it.accountId !in skipped }, session.accountId) { keysOf(it) } to groups.weChatRevision() }
            ?: return null
        val sealed = withContext(Dispatchers.Default) { sealWe(session, targets, payload, announce = entry.role == TaoOutboxEntry.WE, revision) }
        if (sealed.isEmpty()) return null
        val ready = entry.copy(envelopeJson = taoWeOutboxCopies(JSONArray(sealed)))
        chats(session) { commit -> commit.queued += ready }
        return ready
    }

    /**
     * A We message's copies (docs/client.md "We"): sent together. A member the broker says got none
     * — the list changed — gets one sealed now, after the list is read again, under the same client
     * id; the entry keeps every copy, so a retry after a failure sends exactly what was sent.
     */
    private suspend fun deliverWe(session: TaoSession, entry: TaoOutboxEntry) {
        // A reaction, an edit or a tombstone has no bubble to mark sent, and its later copies are not announced either.
        val control = entry.role == TaoOutboxEntry.WE_CONTROL
        var copies = signedNow(session, JSONObject(entry.envelopeJson).getJSONArray("copies"))
        var round = 0
        while (true) {
            val result = session.server.sendWe(copies)
            val sentTo = taoWeRecipients(copies) + blockedSkips(session, entry.payloadJson?.let(::JSONObject))
            // A member whose key is held aside is owed nothing until the person decides (docs/group-chats.md §4.2).
            var revision: ChatRevision? = null
            val owed = if (result.missing.isEmpty() || ++round >= WE_SEND_ROUNDS) emptyList() else {
                val fresh = syncWe(session)
                chats(session) {
                    revision = groups.weChatRevision()
                    taoWeSealTargets(taoWeOwed(sentTo, result.missing, fresh, session.weSigned), session.accountId) { keysOf(it) }
                }.orEmpty()
            }
            if (owed.isEmpty()) {
                val own = result.accepted.firstOrNull { it.recipientAccountId == session.accountId } ?: result.accepted.firstOrNull()
                chats(session) { commit ->
                    commit.sent += entry.id
                    if (control) return@chats
                    val ownCopy = (0 until copies.length()).map { copies.getJSONObject(it) }.firstOrNull { it.optString("recipient_account_id") == session.accountId }
                    if (!deleteDelivered(session, entry, ownCopy ?: JSONObject().put("message_id", own?.messageId), commit))
                        markSent(TaoWe.CHAT_ID, entry.id, own?.messageId, own?.serverSequence)
                }
                return
            }
            val payload = entry.payloadJson?.let(::JSONObject) ?: TaoWire.weMessagePayload(entry.text, entry.id)
            val more = withContext(Dispatchers.Default) { sealWe(session, owed, payload, announce = !control, revision) }
            copies = JSONArray((0 until copies.length()).map { copies.getJSONObject(it) } + more)
            val grown = entry.copy(envelopeJson = taoWeOutboxCopies(copies))
            chats(session) { commit -> commit.queued += grown }
        }
    }

    /**
     * A message deleted here while it was on its way to the broker, which took it after all: it is
     * deleted for both sides now, its self-sync copy never sent. False for a message still here.
     * `envelope` is the copy the broker took — in We our own.
     */
    private fun TaoChatEngine.deleteDelivered(session: TaoSession, entry: TaoOutboxEntry, envelope: JSONObject, commit: TaoCommit): Boolean {
        if (!isDeleted(entry.contactId, entry.id, session.accountId)) return false
        val attachments = entry.payloadJson?.let { TaoAttachment.decode(JSONObject(it).optJSONArray("attachments")) }.orEmpty()
        queueDeletion(session, entry.contactId, listOf(TaoMessage(entry.id, entry.contactId, entry.text, 0, null, true, "sent",
            attachments = attachments, transportMessageId = envelope.optString("message_id").ifEmpty { null })), commit)
        return true
    }

    /** A bot accepts a new subscription on its own schedule: ask again, briefly, before waiting for it. */
    private suspend fun sendAccepted(session: TaoSession, contactId: String, envelope: JSONObject): Long? {
        var attempt = 0
        while (true) {
            try {
                return session.server.sendEnvelope(envelope)
            } catch (error: TaoServerException) {
                if (!error.isSubscriptionRequired || ++attempt >= SUBSCRIPTION_ATTEMPTS) throw error
                session.server.requestSubscription(contactId)
                delay(SUBSCRIPTION_RETRY_MS)
            }
        }
    }

    /**
     * One envelope of `payload` for one account, its deletion keys beside the ciphertext
     * (docs/protocol.md "Messages", schema 22): every envelope this client sends goes through here.
     */
    private fun envelope(session: TaoSession, recipientAccountId: String, encryptionPublicKey: String, payload: JSONObject, pushBehavior: String?,
                         plaintext: String = payload.toString(), chatId: String? = null): JSONObject {
        // `sent_at` by the corrected clock (docs/protocol.md "The device's clock").
        val sealed = session.identity.createMessageEnvelopeAt(session.deviceId, recipientAccountId, encryptionPublicKey, plaintext, pushBehavior, chatId,
            memory.clock.nowMillis())
        return TaoWire.withDeletionKeys(sealed.toJson(), payload)
    }

    private fun seal(session: TaoSession, contact: TaoContact, payload: JSONObject, pushBehavior: String?): JSONObject =
        envelope(session, contact.accountId, contact.encryptionPublicKey, payload, pushBehavior)

    /** A self-sync copy is never announced (docs/protocol.md); `suppress` tells older brokers too. */
    private fun sealToSelf(session: TaoSession, payload: JSONObject, plaintext: String = payload.toString(), chatId: String? = null): JSONObject =
        envelope(session, session.accountId, session.own.encryptionPublicKey, payload, SUPPRESS, plaintext = plaintext, chatId = chatId)

    // MARK: Calls (docs/client.md "Calls")

    /** Hears the calls each inbox poll lists. Set by the process's call center ([TaoCallCenter.attach]). */
    @Volatile var onCalls: ((List<TaoCallObject>) -> Unit)? = null
    /** Takes what the other side of a call shows in it. Set by the process's call center too. */
    @Volatile var onCallMessage: TaoCallMessages? = null
    /** This account is leaving the device (deleted, wiped, replaced): its call ends before anything that waits. */
    @Volatile var onCallsEnd: (() -> Unit)? = null

    /** This account as the call engine sees it: one per repository, whatever account is open in it. */
    val callHost: TaoCallHost = object : TaoCallHost {
        override val callAccountId: String?
            get() = if (TaoAppLock.hermetic) null else state.value.callAccountId
        override val callDeviceId: String get() = state.value.deviceId
        override val callsHaveVideo: Boolean get() = state.value.supportsCallVideo

        private fun open(): TaoSession = session ?: throw IllegalStateException("no account")

        override suspend fun callRequest(method: String, path: String, body: JSONObject?): JSONObject = open().server.callRequest(method, path, body)

        override fun callPeer(accountId: String): TaoCallPeer? = state.value.contacts
            .firstOrNull { it.accountId == accountId && !taoIsSharedChat(it.accountId) && it.kind != "system" && it.encryptionPublicKey.isNotEmpty() }
            ?.let { TaoCallPeer(it.accountId, it.displayName, it.isBot) }

        override suspend fun sealCallInvite(invite: TaoCallInvite, peerAccountId: String): JSONObject {
            val current = open()
            val contact = state.value.contacts.first { it.accountId == peerAccountId }
            // docs/client.md "Key pinning and the safety code": nothing is sealed to a key held aside.
            check(contact.pendingKeys == null) { appContext.getString(R.string.event_key_changed_paused, contact.displayName) }
            return withContext(Dispatchers.Default) {
                val sealed = current.identity.createMessageEnvelopeAt(current.deviceId, contact.accountId, contact.encryptionPublicKey, invite.toJson(), null, null,
                    memory.clock.nowMillis())
                sealed.toJson()
            }
        }

        override suspend fun openCallInvite(call: TaoCallObject): TaoCallInvite? {
            val current = open()
            val envelope = current.server.envelope(call.invite ?: return null)
            if (envelope.senderAccountId != call.callerAccountId || envelope.recipientAccountId != current.accountId || envelope.delegatedBy != null ||
                envelope.chatId != null || callIsBlocked(envelope.senderAccountId)) return null
            when (checkAll(current, listOf(envelope), fromHistory = false).single()) {
                TaoEnvelopeVerification.Outcome.Verified -> Unit
                TaoEnvelopeVerification.Outcome.UnknownKey -> throw TaoCallerUnchecked()
                is TaoEnvelopeVerification.Outcome.Failed -> return null
            }
            val plaintext = withContext(Dispatchers.Default) {
                try { current.identity.decryptEnvelope(with(TaoEnvelopeVerification) { envelope.toCore() }) } catch (_: Exception) { null }
            } ?: return null
            return TaoCallInvite.fromJson(plaintext, call.callId)
        }

        override suspend fun recordCall(record: TaoCallRecord, peerAccountId: String) {
            detached { send(peerAccountId, record.fallbackText, emptyList(), null, shownText = callLine(record, true), call = record) }
        }

        override fun callIsBlocked(accountId: String): Boolean = TaoBlockList.isBlocked(accountId, state.value.accountId, state.value.blocked)

        override fun callNote(line: String) = log(line)
    }

    private fun callLine(record: TaoCallRecord, outgoing: Boolean): String =
        record.line(outgoing) { id, arguments -> appContext.getString(id, *arguments) }

    /** One opening of the live socket, for [TaoCallLive]; null without an account or a broker with calls. */
    suspend fun callSocket(): TaoCallSocketRequest? =
        if (callHost.callAccountId == null || !state.value.supportsCalls) null else session?.server?.callSocket()

    /** These messages of a chat as they are now, those still there: what a call's screen shows of them. */
    suspend fun messagesNow(contactId: String, messageIds: List<String>): List<TaoMessage> = detached {
        session?.let { current -> chats(current) { messageIds.mapNotNull { id -> message(contactId, id) } } }.orEmpty()
    }

    /** The saved account opened, for a call that a push announces before any screen. Returns now, by the server's clock. */
    suspend fun openForCall(): Long = detached { bootstrap(); memory.clock.nowMillis() }

    /** Translate / Extract Tasks (docs/client-ui.md §4.14): the text leaves end-to-end encryption, the person was told. */
    suspend fun completeAI(action: TaoAIAction, text: String): String =
        (session ?: error("Import your Tao account first.")).server.completeAI(action.prompt(), text)

    // MARK: Contacts and profile

    /**
     * Adds the people of a contact link (`taos://contact-bundle/CODE`, its https form, or the bare
     * code) or one account id. Returns the first one added, to open its chat.
     */
    suspend fun addContact(input: String): String? = detached { addContactNow(input) }

    /**
     * [addContact] for a scanned code. The `mark` of a contact's Baukode says which server it is for (docs/protocol.md
     * "Baukode", "The server mark"): another account may be the one, and with none here no server is asked.
     */
    suspend fun addScannedContact(link: String, mark: UByte?): String? {
        val current = session ?: return null
        if (mark == null) return addContact(link)
        val takes = host?.takesContactCode(this, link, mark) ?: (taoServerMark(current.serverUrl) == mark).also { own ->
            if (!own) emit(appContext.getString(R.string.baukode_other_server))
        }
        return if (takes) addContact(link) else null
    }

    /** A one-line message for the snackbar of the app. */
    fun notify(text: String) {
        emit(text)
    }

    /** A notice for the person, kept in the Activity log too. */
    private fun emit(text: String) {
        activity.append(text)
        mutableEvents.tryEmit(text)
    }

    /** A line for the Activity log only: a copy confirmed on its control, a background failure. */
    fun log(text: String) {
        activity.append(text)
    }

    private suspend fun addContactNow(input: String): String? {
        val current = session ?: return null
        val value = input.trim()
        if (value.isEmpty()) return null
        // docs/client.md "Several accounts", "Links": a link that names another server is for the account there.
        if (taoContactLinkServer(value)?.let { !TaoServerAddress.same(it, current.serverUrl) } == true) {
            host?.openLink(value) ?: emit(appContext.getString(R.string.link_other_server, TaoServerAddress.displayHost(taoContactLinkServer(value).orEmpty())))
            return null
        }
        // Its `code` would otherwise be read as a bundle's.
        if (TaoInviteLink.parseLink(value) != null) {
            emit(appContext.getString(R.string.invite_not_contact))
            return null
        }
        return try {
            val bundleCode = if (value.matches(ACCOUNT_ID)) null else taoContactBundleCode(value)
            val people = if (bundleCode == null) listOf(current.server.account(value))
                else TaoServerClient.contactBundle(current.serverUrl, bundleCode, memory.keyChains).contacts
            addPeople(current, people.filter { it.accountId != current.accountId }.map(RemoteContact::toContact), bundleCode)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_contact_failed, error.message ?: ""))
            null
        }
    }

    /** Puts `added` in the roster and the chats, as a contact link does, and says so. Returns the first one, to open its chat. */
    private suspend fun addPeople(current: TaoSession, added: List<TaoContact>, bundleCode: String? = null): String? {
        // docs/client.md "Contact Requests", "One scan is enough": the bundle's code makes its issuer's
        // acceptance automatic, and the IAM that follows lets their client discover us.
        val accepted = HashSet<String>()
        for (person in added) {
            current.server.addRosterContact(person.accountId)
            if (person.accountId in current.subscribed) continue
            try {
                if (current.server.requestSubscription(person.accountId, bundleCode) == "accepted") accepted += person.accountId
                current.subscribed += person.accountId
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (blocked: TaoServerException) {
                // Blocked by them (docs/client.md "Being blocked"): said, as the request's error.
                if (blocked.isBlocked) emit(appContext.getString(R.string.blocked_by_peer, person.displayName))
                // Switched off by the server admin (docs/client.md "Frozen accounts"): the same, in its words.
                else if (taoAccountFrozen(blocked) != null) emit(appContext.getString(R.string.frozen_peer))
            }
            catch (_: Exception) { } // Asked again before the first send.
        }
        chats(current) { commit ->
            added.forEach { person ->
                val known = contact(person.accountId)
                // A contact bundle says nothing of trust (docs/protocol.md "Account trust"): what the roster said stands.
                // Nor of the technical mark (docs/client.md "Technical accounts"): the roster's stands until its next pull.
                upsertContact(person.copy(iamSent = known?.iamSent ?: false, trust = if (bundleCode != null && known != null) known.trust else person.trust,
                    technical = if (bundleCode != null && known != null) known.technical else person.technical))
            }
            for (accountId in accepted) contact(accountId)?.let { introduceIfNeeded(current, it, commit) }
        }
        if (accepted.isNotEmpty()) flushSoon(current)
        // A bundle carries no kind: the roster says which of them are bots.
        try { syncRoster(current); current.rosterAt = System.currentTimeMillis() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) { activity.append(appContext.getString(R.string.activity_roster_failed, error.message ?: "")) }
        emit(
            if (added.isEmpty()) appContext.getString(R.string.event_no_new_contacts)
            else appContext.resources.getQuantityString(R.plurals.event_contacts_added, added.size, added.size)
        )
        return added.firstOrNull()?.accountId
    }

    /**
     * The people who asked to add this account (docs/client.md "Contact Requests"). One already in
     * the contacts is accepted without asking; one that cannot be looked up waits for the next
     * refresh. A failed refresh keeps the last list and says nothing.
     */
    private suspend fun refreshContactRequests(session: TaoSession) {
        try {
            requestsMutex.withLock {
                val pending = session.server.pendingSubscriptions()
                val contacts = chats(session) { contacts.mapTo(HashSet()) { it.accountId } } ?: return
                val (known, unknown) = taoSplitContactRequests(pending, contacts)
                for (accountId in known) {
                    try { session.server.requestSubscription(accountId); session.subscribed += accountId }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { } // Answered on the next refresh.
                }
                val requests = unknown.mapNotNull { accountId ->
                    try { session.server.account(accountId).toContact() }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { null }
                }
                if (session === this.session) mutableState.update { it.copy(contactRequests = requests) }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { } // The last list stays.
    }

    /**
     * Adds someone who asked to add this account, as a one-person contact link would: our own
     * subscription request first, which accepts theirs. Returns their id, to open the chat.
     */
    suspend fun acceptContactRequest(accountId: String): String? = detached { acceptContactRequestNow(accountId) }

    private suspend fun acceptContactRequestNow(accountId: String): String? {
        val current = session ?: return null
        markAnswering(current, accountId, true)
        return try {
            requestsMutex.withLock {
                val request = mutableState.value.contactRequests.firstOrNull { it.accountId == accountId } ?: return@withLock null
                current.server.requestSubscription(accountId)
                current.subscribed += accountId
                addPeople(current, listOf(request)).also { dropContactRequest(current, accountId) }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_request_failed, error.message ?: ""))
            null
        } finally {
            markAnswering(current, accountId, false)
        }
    }

    /** Declines a request on every device of the account (`revoke`). Not a block: a new request comes back. */
    suspend fun declineContactRequest(accountId: String): Unit = detached { declineContactRequestNow(accountId) }

    private suspend fun declineContactRequestNow(accountId: String) {
        val current = session ?: return
        markAnswering(current, accountId, true)
        try {
            requestsMutex.withLock {
                current.server.revokeSubscription(accountId)
                dropContactRequest(current, accountId)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_request_failed, error.message ?: ""))
        } finally {
            markAnswering(current, accountId, false)
        }
    }

    private fun markAnswering(session: TaoSession, accountId: String, answering: Boolean) {
        if (session === this.session) mutableState.update {
            it.copy(answeringRequests = if (answering) it.answeringRequests + accountId else it.answeringRequests - accountId)
        }
    }

    private fun dropContactRequest(session: TaoSession, accountId: String) {
        if (session === this.session) mutableState.update { it.copy(contactRequests = it.contactRequests.filterNot { request -> request.accountId == accountId }) }
    }

    /** Removes a contact here and on the server, so sibling devices drop it too. */
    suspend fun removeContact(accountId: String): Unit = detached { removeContactNow(accountId) }

    private suspend fun removeContactNow(accountId: String) {
        val current = session ?: return
        if (accountId == current.accountId) return
        try {
            current.server.removeRosterContact(accountId)
            if (openChatId == accountId) { openChatId = null; openThreadRootId = null; scrollTarget = null }
            chats(current) { commit ->
                if (activeChatId == accountId) { activeChatId = null; activeThreadRootId = null }
                applyRoster(emptyList(), setOf(accountId))
                commit.publish = true
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_contact_failed, error.message ?: ""))
        }
    }

    /** A link others open to add this account (`POST /v1/contact-bundles`). */
    suspend fun shareContactLink(): Unit = detached { shareContactLinkNow() }

    private suspend fun shareContactLinkNow() {
        val current = session ?: return
        try {
            val link = current.server.createContactBundle(deviceLabel(), listOf(current.accountId))
            if (session === current) mutableState.update { it.copy(contactLink = link) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_link_failed, error.message ?: ""))
        }
    }

    /**
     * Saves our name and photo and publishes them (docs/client-ui.md §4.16.1, G-14). A server that
     * cannot be reached gets them when this device connects again: they are kept here, marked
     * unpublished. One that refuses them changes nothing. Returns whether they were saved.
     */
    suspend fun updateProfile(name: String, avatar: TaoAvatarChange = TaoAvatarChange.Keep): Boolean = detached { updateProfileNow(name, avatar) }

    private suspend fun updateProfileNow(name: String, avatar: TaoAvatarChange): Boolean {
        val current = session ?: return false
        val clean = name.trim()
        if (clean.isEmpty()) return false
        return profileMutex.withLock {
            val before = identityStore.ownProfile(current.accountId)
            val named = before.copy(name = clean, nameUnpublished = true)
            keepProfile(current, when (avatar) {
                TaoAvatarChange.Keep -> named
                TaoAvatarChange.Remove -> named.copy(avatar = null, video = null, avatarUnpublished = true)
                is TaoAvatarChange.Set -> named.copy(avatar = avatar.avatar, video = avatar.video, avatarUnpublished = true)
            })
            try {
                val told = publishProfile(current)
                emit(appContext.getString(if (told > 0) R.string.event_profile_shared else R.string.event_profile_saved))
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is java.io.IOException || (error as? TaoServerException)?.isPermanent == false) {
                    current.profileDueAt = 0L
                    emit(appContext.getString(R.string.event_profile_saved_offline))
                    true
                } else {
                    // Only what the broker did not take goes back: a still it has stays when its video could not follow.
                    if (identityStore.ownProfile(current.accountId).isUnpublished) keepProfile(current, before)
                    emit(appContext.getString(R.string.event_profile_failed, taoFailureText(error)))
                    false
                }
            }
        }
    }

    /**
     * Sends the profile kept here: the `PUT` first — a photo only when it is marked as not published —
     * then, for a photo picked as a video, the video avatar where the broker keeps them (docs/protocol.md
     * "Video avatars"), then the IAM to every person in the roster, never a bot. A mark goes once the
     * broker has what it marks. Returns how many people it was sent to; under [profileMutex].
     */
    private suspend fun publishProfile(session: TaoSession): Int {
        val own = identityStore.ownProfile(session.accountId)
        val name = own.name?.takeIf(String::isNotBlank) ?: return 0
        val change = when {
            !own.avatarUnpublished -> TaoAvatarChange.Keep
            own.avatar == null -> TaoAvatarChange.Remove
            else -> TaoAvatarChange.Set(own.avatar, own.video)
        }
        // A new account's first device registers in its first sync, which may not have run yet.
        if (!session.registered) { session.server.registerDevice(deviceLabel()); session.registered = true }
        // The broker answers with the video it still holds: a new still or none dropped it, the
        // stored one sent again kept it. That is ours here too, until a new one is in.
        val held = session.server.updateProfile(name, change)
        val wanted = (change as? TaoAvatarChange.Set)?.video?.takeIf { it != held }
        var published = own.copy(video = held, nameUnpublished = false, avatarUnpublished = false)
        // The still is in: until its video is too, the mark stays, so a lost connection sends both again.
        keepProfile(session, if (wanted == null) published else own.copy(nameUnpublished = false))
        if (wanted != null) {
            try {
                if ("avatar-video" in session.server.miniAppCapabilities()) {
                    val bytes = withContext(Dispatchers.IO) { space.avatarVideos.read(wanted) }
                        ?: error(appContext.getString(R.string.avatar_video_unusable))
                    check(session.server.setAvatarVideo(bytes)?.sha256 == wanted.sha256) { "The server did not keep the video." }
                    published = published.copy(video = wanted)
                } else emit(appContext.getString(R.string.event_avatar_video_unsupported))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // A video that will never go leaves its still published.
                if (error !is java.io.IOException && (error as? TaoServerException)?.isPermanent != false) keepProfile(session, published)
                throw error
            }
            keepProfile(session, published)
        }
        // One set on another device is fetched like a contact's.
        if (published.video != null) session.avatarVideosDue = true
        val told = chats(session) { commit ->
            contacts.filter { it.kind == "person" && it.accountId != session.accountId }.onEach { contact ->
                commit.queued += TaoOutboxEntry(UUID.randomUUID().toString(), contact.accountId, TaoOutboxEntry.DIRECT,
                    seal(session, contact, TaoWire.iam(name, published.avatar, published.video), SUPPRESS).toString())
                markIamSent(contact.accountId)
            }.size
        } ?: 0
        flushSoon(session)
        return told
    }

    /** Onboarding ③'s Continue (docs/client-ui.md §4.1): the profile is published, then ④. A refusal stays on ③. */
    suspend fun saveOnboardingProfile(name: String, avatar: TaoAvatarChange): Unit = detached {
        val current = session ?: return@detached
        if (updateProfileNow(name, avatar)) setOnboardingStage(current, TaoOnboardingStage.PEOPLE)
    }

    /** Onboarding ④'s Start Messaging or Skip for Now: the chats. */
    fun finishOnboarding() {
        session?.let { setOnboardingStage(it, null) }
    }

    private fun setOnboardingStage(session: TaoSession, stage: TaoOnboardingStage?) {
        // Past the profile page, a roster with people in it no longer skips anything.
        session.finishOnboardingWithRoster = false
        identityStore.saveOnboardingStage(session.accountId, stage)
        if (session === this.session) mutableState.update { it.copy(onboarding = stage) }
    }

    /**
     * Settings › Storage › Clear Local History (the Apple clients' `clearLocalHistory`): every cached
     * message goes, here and in the store; contacts, pinned chats, drafts and sends on their way stay.
     * History is not replayed again this session — what the server keeps comes back at the next launch.
     */
    suspend fun clearLocalHistory(): Unit = detached {
        val current = session ?: return@detached
        syncMutex.withLock {
            openThreadRootId = null
            scrollTarget = null
            current.readingPositions.clear()
            current.historyLoaded = true
            withContext(Dispatchers.IO) { linkPreviews.clear() }
            chats(current) { commit ->
                clearHistory()
                current.store.clearHistory()
                current.pins.clear(); current.banners.clear()
                current.chatMetadataDue = true // The open chat's are asked for again.
                commit.publish = true
            }
        }
        emit(appContext.getString(R.string.event_history_cleared))
    }

    /** How many messages this device keeps (Settings › Storage). */
    suspend fun localMessageCount(): Int = session?.let { current -> chats(current) { messageCount } } ?: 0

    /** Settings › Server Info (docs/client-ui.md §4.17). */
    suspend fun serverInfo(): TaoServerInfo = (session ?: error("Import your Tao account first.")).server.serverInfo()

    /**
     * The code that moves this account to another device (the Apple clients' transfer code), made now:
     * it carries the private keys and moves the account for ten minutes (docs/protocol.md "Account Transfer QR").
     */
    suspend fun transferQr(): TaoTransferQr? {
        // It carries the private keys: the device owner confirms first, every time (docs/client.md "Confirming the device owner").
        if (!ownerCheck.confirm(TaoOwnerAction.TRANSFER_QR)) return null
        val current = session ?: return null
        // A reissued account's code carries its key chain (docs/protocol.md "Account Transfer QR"), which
        // may first have to come from the broker; without one the code cannot be made.
        val chain = try {
            ownKeyChainForTransfer(current)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        if (chain == null) {
            emit(appContext.getString(R.string.transfer_key_chain_unknown))
            return null
        }
        // docs/protocol.md "Account transfer v2": on a broker that lists `transfer-v2` only the rendezvous is offered,
        // never the QR with the keys. The broker is asked now; unreachable, what it last said.
        val v2 = try {
            taoOffersTransferV2(withContext(Dispatchers.IO) { taoCapabilities(current.server.serverInfoJson()) })
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            current.server.supportsTransferV2 ?: run {
                emit(appContext.getString(R.string.event_transfer_failed, error.message ?: error.javaClass.simpleName))
                return null
            }
        }
        if (v2 == true) return transferOffer(current, chain)
        // The payload's created_at, by the corrected clock (docs/protocol.md "The device's clock"); the code is hidden by the same one.
        val madeAt = memory.clock.nowMillis()
        // It carries this device's server too (docs/protocol.md "Account Transfer QR", `server_url`).
        return withContext(Dispatchers.Default) {
            TaoTransferQr(current.identity.transferLinkAt(current.deviceId, deviceLabel(), current.serverUrl, chain, (madeAt / 1000).toULong()), madeAt)
        }
    }

    /**
     * docs/protocol.md "Account transfer v2", step 1: a rendezvous at the broker and the invitation to show — the
     * server, the rendezvous, the secret and the offer key, no account keys. The payload itself is made on Add,
     * with `chain`, and leaves sealed to the key of the device that joined.
     */
    private suspend fun transferOffer(current: TaoSession, chain: String): TaoTransferQr? = try {
        val (transferId, expiresAt) = withContext(Dispatchers.IO) { current.server.createTransfer() }
        val offer = withContext(Dispatchers.Default) { TaoTransferOffer() }
        val server = normalizeServerOriginData(current.serverUrl) ?: current.serverUrl
        val driver = TaoTransferOfferV2(transferId, offer.link(server, transferId), expiresAt, offer, current.server.transferOfferApi,
            payload = {
                withContext(Dispatchers.Default) {
                    current.identity.transferLinkAt(current.deviceId, deviceLabel(), current.serverUrl, chain, memory.clock.nowSeconds().toULong())
                }
            }, now = memory.clock::nowMillis)
        TaoTransferQr(driver.link, memory.clock.nowMillis(), driver)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        emit(appContext.getString(R.string.event_transfer_failed, error.message ?: error.javaClass.simpleName))
        null
    }

    /** The offered rendezvous's Add, Cancel and closing, off the screen's own scope so a closed dialog still cancels it. */
    fun addTransferDevice(offer: TaoTransferOfferV2) {
        scope.launch { offer.add() }
    }

    fun closeTransferOffer(offer: TaoTransferOfferV2) {
        if (!offer.finished) scope.launch { offer.cancel() }
    }

    /** A v2 rendezvous ended on the offering side: what it says, as a toast (past its ten minutes, the hidden code's dialog says it). */
    fun transferOfferEnded(phase: TaoTransferOfferV2.Phase) {
        when (phase) {
            is TaoTransferOfferV2.Phase.Delivered -> emit(appContext.getString(R.string.transfer_v2_delivered, phase.label))
            is TaoTransferOfferV2.Phase.Ended -> phase.failure?.takeIf { it != TaoTransferV2Failure.EXPIRED }?.let { emit(it.message(appContext)) }
            else -> Unit
        }
    }

    /** Whether this account's broker is known to offer transfers v2 (its last `GET /v1/server-info`). */
    fun transferV2Known(): Boolean = session?.server?.supportsTransferV2 == true

    // MARK: Receiving a v2 transfer (docs/protocol.md "Account transfer v2", steps 2 and 5)

    private var transferReceiveJob: Job? = null

    /**
     * A `taos://link-device` link — scanned (`viaLink` false) or opened or pasted — on this device: it joins the
     * rendezvous on the link's server with this device's name, shows the code until the other device adds it, opens
     * the payload and reads it as any transfer, with the same questions ([checkTransfer]).
     */
    private fun receiveTransferV2(link: String, viaLink: Boolean) {
        val join = try {
            TaoTransferJoin(link.trim())
        } catch (_: Exception) {
            emit(TaoTransferV2Failure.NOT_LINK.message(appContext))
            return
        }
        transferReceiveJob?.cancel()
        transferReceiveJob = scope.launch {
            val receive = TaoTransferReceiveV2(join, TaoServerClient.transferJoinApi(join.server()))
            try {
                val code = receive.join(taoTransferLabel(deviceLabel()))
                mutableState.update { it.copy(transferV2Waiting = TaoTransferV2Waiting(code, TaoServerAddress.displayHost(receive.server))) }
                val payload = receive.payload()
                mutableState.update { it.copy(transferV2Waiting = null) }
                checkTransfer(payload, viaLink)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: TaoTransferV2Exception) {
                emit(error.failure.message(appContext))
            } catch (error: Exception) {
                emit(appContext.getString(R.string.event_transfer_failed, error.message ?: error.javaClass.simpleName))
            } finally {
                mutableState.update { it.copy(transferV2Waiting = null) }
                join.close()
            }
        }
    }

    /** Cancel on the code: this device stops waiting; the other one sees the rendezvous end with its ten minutes. */
    fun cancelTransferV2() {
        transferReceiveJob?.cancel()
        transferReceiveJob = null
        mutableState.update { it.copy(transferV2Waiting = null) }
    }

    /**
     * The key chain this account's transfer code carries: `""` for an account that never reissued its
     * keys; else the chain this process holds, or the account's own from the broker's account lookup, up
     * to this device's generation; null when none ends at this device's keys.
     */
    private suspend fun ownKeyChainForTransfer(current: TaoSession): String? {
        val generation = current.identity.keyGeneration().toInt()
        if (generation == 0) return ""
        val own = current.identity.publicIdentity()
        fun holding(): String? {
            val known = org.json.JSONArray(memory.keyChains.chain(current.accountId)?.first ?: return null)
            if (known.length() < generation) return null
            val chain = org.json.JSONArray().apply { for (index in 0 until generation) put(known.get(index)) }.toString()
            return chain.takeIf { verifyKeyChainData(current.accountId, it, own.signingPublicKey, own.encryptionPublicKey) }
        }
        holding()?.let { return it }
        withContext(Dispatchers.IO) { current.server.account(current.accountId) }
        return holding()
    }

    /**
     * A `taos://` link opened from outside: a contact link, which asks before it adds anyone, or
     * an account transfer — which asks first whether to take that account (and its keys and server)
     * here. Returns nothing to open: a contact's chat opens after the question's Add.
     */
    suspend fun handleLink(link: String): String? = detached { handleLinkNow(link) }

    private suspend fun handleLinkNow(link: String): String? {
        val value = link.trim()
        // docs/client.md "Registration by invitation": an invitation is for an account still to make.
        TaoInviteLink.parseLink(value)?.let { invite ->
            if (session == null) mutableState.update { it.copy(pendingInvite = invite) }
            else emit(appContext.getString(R.string.invite_already_have_account))
            return null
        }
        // docs/protocol.md "Account transfer v2": an invitation joins the rendezvous; the payload is asked about as a link's.
        if (transferV2IsLink(value)) {
            receiveTransferV2(value, viaLink = true)
            return null
        }
        if (value.startsWith("taos://transfer-account", ignoreCase = true)) {
            // A link asks first, with an account here or none (docs/protocol.md "Account Transfer QR").
            checkTransfer(value, viaLink = true)
            return null
        }
        askContactBundleNow(value)
        return null
    }

    /**
     * A contact link opened from outside, or tapped in a message: its bundle is fetched and the
     * people it would add wait for Add ([confirmContactBundle]); nothing is written before. Needs an
     * account, as adding does. One that adds nobody says so and asks nothing.
     */
    private suspend fun askContactBundleNow(link: String) {
        val current = session ?: return
        try {
            val code = taoContactBundleCode(link)
            val people = TaoServerClient.contactBundle(current.serverUrl, code, memory.keyChains).contacts
            if (session !== current) return
            val question = TaoContactBundleQuestion.of(code, people, current.accountId)
            if (question == null) emit(appContext.getString(R.string.event_no_new_contacts))
            else mutableState.update { it.copy(pendingContactBundle = question) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_contact_failed, error.message ?: ""))
        }
    }

    /** The question's Add: exactly the people it named are added, as a contact link adds them. Returns the first, to open its chat. */
    suspend fun confirmContactBundle(): String? = detached {
        val question = mutableState.value.pendingContactBundle ?: return@detached null
        mutableState.update { it.copy(pendingContactBundle = null) }
        val current = session ?: return@detached null
        try {
            addPeople(current, question.people.filter { it.accountId != current.accountId }.map(RemoteContact::toContact), question.code)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.event_contact_failed, error.message ?: ""))
            null
        }
    }

    /** The question's Cancel: nothing is added. */
    fun dismissContactBundle() {
        mutableState.update { it.copy(pendingContactBundle = null) }
    }

    private fun deviceLabel(): String {
        val manufacturer = Build.MANUFACTURER.orEmpty().replaceFirstChar { it.uppercase() }
        val model = Build.MODEL.orEmpty()
        return (if (model.startsWith(manufacturer, ignoreCase = true)) model else "$manufacturer $model").trim().ifEmpty { "Android" }
    }

    // MARK: Encrypted files and the file vault

    private fun vaultDeviceState(url: String, own: String, device: String) =
        TaoFileVaultDeviceState(taoVaultDeviceFile(vaultRoot, url, own, device), space.storeKey.sealer())

    suspend fun setFileVaultEnabled(enabled: Boolean): Unit = detached { setFileVaultEnabledNow(enabled) }

    private suspend fun setFileVaultEnabledNow(enabled: Boolean) {
        val current = session ?: return
        val active = current.identity
        val config = mutableState.value.fileVault ?: return
        if (vaultSetting) return
        val own = current.accountId
        val url = current.serverUrl; val device = identityStore.deviceId(); val boundStore = current.store
        fun current() = identity === active && identityStore.serverUrl() == url && identityStore.deviceId() == device
        vaultSetting = true; vaultJob?.cancel()
        mutableState.update { it.copy(fileVaultBusy = true) }
        try {
            withContext(Dispatchers.IO) {
                val backfill = if (enabled) TaoFileVaultJournal.candidates(boundStore.messages(own), own) else emptyList()
                check(current()) { "Account changed while updating file access" }
                vaultDeviceState(url, own, device).desire(enabled, config.accountId, backfill)
            }
            if (current()) mutableState.update { it.copy(fileVaultEnabled = enabled, fileVaultRetrying = false) }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (current()) mutableState.update { it.copy(fileVaultRetrying = true) } }
        finally {
            vaultSetting = false
            if (current()) { mutableState.update { it.copy(fileVaultBusy = false) }; kickFileVault(force = true) }
        }
    }

    private fun noteLocalSavedFileVault(entry: TaoOutboxEntry, active: TaoIdentity) {
        val url = identityStore.serverUrl() ?: return; val device = identityStore.deviceId()
        val own = active.publicIdentity().accountId
        val envelope = JSONObject(entry.envelopeJson)
        if (envelope.optString("sender_device_id") != device) return
        val payload = entry.payloadJson?.let(::JSONObject) ?: return
        val saved = TaoMessage(entry.id, own, "", envelope.getLong("sent_at"), null, true, "sent",
            attachments = TaoAttachment.decode(payload.optJSONArray("attachments")))
        val candidates = TaoFileVaultJournal.candidates(listOf(saved), own)
        if (candidates.isEmpty()) return
        vaultScope.launch {
            try {
                if (identity !== active || identityStore.serverUrl() != url || identityStore.deviceId() != device) return@launch
                vaultDeviceState(url, own, device).noteLocal(candidates)
                if (identity === active && identityStore.serverUrl() == url && identityStore.deviceId() == device) kickFileVault(force = true)
            } catch (_: Exception) { if (identity === active) mutableState.update { it.copy(fileVaultRetrying = true) } }
        }
    }

    @Synchronized
    private fun kickFileVault(force: Boolean = false) {
        val active = identity ?: return
        if (vaultSetting || mutableState.value.fileVaultBusy || vaultJob?.isActive == true || (!force && System.currentTimeMillis() - lastVaultRefresh < 60000)) return
        val url = identityStore.serverUrl() ?: return; val device = identityStore.deviceId()
        lastVaultRefresh = System.currentTimeMillis()
        vaultJob = vaultScope.launch { vaultMutex.withLock {
            fun current() = identity === active && identityStore.serverUrl() == url && identityStore.deviceId() == device
            suspend fun validate() { coroutineContext.ensureActive(); check(current()) { "Account changed while sharing files" } }
            try {
                validate()
                val own = active.publicIdentity().accountId
                val book = vaultDeviceState(url, own, device)
                val state = book.snapshot()
                val server = TaoServerClient(url, active, device, memory, onDeviceWiped = ::deviceWiped)
                var config = mutableState.value.fileVault
                if (force || lastVaultDiscovery == 0L || System.currentTimeMillis() - lastVaultDiscovery >= 300000 || state.has("local") || state.has("desired")) {
                    config = server.fileVaultInfo(); validate(); lastVaultDiscovery = System.currentTimeMillis()
                }
                if (config == null) {
                    book.stage(null, false, null)
                    mutableState.update { if (current()) it.copy(fileVault = null, fileVaultEnabled = false) else it }; return@launch
                }
                val desired = state.optJSONObject("desired")
                val enabled: Boolean
                if (desired != null) {
                    mutableState.update { if (current()) it.copy(fileVaultEnabled = desired.getBoolean("enabled"), fileVaultBusy = true) else it }
                    enabled = server.setFileVaultEnabled(desired.getBoolean("enabled")); validate()
                    book.confirm(desired.getString("revision"), config.accountId)
                } else enabled = server.fileVaultEnabled()
                validate()
                mutableState.update { if (current()) it.copy(fileVault = config, fileVaultEnabled = enabled, fileVaultBusy = false, fileVaultRetrying = false) else it }
                val journal = TaoFileVaultJournal(taoVaultJournalFile(vaultRoot, url, own, device, config.accountId), space.storeKey.sealer())
                book.stage(journal, enabled, config.accountId)
                validate()
                mutableState.update { if (current()) it.copy(fileVaultShared = journal.completedCount) else it }
                if (!enabled || journal.pendingIds.isEmpty()) return@launch
                val recipient = server.account(config.accountId, maxJsonBytes = 1024L * 1024)
                validate()
                for (id in journal.pendingIds) {
                    validate()
                    if (book.snapshot().optJSONObject("desired")?.optBoolean("enabled", true) == false) return@launch
                    if (!server.fileVaultEnabled()) {
                        validate(); mutableState.update { if (current()) it.copy(fileVaultEnabled = false) else it }; break
                    }
                    validate()
                    // A file in parts is every part's reader (docs/protocol.md "Big files in parts").
                    val readerIds = JSONObject(journal.payload(id)).optJSONObject("attachment")?.optJSONObject("blob")
                        ?.let { TaoBlobDescriptor.fromJson(it).fileIds } ?: listOf(id)
                    try { readerIds.forEach { server.addFileReader(it, config.accountId) } }
                    catch (error: TaoServerException) {
                        validate()
                        if (error.status == 404 && error.code in setOf("file_not_found", "file not found")) { journal.finish(id, shared = false); continue }
                        if (error.status == 403) { lastVaultDiscovery = 0L; return@launch }
                        throw error
                    }
                    validate()
                    val envelope = journal.envelope(id) ?: outboxMutex.withLock {
                        validate()
                        active.createMessageEnvelopeAt(device, config.accountId, recipient.encryptionPublicKey, journal.payload(id), SUPPRESS, null,
                            memory.clock.nowMillis()).toJson()
                            .also { journal.rememberEnvelope(id, it) }
                    }
                    validate()
                    server.sendEnvelope(envelope, maxJsonBytes = 65536)
                    validate()
                    journal.finish(id, shared = true)
                    mutableState.update { if (current()) it.copy(fileVaultShared = journal.completedCount) else it }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { if (current()) mutableState.update { it.copy(fileVaultRetrying = true) } }
            finally { if (current() && !vaultSetting) mutableState.update { it.copy(fileVaultBusy = false) } }
        } }
    }

    @Synchronized private fun blobCache(url: String = checkNotNull(session?.serverUrl), account: String = checkNotNull(session?.accountId)): TaoBlobCache {
        return blobCaches.getOrPut("$url\n$account") { TaoBlobCache(blobRoot, url, account) }
    }

    suspend fun cacheSettings(): TaoCacheSettings = withContext(Dispatchers.IO) { blobCache().settings() }
    suspend fun setCacheSettings(settings: TaoCacheSettings) = withContext(Dispatchers.IO) { blobCache().setSettings(settings) }
    suspend fun isAttachmentPinned(attachment: TaoAttachment): Boolean = withContext(Dispatchers.IO) { attachment.blob?.let { blobCache().isPinned(it) } ?: false }

    /**
     * The bytes of one of `message`'s attachments: inline ones from the store (memory keeps only a
     * marker), lazy ones from the cache or the server. Explicit open/visible media only.
     */
    suspend fun attachmentBytes(message: TaoMessage, attachment: TaoAttachment, onProgress: ((Long, Long) -> Unit)? = null): ByteArray {
        if (!attachment.isStoredInline) return fetchAttachment(attachment, onProgress = onProgress)
        val current = checkNotNull(session)
        val index = message.attachments.indexOf(attachment)
        val stored = withContext(engineThread) {
            if (current.closed) emptyList() else current.store.attachments(message.contactId, message.messageId)
        }
        val full = stored.getOrNull(index)?.takeIf { it.filename == attachment.filename && !it.isStoredInline }
            ?: error("The attachment is no longer stored on this device.")
        return withContext(Dispatchers.Default) { TaoBlobCrypto.decode(full.data) }
    }

    /**
     * Explicit open/visible-media only. Decoding/history/search never calls this. `onProgress` hears
     * a download from the server; a file the cache has is not written to it again. Either way the
     * file is decrypted once (docs/client.md "File transfer"): the decryption that verifies it is
     * the plaintext returned, and the cache keeps a download's ciphertext without opening it again.
     */
    suspend fun fetchAttachment(attachment: TaoAttachment, pin: Boolean = false, onProgress: ((Long, Long) -> Unit)? = null): ByteArray = withContext(Dispatchers.IO) {
        val blob = attachment.blob ?: return@withContext TaoBlobCrypto.decode(attachment.data)
        // The descriptor is the sender's: its parts are counted and added up before anything is read.
        blob.validate()
        val current = checkNotNull(session)
        val cache = blobCache(current.serverUrl, current.accountId)
        cache.cleanup()
        // A cached file is opened once, by the decryption that checks it (docs/client.md "File transfer").
        val plaintext = cache.open(blob) ?: if (blob.parts == null) TaoBlobCrypto.decrypt(blob, downloadBlob(current, cache, blob, onProgress))
            else TaoPartsJoiner(blob.sizeBytes).let { whole ->
                // Room for the parts as they come, not for what the descriptor claims.
                try { eachPart(current, cache, blob, onProgress, whole::append); whole.result() }
                catch (failure: Throwable) { whole.discard(); throw failure }
            }
        if (session !== current) { plaintext.fill(0); error("Account changed while opening file") }
        if (pin && !cache.isPinned(blob)) cache.pinCached(blob, true)
        plaintext
    }

    /**
     * A file in parts (docs/protocol.md "Big files in parts"), part by part in order: each from the cache or
     * the broker, checked and opened on its own and handed to `use`, then wiped — one part in memory at a
     * time. A part already cached is not fetched again, so a download that stopped goes on from the part
     * where it stopped; `onProgress` hears the bytes over all the parts.
     */
    private suspend fun eachPart(current: TaoSession, cache: TaoBlobCache, blob: TaoBlobDescriptor,
                                 onProgress: ((Long, Long) -> Unit)?, use: (ByteArray) -> Unit) {
        val total = blob.ciphertextBytes
        var done = 0L
        for (part in blob.partDescriptors()) {
            val before = done
            val bytes = cache.open(part) ?: TaoBlobCrypto.decrypt(part, downloadBlob(current, cache, part,
                onProgress?.let { report -> { received: Long, _: Long -> report(before + received, total) } }))
            try { use(bytes) } finally { bytes.fill(0) }
            done += part.sizeBytes + 28
            onProgress?.invoke(done, total)
        }
    }

    /**
     * The attachment's plaintext as a file in the open cache (where FileProvider serves it, swept once
     * the hand-off is over, [TaoLocalCaches]): for Open…, the player, Share… and Save. A file in parts is written part by part and never
     * held whole; any other is its bytes, written once.
     */
    suspend fun attachmentOpenFile(message: TaoMessage, attachment: TaoAttachment, filename: String = attachment.filename,
                                   onProgress: ((Long, Long) -> Unit)? = null): java.io.File = withContext(Dispatchers.IO) {
        val target = taoNewOpenFile(appContext.cacheDir, filename)
        try {
            val blob = attachment.blob
            if (blob?.parts == null) {
                val bytes = attachmentBytes(message, attachment, onProgress)
                try { target.writeBytes(bytes) } finally { bytes.fill(0) }
            } else {
                val current = checkNotNull(session)
                val cache = blobCache(current.serverUrl, current.accountId)
                cache.cleanup()
                target.outputStream().use { out -> eachPart(current, cache, blob, onProgress) { out.write(it) } }
                check(target.length() == blob.sizeBytes) { "File plaintext size mismatch" }
                if (session !== current) error("Account changed while opening file")
            }
            target
        } catch (error: Throwable) {
            target.parentFile?.deleteRecursively()
            throw error
        }
    }

    /** Whether a server file is already in this device's cache; reads and decrypts nothing. */
    suspend fun isAttachmentCached(attachment: TaoAttachment): Boolean = withContext(Dispatchers.IO) {
        val blob = attachment.blob ?: return@withContext true
        val current = session ?: return@withContext false
        blobCache(current.serverUrl, current.accountId).contains(blob)
    }

    /**
     * A video bubble on screen (docs/client.md "Attachments"): its file into the cache unless it is
     * there, so the viewer plays it at once. Nothing is decrypted into memory here.
     */
    suspend fun prefetchAttachment(attachment: TaoAttachment, onProgress: ((Long, Long) -> Unit)? = null) {
        withContext(Dispatchers.IO) {
            val blob = attachment.blob ?: return@withContext
            val current = checkNotNull(session)
            val cache = blobCache(current.serverUrl, current.accountId)
            cacheParts(current, cache, blob, pin = false, onProgress)
        }
    }

    /** Every part of `blob` (a file not in parts is its one part) into the cache unless it is there, pinned with `pin`; nothing is decrypted into memory to keep. */
    private suspend fun cacheParts(current: TaoSession, cache: TaoBlobCache, blob: TaoBlobDescriptor, pin: Boolean, onProgress: ((Long, Long) -> Unit)?) {
        val total = blob.ciphertextBytes
        var done = 0L
        for (part in blob.partDescriptors()) {
            val before = done
            if (!cache.contains(part)) downloadBlob(current, cache, part, onProgress?.let { report -> { received: Long, _: Long -> report(before + received, total) } })
            // Pinned as it lands: the parts of a big file must not push each other out of the cache.
            if (pin) cache.pinCached(part, true)
            done += part.sizeBytes + 28
        }
        onProgress?.invoke(total, total)
    }

    /** One transfer per file (`TaoFileTransfers`): a bubble and the viewer opened on it share it. */
    private suspend fun downloadBlob(current: TaoSession, cache: TaoBlobCache, blob: TaoBlobDescriptor,
                                     onProgress: ((Long, Long) -> Unit)?): ByteArray =
        fileTransfers.join("${current.serverUrl}\n${current.accountId}\n${blob.fileId}", onProgress) { report ->
            // A deleted or switched-away account gets nothing written back into its cache.
            current.server.fetchFile(blob, report).also { if (session === current) cache.put(blob, it) }
        }

    suspend fun pinAttachment(attachment: TaoAttachment, pinned: Boolean) {
        val blob = attachment.blob
        if (pinned && blob?.parts != null) withContext(Dispatchers.IO) {
            val current = checkNotNull(session)
            cacheParts(current, blobCache(current.serverUrl, current.accountId), blob, pin = true, onProgress = null)
        }
        else if (pinned) fetchAttachment(attachment, pin = true).fill(0)
        else withContext(Dispatchers.IO) { attachment.blob?.let { blobCache().pinCached(it, false) } }
    }

    /** Local metadata snapshot: do not decode legacy inline data for search. */
    suspend fun localHistorySearchMessages(): List<TaoMessage> {
        val current = session ?: return emptyList()
        val messages = withContext(engineThread) {
            if (current.closed) emptyList() else current.store.contacts().flatMap { current.store.historySearchMessages(it.accountId) }
        }
        return if (session === current) messages else emptyList()
    }

    // MARK: Mini Apps

    suspend fun refreshMiniApps() {
        val current = session ?: return
        val server = current.server
        val info = server.serverInfoJson()
        val capabilities = taoCapabilities(info)
        val supported = "mini-apps-launchpad" in capabilities
        val miniApps = "mini-apps" in capabilities || supported
        val apps = if (supported) server.miniApps() else emptyList()
        if (session !== current) return
        identityStore.saveMiniAppsAdvertised(current.accountId, miniApps)
        current.readStateSupported = "read-state" in capabilities
        mutableState.update { it.copy(miniApps = apps,
            supportsSavedMessages = "saved-messages" in capabilities, supportsEncryptedFiles = "encrypted-files" in capabilities,
            supportsMiniApps = miniApps, supportsMiniAppLaunchpad = supported, supportsMiniAppIcons = "mini-apps-icons" in capabilities,
            supportsMiniAppOrder = "mini-apps-order" in capabilities, supportsAIGateway = "ai-gateway" in capabilities,
            supportsFcmPush = "fcm-push" in capabilities, supportsMessageDelete = "message-delete" in capabilities) }
        noteSecurityCapabilities(current, capabilities)
        noteSystemServer(current, info)
        // docs/client.md "App lock": the broker's interval after an unlock.
        taoAppLockInterval(info)?.let { TaoAppLock.setMinIntervalSeconds(space.slot, it) }
        readAppLockExempt(current, capabilities)
        // Whenever server-info is read anyway, a changed address is followed (docs/client.md "The server's address").
        followPublicUrl(current, taoPublicUrl(info))
    }

    // MARK: Blocking and reporting (docs/client.md "Blocking and reporting")

    /** `GET /v1/blocks`, kept here so a launch knows before its first sync. Only where the broker lists `blocks`. */
    private suspend fun syncBlocks(session: TaoSession) {
        if (!mutableState.value.supportsBlocks) return
        // A failed read throws before anything changes: the kept list stays.
        val blocked = session.server.blocks()
        if (session !== this.session) return
        keepBlocked(session.accountId, blocked)
        mutableState.update { it.copy(blocked = blocked) }
    }

    private val blockListFile get() = TaoBlockList.file(space.filesDir)

    /** The block list kept here for `accountId`; one kept in plain preferences by an earlier build is sealed and moved. */
    private fun keptBlocked(accountId: String): Set<String> {
        val sealer = try { space.storeKey.sealer() } catch (_: Exception) { return identityStore.legacyBlocked(accountId) }
        TaoBlockList.load(blockListFile, sealer, accountId)?.let { kept ->
            identityStore.removeLegacyBlocked(accountId)
            return kept
        }
        val legacy = identityStore.legacyBlocked(accountId)
        if (legacy.isNotEmpty() && keepBlocked(accountId, legacy)) identityStore.removeLegacyBlocked(accountId)
        return legacy
    }

    /** Seals the list into `block-list.tsl`; false when it could not be written (said in the Activity log). */
    private fun keepBlocked(accountId: String, blocked: Set<String>): Boolean = try {
        TaoBlockList.save(blockListFile, space.storeKey.sealer(), accountId, blocked)
        true
    } catch (error: Exception) {
        log(error.message ?: error.javaClass.simpleName)
        false
    }

    /** Contact Info opened: whether the contact is switched off now (docs/client.md "Frozen accounts"). */
    suspend fun refreshFrozenMark(accountId: String) {
        val current = session ?: return
        if (mutableState.value.supportsAccountFreeze) refreshFrozenMark(current, accountId)
    }

    /** Contact Info opened: the list is read again. */
    suspend fun refreshBlocks() {
        val current = session ?: return
        try { syncBlocks(current) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
    }

    private fun noteBlocked(session: TaoSession, accountId: String, blocked: Boolean) {
        if (session !== this.session) return
        val next = mutableState.updateAndGet { it.copy(blocked = if (blocked) it.blocked + accountId else it.blocked - accountId) }.blocked
        keepBlocked(session.accountId, next)
    }

    /**
     * Block (the person said Block in the confirmation): `PUT /v1/blocks/{id}`. A request from that
     * account waiting here is declined with it. The chat stays; nothing reaches into We. A failure is said.
     */
    suspend fun block(accountId: String): Boolean = detached {
        val current = session ?: return@detached false
        try {
            current.server.block(accountId)
            noteBlocked(current, accountId, true)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.blocks_failed, taoFailureText(error)))
            return@detached false
        }
        if (mutableState.value.contactRequests.any { it.accountId == accountId }) declineContactRequestNow(accountId)
        true
    }

    /** Unblock asks nothing: `DELETE /v1/blocks/{id}`, and the chat goes on as it was. */
    suspend fun unblock(accountId: String): Unit = detached {
        val current = session ?: return@detached
        try {
            current.server.unblock(accountId)
            noteBlocked(current, accountId, false)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(appContext.getString(R.string.blocks_failed, taoFailureText(error)))
        }
    }

    /** The messages the report sheet offers for `reportedAccountId` in the chat `contactId` ([taoReportCandidates]). */
    suspend fun reportCandidates(contactId: String, reportedAccountId: String): List<TaoMessage> {
        val current = session ?: return emptyList()
        return chats(current) { taoReportCandidates(allMessages(contactId), reportedAccountId, taoIsSharedChat(contactId)) }.orEmpty()
    }

    /**
     * Send Report (docs/client.md "Blocking and reporting"): each checked message as this client shows
     * it, with its key whenever the envelope is still on the broker and verifies; then the block, when
     * asked. `report_sent`, or `report_too_many` for a 429, or `report_failed`. True when it was sent.
     */
    suspend fun report(reportedAccountId: String, reason: TaoReportReason, comment: String, messages: List<TaoMessage>,
                       alsoBlock: Boolean, miniAppInstanceId: String? = null): Boolean = detached {
        val current = session ?: return@detached false
        val words = TaoNotificationWords.of(appContext)
        try {
            val reported = messages.take(TAO_REPORT_MESSAGES).map { message ->
                TaoReportedMessage(message.transportMessageId ?: message.messageId, taoNotificationText(message, words),
                    message.attachments, messageKey(current, message))
            }
            current.server.report(taoReportBody(reportedAccountId, reason, comment, reported, miniAppInstanceId))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            emit(if ((error as? TaoServerException)?.status == 429) appContext.getString(R.string.report_too_many)
                else appContext.getString(R.string.report_failed, taoFailureText(error)))
            return@detached false
        }
        emit(appContext.getString(R.string.report_sent))
        if (alsoBlock) block(reportedAccountId)
        true
    }

    /**
     * The key that opens the envelope `message` came in (docs/protocol.md "Reports"): fetched again with
     * `GET /v1/history/{device}/around/{id}?limit=1`, its signature checked, the key derived by tao-core —
     * or null when the broker no longer holds it or it does not verify; the message then goes unverified.
     */
    private suspend fun messageKey(session: TaoSession, message: TaoMessage): String? {
        val id = message.transportMessageId ?: return null
        return try {
            val envelope = session.server.historyAround(id, limit = 1).firstOrNull { it.messageId == id } ?: return null
            if (checkAll(session, listOf(envelope), fromHistory = true).single() != TaoEnvelopeVerification.Outcome.Verified) return null
            withContext(Dispatchers.Default) {
                session.identity.messageKeyForEnvelope(with(TaoEnvelopeVerification) { envelope.toCore() })
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
    }

    // MARK: Frozen accounts (docs/client.md "Frozen accounts")

    /**
     * A `403 account_frozen` met by any request of `owner`: this account's own id shows the frozen
     * notice and stops everything but the check (nothing is erased, the outbox keeps what it holds);
     * another id marks that contact until the next roster read.
     */
    private fun accountFrozen(owner: TaoSession, frozenAccountId: String) {
        if (TaoAppLock.hermetic || owner !== session) return
        val contact = taoFrozenContact(frozenAccountId, owner.accountId)
        if (contact != null) {
            mutableState.update { if (contact in it.frozenContacts) it else it.copy(frozenContacts = it.frozenContacts + contact) }
            return
        }
        if (mutableState.value.frozen != null) return
        identityStore.saveFrozen(owner.accountId, null)
        mutableState.update { it.copy(frozen = TaoFrozenNotice(), online = false, status = "") }
        activity.append(appContext.getString(R.string.frozen_title))
        // The loop turns to the check at once.
        kicks.trySend(Unit)
    }

    /** Check Again on the frozen notice (`frozen_still` when the answer is still `frozen: true`). */
    fun checkFreezeAgain() {
        val current = session ?: return
        scope.launch { checkFreeze(current, userInitiated = true) }
    }

    private val freezeChecking = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * `GET /v1/accounts/me/freeze`, the one request a frozen account may sign: `frozen: false` clears
     * the flag and the startup sequence runs again from step 1; `frozen: true` keeps the notice with
     * its `frozen_at`. A failure (offline) leaves it as it is for the next check.
     */
    private suspend fun checkFreeze(current: TaoSession, userInitiated: Boolean) {
        if (TaoAppLock.hermetic || mutableState.value.frozen == null || !freezeChecking.compareAndSet(false, true)) return
        try {
            mutableState.update { state -> state.frozen?.let { state.copy(frozen = it.copy(checking = true, stillFrozen = if (userInitiated) false else it.stillFrozen)) } ?: state }
            val answer = try {
                current.server.freezeState()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                if (taoAccountDeleted(error)) scope.launch { accountGone(current, error) }
                null
            }
            if (session !== current) return
            when {
                answer == null -> mutableState.update { state ->
                    state.frozen?.let { state.copy(frozen = it.copy(checking = false, stillFrozen = it.stillFrozen || userInitiated)) } ?: state
                }
                answer.frozen -> {
                    identityStore.saveFrozen(current.accountId, answer.frozenAt)
                    mutableState.update { state ->
                        state.frozen?.let { state.copy(frozen = it.copy(frozenAt = answer.frozenAt ?: it.frozenAt, checking = false, stillFrozen = it.stillFrozen || userInitiated)) } ?: state
                    }
                }
                else -> {
                    identityStore.clearFrozen(current.accountId)
                    // From step 1 again: registration, server-info, roster, inbox, history and the outbox.
                    current.registered = false; current.serverInfoRead = false
                    current.rosterAt = 0L; current.requestsAt = 0L; current.capabilitiesAt = 0L
                    mutableState.update { it.copy(frozen = null) }
                    activity.append(appContext.getString(R.string.activity_starting))
                    kicks.trySend(Unit)
                }
            }
        } finally {
            freezeChecking.set(false)
        }
    }

    /** `GET /v1/accounts/{id}` as Contact Info opens: whether the contact is switched off now. */
    private suspend fun refreshFrozenMark(current: TaoSession, accountId: String) {
        if (TaoAppLock.hermetic || accountId == current.accountId || taoIsSharedChat(accountId)) return
        val remote = try { current.server.account(accountId) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return }
        if (session !== current) return
        mutableState.update { state ->
            val marks = if (remote.frozen) state.frozenContacts + accountId else state.frozenContacts - accountId
            if (marks == state.frozenContacts) state else state.copy(frozenContacts = marks)
        }
    }

    // MARK: Remote wipe (docs/client.md "Remote wipe")

    private val wiping = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * A `403 device_wiped` met by any request: checked, and then the wipe runs on its own, since it closes the
     * session that request was for (docs/client.md "Signed orders").
     */
    private fun deviceWiped(signal: TaoWipeSignal) {
        if (!TaoAppLock.hermetic) scope.launch { followWipe(signal, fromPush = false) }
    }

    /**
     * FCM's `kind: wipe` (TaoPushService), within the push's time: acted on only when it names this
     * install's device — erased for an order that checks, else `push_wipe_unconfirmed`. True when it was.
     */
    fun isFor(push: TaoWipePush): Boolean = push.isFor(identityStore.storedDeviceId())

    /** Its broker was given no `push_tag` for this account, so a push without one may be its. */
    val pushUntagged: Boolean get() = push.registered?.pushTag.isNullOrEmpty()

    suspend fun wipeFromPush(push: TaoWipePush): Boolean {
        if (TaoAppLock.hermetic || !push.isFor(identityStore.storedDeviceId())) return false
        detached { followWipe(push.signal(), fromPush = true) }
        return true
    }

    // MARK: Signed orders (docs/client.md "Signed orders")

    /** The holder the checks run against for `current`: its keys, generation, own chain and the pinned server admin. */
    private suspend fun orderHolder(current: TaoSession): String {
        val pinned = withContext(engineThread) { current.engine.groups.meta.serverAdmin } ?: orderStore.pinnedAdmin(current.accountId)
        return TaoSignedOrders.holderJson(current.accountId, current.deviceId, current.own.signingPublicKey,
            current.identity.keyGeneration().toInt(), memory.keyChains.chain(current.accountId)?.first,
            pinned, pinned?.let { memory.keyChains.chain(it)?.first })
    }

    /** The same holder without an open account (a wipe push to a process that opened none): from the stored keys. */
    private suspend fun storedOrderHolder(): Pair<String, String>? {
        val identity = try { withContext(Dispatchers.IO) { identityStore.loadIdentity() } }
            catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null } ?: return null
        return try {
            val own = identity.publicIdentity()
            val device = identityStore.storedDeviceId() ?: return null
            val pinned = orderStore.pinnedAdmin(own.accountId)
            own.accountId to TaoSignedOrders.holderJson(own.accountId, device, own.signingPublicKey, identity.keyGeneration().toInt(),
                memory.keyChains.chain(own.accountId)?.first, pinned, pinned?.let { memory.keyChains.chain(it)?.first })
        } finally {
            identity.close()
        }
    }

    /** A wipe from the broker: erased only on an order that checks; anything else stops the account here and asks. */
    private suspend fun followWipe(signal: TaoWipeSignal, fromPush: Boolean) {
        val current = session
        val (accountId, holder) = if (current != null) current.accountId to orderHolder(current) else storedOrderHolder() ?: return
        when (val verdict = TaoSignedOrders.wipeVerdict(signal, holder)) {
            is TaoOrderVerdict.Follow -> wipe(verdict.by)
            is TaoOrderVerdict.Unconfirmed -> {
                if (current != null && current === session) orderUnconfirmed(current, TaoNoticeKind.UNCONFIRMED_WIPE, verdict.by)
                else orderStore.saveUnconfirmed(accountId, TaoKeysLeftOutNotice(System.currentTimeMillis(), kind = TaoNoticeKind.UNCONFIRMED_WIPE, by = verdict.by))
                if (fromPush) notifier.showSystem(appContext.getString(R.string.push_title), appContext.getString(R.string.push_wipe_unconfirmed))
            }
        }
    }

    /** A `410` for `current`: it leaves this device on a signed deletion; anything else stops it here and asks. */
    private suspend fun accountGone(current: TaoSession, error: Throwable) {
        val signal = taoDeletionSignal(error) ?: return
        if (session !== current) return
        if (TaoSignedOrders.deletionFollows(signal, orderHolder(current))) leaveAccount(current, TaoAccountGone.DELETED_ELSEWHERE)
        else orderUnconfirmed(current, TaoNoticeKind.UNCONFIRMED_DELETION,
            signal.statement?.optString("deleted_by")?.takeIf { it == TaoWipeMarker.BY_ACCOUNT || it == TaoWipeMarker.BY_ADMIN })
    }

    /**
     * An order nobody signed (docs/client.md "Signed orders"): the account stops here as for a left-out device —
     * every request fails before it is sent, the loop only asks again — the flag is kept, and the notice covers
     * the app. The same order again changes nothing, Keep included.
     */
    private fun orderUnconfirmed(owner: TaoSession, kind: TaoNoticeKind, by: String?) {
        if (owner !== session) return
        owner.server.stopped = true
        owner.orderCheckedAt = System.currentTimeMillis()
        val shown = mutableState.value.keysLeftOut
        if (shown != null && (shown.kind == kind || shown.kind == TaoNoticeKind.LEFT_OUT)) return
        val notice = TaoKeysLeftOutNotice(System.currentTimeMillis(), kind = kind, by = by)
        if (!TaoAppLock.hermetic) orderStore.saveUnconfirmed(owner.accountId, notice)
        mutableState.update { it.copy(keysLeftOut = notice, online = false, status = "") }
        activity.append(appContext.getString(if (kind == TaoNoticeKind.UNCONFIRMED_WIPE) R.string.order_unconfirmed_wipe_title else R.string.order_unconfirmed_delete_title))
    }

    /** The notice's Keep: hidden until the next launch; nothing reaches the server and the connection line says why. */
    fun keepUnconfirmedOrder() {
        mutableState.update { state ->
            val notice = state.keysLeftOut?.takeIf { it.unconfirmed } ?: return@update state
            state.copy(keysLeftOut = notice.copy(kept = true), online = false, status = appContext.getString(R.string.order_unconfirmed_status))
        }
    }

    /** Erase This Device / Remove from This Device: after the owner check, what a signed order would have done. */
    suspend fun followUnconfirmedOrder() {
        val notice = mutableState.value.keysLeftOut?.takeIf { it.unconfirmed } ?: return
        val current = session ?: return
        val wipe = notice.kind == TaoNoticeKind.UNCONFIRMED_WIPE
        if (!ownerCheck.confirm(if (wipe) TaoOwnerAction.ERASE_DEVICE else TaoOwnerAction.DELETE_ACCOUNT)) return
        if (session !== current) return
        if (wipe) wipe(if (notice.by == TaoWipeMarker.BY_ACCOUNT) TaoWipeMarker.BY_ACCOUNT else TaoWipeMarker.BY_ADMIN)
        else leaveAccount(current, TaoAccountGone.DELETED_ELSEWHERE)
    }

    /**
     * While an order waits unconfirmed, at launch and once a day: one `GET /v1/devices`. A signed order that came
     * meanwhile is followed (its `403` reaches [deviceWiped]; a `410` here); a `200` clears the flag and starts again.
     */
    private suspend fun recheckOrder(current: TaoSession) {
        if (mutableState.value.keysLeftOut?.unconfirmed != true || session !== current) return
        current.orderCheckedAt = System.currentTimeMillis()
        try {
            current.server.orderCheck()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (taoAccountDeleted(error)) accountGone(current, error)
            return
        }
        if (session !== current) return
        orderStore.clearUnconfirmed(current.accountId)
        current.server.stopped = false
        current.registered = false; current.serverInfoRead = false
        current.rosterAt = 0L; current.requestsAt = 0L; current.capabilitiesAt = 0L
        mutableState.update { it.copy(keysLeftOut = null, status = "") }
        activity.append(appContext.getString(R.string.activity_starting))
        kicks.trySend(Unit)
    }

    @Volatile private var unprovenNotedAt = 0L

    /** `key_rotated` whose chain proves nothing: said in the status and the activity log, at most once a minute; nothing else. */
    private fun keyRotationUnproven(session: TaoSession) {
        val now = System.currentTimeMillis()
        if (session !== this.session || now - unprovenNotedAt < TaoSignedOrders.UNPROVEN_NOTE_MS) return
        unprovenNotedAt = now
        val text = appContext.getString(R.string.key_rotated_unproven)
        mutableState.update { it.copy(status = text) }
        activity.append(text)
    }

    /** The admin's orders and deletions already asked about in this launch (docs/client-ui.md §4.22.14). */
    private val askedOrders = java.util.Collections.synchronizedSet(HashSet<String>())
    private val orderQuestions = java.util.concurrent.ConcurrentLinkedQueue<TaoOrderQuestion>()

    /**
     * The server admin's client, at launch and when the groups revision changes: the orders and deletions that wait
     * for its signature, each asked about once a launch. True once this revision is settled: read, or not the admin's.
     */
    private suspend fun askUnsignedOrders(session: TaoSession, admin: String?): Boolean {
        if (!mutableState.value.supportsSignedOrders || session !== this.session) return false
        if (admin != session.accountId) return true
        val list = try { session.server.unsignedOrders() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return false }
        list.wipes.filter { askedOrders.add(it.key) }.forEach { orderQuestions.add(TaoOrderQuestion.Wipe(it)) }
        list.deletions.filter { askedOrders.add(it.key) }.forEach { orderQuestions.add(TaoOrderQuestion.Deletion(it)) }
        nextOrderQuestion()
        return true
    }

    private fun nextOrderQuestion() {
        mutableState.update { state -> if (state.orderQuestion != null) state else state.copy(orderQuestion = orderQuestions.poll()) }
    }

    /** Not Now: asked again at the next launch. */
    fun declineOrderQuestion() {
        mutableState.update { it.copy(orderQuestion = null) }
        nextOrderQuestion()
    }

    /** Sign: after the owner check, signed with this account's key at the stored time and sent; a failure says the server's error. */
    suspend fun signOrderQuestion() {
        val question = mutableState.value.orderQuestion ?: return
        mutableState.update { it.copy(orderQuestion = null) }
        try {
            val current = session ?: return
            val action = if (question is TaoOrderQuestion.Wipe) TaoOwnerAction.ERASE_DEVICE else TaoOwnerAction.DELETE_ACCOUNT
            if (!ownerCheck.confirm(action)) return
            when (question) {
                is TaoOrderQuestion.Wipe -> current.server.signWipeOrder(question.order)
                is TaoOrderQuestion.Deletion -> current.server.signDeletion(question.deletion)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            notify(taoFailureText(error))
        } finally {
            nextOrderQuestion()
        }
    }

    /**
     * Erases everything TaoS keeps here (docs/client.md "Remote wipe", Android): the acknowledgement is
     * signed with the keys still in memory; the session closes; the Keystore keys, every TaoS database,
     * `filesDir`, `cacheDir` and the preference files go — the device id and the server address with
     * them — notifications and queued work are cancelled; the marker is written; the acknowledgement is
     * sent; the Mini Apps' WebView storage is cleared on the main thread. The app shows the wiped screen.
     */
    private suspend fun wipe(by: String) = eraseAccount(by)

    /** `by`: who ordered it ([TaoWipeMarker]); null when the person signed this device out, which nobody waits to hear. */
    private suspend fun eraseAccount(by: String?) {
        if (!wiping.compareAndSet(false, true)) return
        val name = host?.nameOf(space.slot).orEmpty()
        var leaving: TaoLeaving? = null
        try {
            gate.withLock {
                val current = session
                // Already erased, and nothing came since: a stray request of the old session says so again.
                if (current == null && (by == null || mutableState.value.wiped != null) && !identityStore.hasIdentity()) return
                onCallsEnd?.invoke()
                loopJob?.cancel()
                vaultJob?.cancel(); lastVaultRefresh = 0L; lastVaultDiscovery = 0L
                val identity = current?.identity ?: try { withContext(Dispatchers.IO) { identityStore.loadIdentity() } }
                    catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
                val url = current?.serverUrl ?: identityStore.serverUrl()
                val device = current?.deviceId ?: identityStore.storedDeviceId()
                val acknowledgement = if (by != null && identity != null && url != null && device != null)
                    try { TaoServerClient(url, identity, device, memory).prepareWipeAcknowledgement() } catch (_: Exception) { null } else null
                withContext(engineThread) {
                    current?.let { it.closed = true; it.store.close() }
                    session = null
                    liveSharing.reset()
                }
                identity?.close()
                openChatId = null; openThreadRootId = null; scrollTarget = null; infoContactId = null
                val marker = by?.let { TaoWipeMarker(it, System.currentTimeMillis()) }
                withContext(Dispatchers.IO) {
                    try { space.avatarVideos.retain(emptySet()) } catch (_: Exception) { }
                    synchronized(this@TaoRepository) { blobCaches.clear() }
                    linkPreviews.enable(false)
                    linkPreviews.clear()
                    // With other accounts here only this one goes; a list that cannot be read is no proof that there are none.
                    // So does an account that is being made beside it and is not in the list yet: it is no part of the one that goes.
                    val alone = accounts == null || host?.makesAnother(space.slot) != true &&
                        try { accounts.read().without(space.slot).spaces.isEmpty() } catch (_: Exception) { false }
                    leaving = if (marker == null) TaoLeaving.SIGNED_OUT else if (alone) TaoLeaving.WIPED_DEVICE else TaoLeaving.WIPED
                    if (alone && marker != null) {
                        taoEraseDevice(appContext, marker)
                        accounts?.erase()
                    } else {
                        try { accounts?.update { list -> list.edit(space.slot) { it.copy(erasing = true) } } } catch (_: Exception) { }
                        notifier.clearAll()
                        taoEraseSpace(space).forEach { activity.append("Not erased: $it") }
                        try { accounts?.update { it.without(space.slot) } } catch (_: Exception) { }
                    }
                    memory.bindings.clear()
                    memory.keyChains.markStore = null
                    memory.keyChains.clear()
                    memory.clock.forget()
                }
                iconCache.evictAll()
                fetchedSigningKeys.clear(); reportedUnverifiedSigners.clear(); publicUrlRefused.clear()
                activity.clear()
                bootstrapped = true
                mutableState.value = TaoAppState(serverUrl = "", ready = true, wiped = marker.takeIf { leaving == TaoLeaving.WIPED_DEVICE })
                withContext(Dispatchers.Main) { if (leaving == TaoLeaving.WIPED_DEVICE) taoEraseWebViewStorage() else taoEraseWebViewStorage(space) }
                try { acknowledgement?.send() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
            }
        } finally {
            wiping.set(false)
            // Last: the host closes this repository, and this coroutine with it.
            leaving?.let { host?.left(this, it, name) }
        }
    }

    // MARK: Signing out (docs/client.md "Signing out")

    /**
     * What Sign Out… has to warn of: whether this is the account's only device — a device being erased is none —
     * or [TaoSignOut.Offline] when the server cannot say.
     */
    suspend fun signOutQuestion(): TaoSignOut {
        return try {
            val devices = inOneSession { withContext(Dispatchers.IO) { it.server.devices() } } ?: return TaoSignOut.Done
            TaoSignOut.Confirm(only = devices.others.none { !it.erasing })
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: TaoServerException) {
            if (error.status >= 500) TaoSignOut.Offline else TaoSignOut.Refused(taoFailureText(error))
        } catch (error: Exception) { notSignedOut(error) }
    }

    private fun notSignedOut(error: Exception) = if (error is java.io.IOException) TaoSignOut.Offline else TaoSignOut.Refused(taoFailureText(error))

    /**
     * `action` in the session there is; again in the one after it when that changed under the request — the first
     * device to ask after another one left reissues the account's keys, and the old ones close. Null without an account.
     */
    private suspend fun <T> inOneSession(action: suspend (TaoSession) -> T): T? {
        var current = session ?: return null
        while (true) {
            try { return action(current) } catch (cancelled: CancellationException) { throw cancelled } catch (error: Exception) {
                // The change holds the gate until the next session is there.
                val next = gate.withLock { session }
                if (next == null || next === current) throw error
                current = next
            }
        }
    }

    /**
     * The person agreed: the server is told first, with this device's own key, and only its answer lets the keys go —
     * a repeat needs them. `only`: they agreed to lose the account's only device.
     */
    suspend fun signOut(only: Boolean): TaoSignOut {
        if (!ownerCheck.confirm(TaoOwnerAction.SIGN_OUT)) return TaoSignOut.Cancelled
        return detached {
            val account = session?.accountId ?: return@detached TaoSignOut.Done
            try {
                // Kept before it is asked: an answer lost with the process is understood at the next start.
                withContext(Dispatchers.IO) { identityStore.saveSignOutAsked(account, true) }
                inOneSession { it.server.signOut(only) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: TaoServerException) {
                if (error.status >= 500) return@detached TaoSignOut.Offline
                withContext(Dispatchers.IO) { identityStore.saveSignOutAsked(account, false) }
                return@detached if (error.status == 409 && error.code == "last_device") TaoSignOut.Confirm(only = true) else TaoSignOut.Refused(taoFailureText(error))
            } catch (error: Exception) {
                return@detached notSignedOut(error)
            }
            eraseAccount(by = null)
            TaoSignOut.Done
        }
    }

    /** Without the server: this device's copy goes, and the device stays in the account's list until another one erases it. */
    suspend fun signOutHere(): TaoSignOut {
        if (!ownerCheck.confirm(TaoOwnerAction.SIGN_OUT)) return TaoSignOut.Cancelled
        detached { eraseAccount(by = null) }
        return TaoSignOut.Done
    }

    /** `403 device_signed_out` from any request: followed only when this device asked for it itself; a broker's word alone erases nothing. */
    private fun signedOut() {
        val current = session ?: return
        if (identityStore.signOutAsked(current.accountId)) scope.launch { if (session === current) eraseAccount(by = null) }
    }

    /** [shut], and waited for: nothing of it writes to the disk after this. */
    suspend fun shutDown() {
        shut().join()
        withTimeoutOrNull(SHUT_WAIT_MS) { scope.coroutineContext[Job]?.join() }
    }

    /** This repository's account left and the device has others: nothing here runs any more. */
    fun shut(): Job = scope.launch(NonCancellable) {
        withContext(engineThread) {
            session?.let { it.closed = true; it.store.close() }
            session = null
            liveSharing.reset()
        }
    }.also { closing -> closing.invokeOnCompletion { scope.cancel(); vaultScope.cancel() } }

    /** The account that was here last is deleted: said on the first run's page (docs/client.md "Deleting the account"). */
    fun sayGone(reason: TaoAccountGone) = mutableState.update { it.copy(accountGone = reason) }

    /** Whether `accountId` is a contact here: whose an untagged push may be (docs/client.md "Several accounts"). */
    fun knows(accountId: String): Boolean = state.value.contacts.any { it.accountId == accountId }

    /**
     * Another app's share goes to another account's chats: this one lets go of it without deleting its files. A chat
     * picked for it here was this account's, even if the other one knows the same person: it is asked for again.
     */
    fun handOverShare(): TaoIncomingShare? = mutableState.getAndUpdate { it.copy(incomingShare = null) }.incomingShare?.copy(target = null)
    fun takeOverShare(share: TaoIncomingShare) {
        mutableState.getAndUpdate { it.copy(incomingShare = share) }.incomingShare?.let(::discardShare)
    }

    /** The wiped screen's Continue (docs/client-ui.md §4.22.5): the marker goes, and the first run shows. */
    fun dismissWiped() {
        TaoWipeMarker.clear(appContext)
        mutableState.update { it.copy(wiped = null) }
    }

    /** Settings › Privacy & Security › Devices: `GET /v1/devices`. */
    suspend fun devices(): TaoDeviceList = (session ?: error("Import your Tao account first.")).server.devices()

    /** Erase… on another device of this account: `POST /v1/devices/{id}/wipe`, then the keys reissued (docs/client.md "Key rotation"). */
    suspend fun eraseDevice(deviceId: String) {
        if (!ownerCheck.confirm(TaoOwnerAction.ERASE_DEVICE)) return
        (session ?: error("Import your Tao account first.")).server.wipeDevice(deviceId)
        if (mutableState.value.supportsKeyRotation) {
            try { reissueKeysConfirmed() } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { notify(appContext.getString(R.string.keys_reissue_failed, taoFailureText(error))) }
        }
    }

    // MARK: Key rotation (docs/client.md "Key rotation")

    /**
     * Start-up: this device's own key, certified by the current signing key — with `device-keys-v2`, its
     * certificate v2 and the claim of its id (docs/client.md "Device request keys") — and the own chain
     * of an account that reissued its keys. An id another installation bound first stops the device.
     */
    private suspend fun registerDeviceKey(session: TaoSession) {
        if (!session.identity.hasDeviceKey()) return
        try {
            if (session.server.claimDeviceKey() == TaoDeviceClaim.TAKEN) { deviceKeyTaken(session); return }
            session.deviceKeyRegistered = true
            if (session.identity.keyGeneration() > 0u && memory.keyChains.chain(session.accountId) == null) session.server.account(session.accountId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            activity.append(appContext.getString(R.string.activity_device_key_failed, taoFailureText(error)))
        }
    }

    private val takingKeys = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * `401 key_rotated` met by any request: this device's package is taken once, on its own, since it replaces the
     * session — on a broker that lists `signed-orders`, only when the chain beside it proves the rotation
     * (docs/client.md "Signed orders"); otherwise nothing changes but the note.
     */
    private fun keyRotated(session: TaoSession, keyChain: org.json.JSONArray?) {
        if (TaoAppLock.hermetic) return
        if (mutableState.value.supportsSignedOrders) {
            val generation = session.identity.keyGeneration().toInt()
            val signing = session.own.signingPublicKey
            val held = TaoSignedOrders.ownHeldChain(memory.keyChains.chain(session.accountId)?.first, generation, signing)
            if (!TaoSignedOrders.keyRotatedProven(session.accountId, signing, generation, held, keyChain)) {
                keyRotationUnproven(session)
                return
            }
        }
        if (!takingKeys.compareAndSet(false, true)) return
        scope.launch { try { takeReissuedKeys(session) } finally { takingKeys.set(false) } }
    }

    /**
     * Another device reissued the keys: the package the broker keeps for this device, opened and
     * checked by the core, becomes this device's identity and the account opens again with it. A
     * device left out — no package, or one that does not check — does not erase itself: it stops
     * talking to the broker, keeps its data and old keys, and shows the notice ([keysLeftOut]).
     */
    private suspend fun takeReissuedKeys(moving: TaoSession) {
        if (mutableState.value.offTheNetwork) return
        val installed = try {
            moving.identity.installKeyPackage(moving.server.keyPackageJson(), moving.deviceId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (TaoKeyPackageFailure.of(error) == TaoKeyPackageFailure.LEFT_OUT) keysLeftOut(moving)
            return
        }
        // docs/client.md "Device request keys": the new session recertifies this device under the new
        // generation (signed with its request key) first, before what was refused goes again.
        reopenWith(moving, installed, recertify = true)
        activity.append(appContext.getString(R.string.activity_keys_taken))
    }

    /**
     * This device was left out of a rotation (docs/client.md "Key rotation"): the flag is kept with the
     * account, every request of the session fails before it is sent, the loop waits, and the notice
     * covers the app until the person erases the device or reads what to do instead.
     */
    private fun keysLeftOut(owner: TaoSession) {
        if (TaoAppLock.hermetic || owner !== session || mutableState.value.keysLeftOut != null) return
        val notice = TaoKeysLeftOutNotice(System.currentTimeMillis())
        owner.server.stopped = true
        identityStore.saveKeysLeftOut(owner.accountId, notice.at)
        mutableState.update { it.copy(keysLeftOut = notice, online = false, status = "") }
        activity.append(appContext.getString(R.string.keys_left_out_title))
    }

    /** The notice's "It was me — erase this device": the erase a remote wipe does, with the keys marker (`wiped_body_keys`). */
    fun eraseLeftOutDevice() {
        if (mutableState.value.keysLeftOut == null) return
        scope.launch { wipe(TaoWipeMarker.BY_KEYS) }
    }

    /** The notice's "It wasn't me": what to do instead shows under the buttons; nothing changes here. */
    fun keysLeftOutNotMe() {
        mutableState.update { state -> state.keysLeftOut?.let { state.copy(keysLeftOut = it.copy(notMe = true)) } ?: state }
    }

    // MARK: Device request keys (docs/client.md "Device request keys")

    /**
     * Another installation bound this device's id first (`409 device_key_bound`, or a claim its own request
     * key cannot answer): as for a device left out, the flag is kept with the account, every request of the
     * session fails before it is sent, and the notice covers the app until the person moves to a new id.
     */
    private fun deviceKeyTaken(owner: TaoSession) {
        if (TaoAppLock.hermetic || owner !== session || mutableState.value.deviceKeyBound != null) return
        val notice = TaoDeviceKeyBoundNotice(System.currentTimeMillis())
        owner.server.stopped = true
        identityStore.saveDeviceKeyBound(owner.accountId, notice.at)
        mutableState.update { it.copy(deviceKeyBound = notice, online = false, status = "") }
        activity.append(appContext.getString(R.string.device_key_bound_title))
    }

    /**
     * The notice's Move to a New ID: a new device id is registered (`POST /v1/devices` with a certificate v2,
     * signed by the account's key), and the account starts again under it with everything kept here —
     * its store is the account's, not the id's. The old id stays one of the account's devices, for the
     * person to erase in Settings › Devices (which reissues the keys). A failure says so, and the notice stays.
     */
    fun moveToNewDeviceId() {
        val current = session ?: return
        val notice = mutableState.value.deviceKeyBound ?: return
        if (notice.moving) return
        mutableState.update { state -> state.deviceKeyBound?.let { state.copy(deviceKeyBound = it.copy(moving = true)) } ?: state }
        scope.launch {
            try {
                val moved = gate.withLock {
                    if (session !== current || current.closed) return@withLock false
                    val identity = withContext(Dispatchers.IO) { identityStore.loadIdentity() } ?: error("Import your Tao account first.")
                    var installed = false
                    try {
                        val newId = java.util.UUID.randomUUID().toString()
                        TaoServerClient(current.serverUrl, identity, newId, memory).registerNewDevice(deviceLabel())
                        withContext(Dispatchers.IO) {
                            identityStore.replaceDeviceId(newId)
                            identityStore.saveDeviceKeyBound(current.accountId, null)
                        }
                        loopJob?.cancel()
                        syncMutex.withLock {
                            saveComposers(current)
                            install(openAccount(identity, identity.publicIdentity(), current.serverUrl, claimLegacy = false).also { it.registered = true })
                        }
                        installed = true
                    } finally {
                        if (!installed) identity.close()
                    }
                    true
                }
                if (moved) notify(appContext.getString(R.string.device_key_bound_moved))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                mutableState.update { state -> state.deviceKeyBound?.let { state.copy(deviceKeyBound = it.copy(moving = false)) } ?: state }
                notify(appContext.getString(R.string.device_key_bound_failed, taoFailureText(error)))
            }
        }
    }

    /** The account opened again with `identity`, its new keys: stored first, then the session replaced. */
    private suspend fun reopenWith(moving: TaoSession, identity: TaoIdentity, recertify: Boolean = false) {
        gate.withLock {
            if (session !== moving || moving.closed) { identity.close(); return }
            withContext(Dispatchers.IO) { identityStore.saveIdentity(identity) }
            loopJob?.cancel()
            syncMutex.withLock {
                saveComposers(moving)
                try {
                    install(openAccount(identity, identity.publicIdentity(), moving.serverUrl, claimLegacy = false).also { it.recertify = recertify })
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    mutableState.update { it.copy(status = error.message ?: appContext.getString(R.string.status_offline)) }
                }
            }
        }
    }

    /** `keys_reissue_failed` with the reason, as Devices shows it. */
    fun keysReissueFailed(reason: String): String = appContext.getString(R.string.keys_reissue_failed, reason)

    @Volatile private var lastDueReissue = 0L

    /** `key_rotation_due` from the inbox: reissue, at most once a minute. */
    private fun reissueKeysWhenDue(session: TaoSession) {
        val now = System.currentTimeMillis()
        if (!mutableState.value.supportsKeyRotation || now - lastDueReissue < 60_000 || session !== this.session) return
        lastDueReissue = now
        scope.launch {
            try { reissueKeysConfirmed() } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { activity.append(appContext.getString(R.string.keys_reissue_failed, taoFailureText(error))) }
        }
    }

    /**
     * Settings › Devices › Reissue Keys…, after Erase…, and when the keys are due (docs/client.md "Key
     * rotation"): new keys, a package for every other device with a key, `POST /v1/accounts/me/keys/rotate`,
     * then the account opens again with them. Another device that was first (`409 key_rotation_stale`)
     * changes nothing here: its rotation reaches this device as a `key_rotated`.
     */
    suspend fun reissueKeys() {
        // Reissue Keys… is the person's: the device owner confirms first. Erase… asked already; a due rotation asks nobody.
        if (!ownerCheck.confirm(TaoOwnerAction.REISSUE_KEYS)) return
        reissueKeysConfirmed()
    }

    private suspend fun reissueKeysConfirmed() {
        val current = session ?: error("Import your Tao account first.")
        val rotation = current.identity.rotate(current.server.devicesJson(), current.deviceId)
        try {
            val answer = current.server.rotateKeys(rotation.bodyJson)
            answer.optJSONArray("key_chain")?.let { memory.keyChains.register(current.accountId, it.toString()) }
        } catch (error: TaoServerException) {
            rotation.identity.close()
            if (error.status == 409 && error.code == "key_rotation_stale") return
            throw error
        }
        reopenWith(current, rotation.identity)
        notify(appContext.getString(R.string.keys_reissued))
    }

    // MARK: The Server feed (docs/client.md "System messages")

    /** The Server feed is on screen ([openSystemFeed]); a chat opened, or another account, closes it. */
    @Volatile private var systemFeedOpen = false

    /** The feed as the screens draw it: titled with the server's `name` ("TaoS" until it is read, docs/client-ui.md §4.17.0), or null with no line yet. */
    private fun systemFeedView(session: TaoSession): TaoSystemFeed? {
        val feed = session.systemFeed
        if (feed.messages.isEmpty()) return null
        return TaoSystemFeed(feed.serverName ?: appContext.getString(R.string.push_title), feed.messages,
            TaoSystemMessages.unread(feed.messages, feed.readUpToId))
    }

    private fun publishSystemFeed(session: TaoSession) {
        if (session !== this.session) return
        mutableState.update { it.copy(systemFeed = systemFeedView(session), systemFeedOpen = systemFeedOpen) }
    }

    /** `next` is the feed now: in the store, then on screen. Under [TaoSession.systemMutex]. */
    private suspend fun keepSystemFeed(session: TaoSession, next: TaoStoredSystemFeed) {
        withContext(engineThread) {
            if (session.closed) return@withContext
            session.systemFeed = next
            session.store.saveSystemFeed(next)
        }
        publishSystemFeed(session)
    }

    /** What `GET /v1/server-info` says of the feed: whether the broker keeps system messages, and the server's name, its title. */
    private suspend fun noteSystemServer(session: TaoSession, info: JSONObject) {
        session.systemSupported = TaoSystemMessages.CAPABILITY in taoCapabilities(info)
        val name = info.optString("name").trim().takeIf(String::isNotEmpty) ?: return
        if (name == session.systemFeed.serverName) return
        session.systemMutex.withLock { keepSystemFeed(session, session.systemFeed.copy(serverName = name)) }
    }

    /**
     * `GET /v1/system-messages?after=<newest id here>`, a page at a time while `has_more` (docs/client.md
     * "System messages", "Keeping up"): after the start, and whenever the inbox names a newer revision.
     * Only where the broker lists `system-messages`. The feed on screen is read at once; a read mark the
     * broker did not take goes again.
     */
    private suspend fun syncSystemMessages(session: TaoSession) {
        if (session.systemSupported != true) return
        // docs/client.md "App lock": news that the admin changed this device's exemption reads it again.
        var lockNews = false
        // docs/client.md "Registration by invitation": someone joined, and is a contact already.
        var rosterNews = false
        val wasSynced = session.systemSynced
        session.systemMutex.withLock {
            var feed = session.systemFeed
            var after = TaoSystemMessages.newestId(feed.messages)
            var reported = session.systemReadReported
            for (page in 0 until SYSTEM_PAGES_AT_MOST) {
                val answer = session.server.systemMessages(after)
                if (answer.messages.any { it.code in TAO_APP_LOCK_MESSAGE_CODES && it.params["device_id"] == session.deviceId }) lockNews = true
                if (TaoSystemMessages.asksForRosterPull(answer.messages)) rosterNews = true
                reported = answer.readUpToId
                feed = feed.copy(messages = TaoSystemMessages.merge(feed.messages, answer.messages), readUpToId = maxOf(feed.readUpToId, answer.readUpToId))
                val newest = TaoSystemMessages.newestId(answer.messages)
                if (!answer.hasMore || newest <= after) break
                after = newest
            }
            session.systemReadReported = reported
            if (feed != session.systemFeed) keepSystemFeed(session, feed)
            session.systemSynced = true
        }
        if (lockNews) readAppLockExempt(session, setOf(TAO_APP_LOCK_EXEMPT))
        // The new contact is in Chats at once, not at the next roster round. The session's first read
        // needs no pull of its own: the same pass pulls the roster right after it.
        if (rosterNews && wasSynced) {
            try {
                syncRoster(session)
                session.rosterAt = System.currentTimeMillis()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { }
        }
        if (systemFeedOpen && foreground.value) markSystemFeedRead(session) else sendSystemRead(session)
    }

    /** The feed opened, or a line arrived while it is open: everything shown is read, here at once and then on the broker. */
    private suspend fun markSystemFeedRead(session: TaoSession) {
        notifier.clear(TaoSystemMessages.FEED_ID)
        session.systemMutex.withLock {
            val feed = session.systemFeed
            val newest = TaoSystemMessages.newestId(feed.messages)
            if (newest > feed.readUpToId) keepSystemFeed(session, feed.copy(readUpToId = newest))
        }
        sendSystemRead(session)
    }

    /** `PUT /v1/system-messages/read` with the newest id read here, when the broker has less; a failure waits for the next sync. */
    private suspend fun sendSystemRead(session: TaoSession) {
        val upTo = session.systemFeed.readUpToId
        if (session.systemSupported != true || upTo <= session.systemReadReported) return
        try {
            session.systemReadReported = maxOf(session.systemReadReported, session.server.markSystemMessagesRead(upTo))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { }
    }

    /** Chats › the Server feed: shown, and read (docs/client.md "System messages"). */
    suspend fun openSystemFeed(): Unit = detached {
        val current = session ?: return@detached
        systemFeedOpen = true
        publishSystemFeed(current)
        markSystemFeedRead(current)
    }

    /** The feed row's one menu item, Mark as Read (docs/client-ui.md §4.17.0). */
    suspend fun markSystemFeedRead(): Unit = detached { session?.let { markSystemFeedRead(it) } }

    fun closeSystemFeed() {
        systemFeedOpen = false
        session?.let(::publishSystemFeed)
    }

    /**
     * docs/client.md "The clock": while the device's clock is off by five minutes or more, a local line
     * says so in the feed — at most once a day; it is never sent, synced or unread.
     */
    private suspend fun noteClockSkew(session: TaoSession) {
        val offset = memory.clock.offsetSeconds
        val now = memory.clock.nowMillis()
        if (!TaoSystemMessages.clockLineDue(offset, session.systemFeed.messages, now)) return
        session.systemMutex.withLock {
            val feed = session.systemFeed
            if (!TaoSystemMessages.clockLineDue(offset, feed.messages, now)) return@withLock
            keepSystemFeed(session, feed.copy(messages = TaoSystemMessages.merge(feed.messages, listOf(TaoSystemMessages.clockLine(offset, now)))))
        }
    }

    /**
     * A push of `kind` `system` (docs/client.md "System messages", "Notifications"): the messages are
     * read up to it, and its notification is worded in the device's language on the messages channel;
     * one that cannot be read keeps the neutral "Message from the server". None while the feed is on
     * screen, nor for one already read on another device.
     */
    suspend fun systemPush(push: TaoSystemPush): Unit = detached {
        bootstrap()
        val current = session ?: return@detached
        // Only a broker that keeps system messages sends their pushes.
        if (current.systemSupported == null) current.systemSupported = true
        try { syncSystemMessages(current) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        if (systemFeedOpen && foreground.value) return@detached
        val feed = current.systemFeed
        val message = feed.messages.firstOrNull { it.id == push.systemId }
        if (message != null && push.systemId <= feed.readUpToId) return@detached
        val text = message?.let { line -> taoSystemWords(line, { null }, ::taoMuteEndText) { id, arguments -> appContext.getString(id, *arguments.toTypedArray()) } }
            ?: appContext.getString(R.string.push_system)
        notifier.showSystem(current.systemFeed.serverName ?: appContext.getString(R.string.push_title), text)
    }

    // MARK: The server's address (docs/client.md "The server's address")

    /** The new addresses that did not check out in this process: logged once, tried again at the next start. */
    private val publicUrlRefused: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    /** Startup step 1a: `GET /v1/server-info`, its `public_url` followed. True when the account is moving to it. */
    private suspend fun readServerInfo(session: TaoSession): Boolean {
        val info = session.server.serverInfoJson()
        session.serverInfoRead = true
        noteSecurityCapabilities(session, taoCapabilities(info))
        noteSystemServer(session, info)
        // docs/protocol.md "The group bot": the bot the admin may put in a group, while the broker offers one.
        session.groupBot = taoGroupBot(info)
        // docs/client.md "App lock": the broker's interval after an unlock, kept for the next lock decisions.
        taoAppLockInterval(info)?.let { TaoAppLock.setMinIntervalSeconds(space.slot, it) }
        readAppLockExempt(session, taoCapabilities(info))
        return followPublicUrl(session, taoPublicUrl(info))
    }

    /**
     * docs/client.md "App lock": whether the server admin exempts this device, from its own entry in
     * `GET /v1/devices`, read with `server-info` where the broker lists `app-lock-exempt` (not exempt
     * elsewhere). A failed read keeps the last answer.
     */
    private suspend fun readAppLockExempt(session: TaoSession, capabilities: Set<String>) {
        if (TaoAppLock.hermetic || session !== this.session) return
        if (TAO_APP_LOCK_EXEMPT !in capabilities) return TaoAppLock.setAdminExempt(space.slot, false)
        val exempt = try {
            taoOwnAppLockExempt(JSONObject(session.server.devicesJson()))
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            null
        }
        if (exempt != null && session === this.session) TaoAppLock.setAdminExempt(space.slot, exempt)
    }

    /** Each control of the security block shows only when the broker lists its capability. */
    private suspend fun noteSecurityCapabilities(session: TaoSession, capabilities: Set<String>) {
        if (session !== this.session) return
        mutableState.update { it.copy(supportsDeviceWipe = "device-wipe" in capabilities, supportsBlocks = "blocks" in capabilities,
            supportsReports = "reports" in capabilities, supportsAccountFreeze = TAO_ACCOUNT_FREEZE in capabilities,
            supportsKeyRotation = TAO_KEY_ROTATION in capabilities, supportsSignedOrders = TaoSignedOrders.CAPABILITY in capabilities,
            supportsPushTags = TAO_PUSH_TAGS in capabilities, supportsSignOut = TAO_DEVICE_SIGN_OUT in capabilities,
            supportsCalls = TaoCalls.CAPABILITY in capabilities,
            supportsCallVideo = TaoCalls.CAPABILITY in capabilities && TaoCalls.VIDEO_CAPABILITY in capabilities) }
        noteMuteSupport(session, TAO_CHAT_MUTE in capabilities)
        // docs/client.md "Key pinning and the safety code", "We's signed member list": signed keys and lists are required.
        session.engine.bundleRequired = TAO_KEY_BUNDLE_V2 in capabilities
        session.weSigned = TAO_WE_SIGNED in capabilities
    }

    /**
     * The broker names `advertised` as its address and it is not the one stored: it is followed once
     * (1) the new address answers `GET /v1/server-info` naming itself, and (2) a signed
     * `GET /v1/accounts/{own}` there answers — so it is the same broker, and it knows this account.
     * True when the move has started ([moveServer], on its own, as it replaces the session this pass
     * runs for). A broker without `public_url` is never followed; push tokens need nothing.
     */
    private suspend fun followPublicUrl(session: TaoSession, advertised: String?): Boolean {
        val target = advertised ?: return false
        if (session.closed || TaoServerAddress.same(target, session.serverUrl) || target in publicUrlRefused) return false
        try {
            val named = taoPublicUrl(TaoServerClient.publicServerInfo(target))
            check(named == target) { "it names ${named ?: "no address"}" }
            TaoServerClient(target, session.identity, session.deviceId, memory).account(session.accountId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            publicUrlRefused += target
            activity.append(appContext.getString(R.string.activity_server_move_failed, TaoServerAddress.displayHost(target),
                (error as? TaoServerException)?.code ?: error.message ?: error.toString()))
            return false
        }
        scope.launch { moveServer(session, target) }
        return true
    }

    /**
     * Moves the account to the broker's new address (step 3 and 4): the session closes, what is kept
     * here under the old address — the database, the encrypted-file cache, the file-vault ledgers —
     * takes the new one's names before anything uses them, so nothing downloads again and no history
     * is lost; the address is stored, and the account opens there again. `server_moved` in the Activity log.
     */
    private suspend fun moveServer(moving: TaoSession, target: String) {
        gate.withLock {
            if (session !== moving || moving.closed) return
            loopJob?.cancel()
            vaultJob?.cancel(); lastVaultRefresh = 0L; lastVaultDiscovery = 0L
            syncMutex.withLock {
                if (session !== moving || moving.closed) return
                saveComposers(moving)
                val old = moving.serverUrl
                val accountId = moving.accountId
                val vaults = mutableState.value.fileVault?.accountId
                withContext(engineThread) {
                    moving.closed = true
                    moving.store.close()
                    session = null
                    liveSharing.reset()
                }
                var url = old
                try {
                    withContext(Dispatchers.IO) {
                        val sealer = space.storeKey.sealer()
                        val ledger = vaultDeviceState(old, accountId, moving.deviceId).snapshot()
                        val vaultIds = setOfNotNull(vaults, ledger.optJSONObject("desired")?.optString("vault"), ledger.optString("backfill_vault"))
                            .filter(String::isNotEmpty)
                        synchronized(this@TaoRepository) { blobCaches.remove("$old\n$accountId") }
                        taoMoveVaultLedger(taoVaultDeviceFile(vaultRoot, old, accountId, moving.deviceId),
                            taoVaultDeviceFile(vaultRoot, target, accountId, moving.deviceId), sealer)
                        vaultIds.forEach { vault ->
                            taoMoveVaultLedger(taoVaultJournalFile(vaultRoot, old, accountId, moving.deviceId, vault),
                                taoVaultJournalFile(vaultRoot, target, accountId, moving.deviceId, vault), sealer)
                        }
                        taoMoveFiles(taoServerScopeMoves(space.database(old, accountId),
                            space.database(target, accountId), blobRoot, old, target, accountId))
                        identityStore.saveServerUrl(target)
                    }
                    url = target
                    push.registered?.takeIf { it.serverUrl == old && it.accountId == accountId }?.let { push.registered = it.copy(serverUrl = target) }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    publicUrlRefused += target
                    activity.append(appContext.getString(R.string.activity_server_move_failed, TaoServerAddress.displayHost(target), error.message ?: error.toString()))
                }
                try {
                    install(openAccount(moving.identity, moving.own, url, claimLegacy = false))
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    mutableState.update { it.copy(status = error.message ?: appContext.getString(R.string.status_offline)) }
                    return
                }
                if (url == target) activity.append(appContext.getString(R.string.server_moved, TaoServerAddress.displayHost(target)))
            }
        }
    }

    suspend fun miniAppIcon(instanceId: String, hash: String): ByteArray? = iconMutex.withLock {
        if (!mutableState.value.supportsMiniAppIcons) return@withLock null
        val current = session ?: return@withLock null
        val key = "${current.serverUrl}|${current.accountId}|$hash"
        iconCache.get(key)?.let { return@withLock it }
        val data = current.server.miniAppIcon(instanceId, hash)
        iconCache.put(key, data)
        data
    }

    suspend fun pinMiniApp(instanceId: String, pinned: Boolean) {
        val current = session ?: error("Import your Tao account first.")
        check(mutableState.value.supportsMiniAppLaunchpad)
        val app = current.server.pinMiniApp(instanceId, pinned)
        if (session === current) {
            val apps = mutableState.value.miniApps
            mutableState.update { it.copy(miniApps = if (apps.any { a -> a.instanceId == instanceId }) apps.map { a -> if (a.instanceId == instanceId) app else a } else listOf(app) + apps) }
            if (mutableState.value.supportsMiniAppOrder) refreshMiniApps()
        }
    }

    suspend fun moveMiniApp(instanceId: String, offset: Int) {
        val current = session ?: error("Import your Tao account first.")
        check(mutableState.value.supportsMiniAppOrder)
        val ids = reorderedMiniAppIds(mutableState.value.miniApps, instanceId, offset) ?: return
        val apps = current.server.orderMiniApps(ids)
        if (session === current) mutableState.update { it.copy(miniApps = apps) }
    }

    suspend fun deleteMiniApp(instanceId: String) {
        val current = session ?: error("Import your Tao account first.")
        check(mutableState.value.supportsMiniAppOrder)
        current.server.deleteMiniApp(instanceId)
        if (session === current) {
            mutableState.update { it.copy(miniApps = it.miniApps.filterNot { app -> app.instanceId == instanceId }) }
            refreshMiniApps()
        }
    }

    /**
     * Opens a Mini App. Its header is the app's own: the title of its launchpad record when this
     * device has one (else the button's), and its bot — the record's, else `botAccountId`, the bot whose
     * message or banner held the button.
     */
    suspend fun launchMiniApp(instanceId: String, title: String, botAccountId: String? = null): TaoMiniAppLaunch {
        require(instanceId.length in 8..128 && instanceId.all { it.isLetterOrDigit() && it.code < 128 || it == '-' || it == '_' }) {
            "Invalid Mini App instance id."
        }
        val current = session ?: error("Import your Tao account first.")
        val base = java.net.URI.create(current.serverUrl)
        val response = try {
            current.server.launchMiniApp(instanceId)
        } catch (unsupported: TaoMiniAppsUnsupported) {
            // The screens show this message as it is.
            throw IllegalStateException(appContext.getString(R.string.mini_apps_unsupported), unsupported)
        }
        val url = base.resolve(response.getString("url"))
        require(url.scheme == base.scheme && url.host == base.host && url.port == base.port && url.userInfo == null) {
            "The Mini App launch URL has an unexpected origin."
        }
        val record = mutableState.value.miniApps.firstOrNull { it.instanceId == instanceId }
        return TaoMiniAppLaunch(instanceId, record?.title?.takeIf(String::isNotBlank) ?: title, url.toString(), record?.botAccountId ?: botAccountId)
    }

    suspend fun miniAppState(instanceId: String): JSONObject =
        (session ?: error("Import your Tao account first.")).server.miniAppState(instanceId)

    suspend fun setMiniAppState(instanceId: String, state: JSONObject, expectedVersion: Long): JSONObject =
        (session ?: error("Import your Tao account first.")).server.setMiniAppState(instanceId, state, expectedVersion)

    suspend fun sendMiniAppEvent(instanceId: String, event: JSONObject): JSONObject {
        val current = session ?: error("Import your Tao account first.")
        val answer = current.server.sendMiniAppEvent(instanceId, event)
        // Server Admin changed who is on We's list: this, the admin's device, signs it (docs/client.md "We's signed member list").
        if (taoWeListCommand(event)) scope.launch {
            try { syncWe(current) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
        }
        return answer
    }

    /**
     * docs/client.md "Retired keys": an outgoing envelope waiting in the outbox that does not verify under this account's
     * current signing key — sealed before the device took new keys — signed again with it: the same envelope and
     * `message_id`, a new `envelope_signature`. Anything else (another account's, a body that is no envelope) as it is.
     */
    private fun signedNow(session: TaoSession, envelope: JSONObject): JSONObject {
        if (envelope.optString("sender_account_id") != session.accountId) return envelope
        val data = taoEnvelopeData(envelope) ?: return envelope
        val holds = try { verifyEnvelopeSignatureData(data, session.own.signingPublicKey) } catch (_: Exception) { false }
        if (holds) return envelope
        val again = try { session.identity.resignEnvelope(data) } catch (_: Exception) { return envelope }
        return JSONObject(envelope.toString()).put("envelope_signature", again.envelopeSignature)
    }

    private fun signedNow(session: TaoSession, copies: JSONArray): JSONArray =
        JSONArray((0 until copies.length()).map { signedNow(session, copies.getJSONObject(it)) })

    private fun MessageEnvelopeData.toJson() = JSONObject()
        // docs/protocol.md "Envelope v2": every envelope the core seals is v2, and says so.
        .apply { version?.let { put("version", it) } }
        // The chat a copy belongs to ("we"), signed on v2 — the broker checks it against the route.
        .apply { chatId?.let { put("chat_id", it) } }
        .put("message_id", messageId)
        .put("sender_account_id", senderAccountId)
        .put("sender_device_id", senderDeviceId)
        .put("recipient_account_id", recipientAccountId)
        .put("sent_at", sentAt)
        .put("nonce", nonce)
        .put("ciphertext", ciphertext)
        .put("envelope_signature", envelopeSignature)
        // Never a push_preview: retired in schema 27 (docs/protocol.md "What a push carries").
        .apply { pushBehavior?.let { put("push_behavior", it) } }

    private companion object {
        /** The Apple clients poll the inbox every 1.5 s while in front. */
        const val POLL_INTERVAL_MS = 1_500L
        const val PROFILE_INTERVAL_MS = 5 * 60_000L
        const val PROFILE_RETRY_MS = 30_000L
        const val CHAT_METADATA_RETRY_MS = 15_000L
        const val MAX_BACKOFF_MS = 30_000L
        const val ROSTER_INTERVAL_MS = 60_000L
        const val CAPABILITIES_INTERVAL_MS = 300_000L
        /** One sync reads at most this many pages of system messages (the broker keeps 200 an account). */
        const val SYSTEM_PAGES_AT_MOST = 10
        /** How long map styles are kept (docs/protocol.md "Maps": at most a day); a server without them, or unreachable, is asked again sooner. */
        const val MAP_STYLES_MS = 86_400_000L
        const val MAP_ABSENT_MS = 3_600_000L
        const val MAP_RETRY_MS = 60_000L
        const val SHUT_WAIT_MS = 5_000L
        const val PUSH_RETRY_MS = 300_000L
        /** The outbox entries that are a bubble in the chat. */
        val SHOWN_ROLES = setOf(TaoOutboxEntry.MESSAGE, TaoOutboxEntry.SAVED, TaoOutboxEntry.WE, TaoOutboxEntry.GROUP)
        /** docs/client.md "Acting on a notification": how long a reply has to go before its chat says it did not. */
        const val REPLY_WAIT_MS = 20_000L
        /** An action's own look at the inbox before it reads the chat. */
        const val ACTION_SYNC_MS = 10_000L
        /** A read the broker could not be told of is tried again for this long. */
        const val ACTION_KEPT_MS = 24 * 60 * 60 * 1000L
        const val CONTACT_REQUESTS_INTERVAL_MS = 300_000L
        const val PRESENCE_EVERY_CYCLES = 3
        const val BANNER_RETRY_MS = 1_500L
        /** How long a tapped notification waits for a sender who is not a contact yet (§3.8). */
        const val NOTIFICATION_SENDER_WAIT_MS = 10_000L
        const val MAX_FLUSH_PASSES = 20
        const val SUBSCRIPTION_ATTEMPTS = 3
        const val SUBSCRIPTION_RETRY_MS = 300L
        /** At most one composer write this often while someone types (docs/client-ui.md §7.2 G-05). */
        const val COMPOSER_SAVE_MS = 2_000L
        /** How long owed reads wait to go to the broker, gathering the ones that follow (docs/protocol.md "Read State"). */
        const val READ_REPORT_DELAY_MS = 1_000L
        /** Rounds of owed reads one send goes through, picking up the ones owed while the last went. */
        const val READ_REPORT_PASSES = 3
        const val SUPPRESS = "suppress"
        const val VOICE_MIME_TYPE = "audio/mp4"
        /** How often a We send reads the list again for members it missed before it settles for what went out. */
        const val WE_SEND_ROUNDS = 3
        /** People who left We and wrote there, looked up per sync at most. */
        const val WE_LOOKUPS_PER_SYNC = 20
        val ACCOUNT_ID = Regex("[A-Za-z0-9]{40,64}")
    }
}

/** Attachment `index` of a message just received: a voice note without a transcript, its bytes inline in `data`. */
internal data class TaoUntranscribedNote(val contactId: String, val messageId: String, val index: Int, val data: String)

/** The notes of a message just received that came without a transcript; as on iOS, a note in an uploaded file is not fetched for one. */
internal fun taoUntranscribedNotes(message: TaoMessage): List<TaoUntranscribedNote> =
    if (message.outgoing) emptyList() else message.attachments.mapIndexedNotNull { index, attachment ->
        attachment.takeIf { it.kind == "audio" && it.description.isNullOrBlank() && it.blob == null && it.data.isNotEmpty() && !it.isStoredInline }
            ?.let { TaoUntranscribedNote(message.contactId, message.messageId, index, it.data) }
    }

/**
 * The body of `POST /v1/messages/delete` for messages of one chat (docs/protocol.md "Deleting
 * Messages"): the chat; the client ids of the messages that have one; every transport id known here,
 * as a message sent before schema 22 is found by nothing else; the encrypted files they referenced.
 * In We only our own: the broker refuses anyone else's, and takes the replies of our root by its
 * thread. An id no broker takes is left out, and so is an empty list.
 */
internal fun taoDeleteRequest(contactId: String, deleted: List<TaoMessage>): JSONObject = JSONObject().apply {
    val messages = if (taoIsSharedChat(contactId)) deleted.filter { it.outgoing } else deleted
    if (taoIsSharedChat(contactId)) put("chat_id", contactId) else put("peer_account_id", contactId)
    fun list(key: String, ids: List<String>) = ids.distinct().takeIf { it.isNotEmpty() }?.let { put(key, JSONArray(it)) }
    list("client_message_ids", messages.filter { it.messageId != it.transportMessageId }.map { it.messageId }.filter(TaoWire::isDeletionKey))
    list("message_ids", messages.mapNotNull { it.transportMessageId }.filter(TaoWire::isDeletionKey))
    list("file_ids", messages.flatMap { message -> message.attachments.flatMap { it.blob?.fileIds.orEmpty() } })
}

/** The transport id an outbox entry goes by: its envelope's, or for We copies our own copy's — the entry's id when it has none. */
internal fun taoOutboxEnvelopeId(entry: TaoOutboxEntry, ownAccountId: String): String {
    val json = JSONObject(entry.envelopeJson)
    val copies = json.optJSONArray("copies") ?: return json.getString("message_id")
    return (0 until copies.length()).mapNotNull { copies.optJSONObject(it) }.firstOrNull { it.optString("recipient_account_id") == ownAccountId }
        ?.optString("message_id")?.takeIf(String::isNotEmpty) ?: entry.id
}

/**
 * One envelope as the inbox or history gave it, checked and opened: its payload, and the plaintext it was read from —
 * kept for a group or We copy held for a member list not applied yet. Both null for one this account cannot open.
 */
internal data class TaoOpened(val envelope: RemoteEnvelope, val payload: TaoPayload?, val plaintext: String?)

/** History as it is replayed: oldest first, so a reaction, receipt or stream finds the message it names. */
internal fun taoReplayOrder(envelopes: List<RemoteEnvelope>): List<RemoteEnvelope> =
    envelopes.sortedWith(compareBy<RemoteEnvelope, Long?>(nullsLast()) { it.serverSequence }.thenBy { it.sentAt })

/** 403 "accepted subscription required": the other side has not accepted this account yet. */
internal val TaoServerException.isSubscriptionRequired: Boolean
    get() = status == 403 && (code ?: message.orEmpty()).contains("subscription", ignoreCase = true)

/** A refusal that sending the same envelope again cannot change. */
internal val TaoServerException.isPermanent: Boolean
    get() = status in 400..499 && status !in setOf(401, 408, 425, 429) &&
        !(status == 409 && (code ?: message.orEmpty()).contains("replay", ignoreCase = true))

/**
 * The accounts of `GET /v1/subscriptions/pending`, once each and in order: the ones already in the
 * contacts, accepted without asking, and the ones shown as requests (docs/client.md "Contact Requests").
 */
internal fun taoSplitContactRequests(pending: List<String>, contacts: Set<String>): Pair<List<String>, List<String>> =
    pending.distinct().partition { it in contacts }

/**
 * A contact link opened from outside — another app, or a `taos://` link tapped in a message — waiting
 * for the person's yes (docs/client.md "Contact Requests"): the people its bundle would add, as
 * fetched, so Add adds exactly them.
 */
internal data class TaoContactBundleQuestion(val code: String, val people: List<RemoteContact>) {
    /** "Ann (7Hq2Lm...Zk9P), …": a name is the bundle's word, so the short id goes with it. */
    fun names(): String = people.joinToString(", ") { person ->
        val short = taoShortAccount(person.accountId)
        if (person.displayName.isBlank()) short else "${person.displayName} ($short)"
    }

    companion object {
        /** The question for `contacts` of the bundle `code`, without this account and repeats; null when it adds nobody. */
        fun of(code: String, contacts: List<RemoteContact>, ownAccountId: String): TaoContactBundleQuestion? =
            contacts.filter { it.accountId != ownAccountId }.distinctBy { it.accountId }
                .takeIf { it.isNotEmpty() }?.let { TaoContactBundleQuestion(code, it) }
    }
}

/** The server a contact link names in `?server=` (docs/client.md "Several accounts", "Links"), as an origin; null when it names none, or no address. */
internal fun taoContactLinkServer(link: String): String? {
    val uri = try { java.net.URI(link.trim()) } catch (_: Exception) { return null }
    if (!uri.scheme.equals("taos", ignoreCase = true) || uri.host != "contact-bundle") return null
    val value = uri.rawQuery?.split('&')?.map { it.split('=', limit = 2) }?.firstOrNull { it.size == 2 && it[0] == "server" }?.get(1) ?: return null
    return TaoServerAddress.normalize(java.net.URLDecoder.decode(value, Charsets.UTF_8.name()))
}

/** The code of a contact link: `taos://contact-bundle/CODE`, `…/v1/contact-bundles/CODE`, `?code=CODE`, or the code itself. */
internal fun taoContactBundleCode(value: String): String {
    val trimmed = value.trim()
    require(trimmed.isNotEmpty()) { "Enter a contact link." }
    val uri = try { java.net.URI(trimmed) } catch (_: Exception) { null }
    if (uri?.scheme != null) {
        val path = uri.path.orEmpty().split('/').filter(String::isNotEmpty)
        if (uri.scheme.equals("taos", ignoreCase = true) && (uri.host == "contact-bundle" || uri.host == "bundle")) path.firstOrNull()?.let { return it }
        if (path.firstOrNull() == "contact-bundle") path.getOrNull(1)?.let { return it }
        path.indexOf("contact-bundles").takeIf { it >= 0 }?.let { index -> path.getOrNull(index + 1)?.let { return it } }
        uri.rawQuery?.split('&')?.map { it.split('=', limit = 2) }?.firstOrNull { it.size == 2 && it[0] == "code" && it[1].isNotEmpty() }
            ?.let { return java.net.URLDecoder.decode(it[1], Charsets.UTF_8.name()) }
    }
    if (trimmed.startsWith("/")) {
        val path = trimmed.split('/').filter(String::isNotEmpty)
        path.indexOf("contact-bundles").takeIf { it >= 0 }?.let { index -> path.getOrNull(index + 1)?.let { return it } }
    }
    return trimmed
}
