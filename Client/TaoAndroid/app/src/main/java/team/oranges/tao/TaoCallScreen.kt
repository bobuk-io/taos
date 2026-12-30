package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What the call is doing, in a string of the app; the talking time stands beside it. */
internal fun taoCallStatus(session: TaoCallSession): Int = when (session.phase) {
    TaoCallPhase.CALLING -> R.string.call_calling
    TaoCallPhase.RINGING -> when {
        session.isAnswering -> R.string.call_connecting
        session.isVideoInvite -> R.string.incoming_video_call
        else -> R.string.call_incoming
    }
    TaoCallPhase.CONNECTING -> R.string.call_connecting
    TaoCallPhase.TALKING -> if (session.isPeerAway) R.string.call_connecting else R.string.call_encrypted
    TaoCallPhase.ENDED -> when (session.outcome) {
        "declined" -> if (session.isOutgoing) R.string.call_declined else R.string.call_ended
        "busy" -> R.string.call_busy
        "missed" -> if (session.isOutgoing) R.string.call_no_answer else R.string.call_ended
        "answered_elsewhere" -> R.string.call_answered_elsewhere
        "failed" -> R.string.call_failed
        else -> R.string.call_ended
    }
}

/** "0:42", ticking, while the two sides talk; null else. */
@Composable
internal fun rememberTaoCallTime(session: TaoCallSession): String? {
    val since = session.talkingSince?.takeIf { session.phase == TaoCallPhase.TALKING && !session.isPeerAway } ?: return null
    var now by remember(since) { mutableLongStateOf(android.os.SystemClock.elapsedRealtime()) }
    LaunchedEffect(since) { while (true) { now = android.os.SystemClock.elapsedRealtime(); delay(1_000 - (now - since) % 1_000) } }
    return TaoCallRecord.durationText(now - since)
}

/** The call (docs/client-ui.md §4.19.1, §4.19.2): the voice screen, or the pictures once either side has a camera on. */
@Composable
internal fun TaoCallScreen(session: TaoCallSession, center: TaoCallCenter, isInPicture: Boolean, isLocked: Boolean, hidesName: Boolean,
                           showsMessages: Boolean, onUnlock: () -> Unit, onLeave: () -> Unit) {
    val contact = center.contact(session)
    when {
        isInPicture -> TaoCallSmallPicture(session, contact, hidesPicture = isLocked)
        session.showsVideo && !isLocked -> TaoCallVideoScreen(session, contact, center, onLeave)
        else -> {
            val repository = center.repository(session)?.takeIf { showsMessages && session.shown.isNotEmpty() }
            val screen = @Composable { TaoCallVoiceScreen(session, contact, center, repository, isLocked, hidesName, showsMessages, onUnlock, onLeave) }
            if (repository == null) screen() else {
                val state by repository.state.collectAsState()
                fun inChat(work: suspend () -> Unit) { onLeave(); center.inItsAccount(repository, work) }
                // A tile's photo opens over the call; what leads on from it is in the chat.
                TaoMediaViewerHost(state, repository, onShowInChat = { inChat { repository.openChatAt(it.contactId, TaoMessageRef.of(it)) } },
                    onReplyInThread = { inChat { repository.openChat(it.contactId); repository.openThread(it) } }, content = screen)
            }
        }
    }
}

