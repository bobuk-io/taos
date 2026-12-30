package team.oranges.tao

import android.annotation.SuppressLint
import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.Image
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.layout.height
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.size
import androidx.compose.ui.Alignment
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.TextButton
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import org.json.JSONObject

internal data class TaoMiniAppButton(val title: String, val instanceId: String)

internal fun reorderedMiniAppIds(apps: List<TaoMiniAppSummary>, id: String, offset: Int): List<String>? {
    val app = apps.firstOrNull { it.instanceId == id } ?: return null
    val group = apps.filter { (it.pinnedAt != null) == (app.pinnedAt != null) }
    val index = group.indexOf(app)
    val target = group.getOrNull(index + offset) ?: return null
    if (target.instanceId == id) return null
    return apps.map { it.instanceId }.toMutableList().apply {
        val destination = indexOf(target.instanceId)
        add(destination, removeAt(indexOf(id)))
    }
}

internal fun miniAppButtonMarkup(type: String, title: String, instanceId: String): String? {
    val safeTitle = title.trim().replace("|", "｜").replace("]", "］").replace("\n", " ")
    if (type != "mini_app" || !instanceId.matches(Regex("[A-Za-z0-9_-]{8,128}")) || safeTitle.isEmpty()) {
        return null
    }
    return "\n:::[${safeTitle}|${safeTitle}=>tao-mini-app:$instanceId]"
}

internal fun parseTaoMiniAppButton(text: String): TaoMiniAppButton? {
    val match = Regex(":::\\[([^|\\]]+)\\|[^\\]]*=>tao-mini-app:([A-Za-z0-9_-]{8,128})\\]").find(text)
        ?: return null
    return TaoMiniAppButton(match.groupValues[1].trim(), match.groupValues[2])
        .takeIf { it.title.isNotEmpty() }
}

/** The Mini App header's second line: "<bot name> · not end-to-end encrypted", the bot left out when unknown. */
internal fun taoMiniAppSubtitle(botName: String?, notEncrypted: String): String =
    listOfNotNull(botName?.takeIf(String::isNotBlank), notEncrypted).joinToString(" · ")

/** The whole header as one line: "<app name> · <bot name> · not end-to-end encrypted". */
internal fun taoMiniAppHeader(appTitle: String, botName: String?, notEncrypted: String): String =
    listOf(appTitle, taoMiniAppSubtitle(botName, notEncrypted)).joinToString(" · ")

@Composable
internal fun TaoMiniAppDialog(
    launch: TaoMiniAppLaunch,
    repository: TaoRepository,
    onDismiss: () -> Unit
) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Surface(
            modifier = Modifier.fillMaxSize().padding(12.dp),
            shape = MaterialTheme.shapes.large,
            color = MaterialTheme.colorScheme.surface
        ) {
            Column(Modifier.fillMaxSize()) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp)) {
                    TaoMiniAppIcon(launch.instanceId, launch.title, repository, 24.dp)
                    // The header is the app's, not the bot's — the launchpad's title, whose bot it is, and that
                    // nothing here is end-to-end encrypted.
                    val state by repository.state.collectAsStateWithLifecycle()
                    val botName = launch.botAccountId?.let { bot -> state.contacts.firstOrNull { it.accountId == bot }?.displayName ?: state.weNames[bot] ?: taoShortAccount(bot) }
                    val notEncrypted = stringResource(R.string.mini_app_not_e2e)
                    Column(Modifier.weight(1f).padding(start = 8.dp).semantics(mergeDescendants = true) {
                        contentDescription = taoMiniAppHeader(launch.title, botName, notEncrypted)
                    }) {
                        Text(launch.title, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(taoMiniAppSubtitle(botName, notEncrypted), style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    TaoMiniAppPinControl(launch.instanceId, repository)
                    TaoMiniAppSafetyMenu(launch, repository)
                    Button(onClick = onDismiss) { Text(stringResource(R.string.mini_apps_close)) }
                }
                MiniAppWebView(
                    launch = launch,
                    repository = repository,
                    onDismiss = onDismiss,
                    modifier = Modifier.weight(1f).fillMaxWidth()
                )
            }
        }
    }
}

