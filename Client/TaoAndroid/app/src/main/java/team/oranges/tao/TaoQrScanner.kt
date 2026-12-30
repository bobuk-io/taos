package team.oranges.tao

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.ImageDecoder
import android.net.Uri
import android.provider.Settings
import android.util.Size
import android.view.HapticFeedbackConstants
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import team.oranges.tao.core.BaukodePlane
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private enum class TaoScannerState { Asking, Scanning, Denied, Unavailable }

/** Opens the scanner of Baukodes and QR codes over the whole app; the code it reads goes to the callback, once. */
internal val LocalTaoQrScanner = staticCompositionLocalOf<(onScan: (TaoScannedCode) -> Unit) -> Unit> { {} }

/**
 * Hosts the scanner (docs/client-ui.md §4.5.2) over `content`: the camera under a dimmed
 * surround with a 260 dp window, ✕ and the torch as round buttons, one line of instruction.
 * Without camera access — or without a camera — it says so and offers Settings and the photo
 * library instead. One code, one callback: the camera stops before the callback runs. It is a
 * layer of the activity rather than a dialog, so it reaches under the status bar and a
 * TextureView preview draws in it.
 */
@Composable
internal fun TaoQrScannerHost(content: @Composable () -> Unit) {
    var pending by remember { mutableStateOf<((TaoScannedCode) -> Unit)?>(null) }
    CompositionLocalProvider(LocalTaoQrScanner provides { callback -> pending = callback }) {
        Box(Modifier.fillMaxSize()) {
            // What is under the scanner is not there for TalkBack while it is open.
            Box(if (pending != null) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) { content() }
            pending?.let { callback ->
                TaoQrScannerLayer(onScan = { value -> pending = null; callback(value) }, onClose = { pending = null })
            }
        }
    }
}

@Composable
private fun TaoQrScannerLayer(onScan: (TaoScannedCode) -> Unit, onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    val view = LocalView.current
    // Light status and navigation bar icons over the camera, as they were afterwards.
    DisposableEffect(view) {
        val window = view.context.taoActivity()?.window
        val bars = window?.let { WindowCompat.getInsetsController(it, view) }
        val lightStatus = bars?.isAppearanceLightStatusBars
        val lightNavigation = bars?.isAppearanceLightNavigationBars
        bars?.isAppearanceLightStatusBars = false
        bars?.isAppearanceLightNavigationBars = false
        onDispose {
            lightStatus?.let { bars.isAppearanceLightStatusBars = it }
            lightNavigation?.let { bars.isAppearanceLightNavigationBars = it }
        }
    }
    // Touches stop here: nothing under the scanner reacts to them.
    Box(Modifier.fillMaxSize().pointerInput(Unit) {
        awaitPointerEventScope { while (true) awaitPointerEvent().changes.forEach { it.consume() } }
    }) {
        TaoQrScanner(onScan, onClose)
    }
}

internal tailrec fun Context.taoActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.taoActivity()
    else -> null
}

