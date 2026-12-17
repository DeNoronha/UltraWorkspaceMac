package nl.denoronha.deckhand.monitor

import android.annotation.SuppressLint
import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Color
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import nl.denoronha.deckhand.monitor.onbar.BarConfig
import nl.denoronha.deckhand.monitor.onbar.LocalSite
import nl.denoronha.deckhand.monitor.onbar.MacLink
import nl.denoronha.deckhand.monitor.onbar.httpJson
import nl.denoronha.deckhand.monitor.onbar.pool
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import kotlin.math.abs

/**
 * Full-screen kiosk WebView for one Deckhand page on the CoreBar (1424×280).
 *
 * Since 1.9 every flavor carries its page (the Mac app's own page files, packaged as assets) and shows it at once
 * from `https://deckhand.invalid/<page>`, answered by [LocalSite]; nothing is ever loaded from anywhere else.
 *
 * - On-bar flavors (flights, crypto, weather, sky, news, verse, tide, teletekst, earth, status; `BuildConfig.ON_BAR`) fetch their own data and
 *   work with the Mac off. Deckhand only gives them their settings: pushed over adb (see `onbar/ConfigReceiver`),
 *   or fetched here as `/config.json` when the beacon is heard.
 * - Mac flavors (monitor, claude, music, calendar, tasks, haven) show what only the Mac knows; [LocalSite] passes their
 *   data requests to Deckhand's data API at the address the beacon names. Without a Mac the page says
 *   "Waiting for the Mac…" by itself and fills in as soon as a beacon arrives.
 *
 * Since 2.4 Deckhand pushes its address and a per-bar key over adb ([MacLink]); the beacon (UDP 5320, every 5 s from
 * Deckhand) is only accepted when it is signed with that key and names its own sender on a private LAN address, and
 * every request to the Mac carries the key. A settings document fetched over HTTP is used in memory only. The last
 * address is remembered, so a Mac page works straight after a restart of the app. The `url` intent extra sets the
 * address by hand (adb testing), under the same LAN rule.
 */
class MainActivity : Activity() {

    companion object {
        private const val TAG = "DeckhandMonitor"
        private const val BEACON_PORT = 5320
        private const val PREFS = "monitor"
        /** 2.4: only addresses from a signed beacon, adb or the push are remembered (the key is sent there); the
         *  unsigned "macBase" of older versions is ignored. */
        private const val PREF_BASE = "macBaseSigned"
        private const val RETRY_DELAY_MS = 5_000L
        private const val LONG_PRESS_MS = 700L
        private const val CONFIG_EVERY_MS = 300_000L    // on-bar flavors: config.json from the Mac at most every 5 min
        /** The bar asks its screensaver to go away with this action (the vendor's screensaver guide). */
        private const val SAVER_STOP = "com.ultrabar.screensaver.action.STOP"
        /** A knob or key event of the bar's modules, sent by Deckhand Home's plugin to the app in front (2.7). Only a
         *  sender holding [MODULE_PERMISSION] is heard: Home defines it with protection level "signature". */
        private const val MODULE_EVENT = "nl.denoronha.deckhand.MODULE"
        private const val MODULE_PERMISSION = "nl.denoronha.deckhand.permission.MODULE"
    }

    private lateinit var web: WebView
    private val main = Handler(Looper.getMainLooper())
    /** The page on screen: the flavor's own, except in Deckhand Screensaver, which shows other apps' pages in turn. */
    @Volatile private var page = BuildConfig.PAGE
    @Volatile private var siteNow: LocalSite? = null
    private val site: LocalSite get() = siteNow ?: LocalSite(applicationContext, page, BuildConfig.TITLE).also { siteNow = it }
    private val pageUrl get() = LocalSite.ORIGIN + "/" + page

    // ---- Deckhand Screensaver (2.7) ----------------------------------------------------------------

    private val saver = BuildConfig.PAGE == "screensaver"
    private var saverPages: List<String> = emptyList()
    private var saverEveryMs = 60_000L

