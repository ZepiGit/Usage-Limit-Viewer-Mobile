package com.usagelimits.core.update

import android.content.Intent
import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException

internal sealed interface UpdateState {
    data object Hidden : UpdateState
    data class Offer(val release: AvailableRelease) : UpdateState
    data class NeedsPermission(val release: AvailableRelease) : UpdateState

    /** [percent] is null while the server has not said how large the file is. */
    data class Downloading(val release: AvailableRelease, val percent: Int? = 0) : UpdateState

    /** [confirmation] is Android's confirmation screen, started by the UI once the app is in front. */
    data class Installing(val release: AvailableRelease, val confirmation: Intent? = null) : UpdateState
    data class Failed(val release: AvailableRelease, val reason: UpdateFailure) : UpdateState
}

internal enum class UpdateFailure { DOWNLOAD, CHECKSUM, INSTALL }

/**
 * Decides whether a newer published release is offered in the app, and drives it from offer
 * through download to Android's package installer.
 *
 * Release builds ask at each main-app opening, reusing a successful network answer for an hour
 * but checking it against the skipped version each time. Failures are logged without prompting.
 * Debug builds skip the check because the GitHub APK can replace only the release package.
 *
 * Events arrive on the main thread; streamed download progress arrives on the IO dispatcher.
 */
