package team.oranges.tao

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONObject
import team.oranges.tao.core.CoreException

/** The onboarding pages an account still has ahead of it (docs/client-ui.md §4.1 ③ and ④); none once it is finished. */
internal enum class TaoOnboardingStage { PROFILE, PEOPLE }

/**
 * Whether a roster pull ends onboarding (docs/client-ui.md §4.1 ②): only for an account that arrived by a transfer,
 * still in onboarding, whose roster brought people (`contacts` counts neither this account nor We). An account made
 * here by an invitation never: the broker makes the invitation's creator its contact at registration, so its roster
 * is never empty, and Add Your People still comes (docs/client.md "Registration by invitation").
 */
internal fun taoRosterFinishesOnboarding(arrivedByTransfer: Boolean, contacts: Int, stage: TaoOnboardingStage?): Boolean =
    arrivedByTransfer && contacts > 0 && stage != null

/** How far the first sync since launch has got (docs/client-ui.md §4.21, G-17). */
internal enum class TaoSyncPhase { STARTING, CONTACTS, HISTORY, READY }

/** The only connection words (docs/client-ui.md §4.21): Connected, Updating…, Offline. */
internal enum class TaoConnectionState {
    CONNECTED, UPDATING, OFFLINE;

    companion object {
        fun resolve(online: Boolean, phase: TaoSyncPhase): TaoConnectionState = when {
            !online -> OFFLINE
            phase != TaoSyncPhase.READY -> UPDATING
            else -> CONNECTED
        }
    }
}

/** Connection & Activity's Push row: why this device gets no FCM wake-up, or that it does. */
internal enum class TaoPushStatus { OFF_IN_BUILD, NOT_OFFERED, NOT_REGISTERED, READY }

/** `configured`: the build has a Firebase app; `advertised`: the broker sends FCM; `registered`: it has this device's token. */
internal fun taoPushStatus(configured: Boolean, advertised: Boolean, registered: Boolean): TaoPushStatus = when {
    !configured -> TaoPushStatus.OFF_IN_BUILD
    !advertised -> TaoPushStatus.NOT_OFFERED
    !registered -> TaoPushStatus.NOT_REGISTERED
    else -> TaoPushStatus.READY
}

/**
 * Why a transfer link or QR asks before it is imported (docs/protocol.md "Account Transfer QR",
 * "Confirmation"): another account is here; this account with other signing keys; this
 * account on another server; or no account here and the payload came through a link, not the scanner.
 */
internal enum class TaoTransferConfirmation { ANOTHER_ACCOUNT, OTHER_KEYS, OTHER_SERVER, OPENED_LINK }

/** The account on this phone, as a transfer is compared with it. */
internal data class TaoTransferHere(val accountId: String, val signingPublicKey: String, val serverUrl: String)

/** What a transfer payload, read and checked by tao-core, brings. */
internal data class TaoTransferIncoming(val accountId: String, val signingPublicKey: String, val serverUrl: String)

/**
 * The payload has been read first (a broken or expired one failed before this). Anything that would
 * change the account, its keys or its server here asks, and so does any link on a phone with no
 * account; the scanner on an empty phone, and the same keys on the same server, import at once — as on
 * the Apple clients (docs/client-ui.md §4.18).
 */
internal fun taoTransferConfirmation(here: TaoTransferHere?, incoming: TaoTransferIncoming, viaLink: Boolean): TaoTransferConfirmation? = when {
    here == null -> if (viaLink) TaoTransferConfirmation.OPENED_LINK else null
    here.accountId != incoming.accountId -> TaoTransferConfirmation.ANOTHER_ACCOUNT
    here.signingPublicKey != incoming.signingPublicKey -> TaoTransferConfirmation.OTHER_KEYS
    here.serverUrl.isNotBlank() && !TaoServerAddress.same(here.serverUrl, incoming.serverUrl) -> TaoTransferConfirmation.OTHER_SERVER
    else -> null
}

