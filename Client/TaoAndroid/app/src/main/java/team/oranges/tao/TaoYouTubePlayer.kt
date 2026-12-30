package team.oranges.tao

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color as AndroidColor
import android.view.View
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature

/** The page the player runs in and where it may go (docs/client.md "Link previews", "The player"). */
internal object TaoYouTubePage {
    /** YouTube plays only for a page that names the app: without this origin and its `Referer` it answers error 153. */
    const val ORIGIN = "https://team.oranges.tao"
    /** Gone, private or not to be embedded; 2 and 5 are a request or a page it cannot use. */
    val CANNOT_PLAY = setOf(2, 5, 100, 101, 150, 153)
    private val hosts = listOf("youtube.com", "youtube-nocookie.com", "ytimg.com", "googlevideo.com", "google.com",
        "gstatic.com", "googleapis.com", "doubleclick.net", "googlesyndication.com", "ggpht.com")

    /** What a frame inside the player may load. */
    fun allows(url: String): Boolean {
        val host = TaoYouTubeLink.host(url).orEmpty()
        return url.startsWith("https://", ignoreCase = true) && hosts.any { host == it || host.endsWith(".$it") }
    }

    /** `id` is eleven of `[A-Za-z0-9_-]` ([TaoYouTubeLink.parse]) and `start` a number: neither can leave its place in the script. */
    fun html(id: String, start: Int?): String = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}#p{position:absolute;inset:0;width:100%;height:100%}</style>
        </head><body><div id="p"></div>
        <script src="https://www.youtube.com/iframe_api" onerror="TaoPlayer.failed(5)"></script>
        <script>
        function onYouTubeIframeAPIReady(){
          var player=new YT.Player('p',{host:'https://www.youtube-nocookie.com',videoId:'$id',
            playerVars:{playsinline:1,autoplay:1,rel:0,origin:'$ORIGIN'${start?.let { ",start:$it" }.orEmpty()}},
            events:{onReady:function(e){e.target.playVideo();
                      setInterval(function(){TaoPlayer.at(Math.floor(player.getCurrentTime()||0))},1000)},
                    onError:function(e){TaoPlayer.failed(Number(e.data))}}});
        }
        </script></body></html>
    """.trimIndent()
}

/**
 * YouTube's own embedded player, full screen on black, with nothing over the video (docs/client-ui.md
 * §4.9.1): ✕ above it, and the title, the author, Open in YouTube and Copy Link below. Back closes it
 * and stops it.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TaoYouTubePlayer(video: TaoPlayingVideo, opener: TaoLinkOpener, onPosition: (Int) -> Unit, onClose: () -> Unit) {
    val context = LocalContext.current
    var failed by remember(video) { mutableStateOf(false) }
    var copied by remember(video) { mutableStateOf(false) }
    // The player's own full-screen control hands its view here, and takes it back through the callback.
    var fullScreen by remember(video) { mutableStateOf<Pair<View, WebChromeClient.CustomViewCallback>?>(null) }
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding()) {
                // As wide as the screen allows; on its side the height decides, and never under 200 dp.
                val height = minOf(maxWidth * 9f / 16f, maxOf(maxHeight - 160.dp, 200.dp))
                Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                    IconButton(onClick = onClose, modifier = Modifier.align(Alignment.Start)) {
                        Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.close), tint = Color.White)
                    }
                    Box(Modifier.width(height * 16f / 9f).height(height), contentAlignment = Alignment.Center) {
                        if (failed) Text(stringResource(R.string.youtube_cant_play), color = Color.White, fontSize = 16.sp, textAlign = TextAlign.Center, modifier = Modifier.padding(24.dp))
                        else TaoYouTubeWebView(video, opener, onPosition, onFailed = { failed = true }, onFullScreen = { fullScreen = it })
                    }
                    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        video.title?.let { Text(it, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis) }
                        video.author?.let { Text(it, color = Color.White.copy(alpha = 0.7f), fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            OutlinedButton(onClick = { try { opener.openOutside(video.link.watchUrl); onClose() } catch (_: IllegalArgumentException) { } }) {
                                Text(stringResource(R.string.youtube_open), color = Color.White)
                            }
                            OutlinedButton(onClick = { taoCopy(context, "Link", video.url); copied = true }) {
                                Text(stringResource(if (copied) R.string.copied else R.string.copy_link), color = Color.White)
                            }
                        }
                    }
                }
            }
            fullScreen?.let { (view, callback) ->
                BackHandler { callback.onCustomViewHidden(); fullScreen = null }
                AndroidView(modifier = Modifier.fillMaxSize().background(Color.Black),
                    factory = { (view.parent as? ViewGroup)?.removeView(view); view })
            }
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun TaoYouTubeWebView(video: TaoPlayingVideo, opener: TaoLinkOpener, onPosition: (Int) -> Unit, onFailed: () -> Unit,
                              onFullScreen: (Pair<View, WebChromeClient.CustomViewCallback>?) -> Unit) {
    val position by rememberUpdatedState(onPosition)
    val failed by rememberUpdatedState(onFailed)
    val fullScreen by rememberUpdatedState(onFullScreen)
    var shown by remember { mutableStateOf<WebView?>(null) }
    // Away from the screen it is silent: this is a player, not a radio.
    LifecycleStartEffect(shown) {
        shown?.onResume()
        onStopOrDispose { shown?.onPause() }
    }
    AndroidView(
        modifier = Modifier.fillMaxSize(),
        factory = { context ->
            newPlayerWebView(context).apply {
                // A web view that wraps its content lays a page's `height:100%` out as nothing: sound, and no picture.
                layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                setBackgroundColor(AndroidColor.BLACK)
                settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    mediaPlaybackRequiresUserGesture = false
                    allowFileAccess = false
                    allowContentAccess = false
                    setSupportMultipleWindows(false)
                    setGeolocationEnabled(false)
                    mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                    cacheMode = WebSettings.LOAD_NO_CACHE
                    safeBrowsingEnabled = true
                }
                addJavascriptInterface(object {
                    // Any frame may call these: they say only that the video cannot play, and where it is.
                    @JavascriptInterface fun failed(code: Int) { if (code in TaoYouTubePage.CANNOT_PLAY) post { failed() } }
                    @JavascriptInterface fun at(seconds: Int) { if (seconds in 0..TaoYouTubeLink.MAX_START_SECONDS.toInt()) post { position(seconds) } }
                }, "TaoPlayer")
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                        val url = request.url.toString()
                        // A frame inside the player loads what the player needs; the page itself never leaves: the browser opens what was tapped.
                        if (!request.isForMainFrame) return !(url.startsWith("about:") || TaoYouTubePage.allows(url))
                        if (request.hasGesture() && taoIsWebLink(url)) try { opener.openOutside(url) } catch (_: IllegalArgumentException) { }
                        return true
                    }
                    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean { failed(); return true }
                }
                webChromeClient = object : WebChromeClient() {
                    override fun onShowCustomView(view: View, callback: CustomViewCallback) = fullScreen(view to callback)
                    override fun onHideCustomView() = fullScreen(null)
                }
                loadDataWithBaseURL(TaoYouTubePage.ORIGIN + "/", TaoYouTubePage.html(video.link.id, video.position), "text/html", "utf-8", null)
                shown = this
            }
        },
        onRelease = { view ->
            view.stopLoading()
            view.removeJavascriptInterface("TaoPlayer")
            view.loadUrl("about:blank")
            view.destroy()
            forgetPlayerStorage()
        }
    )
}

private const val PLAYER_PROFILE = "youtube"

/**
 * Whether this phone's web view can keep the player apart. One without profiles has a single jar of
 * cookies and storage for the whole app: nothing of YouTube's could be cleared from it without the
 * Mini Apps' going too, or being sure that nothing of it stays. There a video opens outside.
 */
internal fun taoHasYouTubePlayer(): Boolean = WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)

/** In a profile of its own: no YouTube account, nothing shared with the Mini Apps, nothing kept between plays. */
private fun newPlayerWebView(context: Context): WebView = WebView(context).also {
    ProfileStore.getInstance().getOrCreateProfile(PLAYER_PROFILE)
    WebViewCompat.setProfile(it, PLAYER_PROFILE)
}

private fun forgetPlayerStorage() {
    val profile = ProfileStore.getInstance().getProfile(PLAYER_PROFILE) ?: return
    profile.cookieManager.removeAllCookies(null)
    profile.webStorage.deleteAllData()
}
