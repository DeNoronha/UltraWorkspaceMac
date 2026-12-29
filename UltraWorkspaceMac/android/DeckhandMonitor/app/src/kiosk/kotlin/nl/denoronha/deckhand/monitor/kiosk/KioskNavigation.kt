package nl.denoronha.deckhand.monitor.kiosk

import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

internal data class KioskConfig(
    val url: String,
    val restrictNavigation: Boolean,
    val allowedUrls: List<String>,
    val css: String,
    val zoomPercent: Int = 100,
)

internal object KioskNavigation {
    private data class Address(
        val scheme: String,
        val host: String,
        val port: Int,
        val path: String,
        val query: String?,
    )

    private val escape = Regex("%[0-9a-fA-F]{2}")

    private fun canonicalEscapes(value: String): String =
        escape.replace(value) { it.value.uppercase(Locale.ROOT) }

    private fun canonicalPath(raw: String): String {
        val segments = canonicalEscapes(raw.ifEmpty { "/" }).split('/').drop(1)
        val path = mutableListOf<String>()
        segments.forEachIndexed { index, segment ->
            when (segment.replace("%2E", ".")) {
                "." -> if (index == segments.lastIndex) path.add("")
                ".." -> {
                    if (path.isNotEmpty()) path.removeAt(path.lastIndex)
                    if (index == segments.lastIndex) path.add("")
                }
                else -> path.add(segment)
            }
        }
        return "/" + path.joinToString("/")
    }

    private fun address(raw: String): Address? {
        if (raw.any { it.isWhitespace() || it.isISOControl() || it == '\\' }) return null
        val uri = try { URI(raw) } catch (_: URISyntaxException) { return null }
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
        val defaultPort = when (scheme) {
            "http" -> 80
            "https" -> 443
            else -> return null
        }
        val host = uri.host?.lowercase(Locale.ROOT) ?: return null
        if (uri.rawUserInfo != null) return null
        val port = if (uri.port == -1) defaultPort else uri.port
        if (port !in 1..65535) return null

        val ascii = URI(uri.toASCIIString())
        val path = canonicalPath(ascii.rawPath.orEmpty())
        return Address(scheme, host, port, path, ascii.rawQuery?.let(::canonicalEscapes))
    }

    fun isBrowserUrl(url: String): Boolean = address(url) != null

    fun allows(config: KioskConfig, url: String): Boolean {
        val target = address(url) ?: return false
        return !config.restrictNavigation || target == address(config.url) ||
            config.allowedUrls.any { target == address(it) }
    }
}
