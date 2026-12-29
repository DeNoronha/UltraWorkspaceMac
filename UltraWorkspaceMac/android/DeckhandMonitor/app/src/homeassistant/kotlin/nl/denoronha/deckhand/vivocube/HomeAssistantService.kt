package nl.denoronha.deckhand.vivocube

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.util.Log
import com.ultrabar.plugin.PluginClient
import com.ultrabar.plugin.callback.CallResponder
import com.ultrabar.plugin.callback.PluginListener
import com.ultrabar.plugin.model.ActionSummary
import com.ultrabar.plugin.model.ActionsPayload
import com.ultrabar.plugin.model.CallPayload
import com.ultrabar.plugin.model.RegisterPayload
import nl.denoronha.deckhand.monitor.R

class HomeAssistantService : Service() {
    companion object {
        private const val TAG = "HomeAssistantService"
        private const val CHANNEL = "vivocube"
        private const val HOME_ASSISTANT_TOGGLE = "vivocube.home_assistant.toggle"
        private const val RELOAD_HOME_ASSISTANT = "reload-home-assistant"
        @Volatile private var running: HomeAssistantService? = null

        internal fun start(context: Context, reload: Boolean = false) {
            val intent = Intent(context, HomeAssistantService::class.java)
            if (reload) intent.action = RELOAD_HOME_ASSISTANT
            context.startForegroundService(intent)
        }

        internal fun dashboard(): HomeAssistantDashboard? = running?.homeAssistant?.dashboard

        internal fun toggleDashboard(targetId: String, turnOn: Boolean) {
            running?.homeAssistant?.toggleDashboard(targetId, turnOn)
        }

        internal fun refreshDashboard(targetId: String? = null) {
            running?.homeAssistant?.refreshDashboard(targetId)
        }
    }

    private lateinit var homeAssistant: HomeAssistantRuntime
    private lateinit var client: PluginClient

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val appName = getString(R.string.app_name)
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel(CHANNEL, appName, NotificationManager.IMPORTANCE_LOW))
        startForeground(1, Notification.Builder(this, CHANNEL)
            .setContentTitle(appName)
            .setContentText(getString(R.string.notification_text))
            .setSmallIcon(android.R.drawable.ic_menu_manage)
            .build())
        homeAssistant = HomeAssistantRuntime(applicationContext)
        client = PluginClient().apply {
            setRegisterConfig(RegisterPayload().apply {
                name = appName
                packageName = this@HomeAssistantService.packageName
                isConfig = false
            })
            setActionsConfig(ActionsPayload(listOf(ActionSummary().apply {
                actionId = HOME_ASSISTANT_TOGGLE
                name = "Toggle VivoCube light or switch"
                description = "Toggle the configured Home Assistant entity while its VivoCube card is visible."
            })))
            setPluginListener(Listener())
        }
        running = this
        client.startAsync().exceptionally {
            Log.w(TAG, "Could not start the launcher connection")
            null
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == RELOAD_HOME_ASSISTANT) homeAssistant.reload()
        return START_STICKY
    }

    override fun onDestroy() {
        running = null
        client.stop()
        homeAssistant.close()
        super.onDestroy()
    }

    private inner class Listener : PluginListener {
        override fun onCall(payload: CallPayload, responder: CallResponder) {
            if (payload.actionId != HOME_ASSISTANT_TOGGLE) {
                responder.sendError("UNKNOWN_ACTION", "No such VivoCube action", false, null)
                return
            }
            homeAssistant.toggle { accepted ->
                if (accepted) responder.sendSuccess(mapOf("accepted" to true))
                else responder.sendError("NOT_READY", "The Home Assistant VivoCube card is unavailable or inactive", false, null)
            }
        }
    }
}

class HomeAssistantStartupReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            HomeAssistantService.start(context)
        }
    }
}
