package team.oranges.tao

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Matrix
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import android.view.TextureView
import androidx.annotation.OptIn
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * A video avatar as account JSON and the IAM name it (docs/protocol.md "Video avatars"): never its
 * bytes, which come from `GET /v1/accounts/{id}/avatar-video` and must have this digest.
 */
internal data class TaoAvatarVideo(val mimeType: String, val sha256: String, val sizeBytes: Long) {
    fun toJson(): JSONObject = JSONObject().put("mime_type", mimeType).put("sha256", sha256).put("size_bytes", sizeBytes)

    companion object {
        const val MIME_TYPE = "video/mp4"
        /** The most the broker keeps. */
        const val MAX_BYTES = 4 * 1024 * 1024
        private val SHA256 = Regex("[0-9a-f]{64}")

        /** The video `json` names; null for anything but an MP4 of at most 4 MiB named by its SHA-256. */
        fun fromJson(json: JSONObject?): TaoAvatarVideo? {
            if (json == null) return null
            val size = (json.opt("size_bytes") as? Number)?.toLong() ?: return null
            val video = TaoAvatarVideo(json.optString("mime_type"), json.optString("sha256"), size)
            return video.takeIf { it.mimeType == MIME_TYPE && it.sha256.matches(SHA256) && size in 1..MAX_BYTES }
        }

        /** How `bytes` this phone made are named. */
        fun of(bytes: ByteArray) = TaoAvatarVideo(MIME_TYPE, TaoBlobCrypto.sha256(bytes), bytes.size.toLong())
    }
}

/**
 * The video avatars kept on this device (docs/client.md): one file per digest, `<sha256>.mp4`,
 * for one account ([TaoAccountScope.avatarVideos]): one account's sync never removes another's. A file holds exactly the
 * bytes its name is the digest of; one nobody names any more goes at the next [retain], except one
 * this process made for the profile editor, which is [held] until it is published or forgotten.
 */
internal class TaoAvatarVideoFiles(private val directory: File) {
    private val held = HashSet<String>()
    private val mutableAvailable = MutableStateFlow<Set<String>>(emptySet())
    /** The digests whose file is here: the large avatars play only these. */
    val available: StateFlow<Set<String>> = mutableAvailable.asStateFlow()

    init {
        directory.mkdirs()
        mutableAvailable.value = names()
    }

    fun file(sha256: String): File = File(directory, "$sha256.mp4")

    fun has(video: TaoAvatarVideo): Boolean = video.sha256 in available.value

    /** The bytes of `video`, when the file here is that video. */
    @Synchronized fun read(video: TaoAvatarVideo): ByteArray? =
        file(video.sha256).takeIf(File::exists)?.readBytes()?.takeIf { TaoBlobCrypto.sha256(it) == video.sha256 }

    /** Keeps `bytes` as `video`, which must name them; `hold` keeps them from [retain] for this process. */
    @Synchronized fun store(video: TaoAvatarVideo, bytes: ByteArray, hold: Boolean = false) {
        require(bytes.size.toLong() == video.sizeBytes && TaoBlobCrypto.sha256(bytes) == video.sha256) { "The video avatar does not match its digest." }
        if (hold) held += video.sha256
        val target = file(video.sha256)
        if (!target.exists()) {
            directory.mkdirs() // An erased account took the folder with it.
            val temp = File.createTempFile("avatar-", ".tmp", directory)
            try {
                temp.writeBytes(bytes)
                Files.move(temp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } finally { temp.delete() }
        }
        mutableAvailable.value = names()
    }

    /** Every file but those of `named` and the held ones goes. */
    @Synchronized fun retain(named: Set<String>) {
        directory.listFiles()?.forEach { file ->
            val digest = file.name.removeSuffix(".mp4")
            if (!file.name.endsWith(".mp4") || (digest !in named && digest !in held)) file.delete()
        }
        mutableAvailable.value = names()
    }

    private fun names(): Set<String> =
        directory.listFiles { file -> file.name.endsWith(".mp4") }.orEmpty().mapTo(HashSet()) { it.name.removeSuffix(".mp4") }
}

/** The video avatars of the account on screen ([TaoAccountScope.avatarVideos]); none, and an avatar is only its still. */
internal val LocalTaoAvatarVideos = staticCompositionLocalOf<TaoAvatarVideoFiles?> { null }

/** The app's one [TaoAvatarTaps], where tap-to-play avatars are drawn; none, and a small avatar is only a picture. */
internal val LocalTaoAvatarTaps = staticCompositionLocalOf<TaoAvatarTaps?> { null }

/**
 * Tap-to-play in small avatars — chat rows, the contacts directory, the forward picker: a tap plays
 * the contact's video avatar once, muted, from its start, and a tap on the one playing stops it. One
 * plays at a time: starting another stops the one before. Each avatar on screen goes by a token of
 * its own, so the same contact in two lists plays in the one tapped. `fetcher` brings a video this
 * device lacks (TaoRepository.fetchAvatarVideo).
 */
internal class TaoAvatarTaps(private val fetcher: suspend (String, TaoAvatarVideo) -> Boolean = { _, _ -> false }) {
    private val mutablePlaying = MutableStateFlow<Any?>(null)
    /** The token of the avatar playing, or null. */
    val playing: StateFlow<Any?> = mutablePlaying.asStateFlow()

    /** A tap on `avatar`: true when it plays now, false when the tap stopped it. */
    fun tap(avatar: Any): Boolean {
        val next = if (mutablePlaying.value == avatar) null else avatar
        mutablePlaying.value = next
        return next != null
    }