@Composable
private fun TaoCallVoiceScreen(session: TaoCallSession, contact: TaoContact, center: TaoCallCenter,
                               /** The account whose tiles to show; null without any. */
                               tiles: TaoRepository?, isLocked: Boolean, hidesName: Boolean, showsMessages: Boolean, onUnlock: () -> Unit, onLeave: () -> Unit) {
    val colors = TaoTheme.colors
    val engine = center.engine
    val time = rememberTaoCallTime(session)
    val agent = session.agent
    Box(Modifier.fillMaxSize().background(colors.paper).systemBarsPadding()) {
        if (session.phase != TaoCallPhase.RINGING && !hidesName) IconButton(onClick = onLeave, modifier = Modifier.padding(4.dp)) {
            Icon(Icons.Filled.KeyboardArrowDown, contentDescription = stringResource(R.string.back), tint = colors.incomingText, modifier = Modifier.size(32.dp))
        }
        Column(Modifier.fillMaxSize().padding(horizontal = 24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Column((if (tiles == null) Modifier.weight(1f).padding(top = 72.dp).verticalScroll(rememberScrollState()) else Modifier.padding(top = 32.dp)), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                val interrupt = stringResource(R.string.call_agent_interrupt)
                if (hidesName) TaoLogo(120.dp)
                else TaoAvatar(contact, if (agent == null && tiles == null) 120.dp else 72.dp,
                    (if (agent == null) Modifier else Modifier.padding(8.dp).taoCallAgentRing(agent.state, contact.isBot))
                        .then(if (agent?.canInterrupt == true) Modifier.clip(if (contact.isBot) RoundedCornerShape(20.dp) else CircleShape).clickable(onClickLabel = interrupt, role = Role.Button) { engine.interrupt() } else Modifier))
                Text(if (hidesName) "TaoS" else center.title(session), fontSize = 28.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText,
                    textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.semantics { heading() })
                val status = stringResource(taoCallStatus(session))
                val doing = agent?.let { stringResource(it.words) }
                Text(when {
                    time == null -> status
                    doing != null -> stringResource(R.string.call_status_time, time, doing)
                    else -> stringResource(R.string.call_status_time, status, time)
                }, fontSize = 17.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center,
                    // The timer is not read out every second.
                    modifier = if (time == null) Modifier.semantics { liveRegion = LiveRegionMode.Polite } else Modifier)
                val problem by engine.problem.collectAsState()
                if (session.phase == TaoCallPhase.ENDED && !hidesName) problem?.let {
                    Text(taoCallProblemText(LocalContext.current, it), fontSize = 14.sp, color = colors.danger, textAlign = TextAlign.Center)
                }
                if (agent != null && showsMessages) TaoCallAgentLines(agent)
                session.videoNotice?.let {
                    Text(taoCallVideoNoticeText(it, session.peerName), fontSize = 14.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                }
            }
            if (tiles != null) TaoCallTiles(session.shown, tiles, Modifier.widthIn(max = 520.dp).fillMaxWidth().weight(1f).padding(top = 12.dp))
            TaoCallNotices(session, onDark = false, hidesName = hidesName)
            Spacer(Modifier.size(16.dp))
            if (isLocked && session.isLive && session.showsVideo) TextButton(onClick = onUnlock) {
                Icon(Icons.Filled.Lock, contentDescription = null, tint = colors.accentText)
                Text(stringResource(R.string.lock_unlock), color = colors.accentText, modifier = Modifier.padding(start = 8.dp))
            }
            TaoCallControls(session, center, size = 72.dp, onDark = false, offersCamera = !isLocked)
            Spacer(Modifier.size(48.dp))
        }
    }
}

@Composable
private fun TaoCallAgentLines(agent: TaoCallAgent) {
    val colors = TaoTheme.colors
    agent.heard?.let { Text(stringResource(R.string.call_agent_heard, it), fontSize = 15.sp, color = colors.incomingSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
    agent.saying?.let { Text(it, fontSize = 17.sp, color = colors.incomingText, maxLines = 2, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center) }
    if (agent.wasInterrupted) Text(stringResource(R.string.call_agent_interrupted), fontSize = 13.sp, color = colors.incomingSecondary)
}

private val TaoCallAgent.words: Int get() = when (state) {
    TaoCallAgentState.LISTENING -> R.string.call_agent_listening
    TaoCallAgentState.THINKING -> R.string.call_agent_thinking
    TaoCallAgentState.SPEAKING -> R.string.call_agent_speaking
}

/** Why one side does not hear the other: this phone's access, the other side's microphone, or its Mute. */
@Composable
internal fun TaoCallNotices(session: TaoCallSession, onDark: Boolean, hidesName: Boolean = false) {
    if (hidesName || session.phase != TaoCallPhase.TALKING && session.phase != TaoCallPhase.CONNECTING) return
    val context = LocalContext.current
    val text = when {
        session.isMicrophoneUnavailable -> R.string.call_microphone_off
        session.peerMicrophone == TaoCallMicrophone.OFF -> R.string.call_peer_microphone_off
        session.peerMicrophone == TaoCallMicrophone.MUTED -> R.string.call_peer_muted
        else -> return
    }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) {
        Icon(painterResource(R.drawable.tao_call_mic_off), contentDescription = null, tint = TaoTheme.colors.warning, modifier = Modifier.size(18.dp))
        Text(stringResource(text, session.peerName), fontSize = 14.sp, color = if (onDark) Color.White else TaoTheme.colors.incomingText, modifier = Modifier.weight(1f, fill = false))
        if (session.isMicrophoneUnavailable) TextButton(onClick = { taoOpenAppSettings(context) }) {
            Text(stringResource(R.string.open_settings), color = if (onDark) Color.White else TaoTheme.colors.accentText)
        }
    }
}

/** Decline, Answer and Answer with video; or the camera, Mute, Speaker and Hang Up; or Close. */
@Composable
internal fun TaoCallControls(session: TaoCallSession, center: TaoCallCenter, size: Dp, onDark: Boolean, offersCamera: Boolean = true) {
    val engine = center.engine
    val colors = TaoTheme.colors
    val green = Color(0xFF2E9E57)
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(if (size < 72.dp) 12.dp else 20.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.Top) {
        when {
            session.phase == TaoCallPhase.ENDED -> TextButton(onClick = { engine.dismissEnded() }) { Text(stringResource(R.string.call_close), color = colors.accentText) }
            session.phase == TaoCallPhase.RINGING && !session.isAnswering -> {
                TaoCallButton(R.drawable.tao_call_end, stringResource(R.string.call_decline), size, colors.danger, Color.White, onDark) { engine.decline() }
                TaoCallButton(R.drawable.tao_call_phone, stringResource(R.string.call_answer), size, green, Color.White, onDark) { center.scope.launch { engine.answer() } }
                if (session.isVideoInvite && center.devices.hasCamera) TaoCallButton(R.drawable.tao_call_camera, stringResource(R.string.answer_video), size, green, Color.White, onDark) {
                    center.scope.launch { engine.answer(withCamera = true) }
                }
            }
            else -> {
                val quiet = if (onDark) Color.White.copy(alpha = 0.18f) else colors.incomingBubble
                val onQuiet = if (onDark) Color.White else colors.incomingText
                val chosen = if (onDark) Color.White else colors.accentFill
                val onChosen = if (onDark) Color.Black else colors.onAccent
                val hasCamera = remember(session.id) { center.devices.hasCamera }
                if (offersCamera && hasCamera && session.offersCamera) {
                    val on = session.camera != TaoCallCameraState.OFF
                    TaoCallButton(if (on) R.drawable.tao_call_camera else R.drawable.tao_call_camera_off, stringResource(if (on) R.string.camera_off else R.string.camera_on), size,
                        if (on) chosen else quiet, if (on) onChosen else onQuiet, onDark) { center.scope.launch { engine.setCameraOn(!on) } }
                    if (onDark && session.camera == TaoCallCameraState.ON) TaoCallButton(R.drawable.tao_call_switch, stringResource(R.string.camera_switch), size, quiet, onQuiet, onDark) {
                        center.scope.launch { engine.switchCamera() }
                    }
                }
                TaoCallButton(if (session.isMuted) R.drawable.tao_call_mic_off else R.drawable.tao_call_mic,
                    stringResource(if (session.isMuted) R.string.call_unmute else R.string.call_mute), size,
                    if (session.isMuted) chosen else quiet, if (session.isMuted) onChosen else onQuiet, onDark) { engine.setMuted(!session.isMuted) }
                val route by center.phone.audio.route.collectAsState()
                val speaker = route == TaoCallRoute.SPEAKER
                TaoCallButton(R.drawable.tao_call_speaker, stringResource(R.string.call_speaker), size, if (speaker) chosen else quiet, if (speaker) onChosen else onQuiet, onDark,
                    isOn = speaker) { center.phone.audio.toggleSpeaker() }
                TaoCallButton(R.drawable.tao_call_end, stringResource(R.string.call_hang_up), size, colors.danger, Color.White, onDark) { engine.hangUp() }
            }
        }
    }
}

@Composable
private fun TaoCallButton(icon: Int, label: String, size: Dp, fill: Color, tint: Color, onDark: Boolean, isOn: Boolean? = null, onClick: () -> Unit) {
    // Labels only where there is room for them; a screen reader always has them.
    val large = size >= 72.dp
    Column(Modifier.width(if (large) size + 8.dp else size), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(size).clip(CircleShape).background(fill)
            .then(if (isOn == null) Modifier.clickable(role = Role.Button, onClick = onClick)
                else Modifier.toggleable(isOn, role = Role.Switch) { onClick() })
            .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
            Icon(painterResource(icon), contentDescription = null, tint = tint, modifier = Modifier.size(size * 0.42f))
        }
        if (large) Text(label, fontSize = 12.sp, lineHeight = 15.sp, maxLines = 2, textAlign = TextAlign.Center, overflow = TextOverflow.Ellipsis,
            color = if (onDark) Color.White else TaoTheme.colors.incomingSecondary, modifier = Modifier.padding(top = 6.dp).clearAndSetSemantics { })
    }
}

/** What stands in the way of a call, in whichever screen of the app is in front. */
@Composable
internal fun TaoCallAlerts(center: TaoCallCenter) {
    val alert by center.engine.alert.collectAsState()
    val shown = alert ?: return
    val context = LocalContext.current
    val dismiss = { center.engine.dismissAlert() }
    val microphone = shown == TaoCallAlert.Microphone
    AlertDialog(onDismissRequest = dismiss,
        title = { Text(stringResource(if (microphone) R.string.call_microphone_denied_title else R.string.camera_denied_title)) },
        text = { Text(stringResource(if (microphone) R.string.call_microphone_denied else R.string.call_camera_denied)) },
        confirmButton = {
            if (shown is TaoCallAlert.CameraPlacing) TextButton(onClick = { center.placeWithoutCamera(shown) }) { Text(stringResource(R.string.voice_call)) }
            TextButton(onClick = { dismiss(); taoOpenAppSettings(context) }) { Text(stringResource(R.string.open_settings)) }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.cancel)) } })
}

