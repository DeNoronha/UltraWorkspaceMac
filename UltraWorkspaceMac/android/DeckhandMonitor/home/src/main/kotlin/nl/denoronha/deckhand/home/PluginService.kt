package nl.denoronha.deckhand.home

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import com.ultrabar.plugin.PluginClient
import com.ultrabar.plugin.callback.A2UIActionCallResponder
import com.ultrabar.plugin.callback.A2UIRenderResponder
import com.ultrabar.plugin.callback.CallResponder
import com.ultrabar.plugin.callback.ModuleEventResponder
import com.ultrabar.plugin.callback.PluginListener
import com.ultrabar.plugin.model.A2UIActionCallPayload
import com.ultrabar.plugin.model.A2UIItem
import com.ultrabar.plugin.model.A2UIRenderPayload
import com.ultrabar.plugin.model.ActionSummary
import com.ultrabar.plugin.model.ActionsPayload
import com.ultrabar.plugin.model.CallPayload
import com.ultrabar.plugin.model.ModuleEventPayload
import com.ultrabar.plugin.model.ModuleType
import com.ultrabar.plugin.model.RegisterPayload
import com.ultrabar.plugin.model.RegisterResultPayload
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap

/**
 * Deckhand's plugin on the bar's own plugin channel (Home 1.8; bar launcher 1.0.10, the vendor's integration SDK
 * 1.1.1, which talks to the launcher on 127.0.0.1:39001). The launcher finds the service by its manifest entry and
 * starts it. Two things go through it:
 *
 * - **Knob and keys.** The launcher offers every KnobKey and DotKey event to the plugins before it acts on it
 *   itself. The event is passed to the Deckhand app in front as an ordered broadcast ([MODULE_EVENT]); the app's
 *   page says whether it used it. Used: the event is consumed. Not used (no Deckhand app in front, or a page
 *   without knob support): it is handed back, and the bar does what it always did with it.
 * - **Live cards.** One card per installed Deckhand app for the launcher's pages, with the app's line from
 *   Deckhand on the Mac (`/home/glance.json`, the same lines as Home's tiles), refreshed once a minute while a card
 *   is on a page. A tap on a card opens the app.
 *
 * Nothing here goes to the desktop: no hotkeys, no host actions, no messages to the PC client.
 */
class PluginService : Service() {

    companion object {
        private const val TAG = "DeckhandPlugin"
        private const val CHANNEL = "plugin"
        private const val OUR_PREFIX = "nl.denoronha.deckhand."
        const val MODULE_EVENT = "nl.denoronha.deckhand.MODULE"
        private const val CATALOG = "https://a2ui.org/specification/v0_9_1/catalogs/basic/catalog.json"
        private const val GLANCE_EVERY_MS = 60_000L
        private const val HOME_ASSISTANT_TOGGLE = "vivocube.home_assistant.toggle"
        private const val RELOAD_HOME_ASSISTANT = "reload-home-assistant"
        /** Not pages with a line of their own. */
        private val NO_CARD = setOf("home", "screensaver")

        fun start(ctx: Context) {
            try { ctx.startForegroundService(Intent(ctx, PluginService::class.java)) } catch (e: Exception) { Log.w(TAG, "Could not start the plugin service", e) }
        }

        fun reloadHomeAssistant(context: Context) {
            context.startForegroundService(Intent(context, PluginService::class.java).setAction(RELOAD_HOME_ASSISTANT))
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var client: PluginClient? = null
    private lateinit var homeAssistant: HomeAssistantCubeRuntime
    /** Cards on a launcher page: instance id to layout id, learned from the launcher's render notices. */
    private val instances = ConcurrentHashMap<String, String>()
    @Volatile private var glance: JSONObject? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        getSystemService(NotificationManager::class.java)
            ?.createNotificationChannel(NotificationChannel(CHANNEL, "Deckhand plugin", NotificationManager.IMPORTANCE_MIN))
        startForeground(1, Notification.Builder(this, CHANNEL).setContentTitle("Deckhand")
            .setContentText("Knob, keys and live cards").setSmallIcon(android.R.drawable.ic_menu_info_details).build())
        homeAssistant = HomeAssistantCubeRuntime(applicationContext)
        connect()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == RELOAD_HOME_ASSISTANT) homeAssistant.reload()
        return START_STICKY
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        try { client?.stop() } catch (_: Exception) {}
        client = null
        homeAssistant.close()
        super.onDestroy()
    }

