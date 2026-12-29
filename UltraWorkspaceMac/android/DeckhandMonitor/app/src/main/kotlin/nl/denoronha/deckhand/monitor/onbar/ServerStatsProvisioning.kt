package nl.denoronha.deckhand.monitor.onbar

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.math.BigInteger
import java.net.URI
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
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

internal fun JSONObject.objects(key: String): List<JSONObject> = optJSONArray(key)?.let { array ->
    (0 until array.length()).map { array.getJSONObject(it) }
} ?: emptyList()

internal fun JSONObject.strings(key: String): List<String> = optJSONArray(key)?.let { array ->
    (0 until array.length()).map { array.getString(it) }
} ?: emptyList()

internal object ServerStatsStore {
    private const val KEY = "server-stats-storage-v1"
    private const val CIPHER = "AES/GCM/NoPadding"
    private const val NONCE_BYTES = 12

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return store.getKey(KEY, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            generateKey()
        }
    }

    private fun file(context: Context, name: String) = AtomicFile(File(context.filesDir, "serverstats-$name"))

    private fun read(context: Context, name: String): JSONObject? {
        val saved = try { file(context, name).readFully() } catch (_: FileNotFoundException) { return null }
        require(saved.size > NONCE_BYTES)
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, saved, 0, NONCE_BYTES))
        cipher.updateAAD(name.toByteArray())
        return JSONObject(cipher.doFinal(saved, NONCE_BYTES, saved.size - NONCE_BYTES).toString(Charsets.UTF_8))
    }

    private fun write(context: Context, name: String, data: JSONObject) {
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(name.toByteArray())
        val bytes = cipher.iv + cipher.doFinal(data.toString().toByteArray())
        val file = file(context, name)
        val output = file.startWrite()
        try {
            output.write(bytes)
            file.finishWrite(output)
        } catch (error: Exception) {
            file.failWrite(output)
            throw error
        }
    }

    @Synchronized
    fun config(context: Context): JSONObject = read(context, "sources")
        ?: JSONObject().put("revision", 0).put("sources", JSONArray())

    @Synchronized
    fun save(context: Context, request: JSONObject): JSONObject? {
        val previous = config(context)
        val revision = previous.getLong("revision")
        if (request.getLong("revision") != revision) return null
        val existing = previous.objects("sources").associateBy { it.getString("id") }
        val submitted = request.getJSONArray("sources")
        require(submitted.length() <= 20)
        val sources = (0 until submitted.length()).map {
            val source = submitted.getJSONObject(it)
            clean(source, existing[source.optString("id")], requireMachine = true)
        }
        require(sources.distinctBy { it.getString("id") }.size == sources.size)
        val updated = JSONObject().put("revision", revision + 1).put("sources", JSONArray(sources))
        write(context, "sources", updated)
        return summary(updated)
    }

    fun summary(config: JSONObject): JSONObject = JSONObject().put("revision", config.getLong("revision"))
        .put("sources", JSONArray(config.objects("sources").map(::redact)))

    fun clean(raw: JSONObject, previous: JSONObject?, requireMachine: Boolean): JSONObject {
        val id = raw.getString("id")
        require(id.matches(Regex("[A-Fa-f0-9-]{36}")))
        val provider = raw.getString("provider")
        require(provider in setOf("beszel", "truenas", "glances"))
        val endpoint = raw.getString("url").trim().trimEnd('/')
        require(endpoint.length in 1..512)
        val uri = URI(endpoint)
        require(uri.scheme in setOf("http", "https") && uri.host != null &&
            uri.userInfo == null && uri.fragment == null && uri.query == null)
        if (provider == "truenas") require(uri.scheme == "https")
        val user = raw.optString("username").trim()
        val secret = if (raw.has("secret") && !raw.isNull("secret")) raw.getString("secret")
            else previous?.takeIf {
                it.optString("provider") == provider && it.optString("url") == endpoint && it.optString("username") == user
            }?.optString("secret").orEmpty()
        require(user.length <= 254 && secret.length <= 2048)
        require(secret.isEmpty() || uri.scheme == "https")
        val name = raw.optString("name").trim()
        require(name.length <= 80 && (!requireMachine || name.isNotEmpty()))
        val clean = JSONObject().put("id", id).put("provider", provider).put("url", endpoint)
            .put("name", name).put("username", user).put("secret", secret)
        for (field in listOf("machineId", "cpuSensor", "gpuSensor")) {
            val value = raw.optString(field)
            require(value.length <= 512)
            if (value.isNotEmpty()) clean.put(field, value)
        }
        if (requireMachine && provider == "beszel") require(clean.has("machineId"))
        val storage = raw.strings("storageIds").distinct()
        require(storage.size <= 64 && storage.all { it.length in 1..512 })
        return clean.put("storageIds", JSONArray(storage))
    }

    fun redact(source: JSONObject): JSONObject = JSONObject(source.toString()).apply {
        put("hasSecret", optString("secret").isNotEmpty())
        remove("secret")
    }

    @Synchronized
    fun identity(context: Context): JSONObject = read(context, "identity") ?: run {
        val pair = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        val point = (pair.public as ECPublicKey).w
        fun bytes(value: BigInteger): ByteArray = value.toByteArray().takeLast(32).toByteArray().let {
            ByteArray(32 - it.size) + it
        }
        JSONObject().put("key", Base64.encodeToString(
            byteArrayOf(4) + bytes(point.affineX) + bytes(point.affineY), Base64.NO_WRAP
        )).put("privateKey", Base64.encodeToString(pair.private.encoded, Base64.NO_WRAP)).also {
            write(context, "identity", it)
        }
    }

    fun setupCode(context: Context): String = MessageDigest.getInstance("SHA-256")
        .digest(Base64.decode(identity(context).getString("key"), Base64.DEFAULT))
        .take(6).joinToString("") { "%02X".format(it.toInt() and 0xff) }

    fun open(context: Context, envelope: String?): JSONObject {
        require(envelope != null && envelope.length in 1..96_000)
        val data = JSONObject(Base64.decode(envelope, Base64.DEFAULT).toString(Charsets.UTF_8))
        val peer = Base64.decode(data.getString("key"), Base64.DEFAULT)
        require(peer.size == 65 && peer[0] == 4.toByte())
        val params = AlgorithmParameters.getInstance("EC").run {
            init(ECGenParameterSpec("secp256r1"))
            getParameterSpec(ECParameterSpec::class.java)
        }
        val point = ECPoint(BigInteger(1, peer.copyOfRange(1, 33)), BigInteger(1, peer.copyOfRange(33, 65)))
        val factory = KeyFactory.getInstance("EC")
        val publicKey = factory.generatePublic(ECPublicKeySpec(point, params))
        val privateKey = factory.generatePrivate(PKCS8EncodedKeySpec(
            Base64.decode(identity(context).getString("privateKey"), Base64.DEFAULT)
        ))
        val shared = KeyAgreement.getInstance("ECDH").run {
            init(privateKey)
            doPhase(publicKey, true)
            generateSecret()
        }
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(ByteArray(32), "HmacSHA256"))
        val extracted = mac.doFinal(shared)
        mac.init(SecretKeySpec(extracted, "HmacSHA256"))
        val derived = mac.doFinal("Server Stats provisioning v1".toByteArray() + byteArrayOf(1))
        val sealed = Base64.decode(data.getString("sealed"), Base64.DEFAULT)
        require(sealed.size >= NONCE_BYTES + 16)
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(derived, "AES"), GCMParameterSpec(128, sealed, 0, NONCE_BYTES))
        return JSONObject(cipher.doFinal(sealed, NONCE_BYTES, sealed.size - NONCE_BYTES).toString(Charsets.UTF_8))
    }
}

