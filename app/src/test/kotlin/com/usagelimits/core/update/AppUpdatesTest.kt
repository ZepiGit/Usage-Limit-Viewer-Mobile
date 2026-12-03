package com.usagelimits.core.update

import android.app.Application
import android.content.Intent
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [34])
@OptIn(ExperimentalCoroutinesApi::class)
class AppUpdatesTest {
    @get:Rule val files = TemporaryFolder()

    @Test fun `only a newer release is offered`() = runTest {
        val newer = fixture().also { it.open() }
        assertEquals(UpdateState.Offer(release), newer.state)
        for (version in listOf("0.5.2", "0.5.1")) {
            val current = fixture(latest = release(version)).also { it.open() }
            assertEquals("release $version is not newer", UpdateState.Hidden, current.state)
        }
    }

    @Test fun `debug and non stable installed versions do not check for updates`() = runTest {
        val debug = fixture(enabled = false).also { it.open() }
        val unstable = fixture(installedVersion = "0.5.2-dev").also { it.open() }
        assertEquals(0, debug.source.latestCalls)
        assertEquals(0, unstable.source.latestCalls)
        assertEquals(UpdateState.Hidden, debug.state)
        assertEquals(UpdateState.Hidden, unstable.state)
    }

    @Test fun `skipping hides this release but does not hide a newer one`() = runTest {
        val app = fixture()
        app.open()
        app.updates.skip()
        assertEquals(UpdateState.Hidden, app.state)
        advanceUntilIdle()
        assertEquals(listOf("0.5.3"), app.skips)

        app.open()
        assertEquals(UpdateState.Hidden, app.state)
        app.source.release = release("0.5.4")
        app.now += HOUR_MS
        app.open()
        assertEquals(UpdateState.Offer(release("0.5.4")), app.state)
    }

    @Test fun `an opening cannot offer a version whose skip is still being stored`() = runTest {
        val app = fixture()
        val write = CompletableDeferred<Unit>()
        app.skipGate = write
        try {
            app.open()
            app.updates.skip()
            app.open()
            assertEquals(UpdateState.Hidden, app.state)

            write.complete(Unit)
            advanceUntilIdle()
            assertEquals(listOf("0.5.3"), app.skips)
            assertEquals(UpdateState.Hidden, app.state)
        } finally {
            write.complete(Unit)
            advanceUntilIdle()
        }
    }

    @Test fun `dismissing does not skip and the cached release returns at the next opening`() = runTest {
        val app = fixture()
        app.open()
        app.updates.dismiss()
        assertEquals(UpdateState.Hidden, app.state)

        app.open()
        assertEquals(emptyList<String>(), app.skips)
        assertEquals(UpdateState.Offer(release), app.state)
        assertEquals(1, app.source.latestCalls)
    }

    @Test fun `a failed request stays silent and is not cached`() = runTest {
        val app = fixture()
        app.source.latestError = IOException("offline")
        app.open()
        assertEquals(UpdateState.Hidden, app.state)

        app.source.latestError = null
        app.open()
        assertEquals(2, app.source.latestCalls)
        assertEquals(UpdateState.Offer(release), app.state)
    }

    @Test fun `a release check asks the network at most once per hour`() = runTest {
        val app = fixture()
        app.open()
        assertEquals(1, app.source.latestCalls)
        app.now = 59 * 60_000L
        app.open()
        assertEquals("the previous answer is still fresh", 1, app.source.latestCalls)
        app.now = HOUR_MS
        app.open()
        assertEquals("the answer has reached its expiry", 2, app.source.latestCalls)
    }

    @Test fun `a pending request is not duplicated and even an empty answer is cached`() = runTest {
        val app = fixture(latest = null)
        val response = CompletableDeferred<Unit>()
        app.source.latestGate = response
        try {
            app.open()
            app.open()
            assertEquals(1, app.source.latestCalls)
            response.complete(Unit)
            advanceUntilIdle()

            app.source.release = release
            app.open()
            assertEquals(1, app.source.latestCalls)
            assertEquals(UpdateState.Hidden, app.state)
            app.now = HOUR_MS
            app.open()
            assertEquals(UpdateState.Offer(release), app.state)
        } finally {
            response.complete(Unit)
            advanceUntilIdle()
        }
    }

    @Test fun `a check during a download does not replace the dialog`() = runTest {
        val app = fixture()
        val download = CompletableDeferred<Unit>()
        app.source.downloadGate = download
        try {
            app.startDownload()
            val active = app.state as UpdateState.Downloading
            app.source.release = release("0.5.4")
            app.now = HOUR_MS
            app.open()
            assertEquals(2, app.source.latestCalls)
            assertEquals(active, app.state)
        } finally {
            download.complete(Unit)
            advanceUntilIdle()
        }
    }

