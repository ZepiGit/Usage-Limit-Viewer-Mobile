package com.usagelimits.core.network

import java.io.File
import java.io.IOException
import java.io.InterruptedIOException
import java.net.InetAddress
import java.net.Proxy
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import okhttp3.Call
import okhttp3.Dns
import okhttp3.EventListener
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * The streaming download of an update APK: it lands in a file, its SHA-256 comes back, and the
 * HTTPS rule and status mapping are the same as [HttpClient.request]'s.
 */
class HttpClientDownloadTest {
    @get:Rule
    val files = TemporaryFolder()

    /** "abc" in SHA-256. */
    private val abcDigest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    private fun http(): HttpClient = HttpClient(
        OkHttpClient.Builder()
            .proxy(Proxy.NO_PROXY)
            .dns(object : Dns {
                override fun lookup(hostname: String): List<InetAddress> = listOf(InetAddress.getByName("127.0.0.1"))
            })
            .build(),
    )

    @Test fun `streams the body to the file and returns its sha256`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            server.enqueue(MockResponse().setBody("abc").setHeader("Content-Length", 3))
            val target = File(files.root, "x.apk")
            val progress = mutableListOf<Pair<Long, Long?>>()

            val digest = http().download("http://localhost:${server.port}/x.apk", target) { r, t -> progress += r to t }

            assertEquals(abcDigest, digest)
            assertEquals("abc", target.readText())
            assertEquals(3L to 3L, progress.last())
        }
    }

    @Test fun `follows a redirect to the asset path`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            // GitHub serves release assets by redirecting to a different host; the local
            // equivalent is a different path on this server.
            server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/asset/x.apk"))
            server.enqueue(MockResponse().setBody("abc").setHeader("Content-Length", 3))
            val target = File(files.root, "x.apk")

            val digest = http().download("http://localhost:${server.port}/download/x.apk", target) { _, _ -> }

            assertEquals(abcDigest, digest)
            assertEquals(2, server.requestCount)
            assertEquals("/download/x.apk", server.takeRequest().path)
            assertEquals("/asset/x.apk", server.takeRequest().path)
            assertEquals("abc", target.readText())
        }
    }

    @Test fun `redirecting outside secure hosts refuses both the apk and its checksums`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            repeat(2) {
                server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "http://example.invalid:${server.port}/asset"))
                server.enqueue(MockResponse().setBody("abc"))
            }
            val client = http()
            val target = File(files.root, "x.apk")
            val apk = runCatching { client.download("http://localhost:${server.port}/x.apk", target) { _, _ -> } }
            val sums = runCatching { client.request("http://localhost:${server.port}/SHA256SUMS", retries = 0) }

            assertEquals("refusing plaintext request", (apk.exceptionOrNull() as? ProviderException.Unexpected)?.message)
            assertEquals("refusing plaintext request", (sums.exceptionOrNull() as? ProviderException.Unexpected)?.message)
            assertFalse(target.exists())
        }
    }

    @Test fun `a non-success status maps onto a ProviderException`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            server.enqueue(MockResponse().setResponseCode(404))
            val target = File(files.root, "x.apk")

            val failure = runCatching {
                http().download("http://localhost:${server.port}/x.apk", target) { _, _ -> }
            }.exceptionOrNull()

            assertEquals(404, (failure as? ProviderException.Unexpected)?.statusCode)
        }
    }

    @Test fun `a plaintext url is refused before any request`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            val target = File(files.root, "x.apk")

            server.enqueue(MockResponse().setBody("abc"))
            val failure = runCatching {
                // example.com is resolved to the loopback server by the DNS override above, so
                // any actual request would be counted here.
                http().download("http://example.com:${server.port}/x.apk", target) { _, _ -> }
            }.exceptionOrNull()

            assertTrue(failure is ProviderException.Unexpected)
            assertEquals(0, server.requestCount)
        }
    }

    @Test fun `an unwritable target is not a connection failure`() = runTest {
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            server.enqueue(MockResponse().setBody("abc"))
            val target = files.newFolder()

            val failure = runCatching {
                http().download("http://localhost:${server.port}/x.apk", target) { _, _ -> }
            }.exceptionOrNull()

            assertEquals("Could not save the download", (failure as? ProviderException.Unexpected)?.message)
        }
    }

    @Test fun `cancelling while the HTTP call is blocked cancels it immediately`() = runTest {
        val entered = CompletableDeferred<Unit>()
        val released = CountDownLatch(1)
        val cancelled = CompletableDeferred<Unit>()
        val client = HttpClient(OkHttpClient.Builder()
            .eventListener(object : EventListener() {
                override fun canceled(call: Call) {
                    cancelled.complete(Unit)
                    released.countDown()
                }
            })
            .addInterceptor {
                entered.complete(Unit)
                released.await()
                throw InterruptedIOException("call ended")
            }
            .build())
        val target = File(files.root, "x.apk")
        val download = launch { client.download("https://example.invalid/x.apk", target) { _, _ -> } }
        try {
            entered.await()
            download.cancel()
            assertTrue("OkHttp is cancelled before the blocked call can return", cancelled.isCompleted)
        } finally {
            released.countDown()
            download.cancelAndJoin()
        }
    }

    @Test fun `a transport failure maps onto Offline`() = runTest {
        val target = File(files.root, "x.apk")
        val offline = HttpClient(OkHttpClient.Builder().addInterceptor { throw IOException("disconnected") }.build())
        val failure = runCatching {
            offline.download("https://example.invalid/x.apk", target) { _, _ -> }
        }.exceptionOrNull()
        assertTrue(failure is ProviderException.Offline)
    }
}
