package team.oranges.tao

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.PersistableBundle
import android.util.AtomicFile
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit

/*
 * Chats in the system's share sheet (docs/client.md "Chats in the share sheet"): the ones the person wrote to
 * last, of all accounts. Android is given a name, a picture and a random id; the id means a chat of one
 * account only here, in that account's own sealed file.
 */

/** A chat this account wrote to: the random `id` Android knows it by, and when it was written to last. */
internal data class TaoShareTarget(val id: String, val chatId: String, val at: Long)

/** A target as the share sheet shows it. */
internal data class TaoShownShareTarget(val id: String, val at: Long, val contact: TaoContact, val label: String)

/** `known` with the chats in `written` moved up, and without those that are `gone`: a chat that comes back gets a new id. */
internal fun taoShareTargets(known: List<TaoShareTarget>, written: Map<String, Long>, gone: (String) -> Boolean,
                             newId: () -> String = { TaoShareTargets.PREFIX + UUID.randomUUID() }): List<TaoShareTarget> {
    val ids = known.associateBy { it.chatId }
    return (ids.keys + written.keys).filterNot(gone).map { chat ->
        val old = ids[chat]
        TaoShareTarget(old?.id ?: newId(), chat, maxOf(old?.at ?: 0L, written[chat] ?: 0L))
    }.sortedByDescending { it.at }.take(TaoShareTargets.KEPT)
}

/** The chat when something can be shared to it now; null for one that is gone, blocked, held by a key change, or an account that sends nothing. */
internal fun TaoAppState.shareContact(chatId: String): TaoContact? {
    if (accountId == null || frozen != null || offTheNetwork || onboarding != null || chatId == accountId) return null
    return chats.firstOrNull { it.contact.accountId == chatId }?.contact?.takeIf { it.kind != "system" && !it.technical && canWrite(it) }
}

/** When this account last wrote in each chat, as far as its list shows; a call is no writing. */
internal fun TaoAppState.writtenChats(): Map<String, Long> = chats.mapNotNull { chat ->
    chat.lastMessage?.takeIf { it.outgoing && it.call == null && shareContact(chat.contact.accountId) != null }?.let { chat.contact.accountId to taoTimestampMillis(it.sentAt) }
}.toMap()

/** One account's targets, in `share-targets.tsl` sealed under its store key: an erased space has none. */
internal class TaoShareTargetBook(private val space: TaoAccountScope) {
    private var known: Pair<String, List<TaoShareTarget>>? = null
    private val file get() = File(space.filesDir, FILE_NAME)

    @Synchronized fun list(accountId: String): List<TaoShareTarget> {
        known?.takeIf { it.first == accountId }?.let { return it.second }
        val read = try {
            if (!file.exists()) emptyList() else JSONObject(String(space.storeKey.sealer().open(PURPOSE, AtomicFile(file).readFully()), Charsets.UTF_8)).run {
                if (getString("account_id") != accountId) emptyList()
                else getJSONArray("chats").let { list -> (0 until list.length()).map { list.getJSONObject(it) } }
                    .map { TaoShareTarget(it.getString("id"), it.getString("chat"), it.getLong("at")) }
            }
        } catch (_: Exception) { emptyList() } // Suggestions only: the next message written makes them again.
        known = accountId to read
        return read
    }

    @Synchronized fun save(accountId: String, targets: List<TaoShareTarget>) {
        if (list(accountId) == targets) return
        val json = JSONObject().put("account_id", accountId).put("chats", JSONArray(targets.map { JSONObject().put("id", it.id).put("chat", it.chatId).put("at", it.at) }))
        file.parentFile?.mkdirs()
        val atomic = AtomicFile(file)
        val output = atomic.startWrite()
        try {
            output.write(space.storeKey.sealer().seal(PURPOSE, json.toString().toByteArray(Charsets.UTF_8)))
            atomic.finishWrite(output)
        } catch (error: Exception) { atomic.failWrite(output); throw error }
        known = accountId to targets
    }

    private companion object { const val FILE_NAME = "share-targets.tsl"; const val PURPOSE = "share-targets" }
}

/** The targets Android has: its dynamic shortcuts whose id begins with [PREFIX]. */
internal object TaoShareTargets {
    const val PREFIX = "share-"
    /** Remembered for each account, and shown of all of them. */
    const val KEPT = 20
    const val SHOWN = 4
    private const val CATEGORY = "team.oranges.tao.category.CHAT"
    private const val PREFERENCE = "shareSuggestions"
    private const val FACE = "face"

