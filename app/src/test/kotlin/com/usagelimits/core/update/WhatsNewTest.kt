package com.usagelimits.core.update

import android.content.Context
import android.content.pm.PackageInfo
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(application = android.app.Application::class, sdk = [34])
class WhatsNewTest {

    @Serializable private data class Table(val cases: List<Case>)
    @Serializable private data class Case(
        val name: String, val previous: Int?, val current: Int, val legacyUpgrade: Boolean,
        val show: Boolean, val stored: Int,
    )

    @Test fun `opening decisions match the shared build history`() {
        val cases = SharedVectors.parse(SharedVectors.file("whats-new.json").readText(), Table.serializer()).cases
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val result = whatsNew(case.previous, case.current, case.legacyUpgrade)
            assertEquals(case.name, case.show, result.show)
            assertEquals(case.name, case.stored, result.stored)
        }
    }

    @Test fun `marker is monotonic and separate from exported settings`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val preferences = context.getSharedPreferences("whats-new-test", Context.MODE_PRIVATE)
        preferences.edit().clear().commit()
        val marker = WhatsNewMarker(preferences)
        assertFalse(marker.claim(890, legacyUpgrade = false))
        assertFalse("same build reinstalled", marker.claim(890, legacyUpgrade = true))
        assertTrue(marker.claim(891, legacyUpgrade = false))
        assertFalse("second opening after upgrade", marker.claim(891, legacyUpgrade = true))
        assertFalse(marker.claim(890, legacyUpgrade = true))
        assertEquals(891, preferences.getInt("last_seen_build_code", 0))
    }

    @Test fun `package timestamps identify a legacy upgrade`() {
        val fresh = PackageInfo().apply { firstInstallTime = 100; lastUpdateTime = 100 }
        val upgraded = PackageInfo().apply { firstInstallTime = 100; lastUpdateTime = 200 }
        assertFalse(fresh.isLegacyUpgrade())
        assertTrue(upgraded.isLegacyUpgrade())
    }
}
