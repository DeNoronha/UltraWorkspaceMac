package nl.denoronha.deckhand.vivocube

import okhttp3.Call
import okhttp3.Dns
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.Proxy
import java.net.UnknownHostException
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

internal enum class HomeAssistantState {
    ON, OFF, UNAVAILABLE;

    companion object {
        fun from(value: String): HomeAssistantState = when (value) {
            "on" -> ON
            "off" -> OFF
            else -> UNAVAILABLE
        }
    }
}

internal data class HomeAssistantEntity(val id: String, val name: String, val state: HomeAssistantState)

internal class HomeAssistantConnection(
    baseUrl: String,
    token: String,
    allowInsecureHttp: Boolean,
    private val onStates: (HomeAssistantConnection, Map<String, HomeAssistantState>) -> Unit,
) : Closeable {
    companion object {
        private const val RECONCILE_MS = 300_000L
        private const val STATE_EVENT_MS = 250L
        private const val FIRST_RETRY_MS = 5_000L
        private const val COMMAND_CONFIRMATION_MS = 2_000L
        private const val SUBSCRIPTION_ID = 1
        private const val MAX_EVENT_CHARS = 1024 * 1024

        fun discover(baseUrl: String, token: String, allowInsecureHttp: Boolean): List<HomeAssistantEntity> =
            HomeAssistantHttp(baseUrl, token, allowInsecureHttp).use { it.discover() }
    }

    private val http = HomeAssistantHttp(baseUrl, token, allowInsecureHttp)
    private val worker = ScheduledThreadPoolExecutor(1) { task -> Thread(task, "Home Assistant") }
    private val closed = AtomicBoolean()
    @Volatile private var socket: WebSocket? = null
    @Volatile private var requestedIds = emptySet<String>()
    private var watchedIds = emptySet<String>()
    private val states = mutableMapOf<String, HomeAssistantState>()
    private val pendingRefresh = mutableSetOf<String>()
    private var retryMs = FIRST_RETRY_MS
    private var watchRevision = 0L
    private var subscribed = false

    init {
        worker.scheduleWithFixedDelay({
            reconcile(watchedIds)
        }, RECONCILE_MS, RECONCILE_MS, TimeUnit.MILLISECONDS)
    }

    fun watch(ids: Set<String>) {
        if (ids == requestedIds) return
        require(ids.all(homeAssistantEntityId::matches))
        val next = ids.toSet()
        requestedIds = next
        schedule {
            val added = next - watchedIds
            watchedIds = next
            states.keys.retainAll(next)
            if (next != requestedIds) return@schedule
            watchRevision++
            socket?.cancel()
            socket = null
            retryMs = FIRST_RETRY_MS
            connect()
            reconcile(added)
        }
    }

    fun refresh(ids: Set<String>) {
        if (ids.isNotEmpty()) schedule { requestRefresh(ids, 0) }
    }

    fun toggle(entityId: String, turnOn: Boolean?, onComplete: (Boolean) -> Unit): Boolean = schedule {
        val current = reconcile(entityId)
        if (current == HomeAssistantState.UNAVAILABLE || closed.get() || entityId !in requestedIds) {
            onComplete(false)
            return@schedule
        }
        val on = turnOn ?: (current == HomeAssistantState.OFF)
        val expected = if (on) HomeAssistantState.ON else HomeAssistantState.OFF
        if (current == expected) {
            onComplete(true)
            return@schedule
        }
        try {
            http.turn(entityId, on)
        } catch (_: IOException) {
            // A timed-out command may still have reached Home Assistant.
        }
        if (reconcile(entityId) == expected) {
            onComplete(true)
            return@schedule
        }
        val scheduled = schedule(COMMAND_CONFIRMATION_MS) {
            onComplete(reconcile(entityId) == expected)
        }
        if (!scheduled) onComplete(false)
    }

    private fun reconcile(entityId: String): HomeAssistantState =
        reconcile(setOf(entityId))[entityId] ?: HomeAssistantState.UNAVAILABLE

    private fun reconcile(ids: Set<String>): Map<String, HomeAssistantState> {
        val current = ids.intersect(requestedIds)
        if (current.isEmpty() || closed.get()) return emptyMap()
        val fresh = try {
            if (current.size == 1) {
                val id = current.first()
                mapOf(id to http.read(id))
            } else {
                http.read(current)
            }
        } catch (_: IOException) {
            current.associateWith { HomeAssistantState.UNAVAILABLE }
        }
        val changed = fresh.filter { (id, state) -> id in requestedIds && states[id] != state }
        if (changed.isNotEmpty() && !closed.get()) {
            states.putAll(changed)
            onStates(this, changed)
        }
        return fresh
    }

    private fun requestRefresh(ids: Set<String>, delayMs: Long) {
        val alreadyQueued = pendingRefresh.isNotEmpty()
        pendingRefresh.addAll(ids)
        if (!alreadyQueued) schedule(delayMs) {
            val refresh = pendingRefresh.toSet()
            pendingRefresh.clear()
            reconcile(refresh)
        }
    }

    private fun connect() {
        if (socket != null || closed.get() || watchedIds.isEmpty()) return
        subscribed = false
        val current = http.openSocket(object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (text.length > MAX_EVENT_CHARS) {
                    schedule { disconnect(webSocket) }
                    return
                }
                val message = try {
                    JSONObject(text)
                } catch (_: JSONException) {
                    return
                }
                schedule {
                    if (webSocket !== socket) return@schedule
                    when (message.optString("type")) {
                        "auth_required" -> http.authenticate(webSocket)
                        "auth_ok" -> {
                            val sent = webSocket.send(JSONObject().put("id", SUBSCRIPTION_ID)
                                .put("type", "subscribe_entities").put("entity_ids", JSONArray(watchedIds))
                                .toString())
                            if (!sent) disconnect(webSocket)
                        }
                        "auth_invalid" -> disconnect(webSocket, retry = false)
                        "result" -> if (message.optInt("id") == SUBSCRIPTION_ID) {
                            if (message.optBoolean("success")) {
                                subscribed = true
                                retryMs = FIRST_RETRY_MS
                                requestRefresh(watchedIds, STATE_EVENT_MS)
                            } else {
                                val error = message.optJSONObject("error")?.optString("code")
                                disconnect(webSocket, retry = error !in setOf(
                                    "unknown_command", "invalid_format", "not_supported", "not_allowed", "unauthorized",
                                ))
                            }
                        }
                        "event" -> if (message.optInt("id") == SUBSCRIPTION_ID) {
                            val changed = affectedIds(message.optJSONObject("event"))
                            if (changed.isNotEmpty()) requestRefresh(changed, STATE_EVENT_MS)
                        }
                    }
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                schedule { disconnect(webSocket) }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                schedule { disconnect(webSocket) }
            }
        })
        socket = current
        if (closed.get()) current.cancel()
        schedule(15_000) {
            if (!subscribed) disconnect(current)
        }
    }

    private fun affectedIds(event: JSONObject?): Set<String> {
        if (event == null) return emptySet()
        val added = event.optJSONObject("a")
        val changed = event.optJSONObject("c")
        val removed = event.optJSONArray("r")
        val removedIds = if (removed == null) emptySet() else (0 until removed.length()).map { removed.optString(it) }.toSet()
        return watchedIds.filterTo(mutableSetOf()) { id ->
            added?.has(id) == true ||
                changed?.optJSONObject(id)?.optJSONObject("+")?.has("s") == true ||
                id in removedIds
        }
    }

    private fun disconnect(source: WebSocket, retry: Boolean = true) {
        if (socket !== source) return
        socket = null
        subscribed = false
        source.cancel()
        requestRefresh(watchedIds, 0)
        if (retry) {
            val revision = watchRevision
            schedule(retryMs) {
                if (revision == watchRevision) connect()
            }
            retryMs = (retryMs * 2).coerceAtMost(RECONCILE_MS)
        }
    }

    private fun schedule(delayMs: Long = 0, action: () -> Unit): Boolean {
        if (closed.get()) return false
        return try {
            worker.schedule({ if (!closed.get()) action() }, delayMs, TimeUnit.MILLISECONDS)
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        socket?.cancel()
        worker.shutdownNow()
        http.close()
    }
}

