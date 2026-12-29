package nl.denoronha.deckhand.monitor.onbar

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.net.Uri
import android.util.Log
import android.webkit.WebResourceResponse
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

/**
 * Every bar app (1.9) carries its own page; this class answers the page's requests. The WebView loads
 * `https://deckhand.invalid/<page>`; `.invalid` never resolves, and every request to that host is answered here
 * from `shouldInterceptRequest`, so nothing for that host reaches the network itself:
 *
 *  - `/<page>`                    the Mac's `shell.html` + `<page>.js`, or `monitor.html` (APK assets, the same files Deckhand serves)
 *
 * On-bar pages (flights, crypto, weather, sky, news, verse, tide, teletekst, earth, status, chess) also get their data here:
 *  - `/<page>/data.json`          [Feeds], fetched by the bar itself and cached ([Feed])
 *  - `/weather/rain.json`, `/weather/rain/<run>/<minutes>.png`  the rain of the next two hours and its map ([RainFeed])
 *  - `/flights/tile/z/x/y.png` (and `/weather/tile/…`)    OpenStreetMap tiles, toned down like the Mac's `MapTiles`, cached 30 days
 *
 * Mac pages (monitor, claude, music, calendar, tasks, haven, strava, cask, schiphol, seo, portfolio, actions, jira, climate, books, traffic, connection, teams, walk) show what only the Mac knows, so their data requests are
 * passed on to Deckhand's data API at the address its beacon names ([macBase]): `/monitor/stats.json`,
 * `/<page>/data.json`, `/music/art.jpg`, and the actions (POST `/music/cmd/…`, `/tasks/done/…`, `/climate/heat/…`, `/climate/schedule`, `/teams/join/<key>`, `/teams/call/<n>/<mode>`, `/walk/<start|back|done|undo>`, with the
 * `X-Deckhand: action` header the Mac requires), each with the per-bar `X-Deckhand-Key` Deckhand pushed ([MacLink]).
 * Nothing else is forwarded. While no Mac is known the answer is 503 and the page shows "Waiting for the Mac…".
 */
internal class LocalSite(private val ctx: Context, private val page: String, private val title: String) {
    companion object {
        const val HOST = "deckhand.invalid"
        const val ORIGIN = "https://$HOST"
        private const val DAY_MS = 86_400_000L
        /** On a data answer that is overdue (no internet, or shown from disk): its age in seconds, for shell.html. */
        private const val AGE_HEADER = "X-Deckhand-Age"
        private const val TILE_MAX_AGE_MS = 30L * 86_400_000
        /** A forwarded answer larger than this is cut off and refused (the Mac's data is a few kB). */
        private const val MAX_FORWARD_BYTES = 2_000_000
    }

    private val feed: Feed? = when (page) {
        // Not kept on disk: where aircraft were, what is worked out here, and a service that was up an hour ago.
        "flights" -> Feed(10_000) { Feeds.flights(it) }
        "sky" -> Feed(60_000) { Feeds.sky(it) }
        "status" -> Feed(60_000) { StatusFeed.status(it) }      // each status page has its own, longer cache
        // The last good answer is kept on disk, for as long as it still means something.
        "crypto" -> Feed(120_000, onDisk(), DAY_MS) { Feeds.crypto(it) }
        "weather" -> Feed(900_000, onDisk(), DAY_MS, { it.has("temp") }) { Feeds.weather(it) }
        "news" -> Feed(600_000, onDisk(), 3 * DAY_MS) { Feeds.news(it) }
        "verse" -> Feed(3_600_000, onDisk(), 7 * DAY_MS) { Feeds.verse(it) }
        "tide" -> Feed(600_000, onDisk(), DAY_MS) { TideFeed.tide(it) }
        "teletekst" -> Feed(60_000, onDisk(), DAY_MS, { !it.has("error") }) { TeletekstFeed.teletekst(it) }   // each NOS page has its own, longer cache
        "earth" -> Feed(60_000, onDisk(), DAY_MS, { it.has("aircraft") || it.has("quakes") }) { EarthFeed.earth(it) }   // each source has its own cache
        "chess" -> Feed(85_000, onDisk(), 14 * DAY_MS, { it.optBoolean("complete") || !it.optBoolean("hasUser") }) { ChessFeed.chess(it) }   // likewise
        else -> null
    }

    /** Weather's rain of the next two hours: asked apart from the forecast, so it never holds that up. */
    private val rain: Feed? = if (page == "weather") Feed(600_000) { RainFeed.rain(it) } else null
    private val serverStats by lazy { ServerStatsRuntime(ctx) }

    private fun onDisk() = File(ctx.filesDir, "feeds/$page.json")

    /** `http://<mac>:7432`, from the beacon (and remembered across restarts); null until a Mac was heard. */
    @Volatile var macBase: String? = null

