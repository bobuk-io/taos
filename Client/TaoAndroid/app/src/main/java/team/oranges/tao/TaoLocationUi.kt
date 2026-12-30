package team.oranges.tao

import android.Manifest
import android.annotation.SuppressLint
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.location.Location
import android.location.LocationManager
import android.location.LocationRequest
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.LruCache
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Place
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.produceState
import androidx.compose.runtime.rememberCoroutineScope
import android.text.format.DateUtils
import kotlinx.coroutines.launch
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.core.graphics.PathParser
import androidx.core.location.LocationManagerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.maplibre.android.MapLibre
import org.maplibre.android.camera.CameraPosition
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.log.Logger
import org.maplibre.android.maps.MapLibreMapOptions
import org.maplibre.android.maps.MapView
import org.maplibre.android.maps.Style
import org.maplibre.android.module.http.HttpRequestUtil
import org.maplibre.android.snapshotter.MapSnapshotter
import org.maplibre.android.style.layers.Property
import org.maplibre.android.style.layers.PropertyFactory
import org.maplibre.android.style.layers.SymbolLayer
import org.maplibre.android.style.sources.GeoJsonSource
import kotlin.coroutines.resume
import kotlin.math.roundToInt

/**
 * MapLibre, started once on the main thread and kept quiet: the style URLs may carry the map
 * provider's key (docs/protocol.md "Maps"), and its request and error logs would print them.
 */
internal object TaoMaps {
    private var started = false

    fun start(context: Context) {
        if (started) return
        MapLibre.getInstance(context.applicationContext)
        HttpRequestUtil.setLogEnabled(false)
        HttpRequestUtil.setPrintRequestUrlOnFailure(false)
        Logger.setVerbosity(Logger.NONE)
        started = true
    }

    private const val PIN = "tao-pin"

    /** The style with the point's pin on top, its tip on the point. */
    fun pinnedStyle(styleUrl: String, location: TaoLocation, pin: Bitmap): Style.Builder = Style.Builder().fromUri(styleUrl)
        .withImage(PIN, pin)
        .withSource(GeoJsonSource(PIN, org.maplibre.geojson.Point.fromLngLat(location.longitude, location.latitude)))
        .withLayer(SymbolLayer(PIN, PIN).withProperties(PropertyFactory.iconImage(PIN), PropertyFactory.iconAnchor(Property.ICON_ANCHOR_BOTTOM),
            PropertyFactory.iconAllowOverlap(true), PropertyFactory.iconIgnorePlacement(true)))

    fun camera(location: TaoLocation): CameraPosition =
        CameraPosition.Builder().target(LatLng(location.latitude, location.longitude)).zoom(location.zoom).build()

    /** The Material place pin (24-unit path) in `fill` with a white ring and dot, 36 dp tall at `density`; its tip is its bottom edge. */
    fun pin(density: Float, fill: Int): Bitmap {
        val unit = 36 * density / 24
        val bitmap = Bitmap.createBitmap((24 * unit).roundToInt(), (23 * unit).roundToInt(), Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply {
            scale(unit, unit)
            translate(0f, 0.25f)
            val path = PathParser.createPathFromPathData("M12,2C8.13,2 5,5.13 5,9c0,5.25 7,13 7,13s7,-7.75 7,-13c0,-3.87 -3.13,-7 -7,-7z")
            drawPath(path, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = fill })
            drawPath(path, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE; style = Paint.Style.STROKE; strokeWidth = 1.5f })
            drawCircle(12f, 9f, 2.6f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE })
        }
        return bitmap
    }
}

/**
 * Still maps of points for bubbles, by style, point, size and theme. In memory only: a file of one
 * would outlive the message it shows, deleted or cleared. At most two render at a time.
 */
internal object TaoMapSnapshots {
    private val cache = object : LruCache<String, Bitmap>(24 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.byteCount
    }
    private val gate = Semaphore(2)
    private val main = Handler(Looper.getMainLooper())

    /** The style goes in by its hash, so no key spells it out. */
    fun key(style: String, location: TaoLocation, width: Int, height: Int, density: Float, dark: Boolean) =
        "${style.hashCode()}|${location.coordinates}|${location.zoom}|${width}x$height@$density|$dark"

