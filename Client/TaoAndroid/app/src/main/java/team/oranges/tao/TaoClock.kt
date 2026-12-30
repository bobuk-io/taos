package team.oranges.tao

import android.content.SharedPreferences
import androidx.core.content.edit
import kotlin.math.abs

/**
 * The device's clock corrected by the broker's (docs/protocol.md "The device's clock"): `offset` is
 * `server_time − now` in seconds, kept in memory and in the account's settings — each account's server has
 * a clock of its own. Every request signature, every new envelope's `sent_at` and the transfer QR's
 * `created_at` and ten minutes read [nowSeconds] or [nowMillis]. A `400 clock_skew` sets it, as does each
 * `GET /v1/server-info` that succeeds; under [NEGLIGIBLE_SECONDS] either way it is 0. Without `storage`
 * it is kept in memory only.
 */
internal class TaoClock(private val storage: Lazy<SharedPreferences>? = null) {
    @Volatile private var offset: Long? = null

    /** The one the last run kept, until this one learns its own. */
    val offsetSeconds: Long get() = offset ?: synchronized(this) { offset ?: (storage?.value?.getLong(OFFSET, 0L) ?: 0L).also { offset = it } }

    fun nowSeconds(): Long = System.currentTimeMillis() / 1000 + offsetSeconds
    fun nowMillis(): Long = System.currentTimeMillis() + offsetSeconds * 1000

    /** The offset to `serverTime` (Unix seconds) from the device's own `now`, kept; returns it. */
    @Synchronized fun adopt(serverTime: Long, now: Long = System.currentTimeMillis() / 1000): Long {
        val next = taoClockOffset(serverTime, now)
        if (next != offsetSeconds) {
            offset = next
            storage?.value?.edit { putLong(OFFSET, next) }
        }
        return next
    }

    /** The account left this device: the next one here starts without an offset. */
    @Synchronized fun forget() { offset = null }

    companion object {
        /** Under this either way, the clocks agree well enough: the offset is 0. */
        const val NEGLIGIBLE_SECONDS = 30L
        /** From this on, the person is told in the Server feed (docs/client.md "System messages"). */
        const val TELL_SECONDS = 300L
        const val PREFERENCES = "tao_clock"
        private const val OFFSET = "offset_seconds"
    }
}

/** `serverTime − now`, and 0 when that is under [TaoClock.NEGLIGIBLE_SECONDS] either way. */
internal fun taoClockOffset(serverTime: Long, now: Long): Long =
    (serverTime - now).takeIf { abs(it) >= TaoClock.NEGLIGIBLE_SECONDS } ?: 0L