/**
 * The Apps tab, a destination of its own in the bottom bar, is there whenever the server runs Mini
 * Apps — even with none yet, which the launchpad then says — never in a menu.
 */
internal fun taoShowsAppsTab(state: TaoAppState): Boolean = state.supportsMiniApps || state.supportsMiniAppLaunchpad

/** The launchpad itself, as the Apps tab (`onDismiss` null: no Close). */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoMiniAppLaunchpadContent(repository: TaoRepository, onDismiss: (() -> Unit)?, modifier: Modifier = Modifier) {
    val state by repository.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var launch by remember { mutableStateOf<TaoMiniAppLaunch?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(true) }
    var opening by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf(false) }
    var mutating by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf<TaoMiniAppSummary?>(null) }
    val busy = loading || opening || mutating
    suspend fun mutate(action: suspend () -> Unit) {
        if (loading || opening || mutating) return
        mutating = true
        try { action() } catch (e: Exception) { error = e.message; try { repository.refreshMiniApps() } catch (_: Exception) { } }
        mutating = false
    }
    LaunchedEffect(state.supportsMiniAppOrder) { if (!state.supportsMiniAppOrder) { editing = false; deleting = null } }
    suspend fun reload() {
        loading = true
        try { repository.refreshMiniApps() } catch (e: Exception) { error = e.message }
        loading = false
    }
    LaunchedEffect(Unit) { reload() }
    val pinnedTitle = stringResource(R.string.mini_apps_pinned)
    val otherTitle = stringResource(R.string.mini_apps_other)
    Column(modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(Modifier.fillMaxWidth()) {
            Text(stringResource(R.string.mini_apps), Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
            if (onDismiss != null) TextButton(onClick = onDismiss) { Text(stringResource(R.string.mini_apps_close)) }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (state.supportsMiniAppOrder && state.miniApps.isNotEmpty()) {
                TextButton(onClick = { editing = !editing }, enabled = !busy) { Text(stringResource(if (editing) R.string.mini_apps_done else R.string.mini_apps_edit)) }
            }
            TextButton(onClick = { scope.launch { reload() } }, enabled = !busy) { Text(stringResource(R.string.mini_apps_refresh)) }
        }
        if (editing) Text(stringResource(R.string.mini_apps_move_hint), style = MaterialTheme.typography.bodySmall)
        if (loading || mutating) CircularProgressIndicator()
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        if (!loading && state.miniApps.isEmpty()) Text(stringResource(R.string.mini_apps_empty))
        LazyVerticalGrid(columns = GridCells.Adaptive(if (editing) 104.dp else 88.dp), modifier = Modifier.weight(1f),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
            for ((title, apps) in listOf(pinnedTitle to state.miniApps.filter { it.pinnedAt != null }, otherTitle to state.miniApps.filter { it.pinnedAt == null })) {
                if (apps.isNotEmpty()) item(span = { GridItemSpan(maxLineSpan) }) { Text(title, Modifier.padding(top = 12.dp), style = MaterialTheme.typography.titleMedium) }
                items(apps, key = { it.instanceId }) { app ->
                    var menu by remember { mutableStateOf(false) }
                    val open: () -> Unit = { scope.launch {
                        if (loading || opening || mutating) return@launch
                        opening = true
                        try { launch = repository.launchMiniApp(app.instanceId, app.title) }
                        catch (e: Exception) { error = e.message; reload() }
                        opening = false
                    }; Unit }
                    Box {
                        Column(Modifier.fillMaxWidth().combinedClickable(enabled = !busy, onClick = { if (!editing) open() else menu = true }, onLongClick = { menu = true }), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            TaoMiniAppIcon(app.instanceId, app.title, repository)
                            Text(app.title, Modifier.height(36.dp), maxLines = 2, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center, style = MaterialTheme.typography.labelMedium)
                            if (editing && state.supportsMiniAppOrder) Row {
                                IconButton(onClick = { scope.launch { mutate { repository.moveMiniApp(app.instanceId, -1) } } },
                                    enabled = !busy && reorderedMiniAppIds(state.miniApps, app.instanceId, -1) != null) {
                                    Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, stringResource(R.string.mini_apps_earlier))
                                }
                                IconButton(onClick = { scope.launch { mutate { repository.moveMiniApp(app.instanceId, 1) } } },
                                    enabled = !busy && reorderedMiniAppIds(state.miniApps, app.instanceId, 1) != null) {
                                    Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, stringResource(R.string.mini_apps_later))
                                }
                            }
                        }
                        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                            // An app the account owns itself is the server's Server Admin app (docs/protocol.md
                            // "Server Admin"): it has no bot to name and, being part of the server, no Delete.
                            val own = app.botAccountId == state.accountId
                            if (!own) {
                                DropdownMenuItem(text = { Text(state.contacts.firstOrNull { it.accountId == app.botAccountId }?.displayName ?: app.botAccountId) }, onClick = {}, enabled = false)
                            }
                            DropdownMenuItem(text = { Text(stringResource(R.string.mini_apps_open)) }, onClick = { menu = false; open() }, enabled = !opening)
                            TaoMiniAppPinControl(app.instanceId, repository, menu = true, onDone = { menu = false })
                            if (state.supportsMiniAppOrder) {
                                DropdownMenuItem(text = { Text(stringResource(R.string.mini_apps_edit)) }, enabled = !busy, onClick = { menu = false; editing = true })
                                if (!own) DropdownMenuItem(text = { Text(stringResource(R.string.mini_apps_delete)) }, enabled = !busy, onClick = { menu = false; deleting = app })
                            }
                        }
                    }
                }
            }
        }
        Text(stringResource(R.string.mini_apps_privacy), style = MaterialTheme.typography.bodySmall)
    }
    launch?.let { TaoMiniAppDialog(it, repository) { launch = null } }
    deleting?.let { app ->
        AlertDialog(onDismissRequest = { deleting = null },
            title = { Text(stringResource(R.string.mini_apps_delete)) },
            text = { Text(stringResource(R.string.mini_apps_delete_confirmation, app.title)) },
            confirmButton = { TextButton(onClick = { deleting = null; scope.launch { mutate { repository.deleteMiniApp(app.instanceId) } } }, enabled = !busy) { Text(stringResource(R.string.mini_apps_delete)) } },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text(stringResource(R.string.mini_apps_cancel)) } })
    }
}