    fun cached(key: String): Bitmap? = cache.get(key)

    /** Null when the map could not be drawn — no network, a style that failed — within 30 s; the next showing tries again. */
    suspend fun render(context: Context, style: String, location: TaoLocation, width: Int, height: Int, density: Float, pin: Bitmap, dark: Boolean): Bitmap? {
        val key = key(style, location, width, height, density, dark)
        cache.get(key)?.let { return it }
        return gate.withPermit {
            cache.get(key) ?: withContext(Dispatchers.Main) { withTimeoutOrNull(30_000) { snapshot(context, style, location, width, height, density, pin) } }
                ?.also { cache.put(key, it) }
        }
    }

    private suspend fun snapshot(context: Context, style: String, location: TaoLocation, width: Int, height: Int, density: Float, pin: Bitmap): Bitmap? =
        suspendCancellableCoroutine { continuation ->
            TaoMaps.start(context)
            val snapshotter = MapSnapshotter(context.applicationContext, MapSnapshotter.Options(width, height).withPixelRatio(density)
                .withLogo(false).withCameraPosition(TaoMaps.camera(location)).withStyleBuilder(TaoMaps.pinnedStyle(style, location, pin)))
            continuation.invokeOnCancellation { main.post { snapshotter.cancel() } }
            // The error says which style failed, with its key: it is dropped, never shown or logged.
            snapshotter.start({ snapshot -> if (continuation.isActive) continuation.resume(snapshot.bitmap) },
                { _ -> if (continuation.isActive) continuation.resume(null) })
        }
}

/**
 * The map part of a location card: the point's still map with its pin once drawn, the coordinates
 * in its place when the server has no map styles or the map could not be drawn — then it returns
 * true — and a faint pin while it is on its way.
 */
