package nl.denoronha.deckhand.vivocube

import android.content.Context
import android.os.SystemClock
import java.io.Closeable
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

internal class HomeAssistantCubeRuntime(private val context: Context) : Closeable {
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private var installation: Installation? = null
    private var connection: HomeAssistantConnection? = null
    private var control: HomeAssistantCubeBarControl? = null
    private var state = HomeAssistantState.UNAVAILABLE
    private var lastCheck = -1_000L
    private var nextCheck: ScheduledFuture<*>? = null
    @Volatile var configuredCubeReachable: Boolean? = null
        private set

    init {
        reload()
        worker.scheduleWithFixedDelay({ reconcile() }, 3, 3, TimeUnit.SECONDS)
    }

    fun reload() = execute {
        val next = runCatching {
            HomeAssistantCubeProvisioning.load(context)?.takeIf { it.optBoolean("enabled") }?.let {
                Installation(
                    it.getString("baseURL"), it.getString("token"), it.getString("entityID"),
                    it.optBoolean("allowLocalHTTP"), it.getInt("coreBarPort"),
                    it.getString("coreBarToken"), it.getString("coreBarCertPin"),
                    it.getString("serial"), it.getInt("layer")
                )
            }
        }.getOrNull()
        if (next == installation) return@execute
        connection?.close()
        connection = null
        control = null
        installation = next
        state = HomeAssistantState.UNAVAILABLE
        configuredCubeReachable = null
        if (next == null) return@execute
        control = HomeAssistantCubeBarControl("127.0.0.1", next.barToken, next.barPin, next.barPort)
        connection = HomeAssistantConnection(next.baseURL, next.token, next.entityID, next.allowLocalHTTP) { update ->
            execute updateState@{
                if (installation !== next) return@updateState
                state = update
                scheduleCheck()
            }
        }.also { it.start() }
    }

    fun toggle(complete: (Boolean) -> Unit) = execute {
        val current = installation
        val accepted = current != null && control?.isActive(current.serial, current.layer, current.widgets) == true &&
            connection?.toggle() == true
        complete(accepted)
    }

    private fun reconcile() {
        val current = installation ?: return
        if (SystemClock.elapsedRealtime() - lastCheck < 800L) {
            scheduleCheck()
            return
        }
        val widget = when (state) {
            HomeAssistantState.ON -> 300 + current.layer
            HomeAssistantState.OFF -> 200 + current.layer
            HomeAssistantState.UNAVAILABLE -> 400 + current.layer
        }
        configuredCubeReachable = control?.reconcile(current.serial, current.layer, widget, current.widgets)
        lastCheck = SystemClock.elapsedRealtime()
    }

    private fun scheduleCheck() {
        if (nextCheck != null || worker.isShutdown) return
        val delay = (lastCheck + 800L - SystemClock.elapsedRealtime()).coerceAtLeast(0L)
        nextCheck = try {
            worker.schedule({
                nextCheck = null
                reconcile()
            }, delay, TimeUnit.MILLISECONDS)
        } catch (_: RejectedExecutionException) {
            null
        }
    }

    private fun execute(action: () -> Unit) {
        try { worker.execute(action) } catch (_: RejectedExecutionException) {}
    }

    override fun close() {
        execute { connection?.close(); installation = null }
        worker.shutdown()
    }

    private data class Installation(
        val baseURL: String, val token: String, val entityID: String, val allowLocalHTTP: Boolean,
        val barPort: Int, val barToken: String, val barPin: String,
        val serial: String, val layer: Int
    ) {
        val widgets = setOf(200 + layer, 300 + layer, 400 + layer)
    }
}
