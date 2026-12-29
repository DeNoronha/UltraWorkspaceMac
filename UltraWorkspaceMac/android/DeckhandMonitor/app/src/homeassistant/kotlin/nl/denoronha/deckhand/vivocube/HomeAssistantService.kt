package nl.denoronha.deckhand.vivocube

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.IBinder
import nl.denoronha.deckhand.monitor.R

class HomeAssistantService : Service() {
    companion object {
        private const val CHANNEL = "vivocube"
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
        running = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == RELOAD_HOME_ASSISTANT) homeAssistant.reload()
        return START_STICKY
    }

    override fun onDestroy() {
        running = null
        homeAssistant.close()
        super.onDestroy()
    }

}

class HomeAssistantStartupReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            HomeAssistantService.start(context)
        }
    }
}
