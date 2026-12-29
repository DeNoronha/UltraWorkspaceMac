package nl.denoronha.deckhand.monitor.kiosk

import java.net.URI
import java.net.URISyntaxException
import java.util.Locale
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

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

    private fun address(raw: String): Address? {
        if (raw.any { it.isWhitespace() || it.isISOControl() || it == '\\' }) return null
        val uri = try { URI(raw) } catch (_: URISyntaxException) { return null }
        val authority = uri.rawAuthority ?: return null
        if ('@' in authority) return null
        val url = raw.toHttpUrlOrNull() ?: return null
        return Address(url.scheme, url.host, url.port, canonicalEscapes(url.encodedPath),
            url.encodedQuery?.let(::canonicalEscapes))
    }

    fun isBrowserUrl(url: String): Boolean = address(url) != null

    fun allows(config: KioskConfig, url: String): Boolean {
        val target = address(url) ?: return false
        return !config.restrictNavigation || target == address(config.url) ||
            config.allowedUrls.any { target == address(it) }
    }
}