    /** `avatar` played to its end, could not be fetched, or left the screen: it stops, if it is the one playing. */
    fun stop(avatar: Any) {
        mutablePlaying.compareAndSet(avatar, null)
    }

    /** The file of `video`, fetched now when this device lacks it; true once it is here. */
    suspend fun fetch(accountId: String, video: TaoAvatarVideo): Boolean = fetcher(accountId, video)
}

/**
 * A large avatar's video (docs/protocol.md "Video avatars"): muted and looped over the still, which
 * stays in sight until the first frame is drawn; played only while the screen is in front, its
 * player let go when it leaves. Battery Saver and Remove animations keep the still (docs/client.md).
 */
@Composable
internal fun TaoAvatarVideoLayer(video: TaoAvatarVideo, modifier: Modifier) {
    val files = LocalTaoAvatarVideos.current ?: return
    val available by files.available.collectAsState()
    val still = taoStillAvatars()
    var resumed by remember { mutableStateOf(false) }
    LifecycleResumeEffect(Unit) {
        resumed = true
        onPauseOrDispose { resumed = false }
    }
    if (video.sha256 !in available || !resumed || still) return
    TaoAvatarVideoSurface(files.file(video.sha256), loop = true, modifier)
}

/**
 * A small avatar's video after a tap ([TaoAvatarTaps]), over its still: fetched first when this
 * device lacks it — a spinner meanwhile, and nothing if it cannot be — then played once, after which
 * the still is back. It stops when the screen leaves the front or the avatar the screen. Battery
 * Saver and Remove animations do not keep it still: the person asked for it.
 */
@Composable
internal fun TaoAvatarVideoOnce(accountId: String, video: TaoAvatarVideo, avatar: Any, taps: TaoAvatarTaps, size: Dp) {
    val files = LocalTaoAvatarVideos.current ?: return
    val available by files.available.collectAsState()
    LifecycleResumeEffect(avatar) { onPauseOrDispose { taps.stop(avatar) } }
    if (video.sha256 !in available) {
        LaunchedEffect(video.sha256) { if (!taps.fetch(accountId, video)) taps.stop(avatar) }
        CircularProgressIndicator(Modifier.size(size * 0.5f), color = Color.White, strokeWidth = 2.dp)
        return
    }
    TaoAvatarVideoSurface(files.file(video.sha256), loop = false, Modifier.size(size)) { taps.stop(avatar) }
}

/**
 * `file` playing muted, without its sound decoded, centred and cropped in a TextureView that shows
 * once the first frame is drawn; looped, or once with `onEnded` at its end. The player goes with it.
 */
@OptIn(UnstableApi::class)
@Composable
private fun TaoAvatarVideoSurface(file: File, loop: Boolean, modifier: Modifier, onEnded: () -> Unit = {}) {
    val context = LocalContext.current
    val currentOnEnded by rememberUpdatedState(onEnded)
    var drawn by remember(file) { mutableStateOf(false) }
    var videoSize by remember(file) { mutableStateOf(VideoSize.UNKNOWN) }
    val player = remember(file, loop) {
        ExoPlayer.Builder(context).build().apply {
            // A video avatar has no sound to play, and another client's might: none is decoded.
            trackSelectionParameters = trackSelectionParameters.buildUpon().setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, true).build()
            volume = 0f
            repeatMode = if (loop) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
            setMediaItem(MediaItem.fromUri(Uri.fromFile(file)))
            prepare()
            playWhenReady = true
        }
    }
    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onRenderedFirstFrame() { drawn = true }
            override fun onVideoSizeChanged(size: VideoSize) { videoSize = size }
            override fun onPlaybackStateChanged(state: Int) { if (state == Player.STATE_ENDED) currentOnEnded() }
            override fun onPlayerError(error: PlaybackException) { currentOnEnded() }
        }
        player.addListener(listener)
        onDispose { player.removeListener(listener); player.release() }
    }
    AndroidView(
        factory = { viewContext ->
            TextureView(viewContext).also { view ->
                player.setVideoTextureView(view)
                view.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> taoCropTexture(view, player.videoSize) }
            }
        },
        update = { view -> taoCropTexture(view, videoSize) },
        modifier = modifier.alpha(if (drawn) 1f else 0f)
    )
}

/** A TextureView stretches the video over itself; this scales it back so that it fills the view, centred and cropped. */
private fun taoCropTexture(view: TextureView, size: VideoSize) {
    val width = view.width.toFloat()
    val height = view.height.toFloat()
    val videoWidth = size.width * size.pixelWidthHeightRatio
    val videoHeight = size.height.toFloat()
    if (width <= 0f || height <= 0f || videoWidth <= 0f || videoHeight <= 0f) return
    val scale = maxOf(width / videoWidth, height / videoHeight)
    view.setTransform(Matrix().apply { setScale(videoWidth * scale / width, videoHeight * scale / height, width / 2f, height / 2f) })
}

/** Battery Saver or Remove animations is on, now: video avatars keep to their still (docs/client.md). */
@Composable
private fun taoStillAvatars(): Boolean {
    val context = LocalContext.current
    var still by remember { mutableStateOf(taoMotionReduced(context)) }
    LifecycleResumeEffect(Unit) {
        still = taoMotionReduced(context)
        onPauseOrDispose { }
    }
    DisposableEffect(context) {
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(receiverContext: Context, intent: Intent) { still = taoMotionReduced(context) }
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        onDispose { context.unregisterReceiver(receiver) }
    }
    return still
}

private fun taoMotionReduced(context: Context): Boolean =
    context.getSystemService(PowerManager::class.java)?.isPowerSaveMode == true ||
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