@Composable
private fun TaoLocationMap(location: TaoLocation, repository: TaoRepository, outgoing: Boolean, width: Dp, height: Dp, modifier: Modifier = Modifier): Boolean {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val dark = TaoTheme.dark
    val density = LocalDensity.current.density
    var styles by remember { mutableStateOf(repository.mapStylesNow()) }
    var asked by remember { mutableStateOf(styles != null) }
    LaunchedEffect(Unit) { styles = repository.mapStyles(); asked = true }
    val style = styles?.style(dark)
    val (w, h) = width.value.roundToInt() to height.value.roundToInt()
    val key = style?.let { TaoMapSnapshots.key(it, location, w, h, density, dark) }
    var map by remember(key) { mutableStateOf(key?.let(TaoMapSnapshots::cached)) }
    var failed by remember(key) { mutableStateOf(false) }
    val pinFill = colors.accentFill.toArgb()
    LaunchedEffect(key) {
        if (style == null || map != null) return@LaunchedEffect
        map = TaoMapSnapshots.render(context, style, location, w, h, density, TaoMaps.pin(density, pinFill), dark)
        failed = map == null
    }
    val text = if (outgoing) colors.outgoingText else colors.incomingText
    val secondary = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary
    val mapless = map == null && asked && (style == null || failed)
    Box(modifier.width(width).height(height).clip(RoundedCornerShape(10.dp)).background(colors.codeBackground(outgoing)),
        contentAlignment = Alignment.Center) {
        val shown = map
        when {
            shown != null -> Image(shown.asImageBitmap(), contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            mapless -> Column(Modifier.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Filled.Place, contentDescription = null, tint = if (outgoing) colors.outgoingText else colors.accentText, modifier = Modifier.size(32.dp))
                Text(location.coordinates, color = text, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                location.accuracyMetres?.let { Text(stringResource(R.string.location_accuracy, it.toString()), color = secondary, fontSize = 13.sp) }
            }
            else -> Icon(Icons.Filled.Place, contentDescription = null, tint = secondary.copy(alpha = 0.4f), modifier = Modifier.size(32.dp))
        }
    }
    return mapless
}

/**
 * A location inside its bubble (docs/protocol.md "Locations"): its map, the place's title and
 * address when it has them, the coordinates and accuracy small. Its fallback text is not shown. A
 * tap opens the map full screen, a long press the message menu.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoLocationCard(location: TaoLocation, repository: TaoRepository, outgoing: Boolean, width: Dp, onLongPress: () -> Unit,
                             onStopLive: (suspend () -> Unit)? = null) {
    val colors = TaoTheme.colors
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    // A live card says how long ago its point was taken, and ends by itself at its time.
    val now by produceState(System.currentTimeMillis(), location.live) {
        while (location.live != null) { delay(30_000); value = System.currentTimeMillis() }
    }
    val viewer = LocalTaoLocationViewer.current
    val text = if (outgoing) colors.outgoingText else colors.incomingText
    val secondary = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary
    val accuracy = location.accuracyMetres?.let { stringResource(R.string.location_accuracy, it.toString()) }
    val label = stringResource(R.string.location_card, listOfNotNull(location.title, location.address, location.coordinates, accuracy).joinToString(", "))
    Column(Modifier.width(width).clip(RoundedCornerShape(10.dp)).combinedClickable(onClick = { viewer?.invoke(location) }, onLongClick = onLongPress)
        .clearAndSetSemantics { contentDescription = label }, verticalArrangement = Arrangement.spacedBy(3.dp)) {
        // The coordinates are said once: in place of a map that is not there, else under it.
        var mapless = false
        Box {
            mapless = TaoLocationMap(location, repository, outgoing, width, width * 0.6f)
            if (location.isLive(now)) TaoLiveMark(quiet = location.isQuiet(now), Modifier.align(Alignment.TopStart).padding(6.dp))
        }
        location.title?.let { Text(it, color = text, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(top = 3.dp)) }
        location.address?.let { Text(it, color = secondary, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        if (!mapless) Text(listOfNotNull(location.coordinates, accuracy).joinToString(" · "), color = secondary, fontSize = 12.sp,
            modifier = Modifier.padding(top = if (location.title == null && location.address == null) 3.dp else 0.dp))
        taoLiveStatus(context, location, now)?.let { Text(it, color = secondary, fontSize = 13.sp, maxLines = 2) }
        if (onStopLive != null && location.isLive(now)) {
            OutlinedButton(onClick = { scope.launch { onStopLive() } }, modifier = Modifier.fillMaxWidth().padding(top = 3.dp)) {
                Text(stringResource(R.string.live_stop), color = TaoTheme.colors.danger, fontWeight = FontWeight.SemiBold)
            }
        }
    }
}

/** The **Live** capsule over the map of a running share; grey once it has gone quiet (docs/client-ui.md "Live location"). */
@Composable
private fun TaoLiveMark(quiet: Boolean, modifier: Modifier = Modifier) {
    Row(modifier.clip(RoundedCornerShape(50)).background(if (quiet) Color.Gray else TaoTheme.colors.accentFill).padding(horizontal = 7.dp, vertical = 3.dp),
        verticalAlignment = Alignment.CenterVertically) {
        val content = if (quiet) Color.White else TaoTheme.colors.onAccent
        Icon(Icons.Filled.Place, contentDescription = null, tint = content, modifier = Modifier.size(12.dp))
        Spacer(Modifier.width(3.dp))
        Text(stringResource(R.string.live_mark), color = content, fontSize = 11.sp, fontWeight = FontWeight.Bold)
    }
}

/** "18:40", with the weekday when it is not today. */
internal fun taoLiveTime(context: Context, at: Long, now: Long = System.currentTimeMillis()): String =
    if (DateUtils.isToday(at)) DateUtils.formatDateTime(context, at, DateUtils.FORMAT_SHOW_TIME)
    else DateUtils.formatDateTime(context, at, DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_SHOW_WEEKDAY or DateUtils.FORMAT_ABBREV_WEEKDAY)

/** The line under a live card's map: "Until 18:40 · Updated 2 minutes ago", or "Live location ended"; null for an ordinary location. */
internal fun taoLiveStatus(context: Context, location: TaoLocation, now: Long = System.currentTimeMillis()): String? {
    val live = location.live ?: return null
    if (!location.isLive(now)) return context.getString(R.string.live_ended)
    val until = context.getString(R.string.live_until, taoLiveTime(context, live.until, now))
    val updated = location.capturedAt?.let { taken ->
        if (now - taken < 60_000) context.getString(R.string.live_updated_now)
        else context.getString(R.string.live_updated, DateUtils.getRelativeTimeSpanString(taken, now, DateUtils.MINUTE_IN_MILLIS).toString())
    }
    return listOfNotNull(until, updated).joinToString(" · ")
}

/** Over the chat while this phone shares its location there: "Sharing your location · until 18:40" and **Stop**. */
@Composable
internal fun TaoLiveLocationBar(repository: TaoRepository, contactId: String) {
    val shares by repository.liveSharing.active.collectAsState()
    val share = shares.lastOrNull { it.contactId == contactId } ?: return
    val context = LocalContext.current
    Row(Modifier.fillMaxWidth().background(TaoTheme.colors.paper).padding(horizontal = 16.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.Place, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(18.dp))
        Spacer(Modifier.width(8.dp))
        Text(stringResource(R.string.live_bar, taoLiveTime(context, share.until)), fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f))
        TextButton(onClick = { repository.liveSharing.stop(share.target) }) {
            Text(stringResource(R.string.live_stop), color = TaoTheme.colors.danger, fontWeight = FontWeight.SemiBold)
        }
    }
}

