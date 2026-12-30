import java.time.LocalDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

/**
 * The version code of a release built at [build], a UTC `yyyyMMddHHmmss` stamp (`-PtaoBuild`):
 * the minutes since 1970, so a later release always has a higher code and installs over the one before.
 * Android's limit of 2 100 000 000 holds until the year 5962.
 */
fun taoVersionCode(build: String): Int {
    require(Regex("\\d{14}").matches(build)) { "taoBuild must be a UTC yyyyMMddHHmmss stamp, not \"$build\"" }
    val moment = LocalDateTime.parse(build, DateTimeFormatter.ofPattern("uuuuMMddHHmmss"))
    return Math.toIntExact(moment.toEpochSecond(ZoneOffset.UTC) / 60)
}
