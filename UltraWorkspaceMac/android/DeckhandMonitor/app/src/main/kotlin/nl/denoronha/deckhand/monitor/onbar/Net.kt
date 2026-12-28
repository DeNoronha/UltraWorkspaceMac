package nl.denoronha.deckhand.monitor.onbar

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal const val TAG = "DeckhandMonitor"
internal const val USER_AGENT = "Deckhand-bar/2.4 (+https://openbarx.com/)"

/** Background work for feed refreshes; three threads are plenty for one page per app. */
internal val pool: ExecutorService = Executors.newFixedThreadPool(3)

/** Plain GET with a timeout. Returns the body for a 2xx answer, else null. Never throws. */
internal fun httpGet(url: String, timeoutMs: Int = 12_000, accept: String? = null, headers: Map<String, String> = emptyMap()): ByteArray? = try {
    val c = URL(url).openConnection() as HttpURLConnection
    c.connectTimeout = timeoutMs; c.readTimeout = timeoutMs
    c.instanceFollowRedirects = true
    c.setRequestProperty("User-Agent", USER_AGENT)
    if (accept != null) c.setRequestProperty("Accept", accept)
    for ((k, v) in headers) c.setRequestProperty(k, v)
    try {
        if (c.responseCode !in 200..299) { Log.w(TAG, "GET $url → HTTP ${c.responseCode}"); null }
        else c.inputStream.use { input -> ByteArrayOutputStream().also { input.copyTo(it) }.toByteArray() }
    } finally { c.disconnect() }
} catch (e: Exception) {
    Log.w(TAG, "GET $url failed: ${e.message}")
    null
}

internal fun httpJson(url: String, timeoutMs: Int = 12_000, headers: Map<String, String> = emptyMap()): JSONObject? =
    httpGet(url, timeoutMs, "application/json", headers)?.let { try { JSONObject(String(it, Charsets.UTF_8)) } catch (_: Exception) { null } }

internal fun JSONObject.dbl(k: String): Double? = (opt(k) as? Number)?.toDouble()?.takeIf { it.isFinite() }
internal fun JSONObject.int(k: String): Int? = (opt(k) as? Number)?.toInt()
internal fun nullable(v: Any?): Any = v ?: JSONObject.NULL
internal fun round1(v: Double) = Math.round(v * 10) / 10.0

/**
 * What Deckhand says the apps should show: pushed over adb ([ConfigReceiver]) and kept in preferences, so the apps
 * keep working while the Mac is off. A `/config.json` picked up from the Mac over HTTP is only used in memory
 * ([LocalSite.liveConfig]) and never stored (2.4): plain HTTP on the LAN is not trusted to change the settings. Without any Mac ever seen: the Mac app's own
 * defaults, and the position from the bar's public IP (ipwho.is), as Deckhand itself falls back to.
 */
