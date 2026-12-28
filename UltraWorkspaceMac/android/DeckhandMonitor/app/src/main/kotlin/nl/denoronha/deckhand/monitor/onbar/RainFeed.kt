package nl.denoronha.deckhand.monitor.onbar

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.util.Locale
import kotlin.math.PI
import kotlin.math.ln
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * The rain of the next two hours for the Weather app, fetched by the bar itself (no key):
 *
 *  - In and around the Netherlands KNMI's radar nowcast (open data, CC BY 4.0; dataset `radar_forecast_2.0a` of its
 *    anonymous WMS): the rain at the user's place per five minutes in two requests, and a map picture per ten minutes.
 *  - Elsewhere Open-Meteo's precipitation per quarter of an hour, without a map.
 *
 * KNMI allows one request a second and shares an hourly allowance between everyone without a key, so the point is asked
 * at most every ten minutes and the pictures only while the radar is open, each once. The place is sent rounded to two
 * decimals (about 1 km) and the map is centred on a coarse grid.
 *
 * Never ask KNMI for times that follow each other directly (a `from/to` range, or a list of every five minutes): its
 * answer is then 0 for all but the first, also when it rains. A list of every ten minutes is right, the same as asking
 * one time at a time (all seen 2026-12-27), so the odd and the even steps are asked apart.
 */
internal object RainFeed {
    private const val WMS = "https://anonymous.api.dataplatform.knmi.nl/wms/adaguc-server?DATASET=radar_forecast_2.0a&SERVICE=WMS&VERSION=1.3.0" +
        "&LAYERS=precipitation_nowcast&CRS=EPSG:3857"
    private const val GAP_MS = 1100L
    private const val STEP_S = 300L
    private const val AHEAD_S = 7200L
    private const val ZOOM = 8
    private const val MAP_W = 700
    private const val MAP_H = 280
    private const val WORLD = 256 * (1 shl ZOOM)
    private const val HALF = 20037508.342789244

    /** The run and map the page may ask pictures of. */
    private class Run(val ref: Long, val cx: Int, val cy: Int)
    @Volatile private var run: Run? = null
    private val pictures = HashMap<Int, ByteArray>()
    private var lastRequest = 0L

    fun rain(cfg: BarConfig): JSONObject? {
        val lat = cfg.lat ?: return JSONObject(); val lon = cfg.lon ?: return JSONObject()
        val out = (if (lat in 49.0..55.9 && lon in 0.1..10.8) knmi(lat, lon) else null) ?: openMeteo(lat, lon) ?: return null
        return out.put("clock24h", cfg.clock24h).put("metric", cfg.metric).put("lat", lat).put("lon", lon)
    }

    private fun knmi(lat: Double, lon: Double): JSONObject? {
        val x = mercX(round2(lon)); val y = mercY(round2(lat))
        val box = String.format(Locale.US, "%.0f,%.0f,%.0f,%.0f", x - 1500, y - 1500, x + 1500, y + 1500)
        val newest = System.currentTimeMillis() / 1000 / STEP_S * STEP_S - 600
        // A run appears about ten minutes after its time; when it is late, the one before.
        for (ref in listOf(newest, newest - STEP_S, newest - 2 * STEP_S)) {
            fun values(from: Long): JSONObject? {
                val times = (from..AHEAD_S step 2 * STEP_S).joinToString(",") { iso(ref + it) }
                val body = get("$WMS&REQUEST=GetFeatureInfo&QUERY_LAYERS=precipitation_nowcast&STYLES=&BBOX=$box&WIDTH=3&HEIGHT=3&I=1&J=1" +
                    "&INFO_FORMAT=application/json&DIM_reference_time=${iso(ref)}&TIME=$times") ?: return null
                return try { JSONArray(String(body, Charsets.UTF_8)).getJSONObject(0).getJSONObject("data").getJSONObject(iso(ref)) } catch (_: Exception) { null }
            }
            val even = values(0) ?: continue
            val odd = values(STEP_S) ?: continue
            val points = JSONArray()
            for (t in ref..ref + AHEAD_S step STEP_S) {
                val mm = (if ((t - ref) % (2 * STEP_S) == 0L) even else odd).optString(iso(t)).toDoubleOrNull()?.takeIf { it.isFinite() && it >= 0 } ?: continue
                points.put(JSONArray().put(t).put(mm))
            }
            if (points.length() == 0) return null          // the radar does not reach here
            val cx = (worldX(lon) / 8).roundToInt() * 8; val cy = (worldY(lat) / 8).roundToInt() * 8
            synchronized(this) { run.let { if (it == null || it.ref != ref || it.cx != cx || it.cy != cy) { pictures.clear(); run = Run(ref, cx, cy) } } }
            return JSONObject().put("source", "KNMI").put("step", STEP_S).put("points", points).put("ref", ref)
                .put("frames", JSONArray((0..120 step 10).toList())).put("map", JSONObject().put("z", ZOOM).put("cx", cx).put("cy", cy).put("w", MAP_W).put("h", MAP_H))
        }
        return null
    }