/** Opens a location full screen ([TaoLocationViewerHost]); null outside the app's screens. */
internal val LocalTaoLocationViewer = staticCompositionLocalOf<((TaoLocation) -> Unit)?> { null }

/**
 * Installs the full-screen map over `content`, as the media viewer is installed: one for the app,
 * over the tabs and the system bars' room, which a bubble's location card opens.
 */
@Composable
internal fun TaoLocationViewerHost(state: TaoAppState, repository: TaoRepository, content: @Composable () -> Unit) {
    var shown by remember { mutableStateOf<TaoLocation?>(null) }
    val open = remember { { location: TaoLocation -> shown = location } }
    // A new account starts with nothing open.
    LaunchedEffect(state.accountId) { shown = null }
    CompositionLocalProvider(LocalTaoLocationViewer provides open) {
        Box(Modifier.fillMaxSize()) {
            // What is under the map is not there for TalkBack while it is open.
            Box(if (shown != null) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) { content() }
            shown?.let { TaoLocationViewer(it, repository) { shown = null } }
        }
    }
}

/**
 * A location full screen: the map to pan and zoom with the pin — the coordinates when there is no
 * map — then Open in Maps and Copy Coordinates.
 */
@Composable
private fun TaoLocationViewer(location: TaoLocation, repository: TaoRepository, onDismiss: () -> Unit) {
    BackHandler(onBack = onDismiss)
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val dark = TaoTheme.dark
    var styles by remember { mutableStateOf(repository.mapStylesNow()) }
    var asked by remember { mutableStateOf(styles != null) }
    LaunchedEffect(Unit) { styles = repository.mapStyles(); asked = true }
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_500); copied = false } }
    var noApp by remember { mutableStateOf(false) }
    // Touches stop here: nothing under the map reacts to them.
    Surface(Modifier.fillMaxSize().pointerInput(Unit) { awaitPointerEventScope { while (true) awaitPointerEvent() } }, color = colors.paper) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 4.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = onDismiss) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.close)) }
                Column(Modifier.weight(1f).padding(end = 12.dp)) {
                    Text(location.title ?: stringResource(R.string.location_title), fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(location.address ?: location.coordinates, fontSize = 13.sp, color = colors.incomingSecondary, maxLines = 1,
                        overflow = TextOverflow.Ellipsis)
                }
            }
            Box(Modifier.weight(1f).fillMaxWidth().background(colors.codeBackgroundIncoming), contentAlignment = Alignment.Center) {
                val style = styles?.style(dark)
                when {
                    style != null -> TaoMapView(style, location, Modifier.fillMaxSize())
                    asked -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Filled.Place, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(48.dp))
                        Text(location.coordinates, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                        location.accuracyMetres?.let { Text(stringResource(R.string.location_accuracy, it.toString()), color = colors.incomingSecondary) }
                    }
                    else -> CircularProgressIndicator(Modifier.size(28.dp), color = colors.accentText, strokeWidth = 2.dp)
                }
            }
            Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Button(onClick = { if (!taoOpenInMaps(context, location)) noApp = true }, modifier = Modifier.weight(1f),
                    colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent)) {
                    Text(stringResource(R.string.location_open_in_maps), maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                OutlinedButton(onClick = { taoCopy(context, "Coordinates", location.coordinates); copied = true }, modifier = Modifier.weight(1f)) {
                    Text(stringResource(if (copied) R.string.copied else R.string.location_copy_coordinates), color = colors.accentText,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
    if (noApp) AlertDialog(onDismissRequest = { noApp = false }, text = { Text(stringResource(R.string.location_no_maps_app)) },
        confirmButton = { TextButton(onClick = { noApp = false }) { Text(stringResource(R.string.ok)) } })
}

/**
 * A MapLibre map of the point to pan and zoom, its pin on the map. The view follows the screen's
 * lifecycle while it is shown and is destroyed with it.
 */
@Composable
private fun TaoMapView(style: String, location: TaoLocation, modifier: Modifier) {
    val context = LocalContext.current
    val density = LocalDensity.current.density
    val pinFill = TaoTheme.colors.accentFill.toArgb()
    val view = remember {
        TaoMaps.start(context)
        MapView(context, MapLibreMapOptions.createFromAttributes(context).camera(TaoMaps.camera(location)).logoEnabled(false)
            .attributionEnabled(true)).apply { onCreate(null) }
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, view) {
        // Adding the observer replays the events up to the current state: the view starts where the screen is.
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> view.onStart()
                Lifecycle.Event.ON_RESUME -> view.onResume()
                Lifecycle.Event.ON_PAUSE -> view.onPause()
                Lifecycle.Event.ON_STOP -> view.onStop()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) view.onPause()
            if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) view.onStop()
            view.onDestroy()
        }
    }
    LaunchedEffect(view, style) { view.getMapAsync { map -> map.setStyle(TaoMaps.pinnedStyle(style, location, TaoMaps.pin(density, pinFill))) } }
    AndroidView({ view }, modifier)
}