@Composable
internal fun TaoMiniAppPinControl(instanceId: String, repository: TaoRepository, menu: Boolean = false, onDone: () -> Unit = {}) {
    val state by repository.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val pinned = state.miniApps.any { it.instanceId == instanceId && it.pinnedAt != null }
    val title = stringResource(if (pinned) R.string.mini_apps_unpin else R.string.mini_apps_pin)
    val action: () -> Unit = { scope.launch {
        busy = true
        try { repository.pinMiniApp(instanceId, !pinned); onDone() } catch (e: Exception) { error = e.message }
        busy = false
    }; Unit }
    if (state.supportsMiniAppLaunchpad) {
        if (menu) DropdownMenuItem(text = { Text(title) }, onClick = action, enabled = !busy)
        else Button(onClick = action, enabled = !busy) { Text(title) }
    }
    error?.let { text -> AlertDialog(onDismissRequest = { error = null }, confirmButton = { Button(onClick = { error = null }) { Text(stringResource(R.string.ok)) } }, text = { Text(text) }) }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoMiniAppLaunchButton(button: TaoMiniAppButton, repository: TaoRepository, onOpen: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Box {
        Surface(shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.combinedClickable(onClick = onOpen, onLongClick = { menu = true })) {
            Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                TaoMiniAppIcon(button.instanceId, button.title, repository, 20.dp)
                Text(button.title, color = MaterialTheme.colorScheme.onPrimary)
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.mini_apps_open)) }, onClick = { menu = false; onOpen() })
            TaoMiniAppPinControl(button.instanceId, repository, menu = true, onDone = { menu = false })
        }
    }
}

