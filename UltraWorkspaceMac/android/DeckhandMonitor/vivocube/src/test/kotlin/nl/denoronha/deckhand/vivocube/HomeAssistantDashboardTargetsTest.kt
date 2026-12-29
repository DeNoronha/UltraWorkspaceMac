package nl.denoronha.deckhand.vivocube

import org.junit.Assert.assertEquals
import org.junit.Test

class HomeAssistantDashboardTargetsTest {
    private val light = HomeAssistantTarget("light.office", "Office")
    private val switch = HomeAssistantTarget("switch.desk", "Desk")

    @Test
    fun keepsDashboardOrderAndDoesNotAddTheCubeTarget() {
        val configured = listOf(switch, light)
        val cube = HomeAssistantTarget("light.hallway", null)

        assertEquals(configured, dashboardTargets(validateDashboardTargets(configured), cube))
    }

    @Test
    fun usesTheCubeTargetWhenThereIsNoDashboardSelection() {
        assertEquals(listOf(light), dashboardTargets(null, light))
    }

    @Test
    fun keepsAnExplicitEmptySelectionEvenWithACubeTarget() {
        assertEquals(emptyList<HomeAssistantTarget>(), dashboardTargets(emptyList(), light))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsDuplicateIdsEvenWithDifferentNames() {
        validateDashboardTargets(listOf(light, light.copy(name = "Office lamp")))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsListsOverTheProvisioningLimit() {
        validateDashboardTargets(List(MAX_DASHBOARD_ENTITIES + 1) { HomeAssistantTarget("switch.outlet_$it", null) })
    }
}
