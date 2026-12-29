package nl.denoronha.deckhand.monitor.onbar

import android.content.Context
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors

internal class ServerStatsRuntime(private val context: Context) {
    companion object {
        private val workers = Executors.newFixedThreadPool(4)
    }

    private class Poll(val source: JSONObject) {
        val interval = if (source.getString("provider") == "beszel") 60_000L else 10_000L
        var result: JSONObject? = null
        var auth = false
        var failed = false
        var inFlight = false
        var due = 0L
    }

    private val polls = LinkedHashMap<String, Poll>()
    private var revision = -1L
    private val setupCode by lazy { ServerStatsStore.setupCode(context) }

    @Synchronized
    fun snapshot(): JSONObject {
        val config = try { ServerStatsStore.config(context) } catch (_: Exception) {
            return JSONObject().put("machines", JSONArray()).put("error", "Server Stats settings could not be read.")
        }
        val nextRevision = config.getLong("revision")
        if (nextRevision != revision) {
            val saved = config.objects("sources").associate { source ->
                val id = source.getString("id")
                id to (polls[id]?.takeIf { it.source.toString() == source.toString() } ?: Poll(source))
            }
            polls.clear()
            polls.putAll(saved)
            revision = nextRevision
        }
        val now = SystemClock.elapsedRealtime()
        val machines = polls.values.map { poll ->
            if (!poll.inFlight && now >= poll.due) fetch(poll)
            machine(poll)
        }
        return JSONObject().put("machines", JSONArray(machines)).put("setupCode", setupCode)
    }

    private fun fetch(poll: Poll) {
        poll.inFlight = true
        workers.execute {
            try {
                val result = ServerStatsProviders.sample(poll.source)
                if (!result.has("observedAt")) result.put("observedAt", System.currentTimeMillis())
                synchronized(this) {
                    applyStorageIssues(result, poll.result)
                    poll.result = result
                    poll.auth = false
                    poll.failed = result.optBoolean("offline")
                    poll.due = SystemClock.elapsedRealtime() + poll.interval
                    poll.inFlight = false
                }
            } catch (error: Exception) {
                synchronized(this) {
                    poll.auth = error is SecurityException
                    poll.failed = true
                    poll.due = SystemClock.elapsedRealtime() + if (poll.auth) 300_000L else poll.interval
                    poll.inFlight = false
                }
            }
        }
    }

    private fun applyStorageIssues(result: JSONObject, previous: JSONObject?) {
        val issues = result.objects("storageIssues").associateBy { it.getString("kind").lowercase() }
        if (issues.isEmpty()) return
        val priorRows = previous?.objects("storage")?.associateBy { it.getString("id") }.orEmpty()
        for (row in result.objects("storage")) {
            val id = row.getString("id")
            val group = if (id.startsWith("fs:")) "mount" else id.substringBefore(':')
            val issue = issues[group] ?: continue
            row.put("kind", issue.getString("kind")).put("issue", issue.getString("reason"))
            priorRows[id]?.let { row.put("name", it.getString("name")) }
        }
    }

    private fun machine(poll: Poll): JSONObject {
        val result = poll.result
        val observation = result?.optLong("observedAt") ?: 0L
        val age = (System.currentTimeMillis() - observation).coerceAtLeast(0)
        val state = when {
            poll.auth -> "auth"
            result == null && poll.failed -> "offline"
            result == null -> "connecting"
            result.optBoolean("offline") -> "offline"
            age > poll.interval * 5 -> "offline"
            age > poll.interval * 2 || poll.failed -> "stale"
            else -> "online"
        }
        val reading = result.takeIf { state == "online" || state == "stale" }
        val machine = JSONObject().put("id", poll.source.getString("id"))
            .put("name", poll.source.getString("name")).put("provider", poll.source.getString("provider"))
            .put("state", state)
        if (observation > 0) machine.put("observedAt", observation)
        for (metric in listOf("cpu", "ram", "cpuTemp", "gpuTemp")) {
            machine.put(metric, reading?.opt(metric) ?: JSONObject.NULL)
        }
        val selected = poll.source.strings("storageIds")
        val byId = result?.objects("storage")?.associateBy { it.getString("id") }.orEmpty()
        val storage = selected.map { id ->
            val known = byId[id]
            if (known != null && reading != null) known else JSONObject().put("id", id)
                .put("name", known?.optString("name") ?: id.substringAfter(':'))
                .put("kind", known?.optString("kind") ?: id.substringBefore(':'))
        }
        return machine.put("storage", JSONArray(storage))
    }
}
