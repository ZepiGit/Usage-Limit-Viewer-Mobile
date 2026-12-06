package com.usagelimits.core.oauth

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException

/**
 * Other apps and browser favicon requests can reach the loopback port.
 * Unrelated requests must not terminate a pending login.
 */
class LoopbackServerNoiseTest {

    /** A free port, released immediately so the server under test can claim it. */
    private fun freePort(): Int =
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }

    private fun send(port: Int, requestLine: String) {
        Socket(InetAddress.getByName("127.0.0.1"), port).use { socket ->
            socket.getOutputStream().write("$requestLine\r\n\r\n".toByteArray())
            socket.getOutputStream().flush()
            // Read the reply so the server's write completes before the socket closes.
            runCatching { socket.getInputStream().readBytes() }
        }
    }

    @Test(timeout = 30_000)
    fun `a stray connection does not end the wait, and the real redirect still lands`() =
        runBlocking {
            val port = freePort()
            val server = LoopbackServer(port)
            server.start()

            val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 15_000) }

            withContext(Dispatchers.IO) {
                // What any other app on the device — or the browser fetching a favicon — sends.
                send(port, "GET / HTTP/1.1")
                send(port, "GET /favicon.ico HTTP/1.1")
                // Then the redirect the sign-in is actually waiting for.
                send(port, "GET /callback?code=the-code&state=the-state HTTP/1.1")
            }

            val response = try {
                waiting.await()
            } finally {
                server.close()
            }

            assertEquals("the-code", response.code)
            assertEquals("the-state", response.state)
        }

    @Test(timeout = 30_000)
    fun `a connection reset before it says anything does not end the wait`() = runBlocking {
        // A browser or another app can abandon a connection with a reset instead of a clean
        // close. Reading it then fails with "Connection reset" rather than timing out, and that
        // failure must not end a sign-in the connection never carried a result for.
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { runCatching { server.awaitRedirect(timeoutMs = 15_000) } }
        // The listener goes when the wait ends, however it ends, so a redirect queued behind a
        // failed wait is refused rather than left waiting for an answer that never comes.
        waiting.invokeOnCompletion { server.close() }

        withContext(Dispatchers.IO) {
            // SO_LINGER 0 makes close() send a reset instead of an orderly end of stream. The
            // listener accepts in arrival order, so it reads this connection before the next.
            Socket(InetAddress.getByName("127.0.0.1"), port).apply { setSoLinger(true, 0) }.close()
            runCatching { send(port, "GET /callback?code=the-code&state=the-state HTTP/1.1") }
        }

        val response = try {
            waiting.await().getOrThrow()
        } finally {
            server.close()
        }
        assertEquals("the-code", response.code)
    }

    @Test(timeout = 30_000)
    fun `an error redirect still ends the wait, because declining is an answer`() = runBlocking {
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 15_000) }
        withContext(Dispatchers.IO) {
            send(port, "GET /callback?error=access_denied&error_description=No HTTP/1.1")
        }

        val response = try {
            waiting.await()
        } finally {
            server.close()
        }

        assertEquals("access_denied", response.error)
    }

    @Test(timeout = 30_000)
    fun `a peer that connects and says nothing does not stall the sign-in`() = runBlocking {
        // The worst of the local-process attacks, and the one the byte cap does NOT stop: it
        // bounds how much a peer may say, not how long it may stay silent. Without a read
        // deadline on the accepted socket this blocks for ever — the wait's own deadline is
        // never re-checked, and a blocking read cannot be interrupted by cancellation, so the
        // sign-in can never finish and never time out either.
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 30_000) }

        withContext(Dispatchers.IO) {
            val silent = Socket(InetAddress.getByName("127.0.0.1"), port)
            // Held open, deliberately never written to, and still open while the real
            // redirect arrives.
            send(port, "GET /callback?code=survived&state=the-state HTTP/1.1")
            runCatching { silent.close() }
        }

        val response = try {
            waiting.await()
        } finally {
            server.close()
        }

        assertEquals("survived", response.code)
    }

    @Test(timeout = 30_000)
    fun `an empty code parameter is not an answer`() = runBlocking {
        // `?code=` parses to an empty string, which is non-null. Treating that as the redirect
        // would end the wait on a request carrying nothing, and the caller would then fail it
        // for having no state — a sign-in killed by six characters from any app on the phone.
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 20_000) }
        withContext(Dispatchers.IO) {
            send(port, "GET /callback?code= HTTP/1.1")
            send(port, "GET /callback?error= HTTP/1.1")
            send(port, "GET /callback?code=real&state=the-state HTTP/1.1")
        }

        val response = try {
            waiting.await()
        } finally {
            server.close()
        }

        assertEquals("real", response.code)
    }

    @Test(timeout = 30_000)
    fun `a request line that never ends is bounded rather than unbounded`() = runBlocking {
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 20_000) }

        withContext(Dispatchers.IO) {
            // No newline, ever. Unbounded, this grows until the app dies; bounded, the server
            // stops reading at the cap, answers, ignores it and keeps waiting.
            Socket(InetAddress.getByName("127.0.0.1"), port).use { socket ->
                val out = socket.getOutputStream()
                try {
                    repeat(40) { out.write(ByteArray(1024) { 'A'.code.toByte() }) }
                    out.flush()
                } catch (_: SocketException) {
                    // The 8 KiB cap can close the peer before this 40 KiB flood finishes.
                    // A rejected flood is expected; the genuine redirect below must still land.
                }
                runCatching { socket.getInputStream().readBytes() }
            }
            send(port, "GET /callback?code=survived&state=the-state HTTP/1.1")
        }

        val response = try {
            waiting.await()
        } finally {
            server.close()
        }

        assertTrue("the sign-in survived the flood", response.code == "survived")
    }
    @Test(timeout = 30_000)
    fun `a peer that trickles one byte at a time cannot hold the sign-in open`() = runBlocking {
        // Each carriage return arrives inside the per-read timeout and adds nothing to the
        // line, so neither the read timeout nor the byte cap ever tripped: such a connection
        // held the accept loop for as long as it liked, past the sign-in's own deadline, and the
        // genuine redirect queued behind it was never read. A TOTAL deadline on the request line
        // drops it after READ_TIMEOUT_MS and the real callback lands.
        val port = freePort()
        val server = LoopbackServer(port)
        server.start()

        val waiting = async(Dispatchers.IO) { server.awaitRedirect(timeoutMs = 30_000) }
        val keepTrickling = java.util.concurrent.atomic.AtomicBoolean(true)
        val trickler = launch(Dispatchers.IO) {
            runCatching {
                Socket(InetAddress.getByName("127.0.0.1"), port).use { socket ->
                    val out = socket.getOutputStream()
                    while (keepTrickling.get()) {
                        out.write('\r'.code)
                        out.flush()
                        Thread.sleep(400)
                    }
                }
            }
        }

        val started = System.nanoTime()
        val response = try {
            withContext(Dispatchers.IO) {
                Thread.sleep(500)
                send(port, "GET /callback?code=survived&state=the-state HTTP/1.1")
            }
            waiting.await()
        } finally {
            keepTrickling.set(false)
            trickler.cancel()
            server.close()
        }

        val elapsedMs = (System.nanoTime() - started) / 1_000_000
        assertTrue("the sign-in survived the trickle", response.code == "survived")
        assertTrue("answered in ${elapsedMs}ms, not at the 30s deadline", elapsedMs < 15_000)
    }

}