internal val homeAssistantEntityId = Regex("(light|switch)\\.[a-z0-9_]+")

private val numericHost = Regex("[0-9.]+")

private class EntityDataTooLarge : IOException("Home Assistant returned too much entity data.")

private fun isLocal(address: InetAddress): Boolean {
    val bytes = address.address
    return address.isSiteLocalAddress || address.isLinkLocalAddress || address.isLoopbackAddress ||
        (bytes.size == 16 && (bytes[0].toInt() and 0xfe) == 0xfc)
}

internal fun normalizeHomeAssistantUrl(baseUrl: String, allowInsecureHttp: Boolean): HttpUrl {
    val value = baseUrl.trim()
    val authority = value.substringAfter("://").substringBefore('/')
    require((value.startsWith("https://", ignoreCase = true) || value.startsWith("http://", ignoreCase = true)) &&
        !value.contains('\\') && !value.any { it.isWhitespace() || it.isISOControl() } &&
        authority.isNotEmpty() && '@' !in authority) {
        "Enter a Home Assistant URL without credentials."
    }
    val url = value.toHttpUrlOrNull()
    require(url != null && url.username.isEmpty() && url.password.isEmpty() && url.query == null && url.fragment == null) {
        "Enter the Home Assistant base URL."
    }
    require(url.isHttps || allowInsecureHttp) { "Enable local HTTP or use HTTPS." }
    if (!url.isHttps && (':' in url.host || numericHost.matches(url.host))) {
        val address = try {
            InetAddress.getByName(url.host)
        } catch (_: UnknownHostException) {
            throw IllegalArgumentException("Enter a valid local Home Assistant address.")
        }
        require(isLocal(address)) { "Home Assistant HTTP requires a local address." }
    }
    return url.newBuilder().encodedPath(url.encodedPath.trimEnd('/').ifEmpty { "/" }).build()
}

