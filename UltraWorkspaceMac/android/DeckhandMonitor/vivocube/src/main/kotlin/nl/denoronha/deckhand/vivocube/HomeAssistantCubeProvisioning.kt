package nl.denoronha.deckhand.vivocube

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.security.spec.PKCS8EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class HomeAssistantCubeProvisioning : ContentProvider() {
    companion object {
        internal fun load(context: Context): HomeAssistantConfiguration = HomeAssistantCubeStore.load(context)

        internal fun target(json: JSONObject): HomeAssistantTarget =
            HomeAssistantCubeStore.run { json.entity() }

        internal fun setupCode(context: Context): String = MessageDigest.getInstance("SHA-256")
            .digest(decode(HomeAssistantCubeStore.publicKey(context)))
            .take(6).joinToString("") { "%02X".format(it.toInt() and 0xff) }
    }

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val app = requireNotNull(context).applicationContext
        app.enforceCallingPermission("android.permission.DUMP", "Home Assistant setup requires the debug bridge")
        val callingIdentity = Binder.clearCallingIdentity()
        val body = try {
            when (method) {
                "deviceKey" -> HomeAssistantCubeStore.deviceKey(app).put("ok", true)
                "start" -> {
                    VivoCubePluginService.start(app)
                    JSONObject().put("ok", true)
                }
                "status" -> {
                    val status = VivoCubePluginService.status()
                    val settings = load(app)
                    val cubeConfigured = settings.cube != null
                    JSONObject().put("ok", true)
                        .put("launcherConnected", status.launcherConnected)
                        .put("vivoCubeDetected", status.vivoCubeDetected ?: JSONObject.NULL)
                        .put("configuredCubeReachable", status.configuredCubeReachable.takeIf { cubeConfigured } ?: JSONObject.NULL)
                        .put("wiredTapListening", status.wiredTapListening.takeIf { cubeConfigured } ?: JSONObject.NULL)
                        .put("homeAssistantConfigured", settings.credentials != null)
                        .put("homeAssistantCubeConfigured", cubeConfigured)
                }
                "save", "saveConnection", "clearConnection" -> {
                    HomeAssistantCubeStore.save(app, arg, method)
                    VivoCubePluginService.start(app, reload = true)
                    JSONObject().put("ok", true)
                }
                else -> errorReply("Unknown Home Assistant setup command.")
            }
        } catch (_: StaleHomeAssistantSetup) {
            errorReply("The settings changed on this CoreBar. Reload the setup information and try again.")
        } catch (_: IllegalArgumentException) {
            errorReply("Check the Home Assistant and VivoCube settings.")
        } catch (_: Exception) {
            errorReply("The CoreBar could not apply the Home Assistant settings.")
        } finally {
            Binder.restoreCallingIdentity(callingIdentity)
        }
        return Bundle().apply { putString("result", encode(body.toString().toByteArray())) }
    }

    private fun errorReply(message: String) = JSONObject().put("ok", false).put("error", message)

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
        selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}

private fun encode(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.NO_WRAP)
private fun decode(value: String): ByteArray = Base64.decode(value, Base64.DEFAULT)

private class StaleHomeAssistantSetup : Exception()

private object HomeAssistantCubeStore {
    private const val STORAGE_KEY = "home-assistant-cube-storage-v1"
    private const val CIPHER = "AES/GCM/NoPadding"
    private const val NONCE_BYTES = 12
    private const val TAG_BYTES = 16
    private const val MAX_ARGUMENT = 32_768
    private const val MAX_CONFIG = 16_384
    private val random = SecureRandom()
    private val certPin = Regex("[0-9a-fA-F]{64}")

    @Synchronized
    fun deviceKey(context: Context): JSONObject = JSONObject()
        .put("key", identity(context).getString("key"))
        .put("revision", configuration(context).getString("revision"))

    @Synchronized
    fun publicKey(context: Context): String = identity(context).getString("key")

    @Synchronized
    fun load(context: Context): HomeAssistantConfiguration {
        val saved = read(context, "configuration")
        val cube = saved?.optJSONObject("settings")
        val credentials = (saved?.optJSONObject("connection") ?: cube)?.let(::readCredentials)
        return HomeAssistantConfiguration(credentials, cube, saved?.dashboardTargets())
    }