@Composable
private fun TaoQrScanner(onScan: (TaoScannedCode) -> Unit, onClose: () -> Unit) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    var state by remember {
        mutableStateOf(when {
            !context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) -> TaoScannerState.Unavailable
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED -> TaoScannerState.Scanning
            else -> TaoScannerState.Asking
        })
    }
    var camera by remember { mutableStateOf<Camera?>(null) }
    var torch by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    val delivered = remember { AtomicBoolean(false) }
    val deliver: (TaoScannedCode) -> Unit = { value ->
        if (delivered.compareAndSet(false, true)) {
            state = TaoScannerState.Asking // the camera goes before the callback runs
            view.performHapticFeedback(if (android.os.Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.LONG_PRESS)
            onScan(value)
        }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        state = if (granted) TaoScannerState.Scanning else TaoScannerState.Denied
    }
    LaunchedEffect(Unit) { if (state == TaoScannerState.Asking && !delivered.get()) permission.launch(Manifest.permission.CAMERA) }
    // Back from Settings with the camera allowed: scan right away.
    LifecycleResumeEffect(Unit) {
        if (state == TaoScannerState.Denied && !delivered.get() &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) state = TaoScannerState.Scanning
        onPauseOrDispose { }
    }
    val photo = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) scope.launch {
            problem = null
            val value = try { withContext(Dispatchers.Default) { taoCodeFromPicture(context, uri) } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { null }
            if (value != null) deliver(value) else problem = context.getString(R.string.baukode_not_in_picture)
        }
    }
    val choosePhoto = { photo.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }

    Box(Modifier.fillMaxSize().background(Color.Black)) {
        when (state) {
            TaoScannerState.Scanning -> {
                TaoCameraPreview(onCode = deliver, onCamera = { camera = it; if (it == null) torch = false },
                    onUnavailable = { state = TaoScannerState.Unavailable })
                TaoViewfinder(Modifier.fillMaxSize())
                Text(stringResource(R.string.baukode_point_camera), color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(start = 32.dp, end = 32.dp, bottom = 104.dp))
            }
            TaoScannerState.Denied, TaoScannerState.Unavailable -> Column(
                Modifier.align(Alignment.Center).widthIn(max = 420.dp).padding(horizontal = 32.dp),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Icon(TaoIcons.Camera, contentDescription = null, tint = Color.White, modifier = Modifier.size(44.dp))
                val denied = state == TaoScannerState.Denied
                Text(stringResource(if (denied) R.string.baukode_camera_needed else R.string.baukode_camera_unavailable), color = Color.White,
                    fontSize = 20.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                Text(stringResource(if (denied) R.string.baukode_camera_needed_explanation else R.string.baukode_camera_unavailable_explanation),
                    color = Color.White.copy(alpha = 0.75f), fontSize = 15.sp, textAlign = TextAlign.Center)
                if (denied) Button(onClick = { taoOpenAppSettings(context) },
                    colors = ButtonDefaults.buttonColors(containerColor = TaoTheme.colors.accentFill, contentColor = Color.White)) {
                    Text(stringResource(R.string.open_settings))
                }
            }
            TaoScannerState.Asking -> Unit
        }

        Row(Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 16.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            TaoScannerCircleButton(Icons.Filled.Close, stringResource(R.string.close), onClose)
            Spacer(Modifier.weight(1f))
            val lamp = camera
            if (state == TaoScannerState.Scanning && lamp != null && lamp.cameraInfo.hasFlashUnit()) {
                TaoScannerCircleButton(if (torch) TaoIcons.FlashOn else TaoIcons.FlashOff,
                    stringResource(if (torch) R.string.baukode_torch_off else R.string.baukode_torch_on)) {
                    torch = !torch
                    lamp.cameraControl.enableTorch(torch)
                }
            }
        }

        Column(Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 28.dp, start = 24.dp, end = 24.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
            problem?.let {
                Text(it, color = Color.White, fontSize = 14.sp, textAlign = TextAlign.Center,
                    modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(Color.Black.copy(alpha = 0.6f)).padding(horizontal = 12.dp, vertical = 8.dp))
            }
            OutlinedButton(onClick = choosePhoto, colors = ButtonDefaults.outlinedButtonColors(containerColor = Color.Black.copy(alpha = 0.45f), contentColor = Color.White)) {
                Icon(TaoIcons.PhotoLibrary, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.size(8.dp))
                Text(stringResource(R.string.baukode_from_photo))
            }
        }
    }
}

/** The back camera, read frame by frame until a code turns up. */
@Composable
private fun TaoCameraPreview(onCode: (TaoScannedCode) -> Unit, onCamera: (Camera?) -> Unit, onUnavailable: () -> Unit) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val code by rememberUpdatedState(onCode)
    val bound by rememberUpdatedState(onCamera)
    val failed by rememberUpdatedState(onUnavailable)
    val preview = remember {
        PreviewView(context).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
    }
    AndroidView({ preview }, Modifier.fillMaxSize())
    DisposableEffect(lifecycleOwner) {
        val analyzer = Executors.newSingleThreadExecutor()
        val main = ContextCompat.getMainExecutor(context)
        val future = ProcessCameraProvider.getInstance(context)
        val found = AtomicBoolean(false)
        var disposed = false
        var provider: ProcessCameraProvider? = null
        future.addListener({
            if (disposed) return@addListener
            try {
                val cameras = future.get().also { provider = it }
                val useCase = Preview.Builder().build().also { it.setSurfaceProvider(preview.surfaceProvider) }
                val analysis = ImageAnalysis.Builder()
                    // A transfer code is dense: 720p gives its modules a few pixels each at arm's length.
                    .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(
                        ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build())
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .build()
                val frames = TaoFrameReader()
                analysis.setAnalyzer(analyzer) { image ->
                    val value = try {
                        if (found.get()) null else frames.read(image)
                    } catch (_: Exception) { null } finally { image.close() }
                    if (value != null && found.compareAndSet(false, true)) main.execute { if (!disposed) { cameras.unbindAll(); code(value) } }
                }
                val selector = if (cameras.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
                cameras.unbindAll()
                bound(cameras.bindToLifecycle(lifecycleOwner, selector, useCase, analysis))
            } catch (_: Exception) {
                failed()
            }
        }, main)
        onDispose {
            disposed = true
            provider?.unbindAll()
            bound(null)
            analyzer.shutdown()
        }
    }
}