internal class BarConfig(
    val lat: Double?, val lon: Double?, val place: String,
    val metric: Boolean, val clock24h: Boolean,
    val coins: List<String>, val currency: String,
    val news: String, val radiusKm: Int,
    val raw: String,
) {
    /** The settings [page] depends on, the same text for the same settings however the document was written (pushed or
     *  fetched, keys in any order), so another app's setting does not make this page's answer outdated. */
    fun settingsOf(page: String): String {
        val app = try { JSONObject(raw).optJSONObject("apps")?.optJSONObject(page) } catch (_: Exception) { null }
        return listOf(lat, lon, place, metric, clock24h, coins, currency, news, radiusKm, canonical(app)).joinToString("|")
    }

    companion object {
        private fun canonical(v: Any?): String = when (v) {
            is JSONObject -> v.keys().asSequence().sorted().joinToString(",", "{", "}") { it + ":" + canonical(v.opt(it)) }
            is JSONArray -> (0 until v.length()).joinToString(",", "[", "]") { canonical(v.opt(it)) }
            else -> v.toString()
        }

        private const val PREFS = "onbar"
        private const val KEY = "config"
        private const val KEY_IP = "iploc"
        private const val KEY_IP_AT = "iplocAt"

        /** The stored document as text ("" when none), cheap: SharedPreferences are held in memory. */
        fun stored(ctx: Context): String = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY, null) ?: ""

        /**
         * The settings for [page] from the stored document. v2 (Deckhand 0.2.4+): shared `location` and `units`,
         * `apps.<page>` for the app's own settings, and an optional `apps.<page>.location` that overrides the shared
         * one. v1 (flat, only ever served as /config.json during development) is read too. Every value is clamped.
         */
        fun load(ctx: Context, page: String, raw: String = stored(ctx)): BarConfig {
            val o = try { if (raw.isEmpty()) JSONObject() else JSONObject(raw) } catch (_: Exception) { JSONObject() }
            val v2 = o.optInt("v", 1) >= 2
            val app = if (v2) o.optJSONObject("apps")?.optJSONObject(page) ?: JSONObject() else o
            val units = if (v2) o.optJSONObject("units") ?: JSONObject() else o
            val loc = app.optJSONObject("location") ?: (if (v2) o.optJSONObject("location") else o) ?: JSONObject()
            var lat = loc.dbl("lat")?.takeIf { it in -90.0..90.0 }; var lon = loc.dbl("lon")?.takeIf { it in -180.0..180.0 }
            var place = loc.optString("place", "").take(60)
            if (lat == null || lon == null) {
                val ip = ipLocation(ctx)
                if (ip != null) { lat = ip.dbl("lat"); lon = ip.dbl("lon"); place = ip.optString("city", "") }
            }
            val cr = if (v2) o.optJSONObject("apps")?.optJSONObject("crypto") else o.optJSONObject("crypto")
            val coins = cr?.optJSONArray("coins")?.let { a -> (0 until a.length()).map { a.optString(it).trim().lowercase() } }
                ?.filter { it.matches(Regex("^[a-z0-9-]{1,40}$")) }?.take(5) ?: listOf("ethereum", "ripple")
            val currency = cr?.optString("currency", "eur")?.lowercase()?.takeIf { it.matches(Regex("^[a-z]{3,4}$")) } ?: "eur"
            val news = (if (v2) o.optJSONObject("apps")?.optJSONObject("news")?.optString("source") else o.optString("news"))?.takeIf { it.isNotBlank() } ?: "cnn"
            val radius = if (v2) o.optJSONObject("apps")?.optJSONObject("flights")?.optInt("radiusKm", 3) ?: 3 else o.optInt("flightsRadiusKm", 3)
            return BarConfig(lat, lon, place, units.optBoolean("metric", true), units.optBoolean("clock24h", true),
                coins, currency, news, radius.coerceIn(1, 50), raw)
        }

        /** Store a document pushed over adb (never one fetched over HTTP); returns true when it differs from what was stored. */
        fun save(ctx: Context, json: JSONObject): Boolean {
            val p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val s = json.toString()
            if (p.getString(KEY, null) == s) return false
            p.edit().putString(KEY, s).apply()
            return true
        }

        /** The bar's public-IP position, cached for a day. Only used while no Mac has given a location. */
        private fun ipLocation(ctx: Context): JSONObject? {
            val p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val cached = p.getString(KEY_IP, null)
            if (cached != null && System.currentTimeMillis() - p.getLong(KEY_IP_AT, 0) < 86_400_000) return try { JSONObject(cached) } catch (_: Exception) { null }
            val o = httpJson("https://ipwho.is/") ?: return cached?.let { try { JSONObject(it) } catch (_: Exception) { null } }
            if (o.optBoolean("success", true) == false) return null
            val out = JSONObject().put("lat", o.dbl("latitude")).put("lon", o.dbl("longitude")).put("city", o.optString("city", ""))
            p.edit().putString(KEY_IP, out.toString()).putLong(KEY_IP_AT, System.currentTimeMillis()).apply()
            return out
        }
    }
}

/**
 * One page's data: computed on demand, kept for [ttlMs]. The first request waits for the first answer; after
 * that a request always gets the last answer at once and a stale one triggers a refresh in the background.
 * A change of [key] (new config, a new day) counts as stale and is waited for, so the page never shows the
 * old place or coins after Deckhand changed them.
 *
 * With a [file] the last good answer is also kept on disk, so an app that starts without internet (or a bar that
 * was restarted) shows it again for up to [keepMs]; [ageS] tells the page how old it is. Only an answer to the same
 * settings is read back. An answer that is not [good] (the source said no and there is nothing to show) never
 * replaces a good one for the same settings, in memory or on disk.
 */