internal fun normalizeHomeAssistantToken(token: String): String = token.trim().also { value ->
    require(value.length in 1..4096 && value.all { it in '!'..'~' }) {
        "Enter a valid Home Assistant access token."
    }
}

private class HomeAssistantHttp(baseUrl: String, token: String, allowInsecureHttp: Boolean) : Closeable {
    private companion object {
        val JSON = "application/json".toMediaType()
        const val ENTITY_LIMIT = 128L * 1024
        const val CATALOG_LIMIT = 8L * 1024 * 1024
        val FALLBACK_BUDGET_NS = TimeUnit.SECONDS.toNanos(10)
        val FALLBACK_REQUEST_NS = TimeUnit.SECONDS.toNanos(2)
    }

    private val base = normalizeHomeAssistantUrl(baseUrl, allowInsecureHttp)
    private val secret = normalizeHomeAssistantToken(token)

    private val client = OkHttpClient.Builder()
        .callTimeout(10, TimeUnit.SECONDS)
        .pingInterval(30, TimeUnit.SECONDS)
        .retryOnConnectionFailure(false)
        .followRedirects(false)
        .apply {
            if (!base.isHttps) {
                proxy(Proxy.NO_PROXY)
                dns(object : Dns {
                    override fun lookup(hostname: String): List<InetAddress> =
                        Dns.SYSTEM.lookup(hostname).filter(::isLocal).ifEmpty {
                            throw UnknownHostException("Home Assistant HTTP requires a local address.")
                        }
                })
            }
        }
        .build()

    private val activeCall = AtomicReference<Call?>()
    private val closed = AtomicBoolean()

    fun openSocket(listener: WebSocketListener): WebSocket =
        client.newWebSocket(Request.Builder().url(base.addPathSegments("api/websocket")).build(), listener)

    fun authenticate(socket: WebSocket) {
        socket.send(JSONObject().put("type", "auth").put("access_token", secret).toString())
    }

    fun read(entityId: String, timeoutNanos: Long? = null): HomeAssistantState = parseJson {
        execute(request("api/states/$entityId").build(), timeoutNanos) {
            if (it.code == 404) return@execute HomeAssistantState.UNAVAILABLE
            HomeAssistantState.from(JSONObject(json(it, ENTITY_LIMIT)).getString("state"))
        }
    }

