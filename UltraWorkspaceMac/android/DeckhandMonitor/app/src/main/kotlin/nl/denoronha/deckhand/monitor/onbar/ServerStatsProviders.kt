package nl.denoronha.deckhand.monitor.onbar

import okhttp3.Credentials
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.Buffer
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener
import java.io.Closeable
import java.io.IOException
import java.time.Instant
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

internal object ServerStatsProviders {
    private const val MAX_RESPONSE_BYTES = 2_000_000L
    private const val GIB_BYTES = 1_073_741_824.0
    private const val TRUENAS_EVENT = "reporting.realtime"
    private val json = "application/json".toMediaType()
    private val cpuLabel = Regex("cpu|core|package|tctl|tdie|soc", RegexOption.IGNORE_CASE)
    private val gpuLabel = Regex("gpu|graphics|geforce|nvidia|radeon|i915|amdgpu", RegexOption.IGNORE_CASE)
    private val http = OkHttpClient.Builder()
        .connectTimeout(4, TimeUnit.SECONDS)
        .readTimeout(5, TimeUnit.SECONDS)
        .callTimeout(7, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .build()
    private val sockets = http.newBuilder().callTimeout(0, TimeUnit.SECONDS).build()

    fun inspect(source: JSONObject): JSONObject = when (source.optString("provider")) {
        "beszel" -> beszel(source, true)
        "glances" -> glances(source, true)
        "truenas" -> trueNas(source, true)
        else -> throw IllegalArgumentException("Choose a supported provider.")
    }

    fun sample(source: JSONObject): JSONObject = when (source.optString("provider")) {
        "beszel" -> beszel(source, false)
        "glances" -> glances(source, false)
        "truenas" -> trueNas(source, false)
        else -> throw IllegalArgumentException("Choose a supported provider.")
    }

    private fun endpoint(source: JSONObject): HttpUrl {
        val raw = source.optString("url").trim()
        val url = raw.toHttpUrlOrNull() ?: throw IllegalArgumentException("Enter an HTTP or HTTPS server address.")
        require(url.username.isEmpty() && url.password.isEmpty() && url.query == null && url.fragment == null) {
            "Enter the server address separately from its credentials."
        }
        if (source.optString("username").isNotEmpty() || source.optString("secret").isNotEmpty()) {
            require(url.isHttps) { "Use HTTPS for a source with credentials." }
        }
        return url.newBuilder().encodedPath(url.encodedPath.trimEnd('/').ifEmpty { "/" }).build()
    }

    private fun read(
        url: HttpUrl,
        authorization: String? = null,
        body: JSONObject? = null,
        allowMissing: Boolean = false,
        login: Boolean = false,
    ): Any? {
        val request = Request.Builder().url(url).header("Accept", "application/json")
        if (authorization != null) request.header("Authorization", authorization)
        if (body != null) request.post(body.toString().toRequestBody(json))
        return http.newCall(request.build()).execute().use { response ->
            when {
                response.code in listOf(401, 403) || (login && response.code == 400) ->
                    throw SecurityException("The server rejected the credentials or permissions.")
                allowMissing && response.code in listOf(404, 405, 501) -> null
                !response.isSuccessful -> throw IOException("The server returned HTTP ${response.code}.")
                else -> {
                    val responseBody = response.body ?: throw IOException("The server sent an empty response.")
                    val buffer = Buffer()
                    val input = responseBody.source()
                    while (buffer.size <= MAX_RESPONSE_BYTES) {
                        val wanted = minOf(16_384L, MAX_RESPONSE_BYTES + 1 - buffer.size)
                        if (input.read(buffer, wanted) == -1L) break
                    }
                    if (buffer.size > MAX_RESPONSE_BYTES) throw IOException("The server response is too large.")
                    JSONTokener(buffer.readUtf8()).nextValue()
                }
            }
        }
    }

    private fun beszel(source: JSONObject, discover: Boolean): JSONObject {
        val base = endpoint(source)
        require(base.isHttps && source.optString("username").isNotBlank() && source.optString("secret").isNotEmpty()) {
            "Beszel needs an HTTPS hub address and account credentials."
        }
        val login = JSONObject()
            .put("identity", source.optString("username"))
            .put("password", source.optString("secret"))
        val token = (read(base.path("api", "collections", "users", "auth-with-password"), body = login, login = true) as? JSONObject)
            ?.optString("token").orEmpty()
        if (token.isEmpty()) throw SecurityException("The Beszel hub did not authenticate the account.")

        val machineId = source.optString("machineId")
        val machines = if (discover) discoverBeszelSystems(base, token) else emptyList()
        if (machineId.isEmpty()) {
            if (discover) return discovery(machines)
            throw IllegalArgumentException("Select a Beszel machine.")
        }
        require(machineId.matches(Regex("[A-Za-z0-9]{1,64}"))) { "Select a valid Beszel machine." }

        val system = read(base.path("api", "collections", "systems", "records", machineId), token) as? JSONObject
            ?: throw IOException("The Beszel hub did not return the selected machine.")
        if (!discover && system.optString("status") != "up") throw IOException("The Beszel machine is offline.")
        val latestUrl = base.path("api", "collections", "system_stats", "records")
            .newBuilder().addQueryParameter("filter", "system = '$machineId' && type = '1m'")
            .addQueryParameter("sort", "-created").addQueryParameter("perPage", "1").build()
        val latest = (read(latestUrl, token) as? JSONObject)?.optJSONArray("items")?.optJSONObject(0)
        val stats = latest?.optJSONObject("stats")
        val info = system.optJSONObject("info")
        val temperatures = stats?.optJSONObject("t").entries()
            .mapNotNull { (id, value) -> (value as? Number)?.toDouble()?.takeIf(Double::isFinite)?.let { Sensor(id, id, it) } }
        val gpuNames = stats?.optJSONObject("g").entries()
            .mapNotNull { (_, value) -> (value as? JSONObject)?.optString("n") }
            .toSet()
        val (gpu, cpu) = temperatures.partition { it.name in gpuNames || gpuLabel.containsMatchIn(it.name) }
        val storage = buildList {
            val rootPct = stats.number("dp") ?: info.number("dp")
            val rootBytes = stats.gib("d")
            if (rootPct != null || rootBytes != null) {
                add(storageRow("root", info?.optString("rdn").orEmpty().ifBlank { "System" }, "Disk", rootPct, rootBytes))
            }
            stats?.optJSONObject("efs").entries().forEach { (name, value) ->
                val fs = value as? JSONObject ?: return@forEach
                add(storageRow("fs:$name", name, "Disk", ratio(fs.number("du"), fs.number("d")), fs.gib("d")))
            }
            stats?.optJSONObject("z").entries().forEach { (name, value) ->
                val pool = value as? JSONObject ?: return@forEach
                add(storageRow("pool:$name", pool.optString("n").ifBlank { name }, "Pool",
                    ratio(pool.number("du"), pool.number("d")), pool.gib("d")))
            }
        }
        return if (discover) {
            discovery(machines, storage, cpu, gpu)
        } else {
            reading(
                source, stats.number("cpu") ?: info.number("cpu"), stats.number("mp") ?: info.number("mp"),
                chooseSensor(source, "cpuSensor", cpu) { cpuLabel.containsMatchIn(it.name) },
                chooseSensor(source, "gpuSensor", gpu) { true },
                storage, pocketBaseTime(latest?.optString("created")) ?: pocketBaseTime(system.optString("updated")),
            )
        }
    }

    private fun discoverBeszelSystems(base: HttpUrl, token: String): List<JSONObject> {
        val machines = mutableListOf<JSONObject>()
        for (page in 1..10) {
            val url = base.path("api", "collections", "systems", "records").newBuilder()
                .addQueryParameter("perPage", "100").addQueryParameter("page", page.toString())
                .addQueryParameter("fields", "id,name").build()
            val response = read(url, token) as? JSONObject ?: throw IOException("The Beszel hub did not return its systems.")
            machines += response.optJSONArray("items").objects().mapNotNull { record ->
                val id = record.optString("id")
                if (id.isEmpty()) null else choice(id, record.optString("name").ifBlank { id })
            }
            if (page >= response.optInt("totalPages", 1)) break
        }
        return machines
    }

    private fun glances(source: JSONObject, discover: Boolean): JSONObject {
        val base = endpoint(source)
        val auth = source.optString("username").takeIf { it.isNotEmpty() }?.let {
            Credentials.basic(it, source.optString("secret"))
        }
        val configuredVersion = base.pathSegments.lastOrNull()?.takeIf { it == "4" || it == "5" }
            ?.takeIf { base.pathSegments.dropLast(1).lastOrNull() == "api" }
        val versions = when {
            configuredVersion != null -> listOf(base)
            else -> listOf(base.path("api", "5"), base.path("api", "4"))
        }
        val (api, quicklook) = versions.firstNotNullOfOrNull { version ->
            (read(version.path("quicklook"), auth, allowMissing = true) as? JSONObject)?.let { version to it }
        } ?: throw IOException("The server did not provide a Glances v4 or v5 quicklook response.")
        if (quicklook.number("cpu") == null && quicklook.number("mem") == null) {
            throw IOException("Glances did not provide CPU or RAM readings.")
        }
        fun optionalPlugin(name: String): Any? = try {
            read(api.path(name), auth, allowMissing = true)
        } catch (_: IOException) {
            null
        } catch (_: SecurityException) {
            null
        } catch (_: JSONException) {
            null
        }
        val thermalSensors = pluginRows(optionalPlugin("sensors")).mapNotNull { row ->
            val label = row.optString("label")
            val value = row.number("value")
            val unit = row.optString("unit").trim().removePrefix("°").uppercase()
            if (label.isEmpty() || value == null || (unit != "C" && unit != "F")) null
            else Sensor("sensor:$label", label, if (unit == "F") (value - 32) * 5 / 9 else value)
        }
        val (gpuSensors, cpu) = thermalSensors.partition { gpuLabel.containsMatchIn(it.name) }
        val gpuDevices = pluginRows(optionalPlugin("gpu")).mapNotNull { row ->
            val id = row.optString("gpu_id").ifBlank { row.optString("name") }
            val temp = row.number("temperature")
            if (id.isEmpty() || temp == null) null else Sensor("gpu:$id", row.optString("name").ifBlank { id }, temp)
        }
        val gpu = gpuDevices + gpuSensors
        val needsStorage = discover || selectedStorage(source).isNotEmpty()
        val filesystems = if (needsStorage) optionalPlugin("fs") else null
        val storage = pluginRows(filesystems).mapNotNull { row ->
            val mount = row.optString("mnt_point")
            if (mount.isEmpty()) null else storageRow("fs:$mount", mount, "Mount",
                row.number("percent") ?: ratio(row.number("used"), row.number("size")), row.number("size")?.toLong())
        }
        val result = if (discover) {
            val system = optionalPlugin("system") as? JSONObject
            discovery(listOf(choice("host", system?.optString("hostname").orEmpty().ifBlank { base.host })), storage, cpu, gpu)
        } else {
            reading(
                source, quicklook.number("cpu"), quicklook.number("mem"),
                chooseSensor(source, "cpuSensor", cpu) { cpuLabel.containsMatchIn(it.name) },
                chooseSensor(source, "gpuSensor", gpu) { true },
                storage, System.currentTimeMillis() - ((quicklook.number("time_since_update") ?: 0.0) * 1000).toLong(),
            )
        }
        if (needsStorage && filesystems == null) {
            result.put("storageIssues", JSONArray().put(JSONObject().put("kind", "Mount").put("reason", "unavailable")))
        }
        return result
    }

    private fun trueNas(source: JSONObject, discover: Boolean): JSONObject {
        val base = endpoint(source)
        require(base.isHttps && source.optString("username").isNotBlank() && source.optString("secret").isNotEmpty()) {
            "TrueNAS needs an HTTPS address, username and API key."
        }
        val api = if (base.pathSegments.takeLast(2) == listOf("api", "current")) base else base.path("api", "current")
        return TrueNasRpc(api).use { rpc ->
            val credentials = JSONObject()
                .put("mechanism", "API_KEY_PLAIN")
                .put("username", source.optString("username"))
                .put("api_key", source.optString("secret"))
                .put("login_options", JSONObject().put("user_info", false))
            val login = try {
                rpc.call("auth.login_ex", JSONArray().put(credentials)) as? JSONObject
            } catch (error: RpcError) {
                throw SecurityException("TrueNAS rejected the account or API key.", error)
            }
            if (login?.optString("response_type") != "SUCCESS") {
                throw SecurityException("TrueNAS rejected the account or API key.")
            }
            rpc.call("core.subscribe", JSONArray().put("$TRUENAS_EVENT:{\"interval\":2}"))
            val selected = selectedStorage(source)
            val storageIssues = JSONArray()
            val storage = buildList {
                if (discover || selected.any { it.startsWith("pool:") }) {
                    val pools = rpc.storage("pool.query", "Pool", storageIssues)
                    pools.objects().forEach { pool ->
                        val id = pool.optString("guid")
                        if (id.isNotEmpty()) add(storageRow("pool:$id", pool.optString("name").ifBlank { id }, "Pool",
                            ratio(pool.number("allocated"), pool.number("size")), pool.number("size")?.toLong()))
                    }
                }
                if (discover || selected.any { it.startsWith("disk:") }) {
                    val disks = rpc.storage("disk.query", "Disk", storageIssues)
                    disks.objects().forEach { disk ->
                        val id = disk.optString("identifier")
                        if (id.isNotEmpty()) add(storageRow("disk:$id", disk.optString("name").ifBlank { id },
                            "Disk", null, disk.number("size")?.toLong()))
                    }
                }
            }
            val sample = rpc.realtime()
            val cores = sample.optJSONObject("cpu")
            val sensors = cores.entries().mapNotNull { (id, value) ->
                (value as? JSONObject).number("temp")?.let { Sensor(id, if (id == "cpu") "CPU" else id, it) }
            }
            val result = if (discover) {
                discovery(listOf(choice("host", base.host)), storage, sensors)
            } else {
                val memory = sample.optJSONObject("memory")
                val total = memory.number("physical_memory_total")
                val ram = memory.number("physical_memory_available")?.let { available ->
                    total?.let { ratio(it - available, it) }
                }
                reading(source, cores?.optJSONObject("cpu").number("usage"), ram,
                    chooseSensor(source, "cpuSensor", sensors) { true }, null, storage, System.currentTimeMillis())
            }
            if (storageIssues.length() > 0) result.put("storageIssues", storageIssues)
            result
        }
    }

    private class RpcError(error: JSONObject?) : IOException("TrueNAS did not complete the requested data operation.") {
        val permissionDenied = error?.let {
            val details = it.optJSONObject("data")
            details?.optString("errname") in listOf("EACCES", "EPERM") ||
                details?.optInt("error") in listOf(13, 1) ||
                it.optString("message").trim().lowercase() in listOf("access denied", "permission denied")
        } ?: false
    }
    private class TrueNasRpc(url: HttpUrl) : Closeable {
        private val messages = ArrayBlockingQueue<Any>(32)
        private val disconnected = Any()
        private var nextId = 0
        private var sample: JSONObject? = null
        private val socket = sockets.newWebSocket(Request.Builder().url(url).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (text.length > MAX_RESPONSE_BYTES || !messages.offer(text)) {
                    webSocket.cancel()
                    messages.clear()
                    messages.offer(disconnected)
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                messages.offer(disconnected)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                messages.offer(disconnected)
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                messages.offer(disconnected)
                webSocket.close(1000, null)
            }
        })

        fun call(method: String, params: JSONArray = JSONArray()): Any? {
            val id = ++nextId
            val request = JSONObject().put("jsonrpc", "2.0").put("id", id).put("method", method).put("params", params)
            if (!socket.send(request.toString())) throw IOException("TrueNAS connection closed.")
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(6)
            while (true) {
                val message = receive(deadline)
                if (message.optInt("id", -1) == id) {
                    if (message.has("error")) throw RpcError(message.optJSONObject("error"))
                    return message.opt("result")
                }
            }
        }

        fun realtime(): JSONObject {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(6)
            while (sample == null) receive(deadline)
            return checkNotNull(sample)
        }

        fun storage(method: String, kind: String, issues: JSONArray): JSONArray? {
            val reason = try {
                val result = call(method)
                if (result is JSONArray) return result
                "unavailable"
            } catch (error: RpcError) {
                if (error.permissionDenied) "denied" else "unavailable"
            } catch (_: IOException) {
                "unavailable"
            }
            issues.put(JSONObject().put("kind", kind).put("reason", reason))
            return null
        }

        private fun receive(deadline: Long): JSONObject {
            val remaining = deadline - System.nanoTime()
            if (remaining <= 0) throw IOException("TrueNAS did not respond in time.")
            val raw = messages.poll(remaining, TimeUnit.NANOSECONDS)
            if (raw == null) throw IOException("TrueNAS did not respond in time.")
            if (raw === disconnected) throw IOException("Could not connect to the TrueNAS WebSocket.")
            val message = JSONObject(raw as String)
            val event = message.optJSONObject("params")
            if (message.optString("method") == "collection_update" &&
                event?.optString("collection")?.substringBefore(':') == TRUENAS_EVENT) {
                event.optJSONObject("fields")?.let { sample = it }
            }
            return message
        }

        override fun close() {
            socket.close(1000, null)
        }
    }