    private fun openMeteo(lat: Double, lon: Double): JSONObject? {
        val o = httpJson("https://api.open-meteo.com/v1/forecast?latitude=${round2(lat)}&longitude=${round2(lon)}&minutely_15=precipitation&forecast_minutely_15=9&timeformat=unixtime")
            ?.optJSONObject("minutely_15") ?: return null
        val t = o.optJSONArray("time") ?: return null; val v = o.optJSONArray("precipitation") ?: return null
        val points = JSONArray()
        // Millimetres in a quarter of an hour, as a rate per hour.
        for (i in 0 until t.length()) points.put(JSONArray().put(t.optLong(i)).put(round2((v.opt(i) as? Number)?.toDouble()?.times(4) ?: continue)))
        return if (points.length() == 0) null else JSONObject().put("source", "Open-Meteo").put("step", 900).put("points", points)
    }

    /** The rain picture of run [ref], [minutes] after it, for the map in the last answer; null for anything else. */
    fun picture(ref: Long?, minutes: Int?): ByteArray? {
        val r = run ?: return null
        if (ref != r.ref || minutes == null || minutes !in 0..120 || minutes % 10 != 0) return null
        synchronized(this) { pictures[minutes]?.let { return it } }
        val res = 2 * HALF / WORLD
        val left = (r.cx - MAP_W / 2) * res - HALF; val top = HALF - (r.cy - MAP_H / 2) * res
        val box = String.format(Locale.US, "%.1f,%.1f,%.1f,%.1f", left, top - MAP_H * res, left + MAP_W * res, top)
        val png = get("$WMS&REQUEST=GetMap&STYLES=rainrate-blue-to-purple/nearest&FORMAT=image/png&TRANSPARENT=TRUE&BBOX=$box&WIDTH=$MAP_W&HEIGHT=$MAP_H" +
            "&DIM_reference_time=${iso(ref)}&TIME=${iso(ref + minutes * 60)}") ?: return null
        // An error can come as text with a 200.
        if (png.size < 8 || png[1] != 'P'.code.toByte() || png[2] != 'N'.code.toByte()) return null
        synchronized(this) { if (run === r) pictures[minutes] = png }
        return png
    }

    private val turn = Any()
    private fun get(url: String): ByteArray? = synchronized(turn) {
        val wait = lastRequest + GAP_MS - System.currentTimeMillis()
        if (wait in 1..GAP_MS) Thread.sleep(wait)
        lastRequest = System.currentTimeMillis()
        httpGet(url, 12_000)
    }

    private fun iso(s: Long): String = Instant.ofEpochSecond(s).toString()
    private fun round2(v: Double) = Math.round(v * 100) / 100.0
    private fun worldX(lon: Double) = (lon + 180) / 360 * WORLD
    private fun worldY(lat: Double): Double { val s = sin(lat * PI / 180); return (0.5 - ln((1 + s) / (1 - s)) / (4 * PI)) * WORLD }
    private fun mercX(lon: Double) = worldX(lon) / WORLD * 2 * HALF - HALF
    private fun mercY(lat: Double) = HALF - worldY(lat) / WORLD * 2 * HALF
}