    @Synchronized
    fun save(context: Context, arg: String?, method: String) {
        val payload = open(identity(context), arg)
        val saved = configuration(context)
        if (payload.getString("revision") != saved.getString("revision")) {
            throw StaleHomeAssistantSetup()
        }

        val updated = JSONObject().put("revision", newRevision())
        if (method == "clearConnection") {
            write(context, "configuration", updated)
            return
        }

        val connectionOnly = method == "saveConnection"
        val existingCube = saved.optJSONObject("settings")
        val existingConnection = saved.optJSONObject("connection") ?: existingCube
        val hasCredentials = payload.has("baseURL") || payload.has("internalURL") || payload.has("externalURL")
        val credentials = if (connectionOnly || hasCredentials) payload else existingConnection
        if (credentials != null) updated.put("connection", readCredentials(credentials).toJSON())

        if (connectionOnly) {
            if (existingCube != null) updated.put("settings", cleanCube(existingCube))
        } else {
            val enabled = payload.get("enabled")
            require(enabled is Boolean)
            if (enabled) {
                require(credentials != null)
                updated.put("settings", cleanCube(payload))
            }
        }

        val targets = when {
            connectionOnly && payload.has("entities") -> payload.getJSONArray("entities").targets()
            connectionOnly && payload.has("entityID") -> if (payload.isNull("entityID")) null else listOf(payload.entity())
            else -> saved.dashboardTargets()
        }
        if (targets != null) updated.put("entities", JSONArray(targets.map { it.toJSON() }))

        write(context, "configuration", updated)
    }

    private fun JSONObject.dashboardTargets(): List<HomeAssistantTarget>? = when {
        has("entities") -> getJSONArray("entities").targets()
        else -> optJSONObject("dashboard")?.let { listOf(it.entity()) }
    }

    private fun JSONArray.targets(): List<HomeAssistantTarget> {
        require(length() <= MAX_DASHBOARD_ENTITIES)
        return validateDashboardTargets(List(length()) { getJSONObject(it).entity() })
    }

    private fun readCredentials(raw: JSONObject): HomeAssistantCredentials {
        val allowLocalHTTP = if (raw.has("allowLocalHTTP")) {
            raw.get("allowLocalHTTP").also { require(it is Boolean) } as Boolean
        } else false
        fun url(key: String) = if (raw.isNull(key)) null else raw.string(key, 2048)
        return HomeAssistantCredentials(
            savedHomeAssistantUrl(url("baseURL"), url("internalURL"), url("externalURL"), allowLocalHTTP),
            normalizeHomeAssistantToken(raw.string("token", 4096)),
            allowLocalHTTP,
        )
    }

    private fun cleanCube(raw: JSONObject): JSONObject {
        val port = raw.get("coreBarPort")
        require(port is Int && port in 1..65535)
        val coreBarToken = raw.string("coreBarToken", 1024)
        val pin = raw.string("coreBarCertPin", 64)
        require(certPin.matches(pin))
        val serial = raw.string("serial", 128)
        val layer = raw.get("layer")
        require(layer is Int && layer in 1..6)

        val cleaned = raw.entity().toJSON().put("enabled", true).put("coreBarPort", port)
            .put("coreBarToken", coreBarToken).put("coreBarCertPin", pin.lowercase())
            .put("serial", serial).put("layer", layer)
        if (raw.has("widgets")) {
            val widgets = HomeAssistantCubeWidgets.from(raw.getJSONObject("widgets"))
            require(widgets.all.size == 3 && widgets.all.all { it in 1..255 })
            cleaned.put("widgets", widgets.toJSON())
        }
        if (raw.has("wiredNode")) {
            val node = raw.get("wiredNode")
            require(raw.has("widgets") && node is Int && node in 1..1022)
            cleaned.put("wiredNode", node)
        }
        return cleaned
    }

    internal fun JSONObject.entity(): HomeAssistantTarget {
        val id = string("entityID", 255)
        require(homeAssistantEntityId.matches(id))
        val name = if (isNull("entityName")) null else string("entityName", 255).trim().ifEmpty { null }
        return HomeAssistantTarget(id, name)
    }