    @Test fun `resuming with permission downloads and installs the checked bytes`() = runTest {
        val app = fixture()
        val leftover = app.updatesDir.resolve("old.apk").apply { writeText("partial") }
        app.canInstall = false
        app.startDownload()
        assertEquals(UpdateState.NeedsPermission(release), app.state)
        app.updates.resumed()
        advanceUntilIdle()
        assertEquals(UpdateState.NeedsPermission(release), app.state)
        assertEquals(0, app.source.downloadCalls)

        app.canInstall = true
        app.updates.resumed()
        advanceUntilIdle()
        assertEquals(UpdateState.Installing(release), app.state)
        assertArrayEquals(APK_BYTES, app.installed.single())
        assertFalse("the APK was copied to the installer session", app.apk.exists())
        assertFalse("downloads clear leftovers from a killed process", leftover.exists())
    }

    @Test fun `a checksum mismatch never reaches the installer`() = runTest {
        val app = fixture()
        app.source.checksums = "${"0".repeat(64)}  ./${release.apkName}"
        app.startDownload()
        assertEquals(UpdateState.Failed(release, UpdateFailure.CHECKSUM), app.state)
        assertTrue(app.installed.isEmpty())
        assertFalse(app.apk.exists())
    }

    @Test fun `a missing checksum prevents the APK download`() = runTest {
        val app = fixture()
        app.source.checksums = "$APK_SHA256  ./another.apk"
        app.startDownload()
        assertEquals(UpdateState.Failed(release, UpdateFailure.CHECKSUM), app.state)
        assertEquals(0, app.source.downloadCalls)
    }

    @Test fun `a failed download can be retried`() = runTest {
        val app = fixture()
        app.source.downloadError = IOException("offline")
        app.startDownload()
        assertEquals(UpdateState.Failed(release, UpdateFailure.DOWNLOAD), app.state)
        assertFalse(app.apk.exists())

        app.source.downloadError = null
        app.updates.update()
        advanceUntilIdle()
        assertEquals(2, app.source.downloadCalls)
        assertEquals(UpdateState.Installing(release), app.state)
    }

    @Test fun `cancel hides immediately and deletes the partial file before the download can continue`() = runTest {
        val app = fixture()
        val download = CompletableDeferred<Unit>()
        app.source.downloadGate = download
        app.source.partialBytes = 42
        try {
            app.startDownload()
            assertTrue("a partial download is on disk", app.apk.isFile)
            app.updates.cancel()
            assertEquals(UpdateState.Hidden, app.state)
            advanceUntilIdle()
            assertFalse("cancel deletes the partial download while the source is held", app.apk.exists())
            assertTrue(app.installed.isEmpty())
        } finally {
            download.complete(Unit)
            advanceUntilIdle()
        }
    }

    @Test fun `retry waits for the cancelled download to release the cache`() = runTest {
        val app = fixture()
        val download = CompletableDeferred<Unit>()
        val cleanup = CompletableDeferred<Unit>()
        app.source.downloadGate = download
        app.source.cleanupGate = cleanup
        app.source.partialBytes = 42
        try {
            app.startDownload()
            app.updates.cancel()
            app.startDownload()
            assertEquals("a retry cannot begin while the old job still owns the file", 1, app.source.downloadCalls)

            download.complete(Unit)
            cleanup.complete(Unit)
            advanceUntilIdle()
            assertEquals(2, app.source.downloadCalls)
            assertArrayEquals(APK_BYTES, app.installed.single())
            assertFalse(app.apk.exists())
        } finally {
            download.complete(Unit)
            cleanup.complete(Unit)
            advanceUntilIdle()
        }
    }

    @Test fun `only an active install responds to package installer status`() = runTest {
        val app = fixture()
        val confirmation = Intent("com.usagelimits.test.CONFIRM_UPDATE")
        app.startDownload()
        assertEquals(UpdateState.Installing(release), app.state)
        app.updates.installStatus(InstallStatus.NeedsConfirmation(confirmation))
        assertEquals(UpdateState.Installing(release, confirmation), app.state)
        app.updates.confirmationLaunched()
        assertEquals(UpdateState.Installing(release), app.state)
        app.updates.installStatus(InstallStatus.Aborted)
        assertEquals(UpdateState.Hidden, app.state)

        app.updates.installStatus(InstallStatus.NeedsConfirmation(confirmation))
        app.updates.installStatus(InstallStatus.Failed)
        assertEquals(UpdateState.Hidden, app.state)

        app.startDownload()
        app.updates.installStatus(InstallStatus.Failed)
        assertEquals(UpdateState.Failed(release, UpdateFailure.INSTALL), app.state)
        app.updates.update()
        advanceUntilIdle()
        assertEquals(UpdateState.Installing(release), app.state)
        app.updates.installStatus(InstallStatus.Succeeded)
        assertEquals(UpdateState.Hidden, app.state)
    }

