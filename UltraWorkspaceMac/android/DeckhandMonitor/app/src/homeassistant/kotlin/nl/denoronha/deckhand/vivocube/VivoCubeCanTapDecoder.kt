package nl.denoronha.deckhand.vivocube

// Tap reports carry a one-byte widget ID even though display selection uses 16 bits.
internal class VivoCubeCanTapDecoder(private val sourceNode: Int, widgetIDs: Set<Int>) {
    private val widgetIDs = widgetIDs.toSet()
    private val transfers = mutableMapOf<Int, Transfer>()
    private val streams = mutableMapOf<Int, Stream>()
    private var pressed: Press? = null

    init {
        require(sourceNode in 0..0xffe)
        require(widgetIDs.isNotEmpty() && widgetIDs.all { it in 1..0xff })
    }

    fun receive(canId: Int, data: ByteArray, elapsedMillis: Long): Int? {
        if (canId !in 0..0x7ff || data.size !in 1..8) return null
        val destination = canId and 0x3ff
        val transfer = transfers[destination]
        if (transfer == null || elapsedMillis - transfer.updatedAt !in 0..TRANSFER_TIMEOUT_MS ||
            !transfer.append(data, elapsedMillis)) {
            transfers.remove(destination)
            startTransfer(destination, data, elapsedMillis)
            return null
        }
        if (transfer.length < transfer.bytes.size) return null
        transfers.remove(destination)
        val payload = transfer.bytes
        if (payload.u8(0) != 0 || crc8(payload, 0, payload.size) != transfer.checksum) return null
        return receiveStream(destination, payload, elapsedMillis)
    }

    private fun startTransfer(destination: Int, header: ByteArray, elapsedMillis: Long) {
        if (header.size != 8 || header.u8(3) != REPORT || header.u8(2) ushr 4 != 3 ||
            ((header.u8(0) and 0x0f) shl 8 or header.u8(1)) != sourceNode ||
            crc8(header, 0, 7) != header.u8(7)) return
        val size = header.u8(5)
        if (size < 2) return
        transfers[destination] = Transfer(ByteArray(size), header.u8(6), elapsedMillis)
    }

    private fun receiveStream(destination: Int, payload: ByteArray, elapsedMillis: Long): Int? {
        val previous = streams.remove(destination)
        val chunk = payload.copyOfRange(1, payload.size)
        val bytes = if (previous != null && elapsedMillis - previous.updatedAt in 0..STREAM_TIMEOUT_MS) {
            previous.bytes + chunk
        } else {
            chunk
        }
        var offset = 0
        var tap: Int? = null
        while (bytes.size - offset >= 6) {
            val start = bytes.u8(offset)
            if ((start != 0 && start != 0xff) || crc8(bytes, offset, offset + 5) != bytes.u8(offset + 5)) {
                offset++
                continue
            }
            val size = bytes.u8(offset + 3)
            val body = offset + 6
            val end = body + size
            if (end > bytes.size) break
            if (crc8(bytes, body, end) != bytes.u8(offset + 4)) {
                offset++
                continue
            }
            if (bytes.u8(offset + 1) == REPORT && size == 6 && bytes.u8(body + 1) == 1 &&
                bytes.u8(body + 2) == 0 && bytes.u8(body + 3) == 0 && bytes.u8(body + 4) == 0) {
                val event = handleButton(bytes.u8(body), bytes.u8(body + 5), elapsedMillis)
                if (tap == null) tap = event
            }
            offset = end
        }
        if (offset < bytes.size) {
            streams[destination] = Stream(bytes.copyOfRange(offset, bytes.size), elapsedMillis)
        }
        return tap
    }

    private fun handleButton(widget: Int, state: Int, elapsedMillis: Long): Int? {
        if (widget !in widgetIDs) return null
        val active = pressed?.takeIf { elapsedMillis - it.startedAt in 0..PRESS_TIMEOUT_MS }
        pressed = active
        when (state) {
            1 -> if (active?.widget != widget) pressed = Press(widget, elapsedMillis)
            0 -> if (active?.widget == widget) {
                pressed = null
                return widget
            }
        }
        return null
    }

    private class Transfer(
        val bytes: ByteArray,
        val checksum: Int,
        var updatedAt: Long,
    ) {
        var length = 0
            private set
        private var tailFirst = false

        fun append(frame: ByteArray, elapsedMillis: Long): Boolean {
            if (frame.size > bytes.size - length) return false
            when {
                tailFirst -> {
                    if (frame.size != 8) return false
                    frame.copyInto(bytes, 0)
                    tailFirst = false
                }
                // A VivoCube release can deliver the short CAN fragment before the full one.
                length == 0 && bytes.size in 9..15 && frame.size == bytes.size - 8 -> {
                    frame.copyInto(bytes, 8)
                    tailFirst = true
                }
                else -> frame.copyInto(bytes, length)
            }
            length += frame.size
            updatedAt = elapsedMillis
            return true
        }
    }

    private data class Stream(val bytes: ByteArray, val updatedAt: Long)
    private data class Press(val widget: Int, val startedAt: Long)

    private companion object {
        const val REPORT = 0x22
        const val TRANSFER_TIMEOUT_MS = 150L
        const val STREAM_TIMEOUT_MS = 500L
        const val PRESS_TIMEOUT_MS = 2_000L

        fun ByteArray.u8(index: Int): Int = this[index].toInt() and 0xff

        fun crc8(bytes: ByteArray, start: Int, end: Int): Int {
            var crc = 0
            for (index in start until end) {
                crc = crc xor bytes.u8(index)
                repeat(8) {
                    crc = ((crc shl 1) xor if (crc and 0x80 != 0) 7 else 0) and 0xff
                }
            }
            return crc
        }
    }
}
