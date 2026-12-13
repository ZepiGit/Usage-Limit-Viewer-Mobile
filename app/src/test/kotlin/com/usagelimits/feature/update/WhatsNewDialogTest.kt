package com.usagelimits.feature.update

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.runtime.mutableStateOf
import com.usagelimits.core.update.AvailableRelease
import com.usagelimits.core.update.ReleaseVersion
import com.usagelimits.core.update.UpdateState
import com.usagelimits.ui.theme.UsageLimitsTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.junit.Assert.assertFalse

@RunWith(RobolectricTestRunner::class)
@Config(application = android.app.Application::class, sdk = [34])
class WhatsNewDialogTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()


    @Test fun `English dialog exposes heading bullets and Got it`() {
        val visible = mutableStateOf(true)
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(visible.value, UpdateState.Hidden, "0.6.0") { visible.value = false }
            }
        }
        compose.onNodeWithText("What’s new in 0.6.0").assertIsDisplayed()
        compose.onNodeWithText("See seven days of usage trends and forecasts for when you might hit a limit.").assertIsDisplayed()
        compose.onNodeWithText("Got it").assertIsDisplayed().performClick()
        compose.runOnIdle { assertFalse(visible.value) }
    }

    @Test
    @Config(qualifiers = "+de")
    fun `German dialog is localized`() {
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(true, UpdateState.Hidden, "0.6.0") {}
            }
        }
        compose.onNodeWithText("Neu in 0.6.0").assertIsDisplayed()
        compose.onNodeWithText("Verstanden").assertIsDisplayed()
    }

    @Test fun `Whats new waits for an overlapping update dialog`() {
        compose.setContent {
            UsageLimitsTheme {
                WhatsNewPrompt(true, UpdateState.Offer(AvailableRelease(ReleaseVersion(0, 6, 1), "next.apk", "apk", "checksums")), "0.6.0") {}
            }
        }
        compose.onNodeWithText("What’s new in 0.6.0").assertDoesNotExist()
    }

}
