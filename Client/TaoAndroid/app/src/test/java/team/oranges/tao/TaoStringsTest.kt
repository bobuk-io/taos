package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * Every string the app shows has its Russian and Ukrainian translation, with
 * the same placeholders — the security block's among them (docs/client.md "Strings").
 */
class TaoStringsTest {
    private val res = File("src/main/res")

    /** name → its placeholders (`%1$s`, `%d`…), of every translatable string and plural in `values<suffix>`. */
    private fun strings(suffix: String): Map<String, List<String>> =
        File(res, "values$suffix").listFiles { file -> file.extension == "xml" }.orEmpty().flatMap { file ->
            val root = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
            (0 until root.childNodes.length).mapNotNull { root.childNodes.item(it) as? Element }
                .filter { it.tagName in setOf("string", "plurals", "string-array") && it.getAttribute("translatable") != "false" }
                .map { it.getAttribute("name") to Regex("%(\\d+\\$)?[sdf]").findAll(it.textContent).map { m -> m.value }.sorted().toList() }
        }.toMap()

    @Test fun everyStringIsInRussianAndUkrainian() {
        val english = strings("")
        assertTrue(english.size > 500)
        for (language in listOf("-ru", "-uk")) {
            val translated = strings(language)
            assertEquals("missing in values$language", emptyList<String>(), english.keys.filter { it !in translated })
            assertEquals("only in values$language", emptyList<String>(), translated.keys.filter { it !in english })
        }
    }

    @Test fun theSecurityStringsKeepTheirPlaceholders() {
        val english = strings("")
        for (language in listOf("-ru", "-uk")) {
            val translated = strings(language)
            for (name in listOf("lock_title", "lock_unlock", "lock_reason", "lock_prompt_title", "lock_no_passcode", "settings_privacy",
                "settings_app_lock", "settings_app_lock_on", "lock_method_passcode", "lock_method_biometrics", "settings_app_lock_footer", "settings_app_lock_footer_interval",
                "local_store_rebuilt", "local_store_migrating", "push_title", "push_new_message", "notif_contact", "transfer_no_server",
                "server_moved", "invite_need_link", "invite_https_only", "wiped_body_admin", "wiped_body_account", "devices_last_seen",
                "devices_erase_confirm_title", "devices_erased", "block_contact", "unblock_contact", "block_confirm_title", "block_confirm_body",
                "blocked_composer", "blocked_by_peer", "blocks_failed", "report_contact", "report_also_block", "report_failed",
                "frozen_title", "frozen_body", "frozen_since", "frozen_check", "frozen_still", "frozen_contact_badge", "frozen_contact_info",
                "frozen_composer", "frozen_peer")) {
                assertEquals("$name$language", english.getValue(name), translated.getValue(name))
            }
        }
        assertEquals(listOf("%1\$s"), english.getValue("settings_app_lock_on"))
        assertEquals(listOf("%1\$s"), english.getValue("settings_app_lock_footer_interval"))
        assertEquals(listOf("%1\$s"), english.getValue("frozen_since"))
        // "Messages … from %1$@ … and %1$@ will be told so": one name, twice.
        assertEquals(listOf("%1\$s", "%1\$s"), english.getValue("block_confirm_body"))
    }
}
