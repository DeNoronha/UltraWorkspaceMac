package nl.denoronha.deckhand.vivocube

import android.os.SystemClock
import android.system.OsConstants
import android.util.Log
import com.sun.jna.Library
import com.sun.jna.Memory
import com.sun.jna.Native
import com.sun.jna.NativeLong
import com.sun.jna.Pointer
import java.io.Closeable

internal class VivoCubeCanReader(
    private val onFrame: (canId: Int, data: ByteArray, elapsedMillis: Long) -> Unit
) : Closeable {
    @Volatile private var closed = false
    private var worker: Thread? = null

    @Synchronized
    fun start(): Boolean {
        if (closed) return false
        if (worker != null) return true

        val libc: LibC
        val fd: Int
        try {
            libc = Native.load("c", LibC::class.java)
            fd = openCanSocket(libc)
        } catch (exception: LinkageError) {
            Log.w(TAG, "SocketCAN is unavailable", exception)
            return false
        } catch (exception: RuntimeException) {
            Log.w(TAG, "SocketCAN is unavailable", exception)
            return false
        }
        if (fd < 0) return false

        val reader = Thread({
            try {
                readFrames(libc, fd)
            } catch (exception: RuntimeException) {
                Log.w(TAG, "SocketCAN receiver stopped", exception)
            } catch (exception: LinkageError) {
                Log.w(TAG, "SocketCAN receiver stopped", exception)
            } finally {
                // The reader owns the descriptor. Closing it from another thread can race with poll.
                libc.close(fd)
                synchronized(this) { worker = null }
            }
        }, "vivocube-can")
        worker = reader
        try {
            reader.start()
        } catch (exception: RuntimeException) {
            worker = null
            libc.close(fd)
            Log.w(TAG, "Could not start SocketCAN receiver", exception)
            return false
        }
        return true
    }

    @Synchronized
    override fun close() {
        closed = true
    }

    private fun openCanSocket(libc: LibC): Int {
        val type = OsConstants.SOCK_RAW or OsConstants.SOCK_CLOEXEC or OsConstants.SOCK_NONBLOCK
        val fd = libc.socket(AF_CAN, type, CAN_RAW)
        if (fd < 0) return -1

        var bound = false
        try {
            val index = libc.if_nametoindex("can0")
            if (index == 0) return -1
            Memory(SOCKADDR_CAN_BYTES).use { address ->
                address.clear()
                address.setShort(0, AF_CAN.toShort())
                address.setInt(4, index)
                bound = libc.bind(fd, address, SOCKADDR_CAN_BYTES.toInt()) == 0
            }
            return if (bound) fd else -1
        } finally {
            if (!bound) libc.close(fd)
        }
    }

    private fun readFrames(libc: LibC, fd: Int) {
        Memory(POLLFD_BYTES).use { pollFd ->
            Memory(CAN_FRAME_BYTES).use { frame ->
                pollFd.clear()
                pollFd.setInt(0, fd)
                pollFd.setShort(4, POLLIN)
                while (!closed) {
                    val ready = libc.poll(pollFd, 1, POLL_MILLIS)
                    if (ready < 0 && Native.getLastError() == OsConstants.EINTR) continue
                    if (ready < 0 || closed) break
                    if (ready == 0) continue
                    if (pollFd.getShort(6).toInt() and POLLIN.toInt() == 0) break

                    val size = libc.recv(fd, frame, NativeLong(CAN_FRAME_BYTES), 0).toLong()
                    if (size < 0) {
                        val errno = Native.getLastError()
                        if (errno == OsConstants.EINTR || errno == OsConstants.EAGAIN) continue
                        break
                    }
                    if (size != CAN_FRAME_BYTES) continue
                    val canId = frame.getInt(0)
                    val length = frame.getByte(4).toInt() and 0xFF
                    if (length > 8 || canId !in 0..MAX_STANDARD_CAN_ID) continue
                    if (!closed) onFrame(canId, frame.getByteArray(8, length), SystemClock.elapsedRealtime())
                }
            }
        }
    }

    interface LibC : Library {
        fun socket(domain: Int, type: Int, protocol: Int): Int
        fun if_nametoindex(name: String): Int
        fun bind(fd: Int, address: Pointer, length: Int): Int
        fun poll(fds: Pointer, count: Int, timeoutMillis: Int): Int
        fun recv(fd: Int, destination: Pointer, length: NativeLong, flags: Int): NativeLong
        fun close(fd: Int): Int
    }

    private companion object {
        const val TAG = "VivoCubeCanReader"
        const val AF_CAN = 29
        const val CAN_RAW = 1
        const val SOCKADDR_CAN_BYTES = 24L
        const val POLLFD_BYTES = 8L
        const val POLLIN: Short = 1
        const val POLL_MILLIS = 250
        const val CAN_FRAME_BYTES = 16L
        const val MAX_STANDARD_CAN_ID = 0x7FF
    }
}
