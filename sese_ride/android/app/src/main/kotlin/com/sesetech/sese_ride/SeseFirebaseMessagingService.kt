package com.sesetech.sese_ride

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingService

/**
 * High-priority FCM data-message handler for incoming driver orders.
 *
 * Subclasses [FlutterFirebaseMessagingService] so Flutter's background handler
 * still operates normally while native Android immediately posts a
 * `setFullScreenIntent` notification on `incoming_orders_fullscreen` even when
 * the app is killed or the screen is locked.
 */
class SeseFirebaseMessagingService : FlutterFirebaseMessagingService() {

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        val data = remoteMessage.data
        val type = (data["type"] ?: "").trim()

        if (INCOMING_ORDER_TYPES.contains(type)) {
            handleIncomingOrderDataPush(data, type)
        } else if (INCOMING_CALL_TYPES.contains(type)) {
            val handledNatively = handleIncomingCallDataPush(data)
            if (handledNatively) return
        } else if (CALL_END_TYPES.contains(type)) {
            handleCallEndedPush(data)
            return
        }

        super.onMessageReceived(remoteMessage)
    }

    private fun handleIncomingOrderDataPush(data: Map<String, String>, type: String) {
        val orderId = (data["orderId"] ?: data["tripId"] ?: "").trim()
        if (orderId.isEmpty()) return

        // Reject expired offers so stale pushes never wake the driver
        val expiresAtMs = (data["expiresAtMs"] ?: data["pingExpiresAt"] ?: "").toLongOrNull()
        if (expiresAtMs != null && expiresAtMs > 0L && System.currentTimeMillis() > expiresAtMs) {
            Log.d(TAG, "Ignoring expired incoming order push: $orderId")
            return
        }

        // Verify local session belongs to an active online driver
        val prefs = getSharedPreferences(SeseLocationForegroundService.PREFS_NAME, Context.MODE_PRIVATE)
        val isDriverOnline = prefs.getBoolean(SeseLocationForegroundService.KEY_IS_ONLINE, false)
        val localUid = prefs.getString(SeseLocationForegroundService.KEY_DRIVER_UID, "")?.trim().orEmpty()
        if (!isDriverOnline || localUid.isEmpty()) {
            Log.d(TAG, "Ignoring incoming order push: driver offline or unauthenticated locally.")
            return
        }

        val targetDriverId = (data["targetDriverId"] ?: "").trim()
        if (targetDriverId.isNotEmpty() && targetDriverId != localUid) {
            Log.w(TAG, "Ignoring incoming order push: targetDriverId mismatch.")
            return
        }

        val title = (data["title"] ?: "New Ride Request").trim().ifEmpty { "New Ride Request" }
        val body = (data["body"] ?: "Tap to view pickup & fare details").trim().ifEmpty {
            "Tap to view pickup & fare details"
        }

        postFullScreenOrderNotification(orderId, type, title, body)
    }

    private fun postFullScreenOrderNotification(
        orderId: String,
        type: String,
        title: String,
        body: String,
    ) {
        val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val notificationId = NOTIFICATION_ID_BASE + (orderId.hashCode() and 0x0FFF)

        val prefs = getSharedPreferences(SeseLocationForegroundService.PREFS_NAME, Context.MODE_PRIVATE)
        val prefForeground = prefs.getBoolean(FloatingBubbleService.KEY_APP_IN_FOREGROUND, false)
        val inForeground = prefForeground && isProcessInForeground()
        val hasOverlay = Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this)

        // Record Android-native handling in FlutterSharedPreferences so the Dart
        // background isolate avoids posting a duplicate notification banner.
        getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .edit()
            .putString("flutter.native_handled_order_id", orderId)
            .putLong("flutter.native_handled_order_ts", System.currentTimeMillis())
            .putBoolean("flutter.native_overlay_granted", hasOverlay)
            .apply()

        // 1. App already in foreground: in-app listener displays IncomingOfferSheet directly.
        //    Do not stack an OS notification banner over the active UI.
        if (inForeground) {
            mgr.cancel(notificationId)
            return
        }

        val wakeIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra(MainActivity.EXTRA_WAKE_ORDER_ID, orderId)
            putExtra(MainActivity.EXTRA_WAKE_TYPE, type)
        }

        // 2. Outside app with overlay permission: launch MainActivity cleanly so the
        //    driver sees the custom offer overlay UI directly without a competing banner.
        if (hasOverlay) {
            try {
                FloatingBubbleService.hide(applicationContext)
                startActivity(wakeIntent)
                mgr.cancel(notificationId)
                return
            } catch (e: Exception) {
                Log.w(TAG, "Overlay order wake startActivity failed; falling back to notification: ${e.message}")
            }
        }

        // 3. Fallback (overlay denied or background activity launch blocked): post ONE
        //    standard high-priority notification for this order.
        ensureIncomingOrderChannel(mgr)
        val pendingIntent = PendingIntent.getActivity(
            this,
            orderId.hashCode(),
            wakeIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val canFullScreen = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            mgr.canUseFullScreenIntent()
        } else {
            true
        }

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setTimeoutAfter(45_000L)
            .setContentIntent(pendingIntent)

        if (canFullScreen) {
            builder.setFullScreenIntent(pendingIntent, true)
        }

        mgr.notify(notificationId, builder.build())
    }

    private fun isProcessInForeground(): Boolean {
        return try {
            val am = getSystemService(Context.ACTIVITY_SERVICE) as? android.app.ActivityManager
                ?: return false
            val procs = am.runningAppProcesses ?: return false
            procs.any {
                it.processName == packageName &&
                    it.importance == android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun ensureIncomingOrderChannel(mgr: NotificationManager) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (mgr.getNotificationChannel(CHANNEL_ID) != null) return
            val soundUri = Uri.parse("android.resource://$packageName/raw/sese_alert_chime")
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Incoming Orders (Full-Screen)",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "High-priority incoming trip and delivery requests."
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 500, 250, 500)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                setSound(soundUri, attrs)
            }
            mgr.createNotificationChannel(channel)
        }
    }

    private fun handleIncomingCallDataPush(data: Map<String, String>): Boolean {
        val callId = (data["callId"] ?: "").trim()
        if (callId.isEmpty()) return true

        // Ignore expired ringing notifications if expiresAtMs was supplied.
        val expiresAtMs = (data["expiresAtMs"] ?: "").toLongOrNull()
        if (expiresAtMs != null && expiresAtMs > 0L && System.currentTimeMillis() > expiresAtMs) {
            return true
        }

        val now = System.currentTimeMillis()
        synchronized(recentCallTimestamps) {
            val lastSeen = recentCallTimestamps[callId]
            if (lastSeen != null && (now - lastSeen) < CALL_DEDUP_WINDOW_MS) {
                Log.d(TAG, "Ignoring duplicate incoming call push: $callId")
                return true
            }
            if (recentCallTimestamps.size >= 64) {
                val oldestKey = recentCallTimestamps.keys.firstOrNull()
                if (oldestKey != null) recentCallTimestamps.remove(oldestKey)
            }
            recentCallTimestamps[callId] = now
        }

        val callerId = (data["callerId"] ?: "").trim()
        val callerName = (data["callerName"] ?: "Incoming Call").trim().ifEmpty { "Incoming Call" }
        val callerAvatar = (data["callerAvatar"] ?: "").trim()

        val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return true
        val notificationId = CALL_NOTIFICATION_ID_BASE + (callId.hashCode() and 0x0FFF)

        val prefs = getSharedPreferences(SeseLocationForegroundService.PREFS_NAME, Context.MODE_PRIVATE)
        val prefForeground = prefs.getBoolean(FloatingBubbleService.KEY_APP_IN_FOREGROUND, false)
        val inForeground = prefForeground && isProcessInForeground()
        val hasOverlay = Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this)

        // 1. App already in foreground: cancel any OS banner, and return false so
        //    super.onMessageReceived forwards the data message to Flutter's
        //    onMessage stream as an instant fallback for IncomingCallOverlay.
        if (inForeground) {
            mgr.cancel(notificationId)
            return false
        }

        val openCallIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra(MainActivity.EXTRA_CALL_ID, callId)
            putExtra(MainActivity.EXTRA_CALL_ACTION, "open")
            putExtra(MainActivity.EXTRA_CALLER_ID, callerId)
            putExtra(MainActivity.EXTRA_CALLER_NAME, callerName)
            putExtra(MainActivity.EXTRA_CALLER_AVATAR, callerAvatar)
            putExtra(CallActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
        }

        // 2. Outside app with overlay permission: present the app's unified call UI
        //    directly without posting a competing Accept/Reject OS notification banner.
        if (hasOverlay) {
            try {
                FloatingBubbleService.hide(applicationContext)
                startActivity(openCallIntent)
                mgr.cancel(notificationId)
                return true
            } catch (e: Exception) {
                Log.w(TAG, "Overlay call wake startActivity failed; falling back to notification: ${e.message}")
            }
        }

        // 3. Fallback when overlay cannot be surfaced: single standard call notification.
        ensureIncomingCallChannel(mgr)
        val bodyPendingIntent = PendingIntent.getActivity(
            this,
            ("call_open_$callId").hashCode(),
            openCallIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val acceptIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            putExtra(MainActivity.EXTRA_CALL_ID, callId)
            putExtra(MainActivity.EXTRA_CALL_ACTION, "accept")
            putExtra(MainActivity.EXTRA_CALLER_ID, callerId)
            putExtra(MainActivity.EXTRA_CALLER_NAME, callerName)
            putExtra(MainActivity.EXTRA_CALLER_AVATAR, callerAvatar)
            putExtra(CallActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
        }
        val acceptPendingIntent = PendingIntent.getActivity(
            this,
            ("call_accept_$callId").hashCode(),
            acceptIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val rejectIntent = Intent(this, CallActionReceiver::class.java).apply {
            action = CallActionReceiver.ACTION_REJECT_CALL
            putExtra(MainActivity.EXTRA_CALL_ID, callId)
            putExtra(CallActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
        }
        val rejectPendingIntent = PendingIntent.getBroadcast(
            this,
            ("call_reject_$callId").hashCode(),
            rejectIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = NotificationCompat.Builder(this, CALL_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(callerName)
            .setContentText("Incoming audio call...")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setTimeoutAfter(40_000L)
            .setContentIntent(bodyPendingIntent)
            .addAction(0, "Accept", acceptPendingIntent)
            .addAction(0, "Reject", rejectPendingIntent)

        mgr.notify(notificationId, builder.build())
        return true
    }

    private fun handleCallEndedPush(data: Map<String, String>) {
        val callId = (data["callId"] ?: "").trim()
        if (callId.isEmpty()) return
        synchronized(recentCallTimestamps) {
            recentCallTimestamps.remove(callId)
        }
        val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val notificationId = CALL_NOTIFICATION_ID_BASE + (callId.hashCode() and 0x0FFF)
        mgr.cancel(notificationId)
        mgr.cancel(888001)
    }

    private fun ensureIncomingCallChannel(mgr: NotificationManager) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (mgr.getNotificationChannel(CALL_CHANNEL_ID) != null) return
            val soundUri = Uri.parse("android.resource://$packageName/raw/sese_alert_chime")
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val channel = NotificationChannel(
                CALL_CHANNEL_ID,
                "Incoming Calls",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "High-priority incoming voice call alerts with Accept and Reject actions."
                enableVibration(true)
                vibrationPattern = longArrayOf(0, 1000, 500, 1000, 500, 1000)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                setSound(soundUri, attrs)
            }
            mgr.createNotificationChannel(channel)
        }
    }

    companion object {
        private const val TAG = "SeseFcmService"
        const val CHANNEL_ID = "incoming_orders_fullscreen"
        const val CALL_CHANNEL_ID = "sese_incoming_calls_v1"
        private const val NOTIFICATION_ID_BASE = 52000
        const val CALL_NOTIFICATION_ID_BASE = 62000
        private const val CALL_DEDUP_WINDOW_MS = 15_000L
        private val recentCallTimestamps = LinkedHashMap<String, Long>()

        private val INCOMING_ORDER_TYPES = setOf(
            "incoming_order",
            "new_trip_offer",
            "trip_offer",
            "direct_ping",
            "tier_ping",
            "marketplace_broadcast",
        )

        private val INCOMING_CALL_TYPES = setOf(
            "incoming_call",
            "call",
            "voip_call",
        )

        private val CALL_END_TYPES = setOf(
            "call_ended",
            "call_cancelled",
            "call_missed",
        )
    }
}
