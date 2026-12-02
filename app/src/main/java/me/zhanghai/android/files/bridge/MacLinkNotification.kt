package me.zhanghai.android.files.bridge

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import androidx.annotation.MainThread
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.lifecycle.Observer
import me.zhanghai.android.files.R
import me.zhanghai.android.files.app.NotificationIds
import me.zhanghai.android.files.folderbridge.FolderBridgeReceiver
import me.zhanghai.android.files.folderbridge.FolderBridgeServer
import me.zhanghai.android.files.folderbridge.FolderBridgeService
import me.zhanghai.android.files.lanshare.LanShareActivity
import me.zhanghai.android.files.lanshare.LanShareService
import me.zhanghai.android.files.util.NotificationChannelTemplate
import me.zhanghai.android.files.util.NotificationTemplate
import me.zhanghai.android.files.util.createIntent
import me.zhanghai.android.files.util.valueCompat

internal val bridgeConnectionNotificationTemplate =
    NotificationTemplate(
        NotificationChannelTemplate(
            "bridge_connection",
            R.string.notification_channel_bridge_connection_name,
            NotificationManagerCompat.IMPORTANCE_LOW,
            descriptionRes = R.string.notification_channel_bridge_connection_description,
            showBadge = false
        ),
        colorRes = R.color.color_primary,
        smallIcon = R.drawable.notification_icon,
        contentTitleRes = R.string.fw_bridge_connection_title,
        ongoing = true,
        onlyAlertOnce = true,
        category = NotificationCompat.CATEGORY_SERVICE,
        priority = NotificationCompat.PRIORITY_LOW
    )

/** The connection, paired file server and guest share use a single foreground notification. */
internal object MacLinkNotification {
    private val services = mutableSetOf<Service>()
    private val statusObserver = Observer<Any> { update() }
    private var displayed: Content? = null

    @MainThread
    fun startForeground(service: Service) {
        if (!services.add(service)) return
        val content = content(service)
        service.startForeground(NotificationIds.BRIDGE_CONNECTION, content.build(service))
        displayed = content
        if (services.size == 1) {
            BridgeConnectionService.stateLiveData.observeForever(statusObserver)
            FolderBridgeService.statusLiveData.observeForever(statusObserver)
            LanShareService.state.observeForever(statusObserver)
        }
    }

    @MainThread
    fun stopForeground(service: Service) {
        if (!services.remove(service)) return
        val remaining = services.firstOrNull()
        if (remaining == null) {
            BridgeConnectionService.stateLiveData.removeObserver(statusObserver)
            FolderBridgeService.statusLiveData.removeObserver(statusObserver)
            LanShareService.state.removeObserver(statusObserver)
            displayed = null
            ServiceCompat.stopForeground(service, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } else {
            // Detach this service before handing the same notification ID to a surviving owner.
            ServiceCompat.stopForeground(service, ServiceCompat.STOP_FOREGROUND_DETACH)
            val content = content(remaining)
            remaining.startForeground(NotificationIds.BRIDGE_CONNECTION, content.build(remaining))
            displayed = content
        }
    }

    @MainThread
    private fun update() {
        val owner = services.firstOrNull() ?: return
        val content = content(owner)
        if (content == displayed) return
        owner.getSystemService(NotificationManager::class.java)
            .notify(NotificationIds.BRIDGE_CONNECTION, content.build(owner))
        displayed = content
    }

    private fun content(context: Context): Content {
        val bridge = BridgeConnectionService.stateLiveData.valueCompat
        val folder = FolderBridgeService.statusLiveData.valueCompat
        val lan = LanShareService.state.valueCompat
        val hasBridge = services.any { it is BridgeConnectionService }
        val hasFolder = services.any { it is FolderBridgeService }
        val lanLabel = if (services.any { it is LanShareService }) when {
            lan.url != null -> R.string.fw_notification_lan_active
            lan.starting -> R.string.fw_notification_lan_starting
            else -> null
        } else null

        val paired = hasBridge || hasFolder
        val title = if (hasBridge) {
            val phase = context.getString(when {
                bridge.connected -> R.string.fw_bridge_notification_state_connected
                bridge.phase == BridgeConnectionService.Phase.PAIRING -> R.string.fw_bridge_notification_state_pairing
                bridge.phase == BridgeConnectionService.Phase.RETRYING -> R.string.fw_bridge_notification_state_reconnecting
                else -> R.string.fw_bridge_notification_state_finding
            })
            val name = bridge.macName?.removeSuffix(".local")?.takeIf { it.isNotBlank() }
            if (name == null) phase else context.getString(R.string.fw_bridge_notification_named_title, name, phase)
        } else context.getString(if (hasFolder) R.string.fw_bridge_connection_title else R.string.fw_lan_share)
        val text = buildList {
            if (paired) {
                when (if (hasFolder) folder.state else FolderBridgeService.State.STOPPED) {
                    FolderBridgeService.State.RUNNING -> {
                        add(context.getString(R.string.fw_folder_bridge_notification_running_compact,
                            folder.port ?: FolderBridgeServer.DEFAULT_PORT))
                        if (folder.fileCount >= 0) add(context.resources.getQuantityString(
                            R.plurals.fw_notification_file_count, folder.fileCount, folder.fileCount))
                    }
                    FolderBridgeService.State.STARTING -> add(context.getString(R.string.fw_folder_bridge_notification_starting))
                    else -> add(context.getString(R.string.fw_folder_bridge_notification_stopped))
                }
            }
            if (lanLabel != null) add(context.getString(lanLabel))
            if (hasFolder && folder.state == FolderBridgeService.State.RUNNING && folder.nsdFailed) {
                add(context.getString(R.string.fw_notification_discovery_off))
            }
        }.joinToString(" · ")
        return Content(title, text, paired, hasBridge && bridge.connected, lanLabel != null)
    }

    private data class Content(
        val title: String, val text: String, val paired: Boolean, val connected: Boolean, val sharing: Boolean
    ) {
        fun build(context: Context): Notification {
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val builder = bridgeConnectionNotificationTemplate.createBuilder(context)
                .setContentTitle(title)
                .setContentText(text)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            if (paired) {
                val clipboard = PendingIntent.getActivity(context, SendClipboardActivity::class.hashCode(),
                    Intent(context, SendClipboardActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK), flags)
                builder.setContentIntent(if (connected) clipboard else PendingIntent.getActivity(context,
                    BridgeActivity::class.hashCode(), BridgeActivity::class.createIntent(), flags))
                builder.addAction(R.drawable.clipboard_icon_white_24dp,
                    context.getString(R.string.fw_send_clipboard_quick), clipboard)
            } else {
                builder.setContentIntent(PendingIntent.getActivity(context, 0,
                    Intent(context, LanShareActivity::class.java), flags))
            }
            if (sharing) {
                builder.addAction(R.drawable.stop_icon_white_24dp,
                    context.getString(R.string.fw_notification_stop_lan), PendingIntent.getService(context, 0,
                        Intent(context, LanShareService::class.java).setAction(LanShareService.ACTION_STOP), flags))
            }
            if (paired) {
                builder.addAction(R.drawable.stop_icon_white_24dp,
                    context.getString(if (sharing) R.string.fw_notification_stop_all else R.string.stop),
                    PendingIntent.getBroadcast(context, FolderBridgeReceiver::class.hashCode(),
                        FolderBridgeReceiver.createIntent(), flags))
            }
            return builder.build()
        }
    }
}