internal class AppUpdates(
    private val enabled: Boolean,
    installedVersion: String,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher,
    private val source: UpdateSource,
    private val installer: UpdateInstaller,
    private val readSkipped: suspend () -> String?,
    private val writeSkipped: suspend (String) -> Unit,
    private val canInstall: () -> Boolean,
    private val updatesDir: File,
    private val now: () -> Long,
) {
    private val _state = MutableStateFlow<UpdateState>(UpdateState.Hidden)
    val state: StateFlow<UpdateState> = _state.asStateFlow()

    /** Null when the installed versionName is not a stable version: no update path can run. */
    private val installed = ReleaseVersion.parse(installedVersion)

    /** The last network answer and when it was asked, also when the answer is "nothing". */
    private var lastAnswer: Pair<Long, AvailableRelease?>? = null
    private var checking = false
    private var skipWrite: Job? = null
    private var work: Job? = null

    fun check() {
        val current = installed ?: return
        if (!enabled || checking) return
        checking = true
        scope.launch {
            try {
                val asked = now()
                val cached = lastAnswer
                val release = if (cached != null && asked - cached.first in 0 until MIN_FETCH_INTERVAL_MS) {
                    cached.second
                } else {
                    withContext(io) { source.latest() }.also { lastAnswer = asked to it }
                }
                if (release != null && release.version > current && _state.value == UpdateState.Hidden) {
                    // A quick reopen must not offer the version whose skip is still being stored.
                    skipWrite?.join()
                    val skipped = readSkipped()?.let(ReleaseVersion::parse)
                    if (skipped == null || release.version > skipped) {
                        _state.compareAndSet(UpdateState.Hidden, UpdateState.Offer(release))
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "release check failed", error)
            } finally {
                checking = false
            }
        }
    }

    /** From an offer or a failure: without the install permission explain and open the setting, else download. */
    fun update() {
        val release = when (val state = _state.value) {
            is UpdateState.Offer -> state.release
            is UpdateState.Failed -> state.release
            else -> return
        }
        if (canInstall()) {
            download(release)
        } else {
            _state.update { UpdateState.NeedsPermission(release) }
        }
    }

    /** Offer → Hidden, and the version stored so later openings stay quiet about it. */
    fun skip() {
        val state = _state.value as? UpdateState.Offer ?: return
        _state.update { UpdateState.Hidden }
        val version = state.release.version.toString()
        skipWrite = scope.launch {
            try {
                writeSkipped(version)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // Ignored: the write failing only means the dialog returns at the next opening.
                Log.w(TAG, "skipped version could not be stored", error)
            }
        }
    }

    /** Every visible state except a running download goes back to quiet; nothing is persisted. */
    fun dismiss() {
        _state.update { if (it is UpdateState.Downloading) it else UpdateState.Hidden }
    }

    /** Cancels the download; the partial file is deleted in the job's finally. */
    fun cancel() {
        _state.update { if (it is UpdateState.Downloading) UpdateState.Hidden else return }
        work?.cancel()
    }

    /** The activity came to the front; a granted install permission picks the download up. */
    fun resumed() {
        val state = _state.value as? UpdateState.NeedsPermission ?: return
        if (canInstall()) download(state.release)
    }

    /** The UI has started Android's confirmation screen. */
    fun confirmationLaunched() {
        _state.update { if (it is UpdateState.Installing && it.confirmation != null) it.copy(confirmation = null) else it }
    }

    /** PackageInstaller's answer; statuses outside an install are from another process life and ignored. */
    fun installStatus(status: InstallStatus) {
        _state.update { state ->
            if (state !is UpdateState.Installing) return
            when (status) {
                is InstallStatus.NeedsConfirmation -> state.copy(confirmation = status.intent)
                InstallStatus.Succeeded, InstallStatus.Aborted -> UpdateState.Hidden
                InstallStatus.Failed -> UpdateState.Failed(state.release, UpdateFailure.INSTALL)
            }
        }
    }

    /** A new download waits for the previous one to release the cache. */
    private fun download(release: AvailableRelease) {
        val previous = work
        _state.update { UpdateState.Downloading(release) }
        work = scope.launch(start = CoroutineStart.UNDISPATCHED) {
            // Register the wait before a second cancellation can skip it. Even a cancelled
            // retry must leave the preceding job's cache cleanup ahead of the next download.
            if (previous != null) withContext(NonCancellable) { previous.cancelAndJoin() }
            ensureActive()
            val apk = File(updatesDir, release.apkName)
            try {
                withContext(io) {
                    if (!updatesDir.deleteRecursively() || !updatesDir.mkdirs()) {
                        throw IOException("could not prepare the update cache")
                    }
                }
                // The checksum line is read before any APK byte moves: a release without one
                // can never be verified and is never downloaded.
                val checksums = source.checksums(release)
                ensureActive()
                val expected = sha256For(checksums, release.apkName)
                    ?: return@launch fail(release, UpdateFailure.CHECKSUM)
                val actual = source.download(release, apk) { received, total ->
                    ensureActive()
                    progress(release, received, total)
                }
                ensureActive()
                if (actual != expected) return@launch fail(release, UpdateFailure.CHECKSUM)
                _state.update {
                    if (it is UpdateState.Downloading && it.release == release) UpdateState.Installing(release) else it
                }
                // Cancelled or dismissed while the last chunk arrived: nothing to hand over.
                if ((_state.value as? UpdateState.Installing)?.release != release) return@launch
                installer.install(apk)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                ensureActive()
                Log.w(TAG, "update failed", error)
                fail(release, if (_state.value is UpdateState.Installing) UpdateFailure.INSTALL else UpdateFailure.DOWNLOAD)
            } finally {
                withContext(NonCancellable + io) { apk.delete() }
            }
        }
    }

    private fun progress(release: AvailableRelease, received: Long, total: Long?) {
        val percent = total?.takeIf { it > 0 }?.let { (received * 100 / it).toInt().coerceIn(0, 100) }
        _state.update {
            if (it is UpdateState.Downloading && it.release == release && it.percent != percent) {
                UpdateState.Downloading(release, percent)
            } else it
        }
    }

    /** A failure replaces only the same release's download or install — never a cancel's Hidden. */
    private fun fail(release: AvailableRelease, reason: UpdateFailure) {
        _state.update {
            val active = when (it) {
                is UpdateState.Downloading -> it.release
                is UpdateState.Installing -> it.release
                else -> null
            }
            if (active == release) UpdateState.Failed(release, reason) else it
        }
    }

    companion object {
        const val RELEASE_APPLICATION_ID = "com.usagelimits"
        const val MIN_FETCH_INTERVAL_MS = 60 * 60 * 1000L

        private const val TAG = "AppUpdates"
    }
}
