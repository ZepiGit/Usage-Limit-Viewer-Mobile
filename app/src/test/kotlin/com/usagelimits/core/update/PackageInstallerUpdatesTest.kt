package com.usagelimits.core.update

import android.app.Application
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [34])
class PackageInstallerUpdatesTest {
    @Test fun `pending user action carries Android's confirmation intent`() {
        val confirmation = Intent("com.usagelimits.test.CONFIRM_UPDATE")
        val response = status(PackageInstaller.STATUS_PENDING_USER_ACTION)
            .putExtra(Intent.EXTRA_INTENT, confirmation)

        assertEquals(InstallStatus.NeedsConfirmation(confirmation), installStatusFrom(response))
        assertEquals(InstallStatus.Failed, installStatusFrom(status(PackageInstaller.STATUS_PENDING_USER_ACTION)))
    }

    @Test fun `success, cancellation and failure have separate outcomes`() {
        assertEquals(InstallStatus.Succeeded, installStatusFrom(status(PackageInstaller.STATUS_SUCCESS)))
        assertEquals(InstallStatus.Aborted, installStatusFrom(status(PackageInstaller.STATUS_FAILURE_ABORTED)))
        assertEquals(InstallStatus.Failed, installStatusFrom(status(PackageInstaller.STATUS_FAILURE_CONFLICT)))
        assertEquals(InstallStatus.Failed, installStatusFrom(Intent()))
    }

    @Test fun `the installer can fill in status on an explicit broadcast to this app`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val pending = installStatusReceiver(context, 7)
        try {
            val shadow = shadowOf(pending)
            assertTrue(shadow.isBroadcast)
            assertEquals(ComponentName(context, UpdateInstallReceiver::class.java), shadow.savedIntent.component)
            assertTrue("Android must be able to add its status extras", shadow.flags and PendingIntent.FLAG_MUTABLE != 0)
        } finally {
            pending.cancel()
        }
    }

    private fun status(code: Int) = Intent().putExtra(PackageInstaller.EXTRA_STATUS, code)
}
