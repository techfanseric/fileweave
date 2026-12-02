package me.zhanghai.android.files.diagnostics

import android.app.Activity
import android.app.ActivityManager
import android.app.Instrumentation
import android.app.NotificationManager
import android.content.Intent
import android.os.Bundle
import android.os.SystemClock
import androidx.preference.PreferenceManager
import me.zhanghai.android.files.app.NotificationIds
import me.zhanghai.android.files.bridge.BackgroundConnections
import me.zhanghai.android.files.bridge.BridgeConnectionService
import me.zhanghai.android.files.bridge.ConnectionIdlePolicy
import me.zhanghai.android.files.folderbridge.FolderBridgeReceiver
import me.zhanghai.android.files.folderbridge.FolderBridgeService
import me.zhanghai.android.files.folderbridge.PairedShares

/** Owns no test files/clipboard. Restores the timeout and never changes sharing scopes. */
class BackgroundConnectionsInstrumentation : Instrumentation() {
    override fun onCreate(arguments: Bundle?) { super.onCreate(arguments); start() }
    override fun onStart() {
        val result = Bundle()
        val prefs = PreferenceManager.getDefaultSharedPreferences(targetContext)
        val original = prefs.getString(ConnectionIdlePolicy.PREFERENCE, null)
        val files = PairedShares.files
        val recordings = PairedShares.recordings
        var activity: Activity? = null
        var success = false
        try {
            activity = open()
            await { BackgroundConnections.active }
            SystemClock.sleep(1500)
            val notification = targetContext.getSystemService(NotificationManager::class.java)
                .activeNotifications.single { it.id == NotificationIds.BRIDGE_CONNECTION }
            val stopAction = notification.notification.actions.last()
            check(stopAction.title.toString() == targetContext.getString(me.zhanghai.android.files.R.string.stop))
            stopAction.actionIntent.send()
            awaitStopped()
            check(PairedShares.files == files && PairedShares.recordings == recordings) { "Stop changed scopes" }
            SystemClock.sleep(2000)
            check(!BackgroundConnections.active) { "Stopped session restarted while still foreground" }
            runOnMainSync { activity?.finish() }
            SystemClock.sleep(1200) // ProcessLifecycleOwner's background debounce.
            activity = open()
            await { BackgroundConnections.active }
            check(prefs.getString(ConnectionIdlePolicy.PREFERENCE, null) == original)
            // Exercise the real deadline callback with simulated elapsed time, not a test-only timeout option.
            runOnMainSync {
                BridgeConnectionService.stop(targetContext)
                prefs.edit().putString(ConnectionIdlePolicy.PREFERENCE, "0").commit()
            }
            SystemClock.sleep(500)
            runOnMainSync {
                val policy = privateField("policy") as ConnectionIdlePolicy
                policy.connectionChanged(false, SystemClock.elapsedRealtime())
                policy.resume(SystemClock.elapsedRealtime() - 31 * 60_000L)
                BackgroundConnections::class.java.getDeclaredField("lastPeerActivity").apply { isAccessible = true }
                    .setLong(BackgroundConnections, SystemClock.elapsedRealtime() - 31 * 60_000L)
                (privateField("deadline") as Runnable).run()
                check(BackgroundConnections.active) { "Never expired" }
                prefs.edit().putString(ConnectionIdlePolicy.PREFERENCE, "30").commit()
                (privateField("deadline") as Runnable).run()
            }
            awaitStopped()
            check(PairedShares.files == files && PairedShares.recordings == recordings)
            runOnMainSync { activity?.finish() }
            SystemClock.sleep(1200)
            activity = open()
            await { BackgroundConnections.active }
            result.putString("stream", "Stop preserves scopes, stops services, stays stopped; foreground resume; Never and elapsed 30-minute deadline: PASS\n")
            success = true
        } catch (error: Throwable) {
            result.putString("stream", "FAILED: ${error.stackTraceToString()}\n")

        } finally {
            runOnMainSync {
                prefs.edit().apply {
                    if (original == null) remove(ConnectionIdlePolicy.PREFERENCE)
                    else putString(ConnectionIdlePolicy.PREFERENCE, original)
                }.commit()
                activity?.finish()
            }
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }
    private fun privateField(name: String): Any? = BackgroundConnections::class.java
        .getDeclaredField(name).apply { isAccessible = true }.get(BackgroundConnections)
    private fun open() = startActivitySync(Intent(targetContext, BackgroundConnectionsProbeActivity::class.java)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    @Suppress("DEPRECATION")
    private fun awaitStopped() {
        await {
            !BackgroundConnections.active &&
                targetContext.getSystemService(ActivityManager::class.java).getRunningServices(100).none {
                    it.service.className in listOf(BridgeConnectionService::class.java.name,
                        FolderBridgeService::class.java.name, "me.zhanghai.android.files.lanshare.LanShareService")
                } && FolderBridgeService.statusLiveData.value?.state == FolderBridgeService.State.STOPPED &&
                targetContext.getSystemService(NotificationManager::class.java)
                    .activeNotifications.none { it.id == NotificationIds.BRIDGE_CONNECTION }
        }
        val power = uiAutomation.executeShellCommand("dumpsys power")
        val dump = android.os.ParcelFileDescriptor.AutoCloseInputStream(power).bufferedReader().use { it.readText() }
        check(!Regex("PARTIAL_WAKE_LOCK[^\n]*(FolderBridgeService|LanShareService)").containsMatchIn(dump)) {
            "Sharing wake lock remains after Stop"
        }
    }
    private fun await(condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 15_000
        while (SystemClock.elapsedRealtime() < deadline) {
            var passed = false
            runOnMainSync { passed = condition() }
            if (passed) return
            SystemClock.sleep(100)
        }
        error("Timed out waiting for connection lifecycle")
    }
}
class BackgroundConnectionsProbeActivity : me.zhanghai.android.files.app.AppActivity() {
    // Lifecycle probe must not publish or inspect the device clipboard.
    override fun onWindowFocusChanged(hasFocus: Boolean) = Unit
}