/** The phone in a chat's header: one button, or Voice call and Video call where the other side can have both. While a call is on it opens that call. */
@Composable
internal fun TaoCallHeaderButton(state: TaoAppState, contact: TaoContact, repository: TaoRepository) {
    if (!state.canCall(contact)) return
    val center = (LocalContext.current.applicationContext as? TaoApplication)?.calls ?: return
    var menu by remember { mutableStateOf(false) }
    val session by center.engine.sessions.collectAsState()
    val busy = session?.let { it.phase != TaoCallPhase.ENDED } == true
    val video = state.canVideoCall(contact)
    Box {
        IconButton(onClick = { if (busy) center.openScreen() else if (video) menu = true else center.place(repository, contact.accountId, video = false) }) {
            Icon(painterResource(R.drawable.tao_call_phone), tint = if (busy) TaoTheme.colors.success else TaoTheme.colors.incomingText,
                contentDescription = stringResource(if (busy) R.string.call_tap_to_return else if (video) R.string.call else R.string.voice_call))
        }
        DropdownMenu(menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.voice_call)) }, leadingIcon = { Icon(painterResource(R.drawable.tao_call_phone), null) },
                onClick = { menu = false; center.place(repository, contact.accountId, video = false) })
            DropdownMenuItem(text = { Text(stringResource(R.string.video_call)) }, leadingIcon = { Icon(painterResource(R.drawable.tao_call_camera), null) },
                onClick = { menu = false; center.place(repository, contact.accountId, video = true) })
        }
    }
}

