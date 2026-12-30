package team.oranges.tao

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * Settings › Notifications › "Hide message text in notifications" (docs/client.md "Notifications",
 * "Hide message text"): off by default, kept on this device. On, a chat's notification still says who
 * wrote — the chat, and in We and groups the author — but each line is "New message".
 */
internal object TaoNotificationPrivacy {
    const val PREFERENCE = "hideNotificationText"

    fun preferences(context: Context): SharedPreferences = TaoMessageTextSize.preferences(context)

    fun hidesText(context: Context): Boolean = preferences(context).getBoolean(PREFERENCE, false)

    fun set(context: Context, hide: Boolean) {
        preferences(context).edit().putBoolean(PREFERENCE, hide).apply()
    }
}

/** One line of a chat's notification: `author: ` (We, groups) and the message's text, or "New message" when the text is hidden. */
internal fun taoNotificationLine(message: TaoMessage, words: TaoNotificationWords, hideText: Boolean, author: String?): String {
    val text = if (hideText) words.newMessage else taoNotificationText(message, words)
    return author?.let { "$it: $text" } ?: text
}

/** The switch and its footer, followed while it changes. */
@Composable
internal fun TaoHideNotificationTextSetting() {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val preferences = remember(context) { TaoNotificationPrivacy.preferences(context) }
    var hide by remember { mutableStateOf(TaoNotificationPrivacy.hidesText(context)) }
    DisposableEffect(preferences) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { changed, key ->
            if (key == TaoNotificationPrivacy.PREFERENCE) hide = changed.getBoolean(key, false)
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        onDispose { preferences.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).toggleable(value = hide, role = Role.Switch) { TaoNotificationPrivacy.set(context, it); hide = it },
        verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.notifications_hide_text), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
        Switch(checked = hide, onCheckedChange = null, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
    }
    Text(stringResource(R.string.notifications_hide_text_footer), fontSize = 13.sp, color = colors.incomingSecondary)
}