    private fun JSONObject.string(name: String, limit: Int): String {
        val value = get(name)
        require(value is String && value.length in 1..limit && value.none { it.isISOControl() })
        return value
    }

    private fun configuration(context: Context): JSONObject = read(context, "configuration")
        ?: JSONObject().put("revision", newRevision()).also { write(context, "configuration", it) }

    private fun newRevision(): String = encode(ByteArray(16).also(random::nextBytes))

    private fun identity(context: Context): JSONObject = read(context, "identity") ?: run {
        val pair = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        val point = (pair.public as ECPublicKey).w
        fun unsignedCoordinate(coordinate: BigInteger): ByteArray {
            val bytes = coordinate.toByteArray().takeLast(32).toByteArray()
            return ByteArray(32 - bytes.size) + bytes
        }
        val publicKey = byteArrayOf(4) + unsignedCoordinate(point.affineX) + unsignedCoordinate(point.affineY)
        JSONObject().put("key", encode(publicKey)).put("privateKey", encode(pair.private.encoded)).also {
            write(context, "identity", it)
        }
    }

    private fun open(identity: JSONObject, envelope: String?): JSONObject {
        require(envelope != null && envelope.length in 1..MAX_ARGUMENT)
        val data = JSONObject(decode(envelope).toString(Charsets.UTF_8))
        val peer = decode(data.getString("key"))
        require(peer.size == 65 && peer[0] == 4.toByte())
        val params = AlgorithmParameters.getInstance("EC").run {
            init(ECGenParameterSpec("secp256r1"))
            getParameterSpec(ECParameterSpec::class.java)
        }
        val point = ECPoint(BigInteger(1, peer.copyOfRange(1, 33)), BigInteger(1, peer.copyOfRange(33, 65)))
        val factory = KeyFactory.getInstance("EC")
        val publicKey = factory.generatePublic(ECPublicKeySpec(point, params))
        val privateKey = factory.generatePrivate(PKCS8EncodedKeySpec(decode(identity.getString("privateKey"))))
        val shared = KeyAgreement.getInstance("ECDH").run {
            init(privateKey)
            doPhase(publicKey, true)
            generateSecret()
        }
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(ByteArray(32), "HmacSHA256"))
        val extracted = mac.doFinal(shared)
        mac.init(SecretKeySpec(extracted, "HmacSHA256"))
        val derived = mac.doFinal("Home Assistant Cube provisioning v1".toByteArray() + byteArrayOf(1))
        val sealed = decode(data.getString("sealed"))
        require(sealed.size in (NONCE_BYTES + TAG_BYTES + 1)..(NONCE_BYTES + TAG_BYTES + MAX_CONFIG))
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(derived, "AES"), GCMParameterSpec(128, sealed, 0, NONCE_BYTES))
        return JSONObject(cipher.doFinal(sealed, NONCE_BYTES, sealed.size - NONCE_BYTES).toString(Charsets.UTF_8))
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return store.getKey(STORAGE_KEY, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(STORAGE_KEY, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            generateKey()
        }
    }

    private fun file(context: Context, name: String) =
        AtomicFile(File(context.noBackupFilesDir, "home-assistant-cube-$name"))

    private fun read(context: Context, name: String): JSONObject? {
        val bytes = try { file(context, name).readFully() } catch (_: FileNotFoundException) { return null }
        require(bytes.size > NONCE_BYTES + TAG_BYTES)
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, NONCE_BYTES))
        cipher.updateAAD(name.toByteArray())
        return JSONObject(cipher.doFinal(bytes, NONCE_BYTES, bytes.size - NONCE_BYTES).toString(Charsets.UTF_8))
    }

    private fun write(context: Context, name: String, value: JSONObject) {
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(name.toByteArray())
        val bytes = cipher.iv + cipher.doFinal(value.toString().toByteArray())
        val file = file(context, name)
        val output = file.startWrite()
        try {
            output.write(bytes)
            file.finishWrite(output)
        } catch (failure: Exception) {
            file.failWrite(output)
            throw failure
        }
    }
}
