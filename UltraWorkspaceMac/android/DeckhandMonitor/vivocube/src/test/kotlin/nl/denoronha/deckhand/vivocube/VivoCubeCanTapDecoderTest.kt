package nl.denoronha.deckhand.vivocube

import org.junit.Assert.assertEquals
import org.junit.Test

class VivoCubeCanTapDecoderTest {
    @Test
    fun reassemblesReleaseWithShortFragmentFirst() {
        val decoder = VivoCubeCanTapDecoder(sourceNode = 22, widgetIDs = setOf(101))
        val frames = listOf(
            "001630220e0da56b",
            "0000221c06a5b665",
            "0100000001",
            "001630220e0dac54",
            "0000221d06ace265",
            "0100000002",
            "001630220e0da27e",
            "0100000000",
            "0000221e06a27565",
            "0100000000",
            "0000221e06a27565",
        )
        val taps = frames.mapIndexedNotNull { index, hex ->
            val data = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            decoder.receive(0x416, data, index * 20L)
        }
        assertEquals(listOf(101), taps)
    }
}
