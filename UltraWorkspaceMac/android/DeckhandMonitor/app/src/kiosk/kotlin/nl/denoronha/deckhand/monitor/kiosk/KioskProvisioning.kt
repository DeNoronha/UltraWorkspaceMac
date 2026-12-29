package nl.denoronha.deckhand.monitor.kiosk

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.util.Base64
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal object KioskStore {
    private const val PREFERENCES = "kiosk-browser"
    private const val SETTINGS = "settings"
    const val MAX_BYTES = 48 * 1024

    private fun preferences(context: Context) = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    @Synchronized
    fun snapshot(context: Context): JSONObject =
        preferences(context).getString(SETTINGS, null)?.let(::JSONObject) ?: JSONObject().put("revision", 0)

    fun read(context: Context): KioskConfig? = try {
        snapshot(context).optJSONObject("config")?.let(::decode)
    } catch (_: JSONException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    @Synchronized
    fun save(context: Context, update: JSONObject): JSONObject? {
        val revision = snapshot(context).getInt("revision")
        if (update.getInt("revision") != revision) return null
        val settings = decode(update.getJSONObject("config"))
        val saved = JSONObject().put("revision", revision + 1).put("config", JSONObject()
            .put("url", settings.url)
            .put("restrictNavigation", settings.restrictNavigation)
            .put("allowedUrls", JSONArray(settings.allowedUrls))
            .put("css", settings.css)
            .put("zoomPercent", settings.zoomPercent))
        check(preferences(context).edit().putString(SETTINGS, saved.toString()).commit())
        return saved
    }

    private fun decode(data: JSONObject): KioskConfig {
        val url = data.getString("url").trim()
        require(KioskNavigation.isBrowserUrl(url)) { "Enter an HTTP or HTTPS start URL without a username or password." }
        val list = data.getJSONArray("allowedUrls")
        val allowed = (0 until list.length()).map { list.getString(it).trim() }.filter(String::isNotEmpty).distinct()
        require(allowed.all(KioskNavigation::isBrowserUrl)) { "Enter a valid HTTP or HTTPS URL on each allowed line." }
        val zoom = if (data.has("zoomPercent")) data.getInt("zoomPercent") else 100
        require(zoom in 50..200) { "Enter a zoom between 50% and 200%." }
        return KioskConfig(url, data.getBoolean("restrictNavigation"), allowed, data.getString("css"), zoom)
    }
}

class KioskProvisioning : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val app = requireNotNull(context).applicationContext
        app.enforceCallingPermission("android.permission.DUMP", "Kiosk setup requires the debug bridge")
        val response = try {
            val settings = when (method) {
                "list" -> KioskStore.snapshot(app)
                "save" -> {
                    val maximumEncoded = ((KioskStore.MAX_BYTES + 2) / 3) * 4
                    if (arg == null || arg.length !in 1..maximumEncoded) {
                        return reply(failure("Kiosk settings are missing or exceed 48 KB."))
                    }
                    val bytes = Base64.decode(arg, Base64.NO_WRAP)
                    if (bytes.size > KioskStore.MAX_BYTES) return reply(failure("Kiosk settings exceed 48 KB."))
                    KioskStore.save(app, JSONObject(bytes.toString(Charsets.UTF_8)))
                        ?: return reply(failure("Kiosk settings changed on the CoreBar. Reload them and try again."))
                }
                else -> return reply(failure("Unknown kiosk setup command."))
            }
            settings.put("ok", true)
        } catch (error: IllegalArgumentException) {
            failure(error.message?.takeIf { it.startsWith("Enter ") } ?: "Invalid kiosk settings.")
        } catch (_: JSONException) {
            failure("Invalid kiosk settings.")
        } catch (_: IllegalStateException) {
            failure("The CoreBar could not save kiosk settings.")
        }
        return reply(response)
    }

    private fun failure(message: String) = JSONObject().put("ok", false).put("error", message)

    private fun reply(data: JSONObject) = Bundle().apply {
        putString("data", Base64.encodeToString(data.toString().toByteArray(), Base64.NO_WRAP))
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