/**
 * One camera frame after another, on one thread; the planes' arrays are used again. QR first: it costs a few
 * milliseconds whatever is in view, while a frame without a Baukode uses up that reader's whole budget.
 */
internal class TaoFrameReader {
    private val planes = Array(3) { ByteArray(0) }

    fun read(image: ImageProxy): TaoScannedCode? {
        val (y, u, v) = image.planes.mapIndexed { index, plane -> BaukodePlane(bytes(index, plane.buffer), plane.rowStride, plane.pixelStride) }
        return read(image.width, image.height, y, u, v)
    }

    fun read(width: Int, height: Int, y: BaukodePlane, u: BaukodePlane, v: BaukodePlane): TaoScannedCode? =
        TaoQrDecoder.decodeLuminance(y.data, y.rowStride, width, height)?.let(::TaoScannedCode)
            ?: TaoBaukodeDecoder.decodeFrame(width, height, y, u, v)

    private fun bytes(index: Int, buffer: ByteBuffer): ByteArray {
        buffer.rewind()
        if (planes[index].size != buffer.remaining()) planes[index] = ByteArray(buffer.remaining())
        return planes[index].also(buffer::get)
    }
}

/** A screenshot or a photo of a code, from the photo library or a file. Blocking. */
internal fun taoCodeFromPicture(context: Context, uri: Uri): TaoScannedCode? {
    val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, uri)) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        val side = maxOf(info.size.width, info.size.height)
        var sample = 1
        while (side / sample > 2048) sample *= 2
        decoder.setTargetSampleSize(sample)
    }
    return try { TaoBaukodeDecoder.decodeBitmap(bitmap) ?: TaoQrDecoder.decodeBitmap(bitmap)?.let(::TaoScannedCode) } finally { bitmap.recycle() }
}

internal fun taoOpenAppSettings(context: Context) {
    context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}

/** The dimmed surround with its clear 260 dp window and the four white corner brackets. */
@Composable
private fun TaoViewfinder(modifier: Modifier) {
    Canvas(modifier) {
        val side = 260.dp.toPx()
        val radius = 24.dp.toPx()
        val window = Rect(Offset((size.width - side) / 2, (size.height - side) / 2), androidx.compose.ui.geometry.Size(side, side))
        val surround = Path().apply {
            fillType = PathFillType.EvenOdd
            addRect(Rect(Offset.Zero, size))
            addRoundRect(RoundRect(window, CornerRadius(radius, radius)))
        }
        drawPath(surround, Color.Black.copy(alpha = 0.45f))
        drawPath(taoBrackets(window, radius, 34.dp.toPx()), Color.White, style = Stroke(width = 4.dp.toPx(), cap = StrokeCap.Round))
    }
}

/** Four L-shaped corners of a rounded square. */
private fun taoBrackets(rect: Rect, r: Float, arm: Float) = Path().apply {
    moveTo(rect.left, rect.top + r + arm); lineTo(rect.left, rect.top + r)
    arcTo(Rect(rect.left, rect.top, rect.left + 2 * r, rect.top + 2 * r), 180f, 90f, false)
    lineTo(rect.left + r + arm, rect.top)
    moveTo(rect.right - r - arm, rect.top); lineTo(rect.right - r, rect.top)
    arcTo(Rect(rect.right - 2 * r, rect.top, rect.right, rect.top + 2 * r), 270f, 90f, false)
    lineTo(rect.right, rect.top + r + arm)
    moveTo(rect.right, rect.bottom - r - arm); lineTo(rect.right, rect.bottom - r)
    arcTo(Rect(rect.right - 2 * r, rect.bottom - 2 * r, rect.right, rect.bottom), 0f, 90f, false)
    lineTo(rect.right - r - arm, rect.bottom)
    moveTo(rect.left + r + arm, rect.bottom); lineTo(rect.left + r, rect.bottom)
    arcTo(Rect(rect.left, rect.bottom - 2 * r, rect.left + 2 * r, rect.bottom), 90f, 90f, false)
    lineTo(rect.left, rect.bottom - r - arm)
}

@Composable
private fun TaoScannerCircleButton(icon: ImageVector, label: String, onClick: () -> Unit) {
    Box(Modifier.size(44.dp).clip(CircleShape).background(Color.White.copy(alpha = 0.18f)).clickable(onClick = onClick)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        Icon(icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(22.dp))
    }
}
