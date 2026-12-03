package com.usagelimits.core.update

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.util.Log
import androidx.core.app.PendingIntentCompat
import androidx.core.content.IntentCompat
import com.usagelimits.UsageLimitsApp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File

internal fun interface UpdateInstaller {
    suspend fun install(apk: File)
}

/**
 * Hands a verified APK to Android's package installer through a `PackageInstaller` session.
 *
 * The session copies the verified bytes from the app's private cache. We leave user confirmation
 * to Android, which sends the session's status to [UpdateInstallReceiver].
 */
internal class SessionUpdateInstaller(private val context: Context) : UpdateInstaller {
    override suspend fun install(apk: File) = withContext(Dispatchers.IO) {
        val installer = context.packageManager.packageInstaller
        val size = apk.length()
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(size)
            setInstallReason(PackageManager.INSTALL_REASON_USER)
        }
        val id = installer.createSession(params)
        try {
            installer.openSession(id).use { session ->
                apk.inputStream().use { input ->
                    session.openWrite("base.apk", 0, size).use { out ->
                        input.copyTo(out)
                        session.fsync(out)
                    }
                }
                ensureActive()
                session.commit(installStatusReceiver(context, id).intentSender)
            }
        } catch (failure: Throwable) {
            // Opening the session can fail too; the installer already allocated it.
            try {
                installer.abandonSession(id)
            } catch (cleanup: Exception) {
                failure.addSuppressed(cleanup)
            }
            throw failure
        }
    }
}

internal sealed interface InstallStatus {
    data class NeedsConfirmation(val intent: Intent) : InstallStatus
    data object Succeeded : InstallStatus
    data object Aborted : InstallStatus
    data object Failed : InstallStatus
}

/** A missing or unknown status is a failure, not an indefinite wait for confirmation. */
internal fun installStatusFrom(intent: Intent): InstallStatus =
    when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
        PackageInstaller.STATUS_PENDING_USER_ACTION -> {
            val confirmation = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)
            if (confirmation != null) InstallStatus.NeedsConfirmation(confirmation) else InstallStatus.Failed
        }
        PackageInstaller.STATUS_SUCCESS -> InstallStatus.Succeeded
        PackageInstaller.STATUS_FAILURE_ABORTED -> InstallStatus.Aborted
        else -> InstallStatus.Failed
    }

/**
 * The PendingIntent the session commits its status to. Mutable, because PackageInstaller adds
 * the status extras; explicit, so only this app's receiver gets it. PendingIntentCompat requests
 * mutability on API 31 and up; older versions allow it without a flag.
 */
internal fun installStatusReceiver(context: Context, sessionId: Int): PendingIntent = checkNotNull(
    PendingIntentCompat.getBroadcast(
        context,
        sessionId,
        Intent(context, UpdateInstallReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT,
        /* isMutable = */ true,
    ),
)

class UpdateInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = installStatusFrom(intent)
        if (status == InstallStatus.Failed) {
            Log.w(TAG, "update install failed: ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
        }
        (context.applicationContext as UsageLimitsApp).appUpdates.installStatus(status)
    }

    private companion object {
        const val TAG = "AppUpdates"
    }
}