    private data class Sensor(val id: String, val name: String, val value: Double)

    private fun chooseSensor(source: JSONObject, key: String, options: List<Sensor>, default: (Sensor) -> Boolean): Double? {
        val selected = source.optString(key)
        return if (selected.isNotEmpty()) options.firstOrNull { it.id == selected }?.value
        else options.filter(default).maxOfOrNull { it.value }
    }

    private fun discovery(
        machines: List<JSONObject>, storage: List<JSONObject> = emptyList(),
        cpu: List<Sensor> = emptyList(), gpu: List<Sensor> = emptyList(),
    ) = JSONObject()
        .put("machines", JSONArray(machines))
        .put("storage", JSONArray(storage))
        .put("cpuSensors", JSONArray(cpu.distinctBy { it.id }.map { choice(it.id, it.name) }))
        .put("gpuSensors", JSONArray(gpu.distinctBy { it.id }.map { choice(it.id, it.name) }))

    private fun reading(
        source: JSONObject, cpu: Double?, ram: Double?, cpuTemp: Double?, gpuTemp: Double?,
        storage: List<JSONObject>, observedAt: Long?,
    ): JSONObject {
        val found = storage.associateBy { it.optString("id") }
        val rows = selectedStorage(source).map { id -> found[id] ?: storageRow(id, id.substringAfter(':'), "", null, null) }
        return JSONObject()
            .put("cpu", percent(cpu) ?: JSONObject.NULL)
            .put("ram", percent(ram) ?: JSONObject.NULL)
            .put("cpuTemp", cpuTemp ?: JSONObject.NULL)
            .put("gpuTemp", gpuTemp ?: JSONObject.NULL)
            .put("storage", JSONArray(rows))
            .put("observedAt", observedAt ?: System.currentTimeMillis())
    }

