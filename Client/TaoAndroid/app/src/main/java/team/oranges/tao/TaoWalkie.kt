package team.oranges.tao

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import android.view.HapticFeedbackConstants
import android.view.textclassifier.TextClassificationManager
import android.view.textclassifier.TextLanguage
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.LifecycleStartEffect
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Locale
import kotlin.math.hypot

/** What the walkie does with one message that arrives while it is open (iOS `TaoIOSWalkieResponse`, docs/client-ui.md §4.12). */
internal sealed interface TaoWalkieResponse {
    data object None : TaoWalkieResponse
    data class Play(val index: Int, val attachment: TaoAttachment) : TaoWalkieResponse
    data class Speak(val text: String) : TaoWalkieResponse
}

/**
 * iOS `walkieResponse`: only a message of the chat the walkie is open on, never our own, a streaming
 * row (its done is spoken, complete) nor a quiet one. A voice note plays; text is read out — parsed,
 * so a keyboard's markup is never — unless a note the walkie plays has the floor: a bot that sends
 * one answer as a note and as text must not cut its own note off. A newer note replaces the one playing.
 */
internal fun taoWalkieResponse(message: TaoMessage, walkieContactId: String?, playingVoiceNote: Boolean): TaoWalkieResponse {
    // A location's text is only coordinates: nothing to read out.
    if (message.contactId != walkieContactId || message.outgoing || message.streaming || message.quiet || message.location != null) return TaoWalkieResponse.None
    val audio = message.attachments.indexOfFirst { it.kind == "audio" }
    if (audio >= 0) return TaoWalkieResponse.Play(audio, message.attachments[audio])
    val text = TaoParsedMessage.parse(message.text).text.trim()
    return if (text.isEmpty() || playingVoiceNote) TaoWalkieResponse.None else TaoWalkieResponse.Speak(text)
}

/** A text-to-speech voice as [taoWalkieVoice] weighs it; `local`: installed, and needs no network. */
internal data class TaoVoiceChoice(val name: String, val languageTag: String, val local: Boolean, val quality: Int)

/** The language of a reply: the classifier's likeliest guess, when it is likely enough — else null, the phone's. */
internal fun taoSpokenLanguage(hypotheses: List<Pair<String, Float>>): String? =
    hypotheses.maxByOrNull { it.second }?.takeIf { it.second >= SPOKEN_LANGUAGE_CONFIDENCE }?.first

private const val SPOKEN_LANGUAGE_CONFIDENCE = 0.5f

/**
 * The voice a reply is read in (iOS `voice(for:)`): one of the language of the text, not of the
 * phone — so a Russian answer on an English phone is not begun in the English voice — on the phone
 * only, the phone's own region first, then the best. Text too short to tell, or a language with no
 * voice, falls back to the phone's language; null leaves the engine's default.
 */
internal fun taoWalkieVoice(language: String?, voices: List<TaoVoiceChoice>, phone: Locale): TaoVoiceChoice? {
    fun of(wanted: String) = voices.filter { it.local && Locale.forLanguageTag(it.languageTag).language == wanted }
        .sortedWith(compareByDescending<TaoVoiceChoice> { Locale.forLanguageTag(it.languageTag).country == phone.country }
            .thenByDescending { it.quality }.thenBy { it.name })
        .firstOrNull()
    return language?.let { of(Locale.forLanguageTag(it).language) } ?: of(phone.language)
}

/** Text in pieces the engine takes (`getMaxSpeechInputLength`), cut between words where it can. */
internal fun taoSpeechChunks(text: String, max: Int): List<String> {
    val chunks = mutableListOf<String>()
    var rest = text.trim()
    while (rest.length > max) {
        val cut = rest.lastIndexOf(' ', max).takeIf { it > 0 } ?: max
        chunks += rest.substring(0, cut).trim()
        rest = rest.substring(cut).trim()
    }
    if (rest.isNotEmpty()) chunks += rest
    return chunks
}

/**
 * The walkie's voice (iOS's speech synthesizer in the Talk cover): the phone's text-to-speech reads a
 * reply in the voice of its language, ducking other apps' sound while it speaks; a call or another
 * app taking the sound stops it. `speaking` drives the status line and Stop. Main thread.
 */
