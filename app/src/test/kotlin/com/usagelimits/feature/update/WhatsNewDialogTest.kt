package com.usagelimits.feature.update

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.runtime.mutableStateOf
import com.usagelimits.BuildConfig
import com.usagelimits.R
import com.usagelimits.core.update.AvailableRelease
import com.usagelimits.core.update.ReleaseVersion
import com.usagelimits.core.update.UpdateState
import com.usagelimits.ui.theme.UsageLimitsTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = android.app.Application::class, sdk = [34])
class WhatsNewDialogTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()


    private fun assertEnglishDialog() {
        compose.onNodeWithText("What’s new in 0.7.0").assertIsDisplayed()
        for (highlight in listOf(
            "CLIProxyAPI sync: connect your server once and all enabled, supported accounts appear automatically.",
            "On Overview, tap Sync CLIProxyAPI below Add account.",
            "To put your accounts in your own order, tap Reorder on Overview.",
            "Overview scrolls more smoothly.",
        )) {
            compose.onNodeWithText(highlight).performScrollTo().assertIsDisplayed()
        }
        compose.onNodeWithText("Got it").assertIsDisplayed()
    }

    @Test fun `English dialog exposes heading bullets and Got it`() {
        val visible = mutableStateOf(true)
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(visible.value, UpdateState.Hidden, BuildConfig.VERSION_NAME) { visible.value = false }
            }
        }
        assertEnglishDialog()
        compose.onNodeWithText("Got it").performClick()
        compose.runOnIdle { assertFalse(visible.value) }
    }

    @Test
    @Config(qualifiers = "de-w360dp-h640dp-xhdpi", fontScale = 2f)
    fun `German device shows the English dialog at large text sizes`() {
        assertEquals("Konto hinzufügen", compose.activity.getString(R.string.overview_add_account))
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(true, UpdateState.Hidden, BuildConfig.VERSION_NAME) {}
            }
        }
        assertEnglishDialog()
    }

    @Test fun `Whats new waits for an overlapping update dialog`() {
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(true, UpdateState.Offer(AvailableRelease(ReleaseVersion(0, 7, 1), "next.apk", "apk", "checksums")), BuildConfig.VERSION_NAME) {}
            }
        }
        compose.onNodeWithText("What’s new in 0.7.0").assertDoesNotExist()
    }

}