/** A transfer waiting for the person's answer: the link, why it asks, and what the question names. */
internal data class TaoTransferQuestion(
    val link: String,
    val confirmation: TaoTransferConfirmation,
    /** The account here: its name, or its short id; null on a phone with no account. */
    val currentName: String?,
    val incomingAccountId: String,
    val serverUrl: String,
    val currentServerUrl: String,
) {
    /** Replace (in red) for another account or other keys; Continue otherwise. */
    val isReplacement: Boolean get() = confirmation == TaoTransferConfirmation.ANOTHER_ACCOUNT || confirmation == TaoTransferConfirmation.OTHER_KEYS

    fun title(context: android.content.Context): String = context.getString(when (confirmation) {
        TaoTransferConfirmation.ANOTHER_ACCOUNT -> R.string.replace_account_title
        TaoTransferConfirmation.OTHER_KEYS -> R.string.transfer_other_keys_title
        TaoTransferConfirmation.OTHER_SERVER -> R.string.transfer_other_server_title
        TaoTransferConfirmation.OPENED_LINK -> R.string.transfer_opened_link_title
    })

    fun message(context: android.content.Context): String {
        val incoming = taoShortAccount(incomingAccountId)
        val host = TaoServerAddress.displayHost(serverUrl)
        val here = currentName ?: incoming
        return when (confirmation) {
            TaoTransferConfirmation.ANOTHER_ACCOUNT -> context.getString(R.string.replace_account_message, incoming, host, here)
            TaoTransferConfirmation.OTHER_KEYS -> context.getString(R.string.transfer_other_keys_message, here, host)
            TaoTransferConfirmation.OTHER_SERVER ->
                context.getString(R.string.transfer_other_server_message, here, host, TaoServerAddress.displayHost(currentServerUrl))
            TaoTransferConfirmation.OPENED_LINK -> context.getString(R.string.transfer_opened_link_message, incoming, host)
        }
    }
}

/**
 * The transfer code this phone shows (docs/protocol.md "Account Transfer QR"): it moves the account for
 * ten minutes from `madeAt` (the wall clock, as the payload's `created_at`), and is hidden once they are
 * up; showing it again makes a new one. A clock set back past the importers' leeway hides it too.
 * On a broker with `transfer-v2` it is a rendezvous's invitation instead ([offer], docs/protocol.md "Account
 * transfer v2"): no keys in it, the same ten minutes.
 */
internal data class TaoTransferQr(val link: String, val madeAt: Long, val offer: TaoTransferOfferV2? = null) {
    fun remainingMillis(now: Long): Long {
        val age = now - madeAt
        return if (age < -CLOCK_LEEWAY_MS) 0 else (LIFETIME_MS - age).coerceIn(0, LIFETIME_MS)
    }

    fun expired(now: Long): Boolean = remainingMillis(now) == 0L

    companion object {
        const val LIFETIME_MS = 10 * 60 * 1000L
        const val CLOCK_LEEWAY_MS = 120 * 1000L
    }
}

/** tao-core's words for a transfer payload past its ten minutes (identity.rs `IdentityError::TransferExpired`). */
internal const val TAO_CORE_TRANSFER_EXPIRED = "this transfer QR has expired"

/** Whether an import was refused because its transfer QR's ten minutes were up. */
internal fun taoTransferExpired(error: Throwable): Boolean =
    (error as? CoreException.Operation)?.v1?.startsWith(TAO_CORE_TRANSFER_EXPIRED) == true

/** tao-core's words for a transfer payload without a `server_url` origin (identity.rs `IdentityError::TransferNoServer`). */
internal const val TAO_CORE_TRANSFER_NO_SERVER = "this transfer QR has no server address"

/** tao-core's words for a reissued account's payload without its `key_chain` (identity.rs `IdentityError::TransferNoKeyChain`). */
internal const val TAO_CORE_TRANSFER_NO_KEY_CHAIN = "this transfer QR carries no key chain"

/**
 * Whether an import was refused because its payload is from an older TaoS (docs/protocol.md "Account
 * Transfer QR"): it names no server — or, in a release build, a development server in the clear — or it
 * moves a reissued account without its key chain. Either way the other device needs a newer TaoS.
 */
internal fun taoTransferNoServer(error: Throwable): Boolean =
    error is TaoTransferNoServer || (error as? CoreException.Operation)?.v1?.let {
        it.startsWith(TAO_CORE_TRANSFER_NO_SERVER) || it.startsWith(TAO_CORE_TRANSFER_NO_KEY_CHAIN)
    } == true

/** A transfer payload whose server this build does not connect to (a local `http://` one in a release build). */
internal class TaoTransferNoServer : IllegalArgumentException(TAO_CORE_TRANSFER_NO_SERVER)

/** What the person is told when a transfer payload is refused: expired, from an older TaoS, or tao-core's own words. */
internal fun taoTransferFailure(context: android.content.Context, error: Throwable): String = when {
    taoTransferExpired(error) -> context.getString(R.string.transfer_expired)
    taoTransferNoServer(error) -> context.getString(R.string.transfer_no_server)
    error is CoreException.Operation -> error.v1
    else -> error.message ?: context.getString(R.string.status_account_failed)
}