internal class Feed(
    private val ttlMs: Long,
    private val file: File? = null,
    private val keepMs: Long = 0,
    private val good: (JSONObject) -> Boolean = { true },
    private val compute: (BarConfig) -> JSONObject?,
) {
    /** [settings]: the settings the answer belongs to; [key]: those plus whatever else makes it outdated (the day). */
    private class Kept(val json: JSONObject, val at: Long, val key: String, val settings: String, val good: Boolean)

    @Volatile private var kept: Kept? = null
    @Volatile private var triedAt = 0L
    private var restored = false
    private var savedAt = 0L
    private var savedKey: String? = null
    private val refreshing = AtomicBoolean(false)

    fun get(cfg: BarConfig, settings: String = cfg.raw, k: String = settings): JSONObject {
        if (kept == null) restore(settings)
        val v = kept
        if (v == null || v.key != k) {
            synchronized(this) { if (kept?.key != k) refresh(cfg, settings, k) }
            return kept?.json ?: JSONObject()
        }
        val now = System.currentTimeMillis()
        // A failed refresh is tried again after half a minute at most, however long a good answer lasts.
        if (now - v.at > ttlMs && now - triedAt > minOf(ttlMs, RETRY_MS) && refreshing.compareAndSet(false, true)) {
            pool.execute { try { refresh(cfg, settings, k) } finally { refreshing.set(false) } }
        }
        return v.json
    }

    /** The age in seconds of what [get] gives, once it is clearly overdue; null while it is fresh. */
    fun ageS(): Long? {
        val v = kept?.takeIf { it.good } ?: return null
        val age = System.currentTimeMillis() - v.at
        return if (age > maxOf(3 * ttlMs, OVERDUE_MS)) age / 1000 else null
    }

    private fun refresh(cfg: BarConfig, settings: String, k: String) {
        triedAt = System.currentTimeMillis()
        val r = try { compute(cfg) } catch (e: Exception) { Log.w(TAG, "feed failed", e); null } ?: return
        val ok = good(r)
        val old = kept
        if (!ok && old != null && old.good && old.settings == settings) return
        val v = Kept(r, if (ok) System.currentTimeMillis() else 0L, k, settings, ok)
        kept = v
        if (ok) save(v)
    }

    @Synchronized private fun restore(settings: String) {
        if (restored || kept != null) return
        restored = true
        val f = file ?: return
        if (!f.exists()) return
        try {
            val o = JSONObject(f.readText(Charsets.UTF_8))
            val at = o.getLong("at")
            // A time in the future: the bar's clock was wrong then or is now; the age would mean nothing.
            if (o.getString("settings") != settings || System.currentTimeMillis() - at !in 0..keepMs) return
            kept = Kept(o.getJSONObject("json"), at, o.getString("key"), settings, true)
        } catch (e: Exception) { Log.w(TAG, "Ignoring the unreadable ${f.name}: ${e.message}") }
    }

    /** At most every five minutes for the same settings, to spare the flash; written aside first, so never half. */
    @Synchronized private fun save(v: Kept) {
        val f = file ?: return
        if (v.key == savedKey && v.at - savedAt < SAVE_EVERY_MS) return
        try {
            f.parentFile?.mkdirs()
            val tmp = File(f.path + ".tmp")
            tmp.writeText(JSONObject().put("settings", v.settings).put("key", v.key).put("at", v.at).put("json", v.json).toString(), Charsets.UTF_8)
            if (tmp.renameTo(f)) { savedAt = v.at; savedKey = v.key } else tmp.delete()
        } catch (e: Exception) { Log.w(TAG, "Could not keep ${f.name}: ${e.message}") }
    }

    private companion object {
        const val RETRY_MS = 30_000L
        const val OVERDUE_MS = 5 * 60_000L
        const val SAVE_EVERY_MS = 5 * 60_000L
    }
}

internal fun JSONArray.strings(): List<String> = (0 until length()).map { optString(it) }