    /** Which pages to show and for how long: `apps.screensaver` of the settings Deckhand pushed (`{"pages":[…],
     *  "seconds":60}`), only pages this app carries. Nothing pushed yet: three that need no Mac. */
    private fun readSaverPlan() {
        val o = try { JSONObject(BarConfig.stored(this)).optJSONObject("apps")?.optJSONObject("screensaver") } catch (_: Exception) { null }
        val carried = (assets.list("") ?: emptyArray()).filter { it.endsWith(".js") }.map { it.removeSuffix(".js") }.toSet() + "monitor"
        val asked = o?.optJSONArray("pages")?.let { a -> (0 until minOf(a.length(), 60)).map { a.optString(it) } }.orEmpty().filter { it in carried }
        saverPages = asked.ifEmpty { listOf("weather", "sky", "verse") }
        saverEveryMs = (o?.optInt("seconds", 60) ?: 60).coerceIn(10, 3600) * 1000L
    }

    /** Put [next] on screen, with the Mac's address and the settings the page before it had. */
    private fun showPage(next: String) {
        if (next == page && siteNow != null) return
        val old = siteNow
        page = next
        siteNow = LocalSite(applicationContext, next, BuildConfig.TITLE).also { it.macBase = old?.macBase; it.liveConfig = old?.liveConfig }
        web.loadUrl(pageUrl)
    }

    private val saverTurn = object : Runnable {
        override fun run() {
            readSaverPlan()                                   // follows a change in Deckhand at the next turn
            val i = saverPages.indexOf(page)
            showPage(saverPages[(i + 1) % saverPages.size])
            main.postDelayed(this, saverEveryMs)
        }
    }

    private var beacon: BeaconListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var configAt = 0L

    private val reload = Runnable { if (!isFinishing && !isDestroyed) web.loadUrl(pageUrl) }
    private val longPressFinish = Runnable { finish() }

    // ---- lifecycle ---------------------------------------------------------------------------

