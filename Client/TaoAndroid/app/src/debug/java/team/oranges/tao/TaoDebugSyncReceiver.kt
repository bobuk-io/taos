package team.oranges.tao

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager

/**
 * Debug builds only: runs the background inbox check now, as the 15-minute worker would.
 * `adb shell am broadcast -n team.oranges.tao/.TaoDebugSyncReceiver`
 */
class TaoDebugSyncReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        WorkManager.getInstance(context).enqueue(OneTimeWorkRequestBuilder<TaoSyncWorker>().build())
    }
}