    private fun selectedStorage(source: JSONObject): List<String> {
        val values = source.optJSONArray("storageIds") ?: return emptyList()
        return (0 until values.length()).mapNotNull { (values.opt(it) as? String)?.takeIf(String::isNotEmpty) }.distinct()
    }

    private fun choice(id: String, name: String) = JSONObject().put("id", id).put("name", name)

    private fun storageRow(id: String, name: String, kind: String, used: Double?, bytes: Long?) = choice(id, name)
        .put("kind", kind)
        .put("usedPercent", percent(used) ?: JSONObject.NULL)
        .put("capacityBytes", bytes?.takeIf { it > 0 } ?: JSONObject.NULL)

    private fun ratio(used: Double?, total: Double?): Double? =
        if (used != null && total != null && total > 0) used * 100 / total else null

    private fun percent(value: Double?): Double? = value?.takeIf(Double::isFinite)?.coerceIn(0.0, 100.0)

    private fun JSONObject?.number(key: String): Double? = when (val number = this?.opt(key)) {
        is Number -> number.toDouble().takeIf(Double::isFinite)
        is String -> number.toDoubleOrNull()?.takeIf(Double::isFinite)
        else -> null
    }

    private fun JSONObject?.gib(key: String): Long? = number(key)?.times(GIB_BYTES)?.toLong()

    private fun JSONObject?.entries(): List<Pair<String, Any?>> =
        this?.let { obj -> obj.keys().asSequence().sorted().map { it to obj.opt(it) }.toList() }.orEmpty()

    private fun JSONArray?.objects(): List<JSONObject> {
        val array = this ?: return emptyList()
        return (0 until array.length()).mapNotNull(array::optJSONObject)
    }

    private fun pluginRows(response: Any?): List<JSONObject> = when (response) {
        is JSONArray -> response.objects()
        is JSONObject -> response.optJSONArray("data").objects()
        else -> emptyList()
    }

    private fun HttpUrl.path(vararg segments: String): HttpUrl = newBuilder().apply {
        for (segment in segments) addPathSegment(segment)
    }.build()

    private fun pocketBaseTime(value: String?): Long? = value?.takeIf(String::isNotBlank)?.let {
        runCatching { Instant.parse(it.replace(' ', 'T')).toEpochMilli() }.getOrNull()
    }
}
