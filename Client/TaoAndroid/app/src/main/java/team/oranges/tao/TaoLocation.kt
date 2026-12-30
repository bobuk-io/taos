package team.oranges.tao

import org.json.JSONObject
import java.net.URLEncoder
import java.util.Locale
import kotlin.math.roundToInt

/**
 * One point on the map (docs/protocol.md "Locations"): a `tao-silence-message`'s `location`. The
 * coordinates carry at most five decimals, about a metre; everything else is optional.
 */
internal data class TaoLocation(
    val latitude: Double,
    val longitude: Double,
    /** How far off the fix may be, in metres. */
    val accuracyM: Double? = null,
    /** When the fix was taken, ms since the epoch. */
    val capturedAt: Long? = null,
    /** A named place a bot or the person chose. */
    val title: String? = null,
    val address: String? = null,
    /** Where and how fast the phone moved (0 ≤ heading < 360 from north, m/s), and that it stopped (docs/protocol.md "Live locations"). */
    val headingDeg: Double? = null,
    val speedMps: Double? = null,
    val stationary: Boolean? = null,
    /** Set on a live location: when it ends, and — this device's own record — the last update applied and whether it stopped. */
    val live: TaoLiveLocation? = null
) {
    /** "50.45010, 30.52410": five decimals and a dot in every language, as bots read it. */
    val coordinates: String get() = "${degrees(latitude)}, ${degrees(longitude)}"

    /** Whole metres, as the fallback line and the card say it. */
    val accuracyMetres: Int? get() = accuracyM?.roundToInt()

    fun toJson(): JSONObject = JSONObject().put("latitude", latitude).put("longitude", longitude).apply {
        accuracyM?.let { put("accuracy_m", if (it % 1.0 == 0.0) it.toLong() else it) }
        capturedAt?.let { put("captured_at", it) }
        title?.let { put("title", it) }
        address?.let { put("address", it) }
        headingDeg?.let { put("heading_deg", it.roundToInt() % 360) }
        speedMps?.let { put("speed_mps", Math.round(it * 10) / 10.0) }
        stationary?.let { put("stationary", it) }
        live?.let { put("live", it.toJson()) }
    }

    /** A live location that has neither reached its end nor been stopped. */
    fun isLive(now: Long = System.currentTimeMillis()): Boolean = live?.let { !it.stopped && now < it.until } == true

    /** Live, and its last point older than [TaoLiveLocation.QUIET_AFTER_MS] without saying it stopped moving: the mark greys. */
    fun isQuiet(now: Long = System.currentTimeMillis()): Boolean =
        isLive(now) && stationary != true && capturedAt?.let { now - it > TaoLiveLocation.QUIET_AFTER_MS } == true

    /** What a forward sends: the point as an ordinary location, without the share. */
    fun forwarded(): TaoLocation = copy(live = null, stationary = null, headingDeg = null, speedMps = null)

    /** Moved to `point` (a live update): its coordinates, accuracy, time and motion; the place's name and the share stay. */
    fun movedTo(point: TaoLocation): TaoLocation = copy(latitude = point.latitude, longitude = point.longitude, accuracyM = point.accuracyM,
        capturedAt = point.capturedAt, headingDeg = point.headingDeg, speedMps = point.speedMps, stationary = point.stationary)

    /**
     * The `text` that goes with the point (docs/protocol.md "Locations"): `📍 lat, lon`, ` (±12 m)`
     * when the accuracy is known, then the title and the address on lines of their own. `accuracy`
     * says "±12 m" in the sender's language. No link: an older client shows it, a bot parses it.
     */
    fun fallbackText(livePrefix: String = "Live location", accuracy: (String) -> String = { "±$it m" }): String = buildString {
        append("📍 ")
        if (live != null) append(livePrefix).append(": ")
        append(coordinates)
        accuracyMetres?.let { append(" (").append(accuracy(it.toString())).append(')') }
        title?.let { append('\n').append(it) }
        address?.let { append('\n').append(it) }
    }

    /** `geo:` for the maps app the person picks (OsmAnd, Organic Maps, Google Maps), with the place's name when it has one. */
    val geoUri: String get() {
        val point = "${degrees(latitude)},${degrees(longitude)}"
        return "geo:$point?q=$point" + (title?.let { "(" + URLEncoder.encode(it, "UTF-8").replace("+", "%20") + ")" } ?: "")
    }

    /** The point on openstreetmap.org, for a phone with no maps app. */
    val openStreetMapUrl: String get() {
        val (lat, lon) = degrees(latitude) to degrees(longitude)
        return "https://www.openstreetmap.org/?mlat=$lat&mlon=$lon#map=16/$lat/$lon"
    }

    /** How close a map of it starts: a fix good to a street, a district, or a town. */
    val zoom: Double get() = when (val metres = accuracyM) {
        null -> 15.0
        else -> if (metres <= 150) 15.0 else if (metres <= 1500) 13.0 else 11.0
    }

    companion object {
        /** `title` and `address` are at most this many characters each. */
        const val MAX_NAME = 200

        /** A fix as it goes out: rounded to five decimals and whole metres. */
        fun fix(latitude: Double, longitude: Double, accuracyM: Float?, capturedAt: Long?): TaoLocation =
            TaoLocation(round(latitude), round(longitude), accuracyM?.takeIf { it.isFinite() && it >= 0 }?.roundToInt()?.toDouble(),
                capturedAt?.takeIf { it > 0 })

        /**
         * The `location` of a payload. A coordinate that is missing, not a number or out of range
         * is no location at all; a bad optional field is only left out.
         */
        fun fromJson(json: JSONObject?): TaoLocation? {
            if (json == null) return null
            val latitude = json.number("latitude")?.takeIf { it in -90.0..90.0 } ?: return null
            val longitude = json.number("longitude")?.takeIf { it in -180.0..180.0 } ?: return null
            val capturedAt = json.number("captured_at")?.takeIf { it >= 1 }?.toLong()
            return TaoLocation(round(latitude), round(longitude),
                accuracyM = json.number("accuracy_m")?.takeIf { it >= 0 },
                capturedAt = capturedAt,
                title = json.name("title"), address = json.name("address"),
                headingDeg = json.number("heading_deg")?.takeIf { it >= 0 && it < 360 },
                speedMps = json.number("speed_mps")?.takeIf { it >= 0 },
                stationary = json.opt("stationary") as? Boolean,
                live = TaoLiveLocation.fromJson(json.optJSONObject("live"), capturedAt))
        }

        fun round(value: Double): Double = Math.round(value * 100_000) / 100_000.0

        private fun degrees(value: Double) = String.format(Locale.ROOT, "%.5f", value)

        private fun JSONObject.number(key: String): Double? = (opt(key) as? Number)?.toDouble()?.takeIf(Double::isFinite)

        private fun JSONObject.name(key: String): String? = (opt(key) as? String)?.trim()?.takeIf(String::isNotEmpty)?.let { name ->
            if (name.length <= MAX_NAME) name
            // Never half of a surrogate pair at the cut.
            else name.take(MAX_NAME).let { if (it.last().isHighSurrogate()) it.dropLast(1) else it }
        }
    }
}

