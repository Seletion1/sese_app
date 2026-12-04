package com.sesetech.sese_ride

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * Handles background notification actions (e.g. "Reject" on an incoming call
 * banner) without launching MainActivity.
 */
class CallActionReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != ACTION_REJECT_CALL) return

        val callId = intent.getStringExtra(MainActivity.EXTRA_CALL_ID)?.trim().orEmpty()
        val notificationId = intent.getIntExtra(
            EXTRA_NOTIFICATION_ID,
            SeseFirebaseMessagingService.CALL_NOTIFICATION_ID_BASE,
        )

        val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        mgr?.cancel(notificationId)

        if (callId.isEmpty()) return

        val pendingResult = goAsync()
        try {
            // Avoid initializing native FirebaseFirestore directly (which would race
            // with FlutterFirebaseFirestorePlugin.setFirestoreSettings() on next app open).
            // Invoke the authenticated `terminateCall` Cloud Function over HTTPS instead.
            val authClass = Class.forName("com.google.firebase.auth.FirebaseAuth")
            val auth = authClass.getMethod("getInstance").invoke(null)
            val currentUser = authClass.getMethod("getCurrentUser").invoke(auth)
            if (currentUser == null) {
                pendingResult.finish()
                return
            }
            val tokenTask = currentUser.javaClass
                .getMethod("getIdToken", Boolean::class.javaPrimitiveType)
                .invoke(currentUser, false)
            val listenerClass = Class.forName("com.google.android.gms.tasks.OnCompleteListener")
            val proxy = java.lang.reflect.Proxy.newProxyInstance(
                context.classLoader,
                arrayOf(listenerClass),
            ) { _, _, args ->
                val taskObj = args?.firstOrNull()
                val isSuccessful = (taskObj?.javaClass?.getMethod("isSuccessful")?.invoke(taskObj) as? Boolean) == true
                val tokenResult = if (isSuccessful) taskObj?.javaClass?.getMethod("getResult")?.invoke(taskObj) else null
                val idToken = tokenResult?.javaClass?.getMethod("getToken")?.invoke(tokenResult) as? String
                if (idToken.isNullOrBlank()) {
                    pendingResult.finish()
                    return@newProxyInstance null
                }
                Thread {
                    var conn: java.net.HttpURLConnection? = null
                    try {
                        val url = java.net.URL("https://us-central1-sese-ride.cloudfunctions.net/terminateCall")
                        conn = (url.openConnection() as java.net.HttpURLConnection).apply {
                            requestMethod = "POST"
                            connectTimeout = 8000
                            readTimeout = 8000
                            doOutput = true
                            setRequestProperty("Content-Type", "application/json; charset=utf-8")
                            setRequestProperty("Authorization", "Bearer $idToken")
                        }
                        val escapedCallId = callId.replace("\\", "\\\\").replace("\"", "\\\"")
                        val body = "{\"data\":{\"callId\":\"$escapedCallId\",\"status\":\"rejected\",\"reason\":\"declined_from_notification\"}}"
                        conn.outputStream.use { os ->
                            os.write(body.toByteArray(Charsets.UTF_8))
                        }
                        conn.responseCode
                    } catch (e: Exception) {
                        Log.w(TAG, "Failed to reject call $callId via HTTPS: ${e.message}")
                    } finally {
                        conn?.disconnect()
                        pendingResult.finish()
                    }
                }.start()
                null
            }
            tokenTask.javaClass
                .getMethod("addOnCompleteListener", listenerClass)
                .invoke(tokenTask, proxy)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to reject call $callId from notification: ${e.message}")
            pendingResult.finish()
        }
    }

    companion object {
        private const val TAG = "CallActionReceiver"
        const val ACTION_REJECT_CALL = "com.sesetech.sese_ride.ACTION_REJECT_CALL"
        const val EXTRA_NOTIFICATION_ID = "sese_call_notification_id"
    }
}
