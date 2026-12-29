package nl.denoronha.deckhand.vivocube

import org.junit.Assert.assertEquals
import org.junit.Test

class HomeAssistantConfigurationTest {
    @Test
    fun keepsTheSingleSavedUrl() {
        assertEquals(
            "https://ha.example.test/ha",
            savedHomeAssistantUrl("https://ha.example.test/ha/", null, null, false),
        )
    }

    @Test
    fun migratesDualUrlsToTheirExternalHttpsUrl() {
        assertEquals(
            "https://ha.example.test/",
            savedHomeAssistantUrl(null, "http://192.168.1.2:8123", "https://ha.example.test", true),
        )
    }

    @Test
    fun keepsAnOptedInPrivateUrlWhenItWasTheOnlyConfiguredUrl() {
        assertEquals(
            "http://192.168.1.2:8123/",
            savedHomeAssistantUrl(null, "http://192.168.1.2:8123", null, true),
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsAnUnapprovedPrivateHttpUrl() {
        savedHomeAssistantUrl("http://192.168.1.2:8123", null, null, false)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsPublicHttpEvenWithLocalHttpEnabled() {
        savedHomeAssistantUrl("http://1.1.1.1:8123", null, null, true)
    }
}
