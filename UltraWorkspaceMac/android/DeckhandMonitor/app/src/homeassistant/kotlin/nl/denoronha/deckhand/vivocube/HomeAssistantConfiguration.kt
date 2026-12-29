package nl.denoronha.deckhand.vivocube

import org.json.JSONObject

internal data class HomeAssistantConfiguration(
    val credentials: HomeAssistantCredentials? = null,
    val cube: JSONObject? = null,
    val dashboard: List<HomeAssistantTarget>? = null,
)

internal data class HomeAssistantCredentials(
    val url: String,
    val token: String,
    val allowLocalHTTP: Boolean,
) {
    fun toJSON(): JSONObject = JSONObject().put("baseURL", url)
        .put("token", token).put("allowLocalHTTP", allowLocalHTTP)
}

internal const val MAX_DASHBOARD_ENTITIES = 32

internal fun dashboardTargets(
    configured: List<HomeAssistantTarget>?, cube: HomeAssistantTarget?,
): List<HomeAssistantTarget> = configured ?: listOfNotNull(cube)

internal fun validateDashboardTargets(targets: List<HomeAssistantTarget>): List<HomeAssistantTarget> {
    require(targets.size <= MAX_DASHBOARD_ENTITIES)
    require(targets.map { it.id }.toSet().size == targets.size)
    return targets
}

internal data class HomeAssistantTarget(val id: String, val name: String?) {
    fun toJSON(): JSONObject = JSONObject().put("entityID", id).apply {
        if (name != null) put("entityName", name)
    }
}

internal fun savedHomeAssistantUrl(
    baseURL: String?, legacyInternalURL: String?, legacyExternalURL: String?, allowLocalHTTP: Boolean,
): String = when {
    baseURL != null -> normalizeHomeAssistantUrl(baseURL, allowLocalHTTP).toString()
    legacyExternalURL != null -> normalizeHomeAssistantUrl(legacyExternalURL, false).toString()
    legacyInternalURL != null -> normalizeHomeAssistantUrl(legacyInternalURL, allowLocalHTTP).toString()
    else -> throw IllegalArgumentException("Enter a Home Assistant URL.")
}
