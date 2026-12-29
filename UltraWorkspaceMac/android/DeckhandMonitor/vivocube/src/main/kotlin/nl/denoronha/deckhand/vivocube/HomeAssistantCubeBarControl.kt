package nl.denoronha.deckhand.vivocube

import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

internal class HomeAssistantCubeBarControl(
    private val ip: String,
    private val token: String,
    certPin: String,
    private val port: Int = 7431,
) {
    private val pin = certPin.takeIf { it.matches(Regex("[0-9a-fA-F]{64}")) }
        ?.chunked(2)?.map { it.toInt(16).toByte() }?.toByteArray()

    @Synchronized
    fun reconcile(serial: String, layer: Int, widget: Int, widgets: Set<Int>): Boolean {
        if (layer !in IDS || widget !in widgets || widgets.any { it !in IDS }) return false
        var selectionRead = false
        withConnection(serial) { connection ->
            val current = connection.readSelection(serial) ?: return@withConnection false
            selectionRead = true
            if (current.layer != layer || current.widget !in widgets || current.widget == widget) {
                return@withConnection true
            }

            val value = (layer.toLong() shl 16) or widget.toLong()
            connection.request(WRITE_PROPERTY, property(serial).put("value", value)) != null
        }
        return selectionRead
    }

    @Synchronized
    fun isActive(serial: String, layer: Int, widgets: Set<Int>): Boolean {
        if (layer !in IDS || widgets.isEmpty() || widgets.any { it !in IDS }) return false
        return withConnection(serial) { connection ->
            val current = connection.readSelection(serial) ?: return@withConnection false
            current.layer == layer && current.widget in widgets
        }
    }

    private fun withConnection(serial: String, action: (Connection) -> Boolean): Boolean {
        val expectedPin = pin ?: return false
        if (serial.isBlank() || ip.isBlank() || token.isBlank() || port !in 1..65535) return false
        return try {
            val sslContext = SSLContext.getInstance("TLS")
            sslContext.init(null, arrayOf(PinnedCertificate(expectedPin)), null)
            Socket().use { raw ->
                raw.connect(InetSocketAddress(ip, port), CONNECT_TIMEOUT_MS)
                val socket = sslContext.socketFactory.createSocket(raw, TLS_HOST, port, true) as SSLSocket
                socket.use {
                    socket.soTimeout = CONNECT_TIMEOUT_MS
                    socket.enabledProtocols = socket.supportedProtocols
                        .filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
                    socket.sslParameters = socket.sslParameters.apply {
                        serverNames = listOf(SNIHostName(TLS_HOST))
                    }
                    socket.startHandshake()
                    val connection = Connection(socket)
                    connection.request(AUTH, token) != null && action(connection)
                }
            }
        } catch (_: IOException) {
            false
        } catch (_: GeneralSecurityException) {
            false
        } catch (_: JSONException) {
            false
        }
    }

    private class PinnedCertificate(private val pin: ByteArray) : X509TrustManager {
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

        override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) {
            throw CertificateException("Client certificates are unsupported")
        }

        override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) {
            val certificate = chain.firstOrNull() ?: throw CertificateException("Missing CoreBar certificate")
            val digest = MessageDigest.getInstance("SHA-256").digest(certificate.encoded)
            if (!MessageDigest.isEqual(digest, pin)) {
                throw CertificateException("CoreBar certificate changed")
            }
        }
    }

    private data class Selection(val layer: Int, val widget: Int)

    private class Connection(private val socket: SSLSocket) {
        private val input = socket.inputStream
        private val output = socket.outputStream
        private val buffer = ByteArray(2048)
        private var offset = 0
        private var length = 0

        fun readSelection(serial: String): Selection? {
            val reply = request(READ_PROPERTY, property(serial).put("extra", JSONObject.NULL)) ?: return null
            val value = reply.optJSONObject("data")?.number("result") ?: return null
            if (value !in 0L..0xFFFF_FFFFL) return null
            return Selection((value ushr 16).toInt(), (value and 0xFFFF).toInt())
        }

        fun request(act: Int, data: Any): JSONObject? {
            val id = UUID.randomUUID().toString().replace("-", "")
            val message = JSONObject().put("act", act).put("id", id).put("data", data)
            output.write("$message\n".toByteArray(Charsets.UTF_8))
            output.flush()

            val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(REPLY_TIMEOUT_MS)
            while (true) {
                val line = readLine(deadline) ?: return null
                val reply = try { JSONObject(line) } catch (_: JSONException) { continue }
                val matches = if (act == AUTH) reply.number("act") == AUTH.toLong() else reply.optString("id") == id
                if (matches) return reply.takeIf { it.number("code") == 200L }
            }
        }

        private fun readLine(deadline: Long): String? {
            val line = ByteArrayOutputStream()
            while (line.size() < MAX_REPLY_BYTES) {
                if (offset == length) {
                    val remaining = deadline - System.nanoTime()
                    if (remaining <= 0) return null
                    socket.soTimeout = TimeUnit.NANOSECONDS.toMillis(remaining).toInt().coerceAtLeast(1)
                    length = input.read(buffer)
                    offset = 0
                    if (length <= 0) return null
                }
                val byte = buffer[offset++].toInt()
                if (byte == '\n'.code) return line.toString(Charsets.UTF_8.name())
                line.write(byte)
            }
            return null
        }
    }

    private companion object {
        const val TLS_HOST = "ultrabar.local"
        const val AUTH = 100
        const val READ_PROPERTY = 30200
        const val WRITE_PROPERTY = 30201
        const val CONNECT_TIMEOUT_MS = 3_000
        const val REPLY_TIMEOUT_MS = 5_000L
        const val MAX_REPLY_BYTES = 64 * 1024
        val IDS = 1..0xFFFF

        fun property(serial: String): JSONObject = JSONObject()
            .put("serialNo", serial).put("deviceId", 256).put("propertyId", 9)

        fun JSONObject.number(key: String): Long? = opt(key)?.toString()?.toLongOrNull()
    }
}