/** `geo:` to the maps app the person uses, else the point on openstreetmap.org in a browser; false when nothing opens either. */
internal fun taoOpenInMaps(context: Context, location: TaoLocation): Boolean {
    for (uri in listOf(location.geoUri, location.openStreetMapUrl)) {
        try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(uri))); return true }
        catch (_: ActivityNotFoundException) { }
    }
    return false
}

internal fun taoLocationGranted(context: Context): Boolean = listOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
    .any { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED }

internal fun taoLocationEnabled(context: Context): Boolean =
    context.getSystemService(LocationManager::class.java)?.let(LocationManagerCompat::isLocationEnabled) == true

internal fun taoOpenLocationSettings(context: Context) {
    try { context.startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)) } catch (_: ActivityNotFoundException) { taoOpenAppSettings(context) }
}

/**
 * One fix for sharing, from the platform's LocationManager — no Play services: the fused provider
 * where Android has one and GPS (with precise access) at once, else GPS and the network, whichever
 * answers first. Approximate access gives an approximate point. When none of them can tell within
 * its 30 s, the freshest fix the phone already had, two minutes old at most; else null.
 */
@SuppressLint("MissingPermission")
internal suspend fun taoCurrentLocation(context: Context): Location? = withContext(Dispatchers.Main) {
    val manager = context.getSystemService(LocationManager::class.java) ?: return@withContext null
    val precise = ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
    val fused = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && LocationManagerCompat.hasProvider(manager, LocationManager.FUSED_PROVIDER)
    val providers = listOfNotNull(LocationManager.FUSED_PROVIDER.takeIf { fused }, LocationManager.GPS_PROVIDER.takeIf { precise },
        LocationManager.NETWORK_PROVIDER.takeIf { !fused })
        .filter { LocationManagerCompat.hasProvider(manager, it) && manager.isProviderEnabled(it) }
    if (providers.isEmpty()) return@withContext null
    // Each provider gives up by itself after about 30 s.
    val fix = suspendCancellableCoroutine { continuation ->
        val signal = CancellationSignal()
        var waiting = providers.size
        continuation.invokeOnCancellation { signal.cancel() }
        val executor = ContextCompat.getMainExecutor(context)
        for (provider in providers) {
            val answer = androidx.core.util.Consumer<Location?> { location ->
                waiting--
                if (continuation.isActive && (location != null || waiting == 0)) {
                    if (location != null) signal.cancel()
                    continuation.resume(location)
                }
            }
            // A plain request is balanced: the fused provider then asks only Wi-Fi and cells, and a phone outdoors gets nothing.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) manager.getCurrentLocation(provider,
                LocationRequest.Builder(0).setQuality(LocationRequest.QUALITY_HIGH_ACCURACY).setDurationMillis(30_000).build(),
                signal, executor, answer::accept)
            else LocationManagerCompat.getCurrentLocation(manager, provider, signal, executor, answer)
        }
    }
    fix ?: providers.mapNotNull { manager.getLastKnownLocation(it) }
        .filter { SystemClock.elapsedRealtimeNanos() - it.elapsedRealtimeNanos <= 120_000_000_000L }.maxByOrNull { it.elapsedRealtimeNanos }
}