    @SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A late STOP for a screensaver that already left would otherwise start the app.
        if (intent?.action == SAVER_STOP) { stopped = true; finish(); return }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        web = WebView(this).apply {
            setBackgroundColor(Color.parseColor("#1c2029"))
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                cacheMode = WebSettings.LOAD_NO_CACHE
                mediaPlaybackRequiresUserGesture = false
                useWideViewPort = true
                loadWithOverviewMode = true
                setSupportZoom(false)
                builtInZoomControls = false
                displayZoomControls = false
            }
            addJavascriptInterface(Bridge(), "Deckhand")
            webViewClient = Client()
            setOnTouchListener { _, event -> onWebTouch(event); false }
            isVerticalScrollBarEnabled = false
            isHorizontalScrollBarEnabled = false
        }
        setContentView(web)

        if (saver) { readSaverPlan(); page = saverPages[0] }
        site.macBase = (MacLink.base(this) ?: prefs().getString(PREF_BASE, null))?.takeIf { isLanHttpUrl(it) }
        prefs().edit().remove("macBase").apply()
        baseFromIntent(intent)
        web.loadUrl(pageUrl)
    }

    override fun onNewIntent(intent: Intent?) {
        super.onNewIntent(intent)
        if (intent?.action == SAVER_STOP) { finish(); return }
        baseFromIntent(intent)
    }

    /** True when the activity was only started to be told to stop: nothing was built. */
    private var stopped = false

    /** Knob and key events for the page, while it is in front. The page answers whether it used the event
     *  (`deckhandModule` in shell.html); Home reads that as the result and otherwise leaves the event to the bar. */
    private val moduleEvents = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val e = JSONObject()
                .put("module", intent.getStringExtra("module") ?: return)
                .put("action", intent.getStringExtra("action") ?: "")
                .put("value", intent.getIntExtra("value", 0))
                .put("key", intent.getIntExtra("key", -1))
                .put("down", intent.getBooleanExtra("down", false))
                .put("repeat", intent.getIntExtra("repeat", 0) > 0)
            if (!isOrderedBroadcast) { web.evaluateJavascript("window.deckhandModule&&deckhandModule($e)", null); return }
            val pending = goAsync()
            web.evaluateJavascript("!!(window.deckhandModule&&deckhandModule($e))") { used ->
                pending.resultCode = if (used == "true") 1 else 0
                pending.finish()
            }
        }
    }

    /** The `url` extra (adb testing): a Deckhand address on the LAN, e.g. http://192.168.50.207:7432 or any page URL on it. */
    private fun baseFromIntent(intent: Intent?) {
        val url = intent?.getStringExtra("url")?.trim()?.takeIf { it.isNotEmpty() } ?: return
        if (isLanHttpUrl(url)) setMac(baseOf(url)) else Log.w(TAG, "Ignoring url extra that is not a LAN http url: $url")
    }

    override fun onResume() {
        super.onResume()
        if (stopped) return
        hideSystemBars()
        acquireMulticastLock()
        startBeaconListener()
        web.onResume()
        registerReceiver(moduleEvents, IntentFilter(MODULE_EVENT), MODULE_PERMISSION, main)
        if (saver) { main.removeCallbacks(saverTurn); main.postDelayed(saverTurn, saverEveryMs) }
    }

    override fun onPause() {
        if (stopped) { super.onPause(); return }
        try { unregisterReceiver(moduleEvents) } catch (_: Exception) {}
        main.removeCallbacks(saverTurn)
        main.removeCallbacks(reload)
        main.removeCallbacks(longPressFinish)
        stopBeaconListener()
        releaseMulticastLock()
        web.onPause()
        super.onPause()
    }

    override fun onDestroy() {
        if (stopped) { super.onDestroy(); return }
        main.removeCallbacksAndMessages(null)
        (web.parent as? ViewGroup)?.removeView(web)
        web.stopLoading()
        web.destroy()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !stopped) hideSystemBars()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        finish()
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        window.decorView.systemUiVisibility =
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_FULLSCREEN
    }

    private fun prefs() = getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    // ---- Deckhand's address --------------------------------------------------------------------

    private fun baseOf(url: String): String {
        val u = Uri.parse(url)
        return "${u.scheme}://${u.host}${if (u.port > 0) ":" + u.port else ""}"
    }

    /** A beacon (or the url extra) named Deckhand at [base]: Mac pages ask it for data, on-bar pages for settings. */
    private fun setMac(base: String) {
        if (base != site.macBase) {
            Log.i(TAG, "Deckhand at $base")
            site.macBase = base
            prefs().edit().putString(PREF_BASE, base).apply()
        }
        if (BuildConfig.ON_BAR || saver) fetchConfig(base)
    }

    /** On-bar flavors: Deckhand's settings document, at most every 5 min (the adb push is the fast path). Used in
     *  memory only and never stored: plain HTTP on the LAN does not get to change the settings for good (2.4). */
    private fun fetchConfig(base: String) {
        val now = System.currentTimeMillis()
        if (now - configAt < CONFIG_EVERY_MS) return
        configAt = now
        val ctx = applicationContext
        pool.execute {
            val cfg = httpJson("$base/config.json", 5_000, MacLink.headers(ctx)) ?: return@execute
            if (cfg.optInt("v", 0) < 2) return@execute
            cfg.remove("mac")
            val raw = cfg.toString()
            val stored = BarConfig.stored(ctx)
            if (site.liveConfig?.second != raw && raw != stored) {
                Log.i(TAG, "Settings from Deckhand at $base (this session only)")
                site.liveConfig = stored to raw
                site.reloadConfig()
            }
        }
    }

    private fun onBeacon(url: String) {
        if (isFinishing || isDestroyed) return
        setMac(baseOf(url))
    }

    // ---- WebView ---------------------------------------------------------------------------------

    private inner class Client : WebViewClient() {
        /** Every request to the private origin is answered by [LocalSite], never the network. */
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
            if (request.url.host == LocalSite.HOST) site.handle(request.url, request.method ?: "GET") else null

        /** Kiosk: the page never navigates anywhere. */
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val ok = request.url.scheme == "https" && request.url.host == LocalSite.HOST
            if (!ok) Log.w(TAG, "Blocked navigation to ${request.url}")
            return !ok
        }

        /** The page is local, so this should never happen; if it does, try again shortly instead of a blank screen. */
        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (!request.isForMainFrame) return
            Log.w(TAG, "Main frame error ${error.errorCode} ${error.description}")
            main.removeCallbacks(reload); main.postDelayed(reload, RETRY_DELAY_MS)
        }
    }

    private inner class Bridge {
        @JavascriptInterface
        fun close() { main.post { finish() } }

        @JavascriptInterface
        fun version(): String = BuildConfig.VERSION_NAME

        @JavascriptInterface
        fun claimLongPress() {
            if (BuildConfig.PAGE == "xcode") main.post { main.removeCallbacks(longPressFinish) }
        }
    }

    // ---- long press anywhere finishes -------------------------------------------------------

    private var downX = 0f
    private var downY = 0f

    private fun onWebTouch(event: MotionEvent) {
        val slop = ViewConfiguration.get(this).scaledTouchSlop
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = event.x; downY = event.y
                main.removeCallbacks(longPressFinish)
                main.postDelayed(longPressFinish, LONG_PRESS_MS)
            }
            MotionEvent.ACTION_MOVE -> {
                if (abs(event.x - downX) > slop || abs(event.y - downY) > slop) main.removeCallbacks(longPressFinish)
            }
            MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL ->
                main.removeCallbacks(longPressFinish)
        }
    }

    // ---- beacon listener --------------------------------------------------------------------

    private fun acquireMulticastLock() {
        if (multicastLock != null) return
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifi.createMulticastLock(TAG).apply { setReferenceCounted(false); acquire() }
        } catch (e: Exception) {
            Log.w(TAG, "MulticastLock unavailable", e)
        }
    }

    private fun releaseMulticastLock() {
        try { multicastLock?.takeIf { it.isHeld }?.release() } catch (_: Exception) {}
        multicastLock = null
    }

    private fun startBeaconListener() {
        if (beacon != null) return
        try { beacon = BeaconListener().also { it.start() } } catch (e: Exception) { Log.w(TAG, "Beacon listener could not start", e) }
    }

    private fun stopBeaconListener() { beacon?.stop(); beacon = null }

    /**
     * One UDP listener on port 5320. Owns its socket, so stopping an old listener can never
     * close the socket of a newer one (onPause/onResume in quick succession).
     */
    private inner class BeaconListener {
        private val socket = DatagramSocket(null)
        private val thread = Thread(::run, "deckhand-beacon").apply { isDaemon = true }

        fun start() = thread.start()

        fun stop() {
            thread.interrupt()
            try { socket.close() } catch (_: Exception) {}
        }

        private fun run() {
            try {
                socket.reuseAddress = true
                socket.broadcast = true
                socket.soTimeout = 1_000
                socket.bind(InetSocketAddress(BEACON_PORT))
                val buf = ByteArray(2048)
                val packet = DatagramPacket(buf, buf.size)
                while (!Thread.currentThread().isInterrupted && !socket.isClosed) {
                    packet.setLength(buf.size)
                    try { socket.receive(packet) } catch (_: SocketTimeoutException) { continue }
                    val text = String(packet.data, packet.offset, packet.length, Charsets.UTF_8)
                    val url = parseBeacon(text, packet.address) ?: continue
                    main.post { onBeacon(url) }
                }
            } catch (e: Exception) {
                if (!Thread.currentThread().isInterrupted && !socket.isClosed) Log.w(TAG, "Beacon listener stopped", e)
            } finally {
                try { socket.close() } catch (_: Exception) {}
            }
        }
    }

    /**
     * `{"deckhand":"monitor","v":3,"base":"http://<mac>:7432","ts":…,"sig":…}` → Deckhand's address. The beacon must
     * be signed with the key Deckhand pushed over adb ([MacLink.verify]), and the address must be a LAN http(s) URL
     * whose host is the beacon's sender. Anything else (no key pushed yet, a forged or old beacon) is dropped.
     */
    private var warnedNoKey = false
    private fun parseBeacon(text: String, from: InetAddress?): String? = try {
        val json = JSONObject(text.trim())
        if (json.optString("deckhand") != "monitor") null
        else {
            val key = MacLink.key(applicationContext)
            if (key == null && !warnedNoKey) { warnedNoKey = true; Log.w(TAG, "Ignoring beacons until Deckhand has pushed its key") }
            val base = MacLink.verify(json, key, MacLink.base(applicationContext))
            val sender = from?.hostAddress
            base.takeIf { it != null && isLanHttpUrl(it) && sender != null && Uri.parse(it).host == sender }.also {
                if (it == null && key != null) Log.w(TAG, "Ignoring beacon from $from: not signed with Deckhand's key, or not a LAN url of the sender")
            }
        }
    } catch (_: Exception) {
        null
    }

    /** True for `http(s)://<private IPv4>[:port]/...`: 10/8, 172.16/12, 192.168/16 or 169.254/16. */
    private fun isLanHttpUrl(url: String): Boolean {
        val uri = try { Uri.parse(url) } catch (_: Exception) { return false }
        if (!(uri.scheme.equals("http", true) || uri.scheme.equals("https", true))) return false
        val parts = (uri.host ?: return false).split('.')
        if (parts.size != 4) return false
        val o = parts.map { it.toIntOrNull() ?: return false }
        if (o.any { it !in 0..255 }) return false
        return o[0] == 10 || (o[0] == 172 && o[1] in 16..31) || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
    }
}