internal data class TaoActivityEntry(val at: Long, val text: String)

/**
 * The Activity log of docs/client-ui.md §4.21: the last 100 status lines and notices, newest first,
 * shown in Settings › Connection & Activity. A repeat is a line of its own — the point is what
 * happened and when. Memory only.
 */
internal class TaoActivityLog(private val capacity: Int = CAPACITY) {
    private val mutableEntries = MutableStateFlow<List<TaoActivityEntry>>(emptyList())
    val entries: StateFlow<List<TaoActivityEntry>> = mutableEntries.asStateFlow()

    fun append(text: String, at: Long = System.currentTimeMillis()) {
        if (text.isBlank()) return
        mutableEntries.update { (listOf(TaoActivityEntry(at, text)) + it).take(capacity) }
    }

    /** Everything goes (docs/client.md "Remote wipe": nothing of the account stays, not even its log). */
    fun clear() {
        mutableEntries.value = emptyList()
    }

    companion object {
        const val CAPACITY = 100
    }
}

/** Copy All: newest first, one `14:05:09  text` line each; `time` writes the clock. */
internal fun taoActivityText(entries: List<TaoActivityEntry>, time: (Long) -> String): String =
    entries.joinToString("\n") { "${time(it.at)}  ${it.text}" }

/** `GET /v1/server-info` as Settings › Server Info shows it (docs/client-ui.md §4.17); `stats` holds the counts it has. */
internal data class TaoServerInfo(val name: String, val version: String, val protocolVersion: String, val serverTime: Long, val stats: Map<String, Long>,
                                   /** The signed `GET /v1/server-info/stats` failed: the counts show "—", not the public zeros (§4.17). */
                                   val statsUnavailable: Boolean = false)

internal fun taoServerInfo(json: JSONObject): TaoServerInfo = TaoServerInfo(
    name = json.optString("name"),
    version = json.optString("version"),
    protocolVersion = json.optString("protocol_version"),
    serverTime = taoTimestampMillis(json.optLong("server_time")),
    stats = taoServerStats(json.optJSONObject("stats") ?: JSONObject())
)

/** The counts of a `stats` object: `server-info`'s, or the answer of `GET /v1/server-info/stats` (docs/protocol.md "Server stats"). */
internal fun taoServerStats(stats: JSONObject): Map<String, Long> =
    stats.keys().asSequence().filter { stats.opt(it) is Number }.associateWith { stats.getLong(it) }

/**
 * Settings › Chats › Message text size (the Apple clients' `TaoIOSMessageTextSize`): 0 follows the
 * system font size; any other choice pins the message rows — and only them — to one of iOS's
 * Dynamic Type sizes, as its body size over the default 17 pt. Per device.
 */
internal object TaoMessageTextSize {
    val SCALES: List<Float> = listOf(14, 15, 16, 17, 19, 21, 23, 28, 33, 40).map { it / 17f }
    val LABELS = listOf(
        R.string.text_size_system, R.string.text_size_extra_small, R.string.text_size_small, R.string.text_size_medium,
        R.string.text_size_default, R.string.text_size_large, R.string.text_size_extra_large, R.string.text_size_huge,
        R.string.text_size_accessibility_1, R.string.text_size_accessibility_2, R.string.text_size_accessibility_3
    )

    /** The font scale a choice pins the rows to; null for System. */
    fun scale(value: Int): Float? = SCALES.getOrNull(value - 1)

    fun preferences(context: Context): SharedPreferences = context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE)

    fun set(context: Context, value: Int) {
        preferences(context).edit().putInt(KEY, value.coerceIn(0, SCALES.size)).apply()
    }

    const val KEY = "messageTextSize"
}

/** The message text size chosen in Settings, followed while it changes. */
@Composable
internal fun rememberTaoMessageTextSize(): Int {
    val preferences = TaoMessageTextSize.preferences(LocalContext.current)
    var value by remember { mutableIntStateOf(preferences.getInt(TaoMessageTextSize.KEY, 0)) }
    DisposableEffect(preferences) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { changed, key ->
            if (key == TaoMessageTextSize.KEY) value = changed.getInt(key, 0)
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        onDispose { preferences.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return value
}

/**
 * Message rows at the chosen size: their font scale replaced, so every `sp` in them follows it —
 * text, footers, chips — as iOS sets the row's Dynamic Type size. System leaves the rows alone.
 */
@Composable
internal fun TaoMessageTextSizeScope(value: Int, content: @Composable () -> Unit) {
    val scale = TaoMessageTextSize.scale(value) ?: return content()
    CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, scale), content = content)
}