    private fun connect() {
        val c = PluginClient()
        c.setRegisterConfig(RegisterPayload().apply { name = "Deckhand"; packageName = this@PluginService.packageName; isConfig = false; supportsA2UI = true })
        c.setActionsConfig(ActionsPayload(listOf(ActionSummary().apply {
            actionId = HOME_ASSISTANT_TOGGLE
            name = "Toggle VivoCube light or switch"
            description = "Toggle the light or switch configured in Deckhand when its VivoCube card is visible."
        })))
        c.setPluginListener(Listener())
        client = c
        c.startAsync().exceptionally { e -> Log.w(TAG, "No plugin channel on this bar (launcher before 1.0.10?): ${e.message}"); null }
    }

    private inner class Listener : PluginListener {
        override fun onCall(payload: CallPayload, responder: CallResponder) {
            if (payload.actionId != HOME_ASSISTANT_TOGGLE) {
                responder.sendError("UNKNOWN_ACTION", "No such Deckhand action", false, null)
                return
            }
            homeAssistant.toggle { accepted ->
                if (accepted) responder.sendSuccess(mapOf("accepted" to true))
                else responder.sendError("NOT_READY", "The Home Assistant VivoCube card is unavailable or inactive", false, null)
            }
        }

        override fun onRegisterSuccess(payload: RegisterResultPayload) {
            Log.i(TAG, "Registered with the bar's launcher")
            client?.subscribeModuleEvents(ModuleType.DOT_KEY, ModuleType.KNOB_KEY)
            try {
                client?.queryModules()?.thenAccept { r -> Log.i(TAG, "Modules: " + (r?.modules?.joinToString { "${it.module}${if (it.online) "" else " (offline)"}" } ?: "none")) }
            } catch (_: Exception) {}
        }

        override fun onRegisterFailed(t: Throwable) { Log.w(TAG, "The launcher refused the plugin: ${t.message}") }

        // ---- knob and keys ---------------------------------------------------------------------

        override fun onModuleEvent(payload: ModuleEventPayload, responder: ModuleEventResponder) {
            val ev = payload.event as? Map<*, *>
            Log.d(TAG, "${payload.module} ${payload.action} (${payload.appState})")
            fun num(k: String) = (ev?.get(k) as? Number)?.toInt()
            val intent = Intent(MODULE_EVENT).addFlags(Intent.FLAG_RECEIVER_FOREGROUND)
                .putExtra("module", payload.module?.name ?: return responder.ignore("no module"))
                .putExtra("action", payload.action ?: "")
            if (payload.action == "rotate") intent.putExtra("value", num("value") ?: 0)
            else intent.putExtra("key", num("keyCode") ?: -1).putExtra("down", num("action") == 1).putExtra("repeat", num("repeatCount") ?: 0)
            // The app in front listens only while it is in front (and only to a sender signed like Home). Its page
            // answers with result 1 when it used the event; no listener leaves the 0 this starts with.
            try {
                sendOrderedBroadcast(intent, null, object : BroadcastReceiver() {
                    override fun onReceive(context: Context, i: Intent) { if (resultCode == 1) responder.consume() else responder.ignore("not used") }
                }, main, 0, null, null)
            } catch (e: Exception) { responder.ignore("broadcast failed") }
        }

        // ---- live cards ------------------------------------------------------------------------

        override fun onA2UIDataRequest(): List<A2UIItem> = cardPages().map { (page, label) ->
            A2UIItem(layoutId(page), page, label, 261, cardUi(page, label).toString())
        }.also { Log.i(TAG, "The launcher asked for the cards: ${it.size}") }

        override fun onA2UIRender(payload: A2UIRenderPayload, responder: A2UIRenderResponder) {
            val instance = payload.instanceId; val layout = payload.layoutId
            Log.i(TAG, "Card on a page: $layout (${payload.stage})")
            if (instance != null && layout != null) {
                val first = instances.isEmpty()
                instances[instance] = layout
                if (first) { main.removeCallbacks(glancePoll); main.post(glancePoll) } else pushOne(instance, layout)
            }
            responder.sendSuccess()
        }

        override fun onA2UIActionCall(payload: A2UIActionCallPayload, responder: A2UIActionCallResponder) {
            val page = (payload.context?.get("page") as? String) ?: payload.cardId
            val launch = page?.takeIf { payload.actionName == "open" && it.matches(Regex("^[a-z0-9]{1,30}$")) }
                ?.let { packageManager.getLaunchIntentForPackage(OUR_PREFIX + it) }
            if (launch == null) { responder.sendError("NO_HANDLER", "no such app", false); return }
            main.post { try { startActivity(launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (e: Exception) { Log.w(TAG, "Cannot open $page", e) } }
            responder.sendSuccess(mapOf("handled" to true))
        }
    }

    private fun layoutId(page: String) = "deckhand-$page"

    /** The installed Deckhand apps: page id and label. */
    private fun cardPages(): List<Pair<String, String>> =
        packageManager.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .filter { it.activityInfo.packageName.startsWith(OUR_PREFIX) }
            .map { it.activityInfo.packageName.removePrefix(OUR_PREFIX) to it.loadLabel(packageManager).toString() }
            .filter { it.first !in NO_CARD }.distinctBy { it.first }.sortedBy { it.second.lowercase() }

    /** What a card shows: the app's name, its line from the Mac, and under it the count or the temperature. */
    private fun cardData(page: String, label: String): JSONObject {
        val g = glance?.optJSONObject("apps")?.optJSONObject(page)
        val n = g?.optInt("badge", 0) ?: 0
        return JSONObject().put("title", label)
            .put("line", g?.optString("line").orEmpty().ifEmpty { if (glance == null) "Waiting for the Mac…" else "Open" })
            .put("sub", listOfNotNull(g?.optString("temp")?.takeIf { it.isNotEmpty() }, if (n > 0) "$n new" else null).joinToString("  ·  "))
    }

    /** The card as A2UI 0.9.1 messages: a dark card that is one button, three lines of text bound to the data. */
    private fun cardUi(page: String, label: String): JSONArray {
        val id = layoutId(page)
        fun text(name: String, variant: String, color: String, bold: Boolean = false) = JSONObject().put("id", name).put("component", "Text")
            .put("text", JSONObject().put("path", "/$name")).put("variant", variant)
            .put("style", JSONObject().put("textColor", color).put("textStyle", if (bold) "bold" else "normal"))
        val components = JSONArray()
            .put(JSONObject().put("id", "root").put("component", "Card").put("child", "open")
                .put("style", JSONObject().put("background", JSONObject().put("color", "#FF15171C").put("cornerRadius", 28)).put("padding", 6)))
            .put(JSONObject().put("id", "open").put("component", "Button").put("variant", "borderless").put("child", "lines")
                .put("action", JSONObject().put("event", JSONObject().put("name", "open").put("context", JSONObject().put("page", page)))))
            .put(JSONObject().put("id", "lines").put("component", "Column").put("children", JSONArray().put("title").put("line").put("sub")))
            .put(text("title", "h5", "#FF8A8F99"))
            .put(text("line", "h4", "#FFFFFFFF", bold = true))
            .put(text("sub", "caption", "#FF64D2FF"))
        fun envelope(key: String, body: JSONObject) = JSONObject().put("version", "v0.9.1").put(key, body.put("surfaceId", id))
        return JSONArray()
            .put(envelope("createSurface", JSONObject().put("catalogId", CATALOG).put("theme", JSONObject().put("primaryColor", "#64D2FF"))))
            .put(envelope("updateComponents", JSONObject().put("components", components)))
            .put(envelope("updateDataModel", JSONObject().put("value", cardData(page, label))))
    }

    private fun pushOne(instance: String, layout: String) {
        val page = layout.removePrefix("deckhand-")
        val label = cardPages().firstOrNull { it.first == page }?.second ?: page
        val body = JSONObject().put("version", "v0.9.1").put("updateDataModel", JSONObject().put("surfaceId", layout).put("value", cardData(page, label)))
        try {
            client?.sendA2UIUpdateDataModel(instance, layout, body.toString(), false)?.thenAccept { ack ->
                // A card that was taken off its page: stop refreshing it.
                if (ack?.success == false) instances.remove(instance)
            }
        } catch (e: Exception) { Log.d(TAG, "card update: ${e.message}") }
    }

    /** Once a minute while a card is on a page: the lines from the Mac, then every card. */
    private val glancePoll = object : Runnable {
        override fun run() {
            if (instances.isEmpty()) return
            Thread({
                fetchGlance()?.let { glance = it }
                for ((instance, layout) in instances) pushOne(instance, layout)
            }, "deckhand-cards").apply { isDaemon = true }.start()
            main.postDelayed(this, GLANCE_EVERY_MS)
        }
    }

    /** `/home/glance.json` from the Mac whose address and key Deckhand pushed over adb ([MacLink]). */
    private fun fetchGlance(): JSONObject? {
        val base = MacLink.base(this) ?: return null
        val key = MacLink.key(this) ?: return null
        return try {
            val conn = URL("$base/home/glance.json").openConnection() as HttpURLConnection
            conn.connectTimeout = 3_000; conn.readTimeout = 3_000; conn.useCaches = false
            conn.setRequestProperty(MacLink.HEADER, key)
            try {
                if (conn.responseCode != 200) null
                else JSONObject(String(conn.inputStream.use { s -> val out = java.io.ByteArrayOutputStream(); val buf = ByteArray(8192)
                    while (out.size() < 262_144) { val n = s.read(buf); if (n < 0) break; out.write(buf, 0, n) }; out.toByteArray() }, Charsets.UTF_8))
            } finally { conn.disconnect() }
        } catch (e: Exception) { Log.d(TAG, "glance: ${e.message}"); null }
    }
}