/** Over TaoS while a call goes on: a strip that leads back to it, and the app under it. */
@Composable
internal fun TaoCallFrame(center: TaoCallCenter, content: @Composable () -> Unit) {
    val session by center.engine.sessions.collectAsState()
    val shown = session?.takeIf { it.phase != TaoCallPhase.ENDED }
    TaoCallAlerts(center)
    Column(Modifier.fillMaxSize()) {
        if (shown != null) {
            val status = stringResource(taoCallStatus(shown))
            val time = rememberTaoCallTime(shown)
            Row(Modifier.fillMaxWidth().background(TaoTheme.colors.success).clickable(onClickLabel = stringResource(R.string.call_tap_to_return), role = Role.Button) { center.openScreen() }
                .statusBarsPadding().heightIn(min = 48.dp).padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Icon(painterResource(R.drawable.tao_call_phone), contentDescription = null, tint = Color.White, modifier = Modifier.size(18.dp))
                Text(center.title(shown), color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Text(time ?: status, color = Color.White, fontSize = 15.sp, maxLines = 1, modifier = Modifier.widthIn(max = 180.dp))
            }
        }
        Box(Modifier.weight(1f).then(if (shown != null) Modifier.consumeWindowInsets(WindowInsets.statusBars) else Modifier)) { content() }
    }
}

/** Settings › Notifications: what keeps a call from ringing on this phone, when something does. */
@Composable
internal fun TaoCallSettings(state: TaoAppState) {
    if (!state.supportsCalls) return
    val context = LocalContext.current
    val colors = TaoTheme.colors
    if (taoPushStatus(TaoPush.configured, state.supportsFcmPush, state.pushRegistered) != TaoPushStatus.READY)
        Text(stringResource(R.string.calls_android_no_push), fontSize = 13.sp, color = colors.incomingSecondary)
    var fullScreen by remember { mutableStateOf(TaoCallNotifications.canUseFullScreen(context)) }
    androidx.lifecycle.compose.LifecycleResumeEffect(Unit) {
        fullScreen = TaoCallNotifications.canUseFullScreen(context)
        onPauseOrDispose { }
    }
    if (!fullScreen && android.os.Build.VERSION.SDK_INT >= 34) {
        Column(Modifier.fillMaxWidth().clickable(onClickLabel = stringResource(R.string.open_settings), role = Role.Button) {
            try {
                context.startActivity(android.content.Intent(android.provider.Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, android.net.Uri.parse("package:${context.packageName}")))
            } catch (_: android.content.ActivityNotFoundException) { }
        }.heightIn(min = 48.dp), verticalArrangement = Arrangement.Center) {
            Text(stringResource(R.string.calls_full_screen_title), fontSize = 16.sp, color = colors.accentText)
            Text(stringResource(R.string.calls_full_screen_off), fontSize = 13.sp, color = colors.incomingSecondary)
        }
    }
}