/**
 * `GET /v1/maps/config` (docs/protocol.md "Maps"): the MapLibre styles to draw with, the dark one
 * in a dark appearance. They may carry the map provider's key, so they never reach a log.
 */
internal data class TaoMapStyles(val light: String, val dark: String) {
    fun style(dark: Boolean): String = if (dark) this.dark else light

    override fun toString(): String = "TaoMapStyles(…)"

    companion object {
        /** Null without a usable `style_url`; `dark_style_url` defaults to it. */
        fun fromJson(json: JSONObject): TaoMapStyles? {
            // Only https — a plain-http style could be swapped on the way, sprites and tiles with it.
            fun url(key: String) = (json.opt(key) as? String)?.trim()?.takeIf { it.startsWith("https://") && it.length > "https://".length }
            val light = url("style_url") ?: return null
            return TaoMapStyles(light, url("dark_style_url") ?: light)
        }
    }
}

/**
 * `location.live` (docs/protocol.md "Live locations"): when the share ends, ms since the epoch. `seq`
 * and `stopped` are this device's record — the last update applied (the start is 0) and whether it
 * was stopped — kept with the message; the start goes out with neither.
 */
internal data class TaoLiveLocation(val until: Long, val seq: Long = 0, val stopped: Boolean = false) {
    fun toJson(): JSONObject = JSONObject().put("until", until).apply {
        if (seq > 0) put("seq", seq)
        if (stopped) put("stopped", true)
    }

