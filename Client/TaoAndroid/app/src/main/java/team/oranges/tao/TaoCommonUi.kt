package team.oranges.tao

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.BitmapFactory
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/** The six avatar gradients of the Apple clients, in order, picked by the same hash (`TaoUIAvatarPalette`). */
internal val TaoAvatarGradients = listOf(
    Color(0xFF007AFF) to Color(0xFF30B0C7),
    Color(0xFF5856D6) to Color(0xFFFF2D55),
    Color(0xFF34C759) to Color(0xFF00C7BE),
    Color(0xFFFF9500) to Color(0xFFFF3B30),
    Color(0xFFAF52DE) to Color(0xFF32ADE6),
    Color(0xFFA2845E) to Color(0xFFFF9500)
)

internal fun taoAvatarGradientIndex(seed: String): Int {
    var value = 0
    seed.codePoints().forEach { value = value * 31 + it }
    return Integer.remainderUnsigned(value, TaoAvatarGradients.size)
}

/** Up to two initials: the first letters of the first two words, else the start of the account id. */
internal fun taoInitials(displayName: String, fallback: String): String {
    val letters = displayName.trim().split(Regex("\\s+")).filter(String::isNotEmpty).take(2)
        .mapNotNull { word -> word.codePoints().findFirst().takeIf { it.isPresent }?.let { String(Character.toChars(it.asInt)) } }
        .joinToString("").uppercase()
    return letters.ifEmpty { fallback.take(2).uppercase() }
}

/**
 * People are circles, bots rounded squares — the one pre-attentive bot cue (docs/client-ui.md
 * §10.2). `online`: a bot that answers right now wears the presence dot on its outline, ringed in
 * the paper it sits on. `playsVideo`: a large avatar (one's own profile) plays the contact's video
 * avatar over the still; everywhere else the still is all there is — unless `tapToPlay` (a chat row,
 * the contacts directory) and the contact has a video avatar: then a tap on the avatar plays it once
 * ([TaoAvatarTaps]) instead of reaching the row, and `onLongPress` is the row's long press.
 */
@Composable
internal fun TaoAvatar(contact: TaoContact, size: Dp, modifier: Modifier = Modifier, online: Boolean = false, playsVideo: Boolean = false,
                       tapToPlay: Boolean = false, onLongPress: (() -> Unit)? = null) {
    val taps = LocalTaoAvatarTaps.current
    val tap = contact.avatarVideo?.takeIf { tapToPlay && taps != null && contact.kind != "system" }?.let { video ->
        rememberTaoAvatarTap(contact, video, checkNotNull(taps), onLongPress)
    }
    if (!online) return TaoAvatarFace(contact, size, modifier, playsVideo, tap)
    val onlineWord = androidx.compose.ui.res.stringResource(R.string.online)
    val dot = maxOf(7.dp, size * 0.34f)
    // The dot's centre on the corner arc of the rounded square, as on the Apple clients.
    val inset = maxOf(0.dp, dot / 2 - size * 0.082f)
    Box(modifier.size(size).semantics { contentDescription = onlineWord }) {
        TaoAvatarFace(contact, size, playsVideo = playsVideo, tap = tap)
        Box(Modifier.align(Alignment.BottomEnd).offset(inset, inset).size(dot + 4.dp).clip(CircleShape)
            .background(TaoTheme.colors.paper).padding(2.dp).clip(CircleShape).background(TaoTheme.colors.online))
    }
}