    /** Android 9 has no share targets of this kind. */
    val supported: Boolean get() = Build.VERSION.SDK_INT >= 29

    private var switch: MutableStateFlow<Boolean>? = null
    @Synchronized private fun switched(context: Context) = switch ?: MutableStateFlow(TaoMessageTextSize.preferences(context).getBoolean(PREFERENCE, true)).also { switch = it }
    /** Settings' "Show chats in the share sheet": the device's, on until it is turned off. */
    fun wanted(context: Context): StateFlow<Boolean> = switched(context)
    /** Counts the uses of the switch: off and on again at once leaves [wanted] as it was, with the targets gone. */
    val switches: StateFlow<Int> get() = mutableSwitches
    private val mutableSwitches = MutableStateFlow(0)
    fun want(context: Context, on: Boolean) {
        TaoMessageTextSize.preferences(context).edit().putBoolean(PREFERENCE, on).apply()
        switched(context).value = on
        if (!on) forget(context)
        mutableSwitches.update { it + 1 }
    }

    private fun posted(context: Context) = ShortcutManagerCompat.getShortcuts(context, ShortcutManagerCompat.FLAG_MATCH_DYNAMIC or ShortcutManagerCompat.FLAG_MATCH_CACHED)
        .filter { it.id.startsWith(PREFIX) }

    /** Exactly `shown` from now on. What is there already as it should be is left alone: Android counts the updates. */
    @Synchronized fun show(context: Context, shown: List<TaoShownShareTarget>) {
        if (!supported) return
        try {
            val there = posted(context).associateBy { it.id }
            remove(context, there.keys - shown.map { it.id }.toSet())
            shown.forEachIndexed { rank, target ->
                val face = target.contact.avatar?.data.hashCode()
                there[target.id]?.let { if (it.shortLabel == target.label && it.extras?.getInt(FACE) == face) return@forEachIndexed }
                ShortcutManagerCompat.addDynamicShortcuts(context, listOf(ShortcutInfoCompat.Builder(context, target.id)
                    .setShortLabel(target.label).setIcon(IconCompat.createWithBitmap(TaoNotificationFace.of(context, target.contact)))
                    .setCategories(setOf(CATEGORY)).setRank(rank)
                    .setExtras(PersistableBundle().apply { putInt(FACE, face) })
                    // The share sheet has an intent of its own; this one is the launcher's, which lists them under TaoS's icon: Android has
                    // no share target a launcher does not see.
                    .setIntent(Intent(context, MainActivity::class.java).setAction(Intent.ACTION_VIEW).putExtra(ShortcutManagerCompat.EXTRA_SHORTCUT_ID, target.id))
                    .build()))
            }
        } catch (_: Exception) {
            // Too many updates, or the profile is locked: the next change tries again.
        }
    }

    private fun remove(context: Context, ids: Collection<String>) {
        if (ids.isNotEmpty()) ShortcutManagerCompat.removeLongLivedShortcuts(context, ids.toList())
    }

    /** All of them, of every account: the ones that stay are shown again when their accounts are looked at next. */
    @Synchronized fun forget(context: Context) {
        if (!supported) return
        try { remove(context, posted(context).map { it.id }) } catch (_: Exception) { }
    }

    /** The lock is due, or the switch is off: what is still shown goes, whatever process this is. */
    fun expire(context: Context) {
        if (!supported) return
        if (!wanted(context).value || TaoAppLock.openFor(context, onScreen = false) <= 0L) forget(context)
    }

    fun expireIn(context: Context, millis: Long) {
        WorkManager.getInstance(context).enqueueUniqueWork("tao-share-targets", ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequestBuilder<TaoShareTargetsWorker>().setInitialDelay(millis, TimeUnit.MILLISECONDS).build())
    }
}

/** Takes the targets back when the app lock becomes due while TaoS is away. */
class TaoShareTargetsWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result { TaoShareTargets.expire(applicationContext); return Result.success() }
}

/** Settings › Privacy & Security: the switch and its footer. */
@Composable
internal fun TaoShareTargetsSetting() {
    if (!TaoShareTargets.supported) return
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val on by TaoShareTargets.wanted(context).collectAsState()
    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).toggleable(value = on, role = Role.Switch) { TaoShareTargets.want(context, it) },
        verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.share_suggestions), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
        Switch(checked = on, onCheckedChange = null, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
    }
    Text(stringResource(R.string.share_suggestions_footer), fontSize = 13.sp, color = colors.incomingSecondary)
}
