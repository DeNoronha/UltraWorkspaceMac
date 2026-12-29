package nl.denoronha.deckhand.vivocube

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import com.ultrabar.plugin.PluginClient
import com.ultrabar.plugin.callback.CallResponder
import com.ultrabar.plugin.callback.PluginListener
import com.ultrabar.plugin.model.ActionSummary
import com.ultrabar.plugin.model.ActionsPayload
import com.ultrabar.plugin.model.CallPayload
import com.ultrabar.plugin.model.ModuleType
import com.ultrabar.plugin.model.RegisterPayload
import com.ultrabar.plugin.model.RegisterResultPayload
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

class VivoCubePluginService : Service() {
    internal data class Status(
        val launcherConnected: Boolean = false,
        // The SDK reports modules visible to the launcher, which may omit paired cubes.
        val vivoCubeDetected: Boolean? = null,
        val configuredCubeReachable: Boolean? = null,
        val wiredTapListening: Boolean? = null,
    )

    companion object {
        private const val TAG = "DeckhandVivoCube"
        private const val CHANNEL = "vivocube"
        private const val HOME_ASSISTANT_TOGGLE = "vivocube.home_assistant.toggle"
        private const val RELOAD_HOME_ASSISTANT = "reload-home-assistant"
        private const val SDK_PROBE_INTERVAL_SECONDS = 15L
        private const val SDK_PROBE_MIN_MS = 2_000L
        @Volatile private var running: VivoCubePluginService? = null

        internal fun start(context: Context, reload: Boolean = false) {
            val intent = Intent(context, VivoCubePluginService::class.java)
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

        internal fun status(): Status {
            val service = running ?: return Status()
            service.queueProbe()
            return service.status.copy(
                configuredCubeReachable = service.homeAssistant.configuredCubeReachable,
                wiredTapListening = service.homeAssistant.wiredTapListening,
            )
        }
    }

    private val sdkWorker = Executors.newSingleThreadScheduledExecutor()
    private val probeQueued = AtomicBoolean()
    private lateinit var homeAssistant: HomeAssistantCubeRuntime
    private lateinit var client: PluginClient
    private var everRegistered = false
    private var lastProbeStarted = -SDK_PROBE_MIN_MS
    @Volatile private var status = Status()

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
        homeAssistant = HomeAssistantCubeRuntime(applicationContext)
        client = PluginClient().apply {
            setRegisterConfig(RegisterPayload().apply {
                name = appName
                packageName = this@VivoCubePluginService.packageName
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
        sdkWorker.scheduleWithFixedDelay(::probe, SDK_PROBE_INTERVAL_SECONDS, SDK_PROBE_INTERVAL_SECONDS, TimeUnit.SECONDS)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == RELOAD_HOME_ASSISTANT) homeAssistant.reload()
        queueProbe()
        return START_STICKY
    }

    override fun onDestroy() {
        running = null
        sdkWorker.shutdownNow()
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

        override fun onRegisterSuccess(payload: RegisterResultPayload) = onSdkWorker {
            everRegistered = true
            status = Status(launcherConnected = true)
            lastProbeStarted = -SDK_PROBE_MIN_MS
            probe()
        }

        override fun onRegisterFailed(t: Throwable) = onSdkWorker {
            status = Status()
        }
    }

    private fun queueProbe() {
        if (!probeQueued.compareAndSet(false, true)) return
        onSdkWorker {
            try {
                probe()
            } finally {
                probeQueued.set(false)
            }
        }
    }

    private fun probe() {
        val now = SystemClock.elapsedRealtime()
        if (!everRegistered || now - lastProbeStarted < SDK_PROBE_MIN_MS) return
        lastProbeStarted = now
        status = try {
            val reply = client.queryModules().get(4L, TimeUnit.SECONDS)
            Status(
                launcherConnected = reply != null,
                vivoCubeDetected = reply?.takeIf { it.succeeded() }?.modules
                    ?.any { it.module == ModuleType.VIVO_CUBE && it.online },
            )
        } catch (_: Exception) {
            Status()
        }
    }

    private fun onSdkWorker(task: () -> Unit) {
        try {
            sdkWorker.execute(task)
        } catch (_: RejectedExecutionException) {
            // The service is shutting down.
        }
    }
}

class VivoCubeStartupReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            VivoCubePluginService.start(context)
        }
    }
}