/** A tap-to-play avatar on screen: its video, its own token among the avatars, whether it plays, and what a tap and a long press do. */
private class TaoAvatarTap(val video: TaoAvatarVideo, val token: Any, val taps: TaoAvatarTaps, val playing: Boolean, val modifier: Modifier)

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun rememberTaoAvatarTap(contact: TaoContact, video: TaoAvatarVideo, taps: TaoAvatarTaps, onLongPress: (() -> Unit)?): TaoAvatarTap {
    val token = remember { Any() }
    val playingToken by taps.playing.collectAsState()
    val playing = playingToken === token
    // The row leaving the screen stops it.
    DisposableEffect(token) { onDispose { taps.stop(token) } }
    val name = contact.shownName()
    val label = androidx.compose.ui.res.stringResource(if (playing) R.string.stop_video_avatar else R.string.play_video_avatar)
    val modifier = Modifier.combinedClickable(onClickLabel = label, role = Role.Button, onLongClick = onLongPress) { taps.tap(token) }
        .semantics { contentDescription = name }
    return TaoAvatarTap(video, token, taps, playing, modifier)
}

@Composable
private fun TaoAvatarFace(contact: TaoContact, size: Dp, modifier: Modifier = Modifier, playsVideo: Boolean = false, tap: TaoAvatarTap? = null) {
    val shape = if (contact.isBot) RoundedCornerShape(size * 0.28f) else CircleShape
    val image = remember(contact.avatar?.data) { contact.avatar?.let(::taoDecodeAvatar) }
    Box(modifier.size(size).clip(shape).then(tap?.modifier ?: Modifier), contentAlignment = Alignment.Center) {
        when {
            contact.kind == "system" -> Box(Modifier.size(size).background(TaoTheme.colors.accentFill), contentAlignment = Alignment.Center) {
                androidx.compose.material3.Icon(TaoIcons.Bookmark, contentDescription = null, tint = Color.White, modifier = Modifier.size(size * 0.5f))
            }
            // We's own face, drawn here: the word "we" on the accent (docs/client-ui.md §4.17.1).
            contact.kind == TaoWe.KIND -> Box(Modifier.size(size).background(TaoTheme.colors.accentFill), contentAlignment = Alignment.Center) {
                Text("we", color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = with(LocalDensity.current) { (size * 0.4f).toSp() }, maxLines = 1)
            }
            image != null -> Image(image, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.size(size))
            // A group (docs/group-chats.md §6.3): the group glyph on the gradient its id picks.
            contact.kind == TaoGroups.KIND -> TaoGroupFace(contact.accountId, size)
            else -> TaoAvatarInitials(contact, size)
        }
        if (playsVideo && contact.kind != "system") contact.avatarVideo?.let { TaoAvatarVideoLayer(it, Modifier.size(size)) }
        else if (tap != null && tap.playing) TaoAvatarVideoOnce(contact.accountId, tap.video, tap.token, tap.taps, size)
    }
}

/** A group's face: the glyph on the gradient of its id, as a contact's initials are on theirs. */
@Composable
internal fun TaoGroupFace(groupId: String, size: Dp) {
    val (start, end) = TaoAvatarGradients[taoAvatarGradientIndex(groupId)]
    Box(Modifier.size(size).background(Brush.linearGradient(listOf(start, end))), contentAlignment = Alignment.Center) {
        androidx.compose.material3.Icon(TaoIcons.Group, contentDescription = null, tint = Color.White, modifier = Modifier.size(size * 0.55f))
    }
}

/** No picture: the initials on the contact's gradient, which the Apple clients pick by the same hash. */
@Composable
private fun TaoAvatarInitials(contact: TaoContact, size: Dp) {
    val (start, end) = TaoAvatarGradients[taoAvatarGradientIndex(contact.accountId)]
    Box(Modifier.size(size).background(Brush.linearGradient(listOf(start, end))), contentAlignment = Alignment.Center) {
        Text(taoInitials(contact.displayName, contact.accountId), color = Color.White, fontWeight = FontWeight.SemiBold,
            // A picture, not text: as large as its circle, whatever the person's text size.
            fontSize = with(LocalDensity.current) { (size * 0.38f).toSp() }, lineHeight = with(LocalDensity.current) { (size * 0.5f).toSp() }, maxLines = 1)
    }
}