internal class TaoWalkieSpeaker(context: Context) {
    private val appContext = context.applicationContext
    private val audioManager = appContext.getSystemService(AudioManager::class.java)
    private val scope = MainScope()
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANT)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK).setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ change -> if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) stop() },
            Handler(Looper.getMainLooper()))
        .build()
    private var ready = false
    private var pending: String? = null
    private var job: Job? = null
    /** The utterance whose end ends the reply: its last piece. */
    private var last: String? = null
    private var serial = 0
    private val engine: TextToSpeech = TextToSpeech(appContext) { status -> scope.launch { started(status) } }

    init {
        // The system classifier starts on first use, and a first answer asked of it cold can come back
        // empty — read in the phone's voice. Asked once as the walkie opens, it is ready for the reply.
        scope.launch(Dispatchers.Default) { language("Tao") }
    }

    var speaking by mutableStateOf(false)
        private set

    private fun started(status: Int) {
        ready = status == TextToSpeech.SUCCESS
        if (!ready) return
        engine.setAudioAttributes(attributes)
        engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {}
            override fun onDone(utteranceId: String?) { scope.launch { if (utteranceId == last) finished() } }
            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) { scope.launch { if (utteranceId == last) finished() } }
            override fun onStop(utteranceId: String?, interrupted: Boolean) { scope.launch { if (utteranceId == last) finished() } }
        })
        pending?.let { pending = null; speak(it) }
    }

    /** Reads `text` out, cutting off whatever it was reading. */
    fun speak(text: String) {
        if (!ready) { pending = text; return }
        stop()
        job = scope.launch {
            val language = withContext(Dispatchers.Default) { language(text) }
            // No voice to choose: the engine's own, not the one the last reply was read in.
            (voice(language) ?: engine.defaultVoice)?.let { engine.voice = it }
            val pieces = taoSpeechChunks(text, TextToSpeech.getMaxSpeechInputLength())
            if (pieces.isEmpty()) return@launch
            serial++
            last = "walkie-$serial-${pieces.lastIndex}"
            audioManager.requestAudioFocus(focus)
            speaking = true
            pieces.forEachIndexed { index, piece ->
                engine.speak(piece, if (index == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD, Bundle(), "walkie-$serial-$index")
            }
        }
    }

    fun stop() {
        job?.cancel()
        pending = null
        last = null
        if (ready) engine.stop()
        finished()
    }

    fun release() {
        stop()
        engine.shutdown()
        scope.cancel()
    }

    private fun finished() {
        if (!speaking) return
        speaking = false
        audioManager.abandonAudioFocusRequest(focus)
    }

    /** The installed voice [taoWalkieVoice] picks for `language`. */
    private fun voice(language: String?): Voice? {
        val voices = try { engine.voices.orEmpty() } catch (_: Exception) { emptySet() }
        val choice = taoWalkieVoice(language, voices.map { voice ->
            TaoVoiceChoice(voice.name, voice.locale.toLanguageTag(),
                !voice.isNetworkConnectionRequired && TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in voice.features, voice.quality)
        }, Locale.getDefault()) ?: return null
        return voices.firstOrNull { it.name == choice.name }
    }

    /** The language the text is written in (`TextClassifier.detectLanguage`, Android 10 and later); off the main thread. */
    private fun language(text: String): String? {
        if (Build.VERSION.SDK_INT < 29) return null
        return try {
            val detected = appContext.getSystemService(TextClassificationManager::class.java).textClassifier
                .detectLanguage(TextLanguage.Request.Builder(text).build())
            taoSpokenLanguage((0 until detected.localeHypothesisCount).map { index ->
                val locale = detected.getLocale(index)
                locale.toLanguageTag() to detected.getConfidenceScore(locale)
            })
        } catch (_: Exception) {
            null
        }
    }
}

/** Opens the walkie on a contact's chat, the chat first (docs/client-ui.md §4.19 entry points); a no-op outside [TaoWalkieHost]. */
internal val LocalTaoWalkie = staticCompositionLocalOf<(String) -> Unit> { { } }

/** The walkie covers the chat: it says itself why a voice note did not go. */
internal val LocalTaoWalkieOpen = compositionLocalOf { false }

/**
 * Installs the Walkie-Talkie over `content` and puts the door to it in [LocalTaoWalkie]: the chat
 * header's Talk, Contact Info's and the row menus'. It covers its chat — or the Contact Info over
 * it — and another chat, none, or the contact going takes it away.
 */