/** "Finding your location…" while the fix is on its way; Cancel stops it. */
@Composable
internal fun TaoLocatingDialog(onCancel: () -> Unit) {
    AlertDialog(onDismissRequest = onCancel,
        text = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(22.dp), color = TaoTheme.colors.accentText, strokeWidth = 2.dp)
                Spacer(Modifier.width(16.dp))
                Text(stringResource(R.string.location_finding))
            }
        },
        confirmButton = { TextButton(onClick = onCancel) { Text(stringResource(R.string.cancel)) } })
}

/**
 * The fix on the map before it goes: Send or Cancel — and, in a direct chat, Share Live Location for 15
 * minutes, 1 hour, 8 hours or 24 hours (docs/client.md "Live locations"). Nothing is sent until one is tapped.
 */
@Composable
internal fun TaoLocationConfirmDialog(location: TaoLocation, repository: TaoRepository, onDismiss: () -> Unit, onSend: () -> Unit,
                                      onShareLive: ((Long) -> Unit)? = null) {
    var choosingPeriod by remember { mutableStateOf(false) }
    if (choosingPeriod && onShareLive != null) {
        AlertDialog(onDismissRequest = { choosingPeriod = false }, title = { Text(stringResource(R.string.live_period_title)) },
            text = {
                Column {
                    val labels = listOf(R.string.live_15m, R.string.live_1h, R.string.live_8h, R.string.live_24h)
                    TaoLiveLocation.PERIODS_MS.zip(labels).forEach { (period, label) ->
                        TextButton(onClick = { choosingPeriod = false; onShareLive(period) }, modifier = Modifier.fillMaxWidth()) {
                            Text(stringResource(label), modifier = Modifier.fillMaxWidth())
                        }
                    }
                }
            },
            confirmButton = {},
            dismissButton = { TextButton(onClick = { choosingPeriod = false }) { Text(stringResource(R.string.cancel)) } })
        return
    }
    AlertDialog(onDismissRequest = onDismiss, title = { Text(stringResource(R.string.location_send_title)) },
        text = {
            BoxWithConstraints {
                val width = minOf(maxWidth, 264.dp)
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    val mapless = TaoLocationMap(location, repository, outgoing = false, width = width, height = width * 2 / 3)
                    val accuracy = location.accuracyMetres?.let { stringResource(R.string.location_accuracy, it.toString()) }
                    if (!mapless) Text(listOfNotNull(location.coordinates, accuracy).joinToString(" · "), color = TaoTheme.colors.incomingSecondary, fontSize = 13.sp)
                    if (onShareLive != null) Button(onClick = { choosingPeriod = true }, modifier = Modifier.fillMaxWidth()) {
                        Text(stringResource(R.string.live_share))
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onSend) { Text(stringResource(R.string.send)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } })
}

/** "Location is turned off": Turn On opens the system's location settings. */
@Composable
internal fun TaoLocationOffDialog(onDismiss: () -> Unit) {
    val context = LocalContext.current
    AlertDialog(onDismissRequest = onDismiss, text = { Text(stringResource(R.string.location_off)) },
        confirmButton = { TextButton(onClick = { onDismiss(); taoOpenLocationSettings(context) }) { Text(stringResource(R.string.location_turn_on)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } })
}