/**
 * Contact Info's avatar (docs/client-ui.md §4.15): a square as wide as the page — never wider than
 * a phone's — with the rounded corners of the page's cards. The picture at full size, the video
 * avatar looping muted over it as in any large avatar, or the initials on the contact's gradient.
 */
@Composable
internal fun TaoAvatarHero(contact: TaoContact, modifier: Modifier = Modifier) {
    val image = remember(contact.avatar?.data) { contact.avatar?.let { taoDecodeAvatar(it, maxSide = 1024) } }
    BoxWithConstraints(modifier.widthIn(max = 480.dp).fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(28.dp)),
        contentAlignment = Alignment.Center) {
        if (image != null) Image(image, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        else TaoAvatarInitials(contact, maxWidth)
        contact.avatarVideo?.let { TaoAvatarVideoLayer(it, Modifier.fillMaxSize()) }
    }
}

/** An avatar decoded at most `maxSide` px on its longer side: a row's or a header's, or the hero's at full size. */
internal fun taoDecodeAvatar(attachment: TaoAttachment, maxSide: Int = 256): ImageBitmap? = try {
    val bytes = TaoBlobCrypto.decode(attachment.data)
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val sample = generateSequence(1) { it * 2 }.first { maxOf(bounds.outWidth, bounds.outHeight) / it <= maxSide }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })?.asImageBitmap()
} catch (_: Exception) {
    null
}

/** The name a chat goes by here: Saved Messages always in the current language, whatever was stored. */
@Composable
internal fun TaoContact.shownName(): String =
    if (kind == "system") androidx.compose.ui.res.stringResource(R.string.saved_messages) else displayName

/** The "Bot" badge beside a bot's name in rows and headers. */
@Composable
internal fun TaoBotBadge() {
    Text(
        androidx.compose.ui.res.stringResource(R.string.bot_badge),
        color = TaoTheme.colors.kindBadgeText, fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
        modifier = Modifier.clip(RoundedCornerShape(4.dp)).background(TaoTheme.colors.kindBadgeFill).padding(horizontal = 5.dp, vertical = 1.dp)
    )
}

internal object TaoTime {
    private val zone: ZoneId get() = ZoneId.systemDefault()

    fun clock(epochMillis: Long): String = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withZone(zone)
        .format(Instant.ofEpochMilli(taoTimestampMillis(epochMillis)))

    fun day(epochMillis: Long): LocalDate = Instant.ofEpochMilli(taoTimestampMillis(epochMillis)).atZone(zone).toLocalDate()

    /** Message Details: "Saturday, October 24, 2026, 14:05" in the device's own words. */
    fun full(epochMillis: Long): String = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.FULL, FormatStyle.SHORT).withZone(zone)
        .format(Instant.ofEpochMilli(taoTimestampMillis(epochMillis)))

    /** A chat row: the time today, "Yesterday", the weekday this week, else the date. */
    fun row(context: Context, epochMillis: Long, today: LocalDate = LocalDate.now(zone)): String {
        val day = day(epochMillis)
        return when {
            day == today -> clock(epochMillis)
            day == today.minusDays(1) -> context.getString(R.string.yesterday)
            day.isAfter(today.minusDays(7)) -> day.format(DateTimeFormatter.ofPattern("EEE"))
            day.year == today.year -> day.format(DateTimeFormatter.ofPattern("d MMM"))
            else -> day.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.SHORT))
        }
    }

    /** A day separator in a chat. */
    fun separator(context: Context, day: LocalDate, today: LocalDate = LocalDate.now(zone)): String = when {
        day == today -> context.getString(R.string.today)
        day == today.minusDays(1) -> context.getString(R.string.yesterday)
        day.year == today.year -> day.format(DateTimeFormatter.ofPattern("d MMMM"))
        else -> day.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.LONG))
    }
}

internal fun taoCopy(context: Context, label: String, text: String) {
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText(label, text))
}