@Composable
internal fun TaoWalkieHost(state: TaoAppState, repository: TaoRepository, content: @Composable () -> Unit) {
    val scope = rememberCoroutineScope()
    var target by rememberSaveable { mutableStateOf<String?>(null) }
    val open = remember(repository) {
        { contactId: String ->
            scope.launch {
                if (repository.state.value.openChatId != contactId) repository.openChat(contactId)
                target = contactId
            }
            Unit
        }
    }
    LaunchedEffect(state.openChatId) { if (target != state.openChatId) target = null }
    val contact = target?.takeIf { it == state.openChatId }?.let { id -> state.contacts.firstOrNull { it.accountId == id } }
    CompositionLocalProvider(LocalTaoWalkie provides open, LocalTaoWalkieOpen provides (contact != null)) {
        Box(Modifier.fillMaxSize()) {
            // What is under the walkie is not there for TalkBack while it is open.
            Box(if (contact != null) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) { content() }
            contact?.let { TaoWalkieScreen(it, state, repository, onClose = { target = null }) }
        }
    }
}

/** Sliding this far from the button, any way, cancels the recording (§4.19). */
private val WalkieSlideToCancel = 100.dp

/**
 * The Walkie-Talkie (docs/client-ui.md §4.19): hold the big button to record, let go to send, slide
 * away to cancel; TalkBack's double tap toggles instead. While it is open a voice note from the
 * contact plays and a reply is read out, with Stop; a message with pictures, files, links or a card
 * shows as tiles, the newest on top (§4.19 "Tiles"). Close — or Back — throws a recording away and
 * silences it, and so does leaving the app.
 */
