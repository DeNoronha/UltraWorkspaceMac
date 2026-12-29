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
    private val entityId: String,
    allowInsecureHttp: Boolean,
    private val onState: (HomeAssistantState) -> Unit,
) : Closeable {
    companion object {
        private const val RECONCILE_MS = 300_000L
        private const val STATE_EVENT_MS = 250L
        private const val FIRST_RETRY_MS = 5_000L
        private const val SUBSCRIPTION_ID = 1
        private const val MAX_EVENT_CHARS = 128 * 1024

        fun discover(baseUrl: String, token: String, allowInsecureHttp: Boolean): List<HomeAssistantEntity> =
            HomeAssistantHttp(baseUrl, token, allowInsecureHttp).use { it.discover() }
    }

    init {
        require(homeAssistantEntityId.matches(entityId)) { "Select a Home Assistant light or switch." }
    }

    private val http = HomeAssistantHttp(baseUrl, token, allowInsecureHttp)
    private val worker = ScheduledThreadPoolExecutor(1) { task -> Thread(task, "Home Assistant card") }
    private val started = AtomicBoolean()
    private val closed = AtomicBoolean()
    private val refreshQueued = AtomicBoolean()
    private val toggleQueued = AtomicBoolean()
    @Volatile private var socket: WebSocket? = null
    private var lastState: HomeAssistantState? = null
    private var retryMs = FIRST_RETRY_MS
    private var subscribed = false

    fun start() {
        if (!started.compareAndSet(false, true)) return
        schedule {
            connect()
            reconcile()
            if (!closed.get()) {
                try {
                    worker.scheduleWithFixedDelay(::reconcile, RECONCILE_MS, RECONCILE_MS, TimeUnit.MILLISECONDS)
                } catch (_: RejectedExecutionException) {
                    // The card was closed during its first read.
                }
            }
        }
    }

    fun refresh() = requestRefresh(0)

    fun toggle(): Boolean {
        if (!started.get() || !toggleQueued.compareAndSet(false, true)) return false
        if (schedule {
            try {
                val current = reconcile()
                if (current != HomeAssistantState.UNAVAILABLE && !closed.get()) {
                    try {
                        http.turn(entityId, on = current == HomeAssistantState.OFF)
                    } catch (_: IOException) {
                        // A timed-out command may still have reached Home Assistant.
                    }
                    val confirmed = reconcile()
                    if (confirmed == current || confirmed == HomeAssistantState.UNAVAILABLE) schedule(2_000) {
                        if (lastState == confirmed) reconcile()
                    }
                }
            } finally {
                toggleQueued.set(false)
            }
        }) return true
        toggleQueued.set(false)
        return false
    }

    private fun reconcile(): HomeAssistantState {
        if (closed.get()) return HomeAssistantState.UNAVAILABLE
        val state = try {
            http.read(entityId)
        } catch (_: IOException) {
            HomeAssistantState.UNAVAILABLE
        }
        if (state != lastState && !closed.get()) {
            lastState = state
            onState(state)
        }
        return state
    }

    private fun requestRefresh(delayMs: Long) {
        if (!started.get() || !refreshQueued.compareAndSet(false, true)) return
        if (!schedule(delayMs) {
            refreshQueued.set(false)
            reconcile()
        }) refreshQueued.set(false)
    }

    private fun connect() {
        if (socket != null || closed.get()) return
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
                when (message.optString("type")) {
                    "auth_required" -> schedule {
                        if (webSocket === socket) http.authenticate(webSocket)
                    }
                    "auth_ok" -> schedule {
                        if (webSocket !== socket) return@schedule
                        val sent = webSocket.send(JSONObject().put("id", SUBSCRIPTION_ID)
                            .put("type", "subscribe_entities").put("entity_ids", JSONArray().put(entityId))
                            .toString())
                        if (!sent) disconnect(webSocket)
                    }
                    "auth_invalid" -> schedule { disconnect(webSocket, retry = false) }
                    "result" -> if (message.optInt("id") == SUBSCRIPTION_ID) schedule {
                        if (webSocket !== socket) return@schedule
                        if (message.optBoolean("success")) {
                            subscribed = true
                            retryMs = FIRST_RETRY_MS
                            requestRefresh(0)
                        } else {
                            val error = message.optJSONObject("error")?.optString("code")
                            disconnect(webSocket, retry = error !in setOf(
                                "unknown_command", "invalid_format", "not_supported", "not_allowed", "unauthorized",
                            ))
                        }
                    }
                    "event" -> if (webSocket === socket && message.optInt("id") == SUBSCRIPTION_ID &&
                        affectsState(message.optJSONObject("event"))) requestRefresh(STATE_EVENT_MS)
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

    private fun affectsState(event: JSONObject?): Boolean {
        if (event == null) return false
        if (event.optJSONObject("a")?.has(entityId) == true) return true
        if (event.optJSONObject("c")?.optJSONObject(entityId)?.optJSONObject("+")?.has("s") == true) return true
        val removed = event.optJSONArray("r") ?: return false
        return (0 until removed.length()).any { removed.optString(it) == entityId }
    }

    private fun disconnect(source: WebSocket, retry: Boolean = true) {
        if (socket !== source) return
        socket = null
        subscribed = false
        source.cancel()
        requestRefresh(0)
        if (retry) {
            schedule(retryMs, ::connect)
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

    fun read(entityId: String): HomeAssistantState = parseJson {
        execute(request("api/states/$entityId").build()) {
            if (it.code == 404) return@execute HomeAssistantState.UNAVAILABLE
            HomeAssistantState.from(JSONObject(json(it, ENTITY_LIMIT)).getString("state"))
        }
    }

    fun discover(): List<HomeAssistantEntity> = parseJson {
        execute(request("api/states").build()) { response ->
            val entities = JSONArray(json(response, CATALOG_LIMIT))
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
        execute(request("api/services/$domain/$service").post(body).build(), ::checkStatus)
    }

    private fun request(path: String) = Request.Builder()
        .url(base.addPathSegments(path))
        .header("Authorization", "Bearer $secret")
        .header("Accept", "application/json")

    private fun HttpUrl.addPathSegments(path: String) = newBuilder().addPathSegments(path).build()

    private fun <T> execute(request: Request, read: (Response) -> T): T {
        val call = client.newCall(request)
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
        val source = response.body?.source() ?: throw IOException("Home Assistant returned an empty response.")
        if (source.request(byteLimit + 1)) throw IOException("Home Assistant returned too much entity data.")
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