    @Test fun `progress uses the whole percentage or remains unknown without a total`() = runTest {
        for ((total, percent) in listOf(100L to 42, null to null)) {
            val app = fixture()
            val download = CompletableDeferred<Unit>()
            app.source.downloadGate = download
            app.source.partialBytes = 42
            app.source.total = total
            try {
                app.open()
                app.updates.update()
                runCurrent()
                assertEquals(UpdateState.Downloading(release, percent), app.state)
            } finally {
                download.complete(Unit)
                advanceUntilIdle()
            }
        }
    }

    private fun TestScope.fixture(
        enabled: Boolean = true,
        installedVersion: String = "0.5.2",
        latest: AvailableRelease? = release,
    ) = Fixture(this, files.newFolder(), enabled, installedVersion, latest)

    private class Fixture(
        private val scope: TestScope,
        val updatesDir: File,
        enabled: Boolean,
        installedVersion: String,
        latest: AvailableRelease?,
    ) {
        val source = FakeSource(latest)
        val installed = mutableListOf<ByteArray>()
        val skips = mutableListOf<String>()
        var skipGate: CompletableDeferred<Unit>? = null
        var canInstall = true
        var now = 0L
        val updates = AppUpdates(
            enabled = enabled,
            installedVersion = installedVersion,
            scope = scope,
            io = StandardTestDispatcher(scope.testScheduler),
            source = source,
            installer = UpdateInstaller { installed += it.readBytes() },
            readSkipped = { skips.lastOrNull() },
            writeSkipped = {
                skipGate?.await()
                skips += it
            },
            canInstall = { canInstall },
            updatesDir = updatesDir,
            now = { now },
        )
        val state get() = updates.state.value
        val apk get() = updatesDir.resolve(release.apkName)

        fun open() {
            updates.check()
            scope.advanceUntilIdle()
        }

        fun startDownload() {
            open()
            updates.update()
            scope.advanceUntilIdle()
        }
    }

    private class FakeSource(var release: AvailableRelease?) : UpdateSource {
        var latestCalls = 0
        var latestError: IOException? = null
        var latestGate: CompletableDeferred<Unit>? = null
        var downloadCalls = 0
        var downloadError: IOException? = null
        var downloadGate: CompletableDeferred<Unit>? = null
        var cleanupGate: CompletableDeferred<Unit>? = null
        var partialBytes = 0
        var total: Long? = APK_BYTES.size.toLong()
        var checksums = "$APK_SHA256  ./UsageLimits-0.5.3.apk"

        override suspend fun latest(): AvailableRelease? {
            latestCalls++
            latestGate?.await()
            latestError?.let { throw it }
            return release
        }

        override suspend fun checksums(release: AvailableRelease) = checksums

        override suspend fun download(release: AvailableRelease, target: File, onProgress: (Long, Long?) -> Unit): String {
            downloadCalls++
            downloadError?.let { throw it }
            if (partialBytes > 0) {
                target.outputStream().use { it.write(APK_BYTES, 0, partialBytes) }
                onProgress(partialBytes.toLong(), total)
            }
            try {
                downloadGate?.await()
            } finally {
                cleanupGate?.let { gate -> withContext(NonCancellable) { gate.await() } }
            }
            target.writeBytes(APK_BYTES)
            onProgress(APK_BYTES.size.toLong(), total)
            return APK_SHA256
        }
    }

    private companion object {
        const val HOUR_MS = 60 * 60_000L
        val APK_BYTES = ByteArray(100) { it.toByte() }
        val APK_SHA256 = MessageDigest.getInstance("SHA-256").digest(APK_BYTES).toHexString()
        val release = release("0.5.3")

        fun release(version: String) = AvailableRelease(
            checkNotNull(ReleaseVersion.parse(version)),
            "UsageLimits-$version.apk",
            "https://example.invalid/UsageLimits-$version.apk",
            "https://example.invalid/SHA256SUMS",
        )
    }
}