@Composable
private fun TaoWalkieScreen(contact: TaoContact, state: TaoAppState, repository: TaoRepository, onClose: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val view = LocalView.current
    val contactId = contact.accountId
    var error by remember(contactId) { mutableStateOf<String?>(null) }
    var micDenied by remember(contactId) { mutableStateOf(false) }
    var slide by remember { mutableFloatStateOf(0f) }
    // §4.19 "Tiles": what arrived while it is open, the newest first, for its last few messages.
    var artifacts by remember(contactId) { mutableStateOf(emptyList<TaoWalkieArtifact>()) }
    // The tiles' layout: on from the first tile, never while a recording runs (the button would shrink
    // under the finger), and kept while the walkie is open.
    var showsTiles by remember(contactId) { mutableStateOf(false) }
    val player = remember { TaoVoicePlayer(context) }
    val speaker = remember { TaoWalkieSpeaker(context) }
    val recording = rememberTaoVoiceRecording("walkie/$contactId",
        // What cannot go is kept in the chat's composer, and said here ([TaoRepository.sendVoiceNote]).
        onRecorded = { bytes -> repository.sendVoiceNote(contactId, null, bytes) },
        onError = { error = it })
    val sending = recording.delivering
    val sends by repository.composerSends.collectAsState()
    val sendFailure = sends[TaoComposerKey(contactId)]?.failure
    fun forgetErrors() { error = null; repository.dismissSendFailure(contactId, null) }
    // Read here, so the chat under the walkie does not say it again.
    val close = { if (sendFailure != null) repository.dismissSendFailure(contactId, null); onClose() }
    // Nothing the walkie started plays on once it is gone (§4.19 "Stop").
    DisposableEffect(player, speaker) { onDispose { player.release(); speaker.release() } }
    LifecycleStartEffect(Unit) { onStopOrDispose { player.stop(); speaker.stop() } }
    BackHandler(onBack = close)
    val playback by player.state.collectAsState()
    val playing = playback?.playing == true
    // What arrives while it is open sounds (§4.12) — not while a recording runs, which would take it in.
    LaunchedEffect(contactId) {
        val photo = context.getString(R.string.preview_photo)
        repository.arrivals.collect { message ->
            // Shown even while a recording runs: only the sound waits.
            taoWalkieArtifact(message, contactId, photo)?.let { artifacts = taoWalkieAdding(artifacts, it) }
            if (recording.active) return@collect
            when (val response = taoWalkieResponse(message, contactId, playingVoiceNote = player.state.value?.playing == true)) {
                TaoWalkieResponse.None -> Unit
                is TaoWalkieResponse.Play -> {
                    speaker.stop()
                    player.toggle("walkie:${message.messageId}",
                        onError = { failure -> error = context.getString(R.string.walkie_playback_failed, failure.message ?: "") }) {
                        repository.attachmentBytes(message, response.attachment)
                    }
                }
                is TaoWalkieResponse.Speak -> {
                    player.stop()
                    speaker.speak(response.text)
                }
            }
        }
    }
    val microphone = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        micDenied = !granted
        if (granted) error = null
    }
    fun microphoneGranted(): Boolean {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) return true
        microphone.launch(Manifest.permission.RECORD_AUDIO)
        return false
    }
    // Back from Open Settings with the microphone allowed: the denial is old news.
    LifecycleResumeEffect(Unit) {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) micDenied = false
        onPauseOrDispose { }
    }
    fun silence() { player.stop(); speaker.stop() }
    LaunchedEffect(artifacts.isEmpty(), recording.active) { if (artifacts.isNotEmpty() && !recording.active) showsTiles = true }
    LaunchedEffect(recording.startedAt) { if (recording.startedAt != null) view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS) }

    // The page takes every touch: nothing under it is reachable while it is open.
    Box(Modifier.fillMaxSize().background(colors.paper).pointerInput(Unit) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false) } }) {
        Column(Modifier.fillMaxSize().systemBarsPadding().padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            if (showsTiles) {
                // A 44 dp avatar beside the name, level with Close and clear of it, over the tiles.
                Row(Modifier.fillMaxWidth().offset(y = (-8).dp).padding(end = 52.dp).semantics(mergeDescendants = true) { heading() },
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    TaoAvatar(contact, 44.dp, online = contactId in state.onlineBots)
                    Text(contact.shownName(), fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText, maxLines = 1,
                        overflow = TextOverflow.Ellipsis)
                }
                TaoWalkieTileList(artifacts, state.openMessages, repository, onError = { error = it },
                    Modifier.widthIn(max = 520.dp).fillMaxWidth().weight(1f).padding(top = 8.dp, bottom = 16.dp))
            } else {
                Spacer(Modifier.height(36.dp))
                TaoAvatar(contact, 88.dp, online = contactId in state.onlineBots)
                Text(contact.shownName(), fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 12.dp))
                Spacer(Modifier.weight(1f).heightIn(min = 24.dp))
            }
            Column(Modifier.widthIn(max = 320.dp).heightIn(min = if (showsTiles) 56.dp else 96.dp), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
                when {
                    recording.active -> {
                        TaoWalkieRecordingLine(recording)
                        if (!recording.toggled) Text(stringResource(R.string.walkie_slide_away), fontSize = 13.sp, color = colors.incomingSecondary,
                            modifier = Modifier.alpha(1 - 0.75f * (slide / with(LocalDensity.current) { WalkieSlideToCancel.toPx() }).coerceIn(0f, 1f)))
                    }
                    speaker.speaking || playing -> TaoWalkieOutputLine(contact, voiceNote = !speaker.speaking, positionMs = playback?.positionMs,
                        onStop = ::silence)
                    sending -> TaoWalkieNote(stringResource(R.string.walkie_sending), colors.incomingSecondary)
                    micDenied -> {
                        TaoWalkieNote(stringResource(R.string.walkie_mic_denied), colors.danger)
                        TaoWalkieCapsule(stringResource(R.string.open_settings)) {
                            context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        }
                    }
                    error != null || sendFailure != null -> TaoWalkieNote(error ?: sendFailure.orEmpty(), colors.danger)
                    else -> TaoWalkieNote(stringResource(R.string.walkie_hint), colors.incomingSecondary)
                }
            }
            Spacer(if (showsTiles) Modifier.height(16.dp) else Modifier.weight(1f).heightIn(min = 24.dp))
            TaoWalkieButton(contact, recording, compact = showsTiles,
                onPress = { microphoneGranted().also { if (it) { silence(); forgetErrors(); recording.press() } } },
                onToggle = { if (recording.active || microphoneGranted()) { silence(); forgetErrors(); recording.toggle() } },
                onSlide = { slide = it })
            Spacer(Modifier.height(if (showsTiles) 8.dp else 32.dp))
        }
        Box(Modifier.align(Alignment.TopEnd).systemBarsPadding().padding(top = 16.dp, end = 16.dp).size(44.dp).clip(CircleShape)
            .background(colors.incomingBubble).clickable(onClickLabel = null, role = Role.Button) { close() }
            .semantics { contentDescription = context.getString(R.string.close) }, contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Close, contentDescription = null, tint = colors.incomingText, modifier = Modifier.size(20.dp))
        }
    }
}

