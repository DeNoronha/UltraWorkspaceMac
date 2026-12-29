package nl.denoronha.deckhand.vivocube

import android.content.Context
import android.os.SystemClock
import org.json.JSONObject
import java.io.Closeable
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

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

internal class HomeAssistantCubeRuntime(private val context: Context) : Closeable {
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private var credentials: HomeAssistantCredentials? = null
    private var cube: CubeInstallation? = null
    private var dashboardSelection = emptyList<HomeAssistantTarget>()
    private var connection: HomeAssistantConnection? = null
    private val subscriptions = mutableMapOf<String, Subscription>()
    private var control: HomeAssistantCubeBarControl? = null
    private var reader: VivoCubeCanReader? = null
    private val tapQueued = AtomicBoolean()
    private var lastCheck = -1_000L
    private var nextCheck: ScheduledFuture<*>? = null
    @Volatile var dashboard: HomeAssistantDashboard? = null
        private set
    @Volatile var configuredCubeReachable: Boolean? = null
        private set
    @Volatile var wiredTapListening: Boolean? = null
        private set

    init {
        reload()
        worker.scheduleWithFixedDelay(::reconcile, 3, 3, TimeUnit.SECONDS)
    }

    fun reload() = execute {
        val config = runCatching { HomeAssistantCubeProvisioning.load(context) }
            .getOrDefault(HomeAssistantConfiguration())
        val nextCube = config.cube?.let { runCatching { CubeInstallation.from(it) }.getOrNull() }
        if (config.credentials != credentials) {
            connection?.close()
            connection = null
            subscriptions.clear()
            credentials = config.credentials
        }
        if (nextCube != cube) updateCube(nextCube)
        dashboardSelection = dashboardTargets(config.dashboard, cube?.target)
        val watched = dashboardSelection.mapTo(mutableSetOf()) { it.id }
        cube?.target?.id?.let(watched::add)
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
        if (cube != null) scheduleCheck()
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
                    if (cube?.target?.id?.let(updates::containsKey) == true) scheduleCheck()
                }
            }
        }

    private fun updateCube(next: CubeInstallation?) {
        reader?.close()
        reader = null
        control = null
        cube = next
        configuredCubeReachable = null
        wiredTapListening = null
        if (next == null) return

        control = HomeAssistantCubeBarControl("127.0.0.1", next.barToken, next.barPin, next.barPort)
        next.wiredNode?.let { node ->
            val decoder = VivoCubeCanTapDecoder(node, next.widgets.all)
            val wire = VivoCubeCanReader frame@{ canId, data, elapsedMillis ->
                val widget = decoder.receive(canId, data, elapsedMillis) ?: return@frame
                if (!tapQueued.compareAndSet(false, true)) return@frame
                execute {
                    try {
                        if (cube === next && SystemClock.elapsedRealtime() - elapsedMillis <= 1_000) {
                            toggleActive(next, setOf(widget))
                        }
                    } finally {
                        tapQueued.set(false)
                    }
                }
            }
            reader = wire
            wiredTapListening = wire.start()
        }
    }

    fun toggle(complete: (Boolean) -> Unit) = execute {
        val current = cube
        complete(current != null && toggleActive(current, current.widgets.all))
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

    private fun toggleActive(current: CubeInstallation, widgets: Set<Int>): Boolean {
        val watch = subscriptions[current.target.id] ?: return false
        if (!watch.canToggle()) return false
        if (control?.isActive(current.serial, current.layer, widgets) != true) return false
        return watch.toggle()
    }

    private fun publishDashboard() {
        dashboard = HomeAssistantDashboard(credentials != null, dashboardSelection.map { target ->
            val watch = subscriptions[target.id]
            HomeAssistantDashboardTile(target, watch?.state, watch?.toggling ?: false, watch?.toggleFailed ?: false)
        })
    }

    private fun reconcile() {
        val current = cube ?: return
        if (SystemClock.elapsedRealtime() - lastCheck < 800L) {
            scheduleCheck()
            return
        }
        val state = subscriptions[current.target.id]?.state ?: HomeAssistantState.UNAVAILABLE
        wiredTapListening = reader?.start()
        configuredCubeReachable = control?.reconcile(current.serial, current.layer, current.widgets[state], current.widgets.all)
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
        execute {
            reader?.close()
            connection?.close()
            connection = null
            subscriptions.clear()
            cube = null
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

    private data class CubeInstallation(
        val target: HomeAssistantTarget, val barPort: Int, val barToken: String, val barPin: String,
        val serial: String, val layer: Int, val widgets: HomeAssistantCubeWidgets, val wiredNode: Int?,
    ) {
        companion object {
            fun from(json: JSONObject): CubeInstallation {
                val layer = json.getInt("layer")
                return CubeInstallation(
                    HomeAssistantCubeProvisioning.target(json), json.getInt("coreBarPort"),
                    json.getString("coreBarToken"), json.getString("coreBarCertPin"),
                    json.getString("serial"), layer,
                    json.optJSONObject("widgets")?.let(HomeAssistantCubeWidgets::from) ?: HomeAssistantCubeWidgets.legacy(layer),
                    json.optInt("wiredNode", -1).takeIf { it in 1..1022 },
                )
            }
        }
    }
}

internal data class HomeAssistantCubeWidgets(val off: Int, val on: Int, val unavailable: Int) {
    val all = setOf(off, on, unavailable)

    operator fun get(state: HomeAssistantState): Int = when (state) {
        HomeAssistantState.OFF -> off
        HomeAssistantState.ON -> on
        HomeAssistantState.UNAVAILABLE -> unavailable
    }

    fun toJSON(): JSONObject = JSONObject().put("off", off).put("on", on).put("unavailable", unavailable)

    companion object {
        fun from(json: JSONObject): HomeAssistantCubeWidgets {
            val off = json.get("off")
            val on = json.get("on")
            val unavailable = json.get("unavailable")
            require(off is Int && on is Int && unavailable is Int)
            return HomeAssistantCubeWidgets(off, on, unavailable)
        }

        fun legacy(layer: Int) = HomeAssistantCubeWidgets(200 + layer, 300 + layer, 400 + layer)
    }
}