/** The words a preview is made of, in the device's language (tests bring their own). */
internal data class TaoPreviewWords(
    val photo: String,
    val video: String,
    val voice: String,
    val file: (String) -> String,
    val typing: String,
    val message: String,
    val sayHello: String,
    val botStart: String,
    /** A contact card: "Contact: Wika". */
    val contact: (String) -> String = { it },
    /** A location: "📍 Location", or "📍 " and its place's title. */
    val location: (String?) -> String = { "📍 " + (it ?: "Location") },
    /** A live location: "📍 Live location" (docs/protocol.md "Live locations"). */
    val liveLocation: String = "📍 Live location"
) {
    companion object {
        fun of(context: Context) = TaoPreviewWords(
            photo = context.getString(R.string.preview_photo),
            video = context.getString(R.string.preview_video),
            voice = context.getString(R.string.preview_voice),
            file = { name -> if (name.isBlank()) context.getString(R.string.preview_file) else context.getString(R.string.preview_file_named, name) },
            typing = context.getString(R.string.typing),
            message = context.getString(R.string.preview_message),
            sayHello = context.getString(R.string.preview_say_hello),
            botStart = context.getString(R.string.preview_bot_start),
            contact = { name -> context.getString(R.string.preview_contact, name) },
            location = { title -> if (title == null) context.getString(R.string.preview_location) else context.getString(R.string.preview_location_named, title) },
            liveLocation = context.getString(R.string.preview_live_location)
        )
    }
}

/**
 * A message in the chat list's words (docs/client-ui.md §4.3.1 "Preview priority" 3): its text
 * — button markup and a heading's #s gone — or what is attached, "Photo", "Video", "File · name"
 * or "Voice message 0:07", or the contact a card shares, "Contact: Wika", with any caption after
 * " · "; a location is "📍 Location" or its place. An empty stream reads "typing…" and a message
 * with nothing visible "Message".
 * `voiceDuration` only looks a measured length up: a row never decodes a note.
 */
internal fun taoPreviewText(message: TaoMessage, words: TaoPreviewWords, voiceDuration: (Int, TaoAttachment) -> Long? = { _, _ -> null }): String {
    // A location has no caption: its text is the fallback line, which says where (docs/protocol.md "Locations").
    message.location?.let { return if (it.live != null) words.liveLocation else words.location(it.title) }
    val parsed = TaoParsedMessage.parse(message.text).text.trim()
    val heading = Regex("^#+ +").find(parsed)
    val caption = (if (heading != null) parsed.substring(heading.range.last + 1) else parsed)
        .split(Regex("\\s+")).filter(String::isNotEmpty).joinToString(" ")
    fun labelled(label: String) = if (caption.isEmpty()) label else "$label · $caption"
    val attachments = message.attachments.withIndex()
    attachments.firstOrNull { !taoIsImage(it.value) && it.value.kind != "audio" }?.value?.let { file ->
        return labelled(if (file.kind == "video" || file.mimeType.startsWith("video/")) words.video else words.file(file.filename))
    }
    if (attachments.any { taoIsImage(it.value) }) return labelled(words.photo)
    attachments.firstOrNull { it.value.kind == "audio" }?.let { (index, audio) ->
        val duration = voiceDuration(index, audio)
        return labelled(if (duration == null) words.voice else "${words.voice} ${taoDurationText(duration)}")
    }
    message.contactCard?.let { return labelled(words.contact(it.displayName.ifBlank { taoShortAccount(it.accountId) })) }
    return caption.ifEmpty { message.secretRequest?.prompt ?: if (message.streaming) words.typing else words.message }
}

/** What a chat row shows of a message ([taoPreviewText]), with a voice note's length once it has been measured. */
internal fun taoPreview(context: Context, message: TaoMessage): String = taoPreviewText(message, TaoPreviewWords.of(context)) { index, audio ->
    TaoVoiceShapes[taoVoiceKey(message, index, audio)]?.durationMs
}