    companion object {
        /** A share is never live longer than this after it started. */
        const val MAX_DURATION_MS = 24L * 60 * 60 * 1000
        /** The periods a share starts for: 15 minutes, 1 hour, 8 hours, 24 hours. */
        val PERIODS_MS = listOf(15L * 60 * 1000, 60L * 60 * 1000, 8L * 60 * 60 * 1000, MAX_DURATION_MS)
        /** An update goes when the phone moved this far (or its accuracy, when larger), this long after the last, and at least this often. */
        const val MIN_DISTANCE_M = 25.0
        const val MIN_INTERVAL_MS = 15_000L
        const val HEARTBEAT_MS = 5L * 60 * 1000
        /** A point older than this, not stationary, greys the live mark. */
        const val QUIET_AFTER_MS = 15L * 60 * 1000

        /** `until` as a number, never more than a day after the start's capture (or now); null for anything else. */
        fun fromJson(json: JSONObject?, capturedAt: Long?, now: Long = System.currentTimeMillis()): TaoLiveLocation? {
            val until = (json?.opt("until") as? Number)?.toDouble()?.takeIf { it.isFinite() && it > 0 }?.toLong() ?: return null
            val seq = (json.opt("seq") as? Number)?.toLong()?.coerceAtLeast(0) ?: 0
            return TaoLiveLocation(minOf(until, (capturedAt ?: now) + MAX_DURATION_MS), seq, json.opt("stopped") == true)
        }

        /**
         * `location` after `update`, or null when it does not apply: no live location, stopped already, or a `seq`
         * not past the last one applied. A stop is final whatever its seq; the end time never changes. Who may
         * move it (the author) is the caller's to check.
         */
        fun applying(update: TaoLocationUpdate, location: TaoLocation): TaoLocation? {
            val live = location.live?.takeIf { !it.stopped } ?: return null
            return if (update.stopped) {
                (update.location?.let(location::movedTo) ?: location).copy(live = live.copy(stopped = true))
            } else {
                val seq = update.seq ?: return null
                val point = update.location ?: return null
                if (seq <= live.seq) return null
                location.movedTo(point).copy(live = live.copy(seq = seq))
            }
        }

        /** Whether a sharing phone sends `fix` now, given the last point it sent and when. */
        fun shouldSend(fix: TaoLocation, last: TaoLocation?, lastSentAt: Long?, now: Long): Boolean {
            if (last == null || lastSentAt == null) return true
            val elapsed = now - lastSentAt
            if (elapsed >= HEARTBEAT_MS) return true
            if (elapsed < MIN_INTERVAL_MS) return false
            if ((fix.stationary ?: false) != (last.stationary ?: false)) return true
            return distance(last, fix) >= maxOf(MIN_DISTANCE_M, fix.accuracyM ?: 0.0)
        }

        /** Metres between two points on a sphere: enough for "has it moved 25 m". */
        fun distance(a: TaoLocation, b: TaoLocation): Double {
            val lat1 = Math.toRadians(a.latitude)
            val lat2 = Math.toRadians(b.latitude)
            val dLat = lat2 - lat1
            val dLon = Math.toRadians(b.longitude - a.longitude)
            val h = Math.sin(dLat / 2) * Math.sin(dLat / 2) + Math.cos(lat1) * Math.cos(lat2) * Math.sin(dLon / 2) * Math.sin(dLon / 2)
            return 2 * 6_371_000.0 * Math.asin(minOf(1.0, Math.sqrt(h)))
        }
    }
}

/** A `tao-silence-location` (docs/protocol.md "Live locations"): a move of the live message `target`, or its stop. */
internal data class TaoLocationUpdate(val target: String, val seq: Long?, val stopped: Boolean, val location: TaoLocation?) {
    fun toJson(syncRecipientAccountId: String? = null): JSONObject = JSONObject().put("version", "v1").put("kind", TaoWire.LOCATION)
        .put("target_client_message_id", target).put("state", if (stopped) "stopped" else "update").apply {
            seq?.let { put("seq", it) }
            location?.let { put("location", it.copy(live = null, title = null, address = null).toJson()) }
            syncRecipientAccountId?.let { put("sync_recipient_account_id", it) }
        }

    companion object {
        /** One a receiver can apply: a target, and an `update` with a valid point and a seq, or a `stopped`; else null. */
        fun fromJson(json: JSONObject): TaoLocationUpdate? {
            val target = (json.opt("target_client_message_id") as? String)?.takeIf(String::isNotEmpty) ?: return null
            val seq = (json.opt("seq") as? Number)?.takeIf { it is Int || it is Long }?.toLong()?.takeIf { it >= 0 }
            val location = TaoLocation.fromJson(json.optJSONObject("location"))?.copy(live = null)
            return when (json.opt("state")) {
                "update" -> if (seq == null || location == null) null else TaoLocationUpdate(target, seq, false, location)
                "stopped" -> TaoLocationUpdate(target, seq, true, location)
                else -> null
            }
        }
    }
}
