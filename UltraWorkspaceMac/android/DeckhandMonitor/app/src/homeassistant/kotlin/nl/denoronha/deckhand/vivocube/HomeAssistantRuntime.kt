package nl.denoronha.deckhand.vivocube

import android.content.Context
import android.os.SystemClock
import java.io.Closeable
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

internal data class HomeAssistantDashboard(
    val configured: Boolean,
    val tiles: List<HomeAssistantDashboardTile> = emptyList(),
)

internal data class HomeAssistantDashboardTile(
    val target: HomeAssistantTarget,
    val state: HomeAssistantState? = null,
    val toggling: Boolean = false,
    val toggleFailed: Boolean = false,
)

internal class HomeAssistantRuntime(private val context: Context) : Closeable {
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private var credentials: HomeAssistantCredentials? = null
    private var dashboardSelection = emptyList<HomeAssistantTarget>()
    private var connection: HomeAssistantConnection? = null
    private val subscriptions = mutableMapOf<String, Subscription>()
    @Volatile var dashboard: HomeAssistantDashboard? = null
        private set
    init {
        reload()
    }

    fun reload() = execute {
        val config = runCatching { HomeAssistantProvisioning.load(context) }
            .getOrDefault(HomeAssistantConfiguration())
        if (config.credentials != credentials) {
            connection?.close()
            connection = null
            subscriptions.clear()
            credentials = config.credentials
        }
        dashboardSelection = config.dashboard
        val watched = dashboardSelection.mapTo(hashSetOf()) { it.id }
        subscriptions.keys.retainAll(watched)
        if (watched.isEmpty()) {
            connection?.close()
            connection = null
        } else {
            config.credentials?.let { settings ->
                for (id in watched) subscriptions.getOrPut(id) { Subscription(id) }
                val active = connection ?: connect(settings).also { connection = it }
                active.watch(watched)
            }
        }
        publishDashboard()
    }

    private fun connect(settings: HomeAssistantCredentials): HomeAssistantConnection =
        HomeAssistantConnection(settings.url, settings.token, settings.allowLocalHTTP) { source, updates ->
            execute {
                if (connection === source) {
                    for ((id, state) in updates) {
                        val watch = subscriptions[id] ?: continue
                        watch.state = state
                        watch.toggleFailed = false
                    }
                    publishDashboard()
                }
            }
        }

    fun toggleDashboard(targetId: String, turnOn: Boolean) = execute {
        if (dashboardSelection.none { it.id == targetId }) return@execute
        val watch = subscriptions[targetId] ?: return@execute
        if (watch.state == HomeAssistantState.ON || watch.state == HomeAssistantState.OFF) watch.toggle(turnOn)
    }

    fun refreshDashboard(targetId: String? = null) = execute {
        val ids = if (targetId == null) dashboardSelection.map { it.id }
            else dashboardSelection.filter { it.id == targetId }.map { it.id }
        connection?.refresh(ids.toSet())
    }

    private fun publishDashboard() {
        dashboard = HomeAssistantDashboard(credentials != null, dashboardSelection.map { target ->
            val watch = subscriptions[target.id]
            HomeAssistantDashboardTile(target, watch?.state, watch?.toggling ?: false, watch?.toggleFailed ?: false)
        })
    }

    private fun execute(action: () -> Unit) {
        try { worker.execute(action) } catch (_: RejectedExecutionException) {}
    }

    override fun close() {
        execute {
            connection?.close()
            connection = null
            subscriptions.clear()
        }
        worker.shutdown()
    }

    private inner class Subscription(private val entityId: String) {
        var state: HomeAssistantState? = null
        var toggling = false
            private set
        var toggleFailed = false
        private var lastToggle = -500L

        fun canToggle(): Boolean = !toggling && SystemClock.elapsedRealtime() - lastToggle >= 500L

        fun toggle(turnOn: Boolean? = null): Boolean {
            val active = connection ?: return false
            if (!canToggle()) return false
            if (!active.toggle(entityId, turnOn) { success ->
                    execute {
                        if (connection === active && subscriptions[entityId] === this) {
                            toggling = false
                            toggleFailed = !success
                            publishDashboard()
                        }
                    }
                }) return false
            lastToggle = SystemClock.elapsedRealtime()
            toggling = true
            toggleFailed = false
            publishDashboard()
            return true
        }
    }
}