    @Volatile private var config: BarConfig? = null
    /** A `/config.json` fetched from the Mac over HTTP: used in memory only, never stored (2.4), and only until the
     *  stored (pushed) document changes. First: the stored document when it was fetched; second: the fetched one. */
    @Volatile var liveConfig: Pair<String, String>? = null
    /** Drop the parsed config; the next data request reads the stored document again. */
    fun reloadConfig() { config = null }
    /** The parsed config, read again whenever the document in use changed (a push, or a fetch from the Mac). */
    private fun cfg(): BarConfig {
        val stored = BarConfig.stored(ctx)
        val raw = liveConfig?.takeIf { it.first == stored }?.second ?: stored
        val c = config
        if (c != null && c.raw == raw) return c
        return BarConfig.load(ctx, page, raw).also { config = it }
    }

    private val tileDir = File(ctx.cacheDir, "tiles-v3").apply { mkdirs() }
    private val tileSlots = Semaphore(4)

    fun handle(uri: Uri, method: String = "GET"): WebResourceResponse {
        val parts = (uri.path ?: "").split('/').filter { it.isNotEmpty() }
        return try {
            when {
                parts == listOf(page) -> text(shell(), "text/html")
                page == "serverstats" -> if (method == "GET") serverStatsRoute(parts) else notFound()
                feed == null -> forward(parts, uri.encodedQuery, method)
                parts == listOf(page, "data.json") -> {
                    val c = cfg()
                    val settings = c.settingsOf(page)
                    val key = if (page == "verse") Feeds.verseReference() + settings else settings
                    val body = feed.get(c, settings, key).toString()
                    text(body, "application/json", feed.ageS()?.let { mapOf(AGE_HEADER to it.toString()) } ?: emptyMap())
                }
                rain != null && parts == listOf(page, "rain.json") -> { val c = cfg(); text(rain.get(c, c.settingsOf(page)).toString(), "application/json") }
                page == "weather" && parts.size == 4 && parts[1] == "rain" ->
                    RainFeed.picture(parts[2].toLongOrNull(), parts[3].removeSuffix(".png").toIntOrNull())?.let(::png) ?: notFound()
                (page == "flights" || page == "weather") && parts.size == 5 && parts[1] == "tile" -> tile(parts[2].toIntOrNull(), parts[3].toIntOrNull(), parts[4].removeSuffix(".png").toIntOrNull())
                else -> notFound()
            }
        } catch (e: Exception) {
            Log.w(TAG, "local ${uri.path} failed", e); notFound()
        }
    }

    private fun serverStatsRoute(parts: List<String>): WebResourceResponse {
        val asset = when (parts) {
            listOf(page, "data.json") -> return text(serverStats.snapshot().toString(), "application/json")
            listOf(page, "geist.woff2") -> "serverstats-geist.woff2"
            listOf(page, "geist-mono.woff2") -> "serverstats-geist-mono.woff2"
            else -> return notFound()
        }
        return WebResourceResponse("font/woff2", null, ctx.assets.open(asset))
    }

    /** The Mac pages' data requests, passed to Deckhand unchanged. Only these shapes are forwarded. */
    private fun forward(parts: List<String>, query: String?, method: String): WebResourceResponse {
        val allowed = when {
            method == "GET" && parts == listOf(page, "data.json") && page != "monitor" -> true
            method == "GET" && page == "monitor" && parts == listOf("monitor", "stats.json") -> true
            method == "GET" && page == "audiobooks" && parts.size == 2 && parts[0] == page && parts[1].matches(Regex("[a-f0-9]{16}[.]jpg")) -> true
            method == "GET" && page == "music" && parts == listOf("music", "art.jpg") -> true
            method == "POST" && page == "audiobooks" && parts.size == 3 && parts[0] == page && parts[1] == "cmd" &&
                parts[2].matches(Regex("refresh|(?:room|book)-[a-f0-9]{16}|(?:play|pause|back|forward|previous|next|louder|softer)-[a-f0-9]{16}-[a-f0-9]{16}")) -> true
            method == "POST" && page == "music" && parts.size == 3 && parts[1] == "cmd" && parts[2] in setOf("play", "next", "previous", "louder", "softer") -> true
            method == "POST" && page == "tasks" && parts.size == 3 && parts[1] == "done" && parts[2].matches(Regex("^[0-9a-fA-F-]{36}$")) -> true
            method == "POST" && page == "climate" && parts.size == 4 && parts[1] == "heat" && parts[2].matches(Regex("^[0-9]{2}(\\.5)?$")) && parts[3] in setOf("30", "60", "120", "240", "next") -> true
            method == "POST" && page == "climate" && parts == listOf("climate", "schedule") -> true
            method == "POST" && page == "teams" && parts.size == 3 && parts[1] == "join" && parts[2].matches(Regex("^[0-9a-f]{16}$")) -> true
            method == "POST" && page == "teams" && parts.size == 4 && parts[1] == "call" && parts[2].matches(Regex("^[0-7]$")) && parts[3] in setOf("audio", "video", "chat") -> true
            method == "POST" && page == "walk" && parts.size == 2 && parts[1] in setOf("start", "back", "done", "undo") -> true
            else -> false
        }
        if (!allowed) return notFound()
        val base = macBase ?: return status(503, "Service Unavailable")
        val target = base + "/" + parts.joinToString("/") + (if (query.isNullOrEmpty()) "" else "?$query")
        return try {
            val c = URL(target).openConnection() as HttpURLConnection
            c.connectTimeout = 4_000; c.readTimeout = 6_000; c.requestMethod = method
            c.setRequestProperty("User-Agent", USER_AGENT)
            MacLink.key(ctx)?.let { c.setRequestProperty(MacLink.HEADER, it) }
            if (method == "POST") { c.setRequestProperty("X-Deckhand", "action"); c.doOutput = true; c.setFixedLengthStreamingMode(0); c.outputStream.close() }
            val code = c.responseCode
            val body = (if (code in 200..299) c.inputStream else c.errorStream)?.use { input ->
                val out = ByteArrayOutputStream(); val buf = ByteArray(16_384)
                while (true) { val n = input.read(buf); if (n < 0) break; out.write(buf, 0, n); if (out.size() > MAX_FORWARD_BYTES) { c.disconnect(); return status(502, "Bad Gateway") } }
                out.toByteArray()
            } ?: ByteArray(0)
            val type = (c.contentType ?: "application/octet-stream").substringBefore(';').trim()
            c.disconnect()
            WebResourceResponse(type, "utf-8", code, if (code in 200..299) "OK" else "Error", mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(body))
        } catch (e: Exception) {
            status(502, "Bad Gateway")
        }
    }