    fun read(ids: Set<String>): Map<String, HomeAssistantState> {
        val found: Map<String, HomeAssistantState> = try {
            catalog { entries ->
                buildMap {
                    for (i in 0 until entries.length()) {
                        val entry = entries.optJSONObject(i) ?: continue
                        val id = entry.optString("entity_id")
                        if (id in ids) put(id, HomeAssistantState.from(entry.optString("state")))
                    }
                }
            }
        } catch (_: EntityDataTooLarge) {
            val deadline = System.nanoTime() + FALLBACK_BUDGET_NS
            return ids.associateWith { id ->
                val remaining = deadline - System.nanoTime()
                if (remaining <= 0 || closed.get()) {
                    HomeAssistantState.UNAVAILABLE
                } else {
                    try {
                        read(id, minOf(remaining, FALLBACK_REQUEST_NS))
                    } catch (_: IOException) {
                        HomeAssistantState.UNAVAILABLE
                    }
                }
            }
        }
        return ids.associateWith { found[it] ?: HomeAssistantState.UNAVAILABLE }
    }

    fun discover(): List<HomeAssistantEntity> = catalog { entities ->
        buildList {
            for (i in 0 until entities.length()) {
                val entity = entities.optJSONObject(i) ?: continue
                val id = entity.optString("entity_id")
                if (!homeAssistantEntityId.matches(id)) continue
                val name = entity.optJSONObject("attributes")?.optString("friendly_name").orEmpty().ifBlank { id }
                add(HomeAssistantEntity(id, name, HomeAssistantState.from(entity.optString("state"))))
            }
        }.sortedWith(compareBy({ it.name.lowercase() }, { it.id }))
    }

    private fun <T> catalog(read: (JSONArray) -> T): T = parseJson {
        execute(request("api/states").build()) { response ->
            read(JSONArray(json(response, CATALOG_LIMIT)))
        }
    }

    fun turn(entityId: String, on: Boolean) {
        val domain = entityId.substringBefore('.')
        val service = if (on) "turn_on" else "turn_off"
        val payload = JSONObject().put("entity_id", entityId).toString().toRequestBody(JSON)
        val body = object : RequestBody() {
            override fun contentType() = payload.contentType()
            override fun contentLength() = payload.contentLength()
            override fun writeTo(sink: BufferedSink) = payload.writeTo(sink)
            override fun isOneShot() = true
        }
        execute(request("api/services/$domain/$service").post(body).build(), read = ::checkStatus)
    }

    private fun request(path: String) = Request.Builder()
        .url(base.addPathSegments(path))
        .header("Authorization", "Bearer $secret")
        .header("Accept", "application/json")

    private fun HttpUrl.addPathSegments(path: String) = newBuilder().addPathSegments(path).build()

    private fun <T> execute(request: Request, timeoutNanos: Long? = null, read: (Response) -> T): T {
        val call = client.newCall(request)
        if (timeoutNanos != null) call.timeout().timeout(timeoutNanos, TimeUnit.NANOSECONDS)
        activeCall.set(call)
        if (closed.get()) call.cancel()
        try {
            return call.execute().use(read)
        } finally {
            activeCall.compareAndSet(call, null)
        }
    }

    private fun checkStatus(response: Response) {
        if (!response.isSuccessful) {
            throw IOException(when (response.code) {
                401, 403 -> "Home Assistant rejected the token or permissions."
                else -> "Home Assistant returned HTTP ${response.code}."
            })
        }
    }

    private fun json(response: Response, byteLimit: Long): String {
        checkStatus(response)
        val body = response.body ?: throw IOException("Home Assistant returned an empty response.")
        if (body.contentLength() > byteLimit) throw EntityDataTooLarge()
        val source = body.source()
        if (source.request(byteLimit + 1)) throw EntityDataTooLarge()
        return source.readUtf8()
    }

    private fun <T> parseJson(read: () -> T): T = try {
        read()
    } catch (_: JSONException) {
        throw IOException("Home Assistant returned invalid entity data.")
    }

    override fun close() {
        closed.set(true)
        activeCall.getAndSet(null)?.cancel()
        client.dispatcher.cancelAll()
        client.connectionPool.evictAll()
        client.dispatcher.executorService.shutdown()
    }
}