/** "Recording… 0:07", in red, while the button records. */
@Composable
private fun TaoWalkieRecordingLine(recording: TaoVoiceRecording) {
    var now by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    LaunchedEffect(Unit) { while (true) { now = SystemClock.elapsedRealtime(); delay(250) } }
    val started = recording.startedAt
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.walkie_recording), fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.danger)
        if (started != null) Text(taoDurationText((now - started).coerceAtLeast(0) / 1000 * 1000), fontSize = 17.sp,
            fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.danger, style = TextStyle(fontFeatureSettings = "tnum"))
    }
}

/** What the walkie is saying — "Reading Mom's reply…", "Playing Mom's voice message… 0:04" — and Stop (§4.19 "Stop"). */
@Composable
private fun TaoWalkieOutputLine(contact: TaoContact, voiceNote: Boolean, positionMs: Long?, onStop: () -> Unit) {
    val colors = TaoTheme.colors
    val name = contact.shownName()
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(TaoIcons.Waveform, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(18.dp))
        Text(stringResource(if (voiceNote) R.string.walkie_playing else R.string.walkie_reading, name), fontSize = 16.sp,
            color = colors.incomingSecondary, textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false))
        if (voiceNote && positionMs != null) Text(taoDurationText(positionMs), fontSize = 16.sp, color = colors.incomingSecondary,
            style = TextStyle(fontFeatureSettings = "tnum"), modifier = Modifier.clearAndSetSemantics { })
    }
    TaoWalkieCapsule(stringResource(R.string.walkie_stop), TaoIcons.Stop, onClickLabel = stringResource(R.string.walkie_stop_hint), onClick = onStop)
}

@Composable
private fun TaoWalkieNote(text: String, color: Color) {
    Text(text, fontSize = 16.sp, color = color, textAlign = TextAlign.Center)
}