class ServerStatsProvisioning : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val app = requireNotNull(context).applicationContext
        app.enforceCallingPermission("android.permission.DUMP", "Server Stats setup requires the debug bridge")
        val body = try {
            when (method) {
                "deviceKey" -> JSONObject().put("key", ServerStatsStore.identity(app).getString("key"))
                "list" -> ServerStatsStore.summary(ServerStatsStore.config(app))
                "inspect" -> {
                    val submitted = ServerStatsStore.open(app, arg).getJSONObject("source")
                    val previous = ServerStatsStore.config(app).objects("sources")
                        .firstOrNull { it.optString("id") == submitted.optString("id") }
                    ServerStatsProviders.inspect(ServerStatsStore.clean(submitted, previous, requireMachine = false))
                }
                "save" -> ServerStatsStore.save(app, ServerStatsStore.open(app, arg))
                    ?: return reply(error("Sources changed on the bar. Reload them and try again."))
                else -> return reply(error("Unknown Server Stats setup command."))
            }.put("ok", true)
        } catch (_: SecurityException) {
            error("Check the source credentials and permissions.")
        } catch (_: IllegalArgumentException) {
            error("Check the source details. Credentials require HTTPS.")
        } catch (_: IOException) {
            error("The CoreBar could not complete the source request. Check its network access and certificate.")
        } catch (_: Exception) {
            error("The CoreBar could not apply these Server Stats settings.")
        }
        return reply(body)
    }

    private fun error(message: String) = JSONObject().put("ok", false).put("error", message)

    private fun reply(body: JSONObject) = Bundle().apply {
        putString("data", Base64.encodeToString(body.toString().toByteArray(), Base64.NO_WRAP))
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
        selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