    private fun status(code: Int, reason: String) = WebResourceResponse("text/plain", "utf-8", code, reason, mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(ByteArray(0)))

    private var shellCache: String? = null
    private fun shell(): String = shellCache ?: run {
        fun asset(n: String) = ctx.assets.open(n).use { String(it.readBytes(), Charsets.UTF_8) }.removeSuffix("\n")
        if (page == "monitor" || page == "serverstats") return@run asset("$page.html").also { shellCache = it }
        asset("shell.html").replace("{{TITLE}}", title).replace("{{WAIT}}", if (feed != null) "Loading…" else "Waiting for the Mac…").replace("\n{{JS}}\n", "\n" + asset("$page.js") + "\n")
            .also { shellCache = it }
    }

    private fun text(body: String, type: String, headers: Map<String, String> = emptyMap()) = WebResourceResponse(type, "utf-8", 200, "OK",
        mapOf("Cache-Control" to "no-store") + headers, ByteArrayInputStream(body.toByteArray(Charsets.UTF_8)))

    private fun notFound() = WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))

    private fun png(b: ByteArray) = WebResourceResponse("image/png", null, 200, "OK", mapOf("Cache-Control" to "max-age=86400"), ByteArrayInputStream(b))

    private fun tile(z: Int?, x: Int?, y: Int?): WebResourceResponse {
        if (z == null || x == null || y == null || z !in 2..17 || x < 0 || y < 0 || x >= (1 shl z) || y >= (1 shl z)) return notFound()
        val f = File(tileDir, "$z-$x-$y.png")
        var stale: ByteArray? = null
        if (f.exists() && f.length() > 0) {
            val b = f.readBytes()
            if (System.currentTimeMillis() - f.lastModified() < TILE_MAX_AGE_MS) return png(b)
            stale = b   // older than 30 days: try to refresh, but an old map beats no map
        }
        if (!tileSlots.tryAcquire(2, TimeUnit.SECONDS)) return stale?.let(::png) ?: notFound()
        try {
            val raw = httpGet("https://tile.openstreetmap.org/$z/$x/$y.png", 8_000) ?: return stale?.let(::png) ?: notFound()
            val toned = tone(raw) ?: return stale?.let(::png) ?: notFound()
            f.writeBytes(toned)
            return png(toned)
        } finally { tileSlots.release() }
    }

    /** The Mac's filter: saturation 0.8, brightness −0.08 (CIColorControls), so the map does not glare at night. */
    private fun tone(pngBytes: ByteArray): ByteArray? {
        val src = BitmapFactory.decodeByteArray(pngBytes, 0, pngBytes.size) ?: return null
        val out = Bitmap.createBitmap(src.width, src.height, Bitmap.Config.ARGB_8888)
        val m = ColorMatrix().apply { setSaturation(0.8f) }
        m.postConcat(ColorMatrix(floatArrayOf(1f, 0f, 0f, 0f, -20.4f, 0f, 1f, 0f, 0f, -20.4f, 0f, 0f, 1f, 0f, -20.4f, 0f, 0f, 0f, 1f, 0f)))
        Canvas(out).drawBitmap(src, 0f, 0f, Paint().apply { colorFilter = ColorMatrixColorFilter(m) })
        src.recycle()
        return ByteArrayOutputStream().also { out.compress(Bitmap.CompressFormat.PNG, 100, it); out.recycle() }.toByteArray()
    }
}