@Composable
private fun TaoWalkieCapsule(title: String, icon: androidx.compose.ui.graphics.vector.ImageVector? = null, onClickLabel: String? = null, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    Row(Modifier.heightIn(min = 44.dp).clip(RoundedCornerShape(22.dp)).background(colors.incomingBubble)
        .border(0.5.dp, colors.incomingStroke, RoundedCornerShape(22.dp)).clickable(onClickLabel = onClickLabel, role = Role.Button, onClick = onClick)
        .padding(horizontal = 18.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        icon?.let { Icon(it, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(16.dp)) }
        Text(title, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText)
    }
}

/**
 * The 198 dp push-to-talk button over the 6 % ensō, red with two pulsing rings while it records —
 * 150 dp over a 240 dp ensō while the tiles are up (`compact`, §4.19 "Tiles").
 * Hold to record, release to send, slide 100 dp away to cancel; a double tap from TalkBack toggles,
 * and Cancel Recording is its action while recording. `onPress` answers false when it had to ask
 * for the microphone first.
 */
@Composable
private fun TaoWalkieButton(contact: TaoContact, recording: TaoVoiceRecording, compact: Boolean, onPress: () -> Boolean, onToggle: () -> Unit,
                           onSlide: (Float) -> Unit) {
    val colors = TaoTheme.colors
    val view = LocalView.current
    val press by rememberUpdatedState(onPress)
    val toggle by rememberUpdatedState(onToggle)
    val slide by rememberUpdatedState(onSlide)
    val cancelDistance = with(LocalDensity.current) { WalkieSlideToCancel.toPx() }
    val active = recording.active
    val scale by animateFloatAsState(if (active) 1.08f else 1f, label = "walkie")
    val label = stringResource(if (active) R.string.walkie_stop_recording else R.string.walkie_record_audio)
    val hint = stringResource(R.string.walkie_hold_hint, contact.shownName())
    val cancelLabel = stringResource(R.string.voice_cancel)
    val ratio = if (compact) 150f / 198f else 1f
    val area = if (compact) 240.dp else 320.dp
    Box(Modifier.size(area), contentAlignment = Alignment.Center) {
        TaoEnso(area, colors.incomingText, alpha = 0.06f)
        if (active) TaoWalkieRings(area, ratio)
        Box(
            Modifier.size(198.dp * ratio).graphicsLayer { scaleX = scale; scaleY = scale }.clip(CircleShape)
                .background(if (active) colors.danger else colors.accentFill)
                .semantics {
                    contentDescription = "$label. $hint"
                    role = Role.Button
                    onClick(label = label) { toggle(); true }
                    if (active) customActions = listOf(CustomAccessibilityAction(cancelLabel) { recording.cancel(); true })
                }
                .pointerInput(recording) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        down.consume()
                        if (!press()) {
                            // The microphone prompt is up: this touch records nothing.
                            while (true) {
                                val event = awaitPointerEvent()
                                event.changes.forEach { it.consume() }
                                if (event.changes.none { it.pressed }) break
                            }
                            return@awaitEachGesture
                        }
                        var ended = false
                        try {
                            while (true) {
                                val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                change.consume()
                                val moved = (change.position - down.position).let { hypot(it.x, it.y) }
                                if (!change.pressed) {
                                    ended = true
                                    if (moved >= cancelDistance) recording.cancel()
                                    else { recording.release(); view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP) }
                                    break
                                }
                                slide(moved)
                                if (moved >= cancelDistance) {
                                    recording.cancel()
                                    ended = true
                                    view.performHapticFeedback(if (Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS)
                                    // A slide that cancelled this hold sends nothing, even if the finger comes back.
                                    while (true) {
                                        val rest = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                        rest.consume()
                                        if (!rest.pressed) break
                                    }
                                    break
                                }
                            }
                        } finally {
                            slide(0f)
                            // The system took the touch away: the recording goes on as a toggled one.
                            if (!ended) recording.holdLost()
                        }
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            Icon(if (active) TaoIcons.Stop else TaoIcons.Mic, contentDescription = null, tint = Color.White, modifier = Modifier.size(74.dp * ratio))
        }
    }
}

/** Two rings that breathe around the recording button, sized with it (`ratio`). */
@Composable
private fun TaoWalkieRings(area: Dp, ratio: Float) {
    val danger = TaoTheme.colors.danger
    val transition = rememberInfiniteTransition(label = "rings")
    val pulse by transition.animateFloat(0f, 1f, infiniteRepeatable(tween(450), RepeatMode.Reverse), label = "pulse")
    Canvas(Modifier.size(area).clearAndSetSemantics { }) {
        val inner = 1.02f + 0.08f * pulse
        val outer = 1.08f + 0.10f * pulse
        drawCircle(danger.copy(alpha = 0.18f), radius = 115.dp.toPx() * ratio * inner, style = Stroke(22.dp.toPx() * ratio))
        drawCircle(danger.copy(alpha = 0.10f), radius = 138.dp.toPx() * ratio * outer, style = Stroke(18.dp.toPx() * ratio))
    }
}

/**
 * The ensō of docs/client-ui.md §2.9 drawn in code: an open circle with its gap at the upper right,
 * full weight for 70 % of the arc, then thinning in five steps. Drawn in a layer of its own, so the
 * steps overlap without darkening at `alpha`.
 */
@Composable
internal fun TaoEnso(size: Dp, color: Color, alpha: Float) {
    Canvas(Modifier.size(size).graphicsLayer { this.alpha = alpha; compositingStrategy = CompositingStrategy.Offscreen }.clearAndSetSemantics { }) {
        val diameter = this.size.minDimension
        val full = diameter * 0.09f
        val thin = diameter * 0.05f
        val radius = diameter / 2 - full
        val topLeft = Offset(center.x - radius, center.y - radius)
        val box = Size(radius * 2, radius * 2)
        val start = -32.5f
        val sweep = 335f
        drawArc(color, start, sweep * 0.7f, useCenter = false, topLeft = topLeft, size = box, style = Stroke(full, cap = StrokeCap.Round))
        for (step in 0 until 5) {
            val from = 0.7f + 0.3f * step / 5
            val width = full + (thin - full) * (step + 0.5f) / 5
            drawArc(color, start + sweep * from, sweep * 0.06f, useCenter = false, topLeft = topLeft, size = box,
                style = Stroke(width, cap = StrokeCap.Round))
        }
    }
}

/** The chat header's Talk (§4.7.2): the walkie, as a labelled capsule; "Walkie-Talkie" to TalkBack. */
@Composable
internal fun TaoTalkButton(onClick: () -> Unit) {
    val colors = TaoTheme.colors
    val name = stringResource(R.string.walkie_talkie)
    Box(Modifier.heightIn(min = 48.dp).padding(horizontal = 4.dp), contentAlignment = Alignment.Center) {
        Row(Modifier.height(36.dp).clip(RoundedCornerShape(18.dp)).background(colors.incomingBubble)
            .clickable(onClickLabel = stringResource(R.string.walkie_opens), role = Role.Button, onClick = onClick)
            .semantics { contentDescription = name }.padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(TaoIcons.Talk, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(18.dp))
            Text(stringResource(R.string.talk), fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText, maxLines = 1)
        }
    }
}
