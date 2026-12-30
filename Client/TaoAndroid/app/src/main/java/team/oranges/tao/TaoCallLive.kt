package team.oranges.tao

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONException
import org.json.JSONObject
import java.util.concurrent.TimeUnit

/** One signed opening of the live socket: a signature is good for one request only. */
internal class TaoCallSocketRequest(val url: String, val headers: Map<String, String>)

/** The call of one frame of a live socket opened with `calls=1`; null for every other frame (an envelope has no `type`). */
internal fun taoCallOfFrame(text: String): TaoCallObject? {
    val json = try { JSONObject(text) } catch (_: JSONException) { return null }
    if (json.opt("type") != "call") return null
    return try { json.optJSONObject("call")?.let(TaoCallObject::fromJson) } catch (_: JSONException) { null }
}

/**
 * The live socket while the app is in front (docs/protocol.md "Calls", "Live sockets"): a call rings, and stops
 * ringing, at once instead of with the next inbox poll. It carries nothing else for this app — messages, wipes and
 * freezes keep their own ways — and without it the poll still brings every call.
 */
internal class TaoCallLive(
    private val scope: CoroutineScope,
    private val open: suspend () -> TaoCallSocketRequest?,
    private val onCall: (TaoCallObject) -> Unit
) {
    private var running: Job? = null
    @Volatile private var socket: WebSocket? = null

    /** `wanted`: the app is in front, with an account on a broker that has calls. */
    fun setWanted(wanted: Boolean) {
        if (wanted == (running != null)) return
        running?.cancel()
        running = null
        socket?.cancel()
        socket = null
        if (!wanted) return
        running = scope.launch {
            var wait = FIRST_RETRY_MS
            while (true) {
                val request = try { open() } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (_: Exception) { null }
                if (request != null && listen(request)) wait = FIRST_RETRY_MS
                delay(wait)
                wait = minOf(wait * 2, LAST_RETRY_MS)
            }
        }
    }

    /** Until the socket closes; true when it had opened. */
    private suspend fun listen(request: TaoCallSocketRequest): Boolean {
        val ended = CompletableDeferred<Unit>()
        var opened = false
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) { opened = true }
            override fun onMessage(webSocket: WebSocket, text: String) {
                val call = taoCallOfFrame(text) ?: return
                scope.launch { if (socket === webSocket) onCall(call) }
            }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.close(1000, null) }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { ended.complete(Unit) }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { ended.complete(Unit) }
        }
        val opening = client.newWebSocket(Request.Builder().url(request.url).apply { request.headers.forEach { (name, value) -> header(name, value) } }.build(), listener)
        socket = opening
        try { ended.await() } finally { opening.cancel() }
        return opened
    }

    private companion object {
        const val FIRST_RETRY_MS = 2_000L
        const val LAST_RETRY_MS = 60_000L
        /** No redirects: the request is signed for this address (docs/client.md "API requests"). */
        val client: OkHttpClient by lazy {
            OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).cache(null)
                .connectTimeout(15, TimeUnit.SECONDS).readTimeout(0, TimeUnit.SECONDS).pingInterval(25, TimeUnit.SECONDS).build()
        }
    }
}