@Composable
internal fun TaoMiniAppIcon(instanceId: String, title: String, repository: TaoRepository, size: Dp = 60.dp) {
    val state by repository.state.collectAsStateWithLifecycle()
    val summary = state.miniApps.firstOrNull { it.instanceId == instanceId }
    val hash = summary?.iconSha256
    var image by remember { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(state.serverUrl, state.accountId, state.supportsMiniAppIcons, hash) {
        image = null
        if (hash != null && state.supportsMiniAppIcons) try {
            repository.miniAppIcon(instanceId, hash)?.let { data ->
                image = withContext(Dispatchers.IO) {
                    val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    android.graphics.BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
                    val options = android.graphics.BitmapFactory.Options().apply { inSampleSize = (bounds.outWidth / 128).coerceAtLeast(1) }
                    android.graphics.BitmapFactory.decodeByteArray(data, 0, data.size, options)?.asImageBitmap()
                }
            }
        } catch (_: Exception) { /* Generated icon remains available offline. */ }
    }
    val seed = instanceId.fold(2166136261u) { value, c -> (value xor c.code.toUInt()) * 16777619u }
    val label = (summary?.title ?: title).trim().ifEmpty { "?" }
    Surface(Modifier.size(size), shape = RoundedCornerShape(size * .23f), color = Color.hsv((seed % 360u).toFloat(), .58f, .47f)) {
        Box(contentAlignment = Alignment.Center) {
            val bitmap = image
            if (bitmap != null) Image(bitmap, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            else Text(String(Character.toChars(label.codePointAt(0))).uppercase(), color = Color.White,
                fontSize = with(androidx.compose.ui.platform.LocalDensity.current) { (size * .45f).toSp() })
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun MiniAppWebView(
    launch: TaoMiniAppLaunch,
    repository: TaoRepository,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val webViewRef = remember { mutableStateOf<WebView?>(null) }
    if (!WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
        Text(stringResource(R.string.mini_apps_webview_outdated), modifier = modifier.padding(16.dp))
        return
    }
    AndroidView(
        modifier = modifier,
        factory = {
            val webView = WebView(context)
            // First of all: a web view that did anything takes no profile any more.
            val cookies = taoWebCookies(webView, repository.space)
            webView.settings.apply {
                javaScriptEnabled = true
                allowFileAccess = false
                allowContentAccess = false
                domStorageEnabled = false
                databaseEnabled = false
                javaScriptCanOpenWindowsAutomatically = false
                setSupportMultipleWindows(false)
                mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW
                cacheMode = android.webkit.WebSettings.LOAD_NO_CACHE
                safeBrowsingEnabled = true
            }
            cookies.setAcceptCookie(false)
            cookies.setAcceptThirdPartyCookies(webView, false)
            webView.addJavascriptInterface(
                MiniAppBridge(launch.instanceId, repository, scope, webView, onDismiss),
                "TaoNative"
            )
            WebViewCompat.addDocumentStartJavaScript(webView, BRIDGE_SCRIPT, setOf("*"))
            webView.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                    request.url.toString() != launch.url

                override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                    if (request.url.toString() == launch.url) return null
                    return WebResourceResponse("text/plain", "utf-8", 403, "Blocked", emptyMap(),
                        "Mini App network access is disabled.".byteInputStream())
                }

                // A hardware keyboard types into the page's focused field at once.
                override fun onPageFinished(view: WebView, url: String) {
                    view.requestFocus()
                }
            }
            webView.loadUrl(launch.url)
            webViewRef.value = webView
            webView
        },
        update = { }
    )
    DisposableEffect(launch.url) {
        onDispose {
            webViewRef.value?.let { webView ->
                webView.stopLoading()
                webView.removeJavascriptInterface("TaoNative")
                webView.webViewClient = WebViewClient()
                webView.destroy()
            }
            webViewRef.value = null
        }
    }
}

private class MiniAppBridge(
    private val instanceId: String,
    private val repository: TaoRepository,
    private val scope: CoroutineScope,
    private val webView: WebView,
    private val onDismiss: () -> Unit
) {
    @JavascriptInterface
    fun postMessage(raw: String) {
        val message = runCatching { JSONObject(raw) }.getOrNull() ?: return
        val requestId = message.optString("requestId")
        val method = message.optString("method")
        scope.launch {
            try {
                val result = when (method) {
                    "getState" -> repository.miniAppState(instanceId).let {
                        JSONObject().put("state", it.getJSONObject("state")).put("version", it.getLong("version"))
                    }
                    "setState" -> repository.setMiniAppState(
                        instanceId,
                        message.getJSONObject("state"),
                        message.getLong("expectedVersion")
                    ).let {
                        JSONObject().put("state", it.getJSONObject("state")).put("version", it.getLong("version"))
                    }
                    "sendEvent" -> {
                        repository.sendMiniAppEvent(instanceId, message.getJSONObject("event"))
                        JSONObject().put("accepted", true)
                    }
                    "close" -> {
                        onDismiss()
                        JSONObject().put("closed", true)
                    }
                    else -> error("Unsupported Mini App bridge method.")
                }
                reply(requestId, result, null)
            } catch (error: Exception) {
                reply(requestId, null, error.message ?: "Mini App request failed.")
            }
        }
    }

    private fun reply(requestId: String, result: JSONObject?, error: String?) {
        val response = JSONObject()
            .put("requestId", requestId)
            .put("result", result ?: JSONObject.NULL)
            .put("error", error ?: JSONObject.NULL)
        val encoded = JSONObject.quote(response.toString())
        webView.post { webView.evaluateJavascript("window.__taoReply(JSON.parse($encoded))", null) }
    }
}

private const val BRIDGE_SCRIPT = """
(() => {
  let nextId = 0;
  const pending = new Map();
  window.__taoReply = message => {
    const item = pending.get(message.requestId);
    if (!item) return;
    pending.delete(message.requestId);
    if (message.error && message.error !== null) item.reject(new Error(message.error));
    else item.resolve(message.result);
  };
  const call = (method, params = {}) => new Promise((resolve, reject) => {
    const requestId = String(++nextId);
    pending.set(requestId, {resolve, reject});
    window.TaoNative.postMessage(JSON.stringify({requestId, method, ...params}));
  });
  Object.defineProperty(window, 'tao', {value: Object.freeze({
    getState: () => call('getState'),
    setState: (state, expectedVersion) => call('setState', {state, expectedVersion}),
    sendEvent: event => call('sendEvent', {event}),
    close: () => call('close')
  }), configurable: false, writable: false});
})();
"""

/**
 * The header's ⋮ (docs/client-ui.md §4.22.4): Report This App… and Block for its bot, where the broker
 * lists `reports` / `blocks` — never on Server Admin, the app the account owns itself, nor on an app whose
 * bot this device does not know. A report names the bot and the instance, with no messages.
 */
@Composable
private fun TaoMiniAppSafetyMenu(launch: TaoMiniAppLaunch, repository: TaoRepository) {
    val state by repository.state.collectAsStateWithLifecycle()
    val bot = launch.botAccountId?.takeIf { it != state.accountId } ?: return
    if (!state.supportsReports && !state.supportsBlocks) return
    val name = state.contacts.firstOrNull { it.accountId == bot }?.displayName ?: taoShortAccount(bot)
    val scope = rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    var confirmBlock by remember { mutableStateOf(false) }
    var reporting by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) { Icon(Icons.Filled.MoreVert, contentDescription = stringResource(R.string.more)) }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            if (state.supportsReports) DropdownMenuItem(text = { Text(stringResource(R.string.report_app)) },
                leadingIcon = { Icon(TaoIcons.Report, contentDescription = null) }, onClick = { open = false; reporting = true })
            if (state.supportsBlocks && bot !in state.blocked) DropdownMenuItem(text = { Text(stringResource(R.string.block_contact, name)) },
                leadingIcon = { Icon(TaoIcons.Block, contentDescription = null) }, onClick = { open = false; confirmBlock = true })
        }
    }
    if (confirmBlock) TaoBlockConfirmDialog(name, onBlock = { confirmBlock = false; scope.launch { repository.block(bot) } }, onDismiss = { confirmBlock = false })
    if (reporting) TaoReportSheet(repository, TaoReportTarget(bot, name, miniAppInstanceId = launch.instanceId), state.supportsBlocks) { reporting = false }
}
