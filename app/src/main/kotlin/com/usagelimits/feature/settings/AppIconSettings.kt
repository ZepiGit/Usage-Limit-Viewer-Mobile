package com.usagelimits.feature.settings

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.usagelimits.UsageLimitsActivity
import com.usagelimits.R
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors

enum class AppIcon(
    val alias: String,
    @StringRes val labelRes: Int,
    @DrawableRes val foreground: Int,
) {
    CURRENT(".MainActivity", R.string.app_icon_default, R.drawable.ic_launcher_foreground),
    GAUGE_COIN(".IconGaugeCoin", R.string.app_icon_gauge_coin, R.mipmap.ic_launcher_gauge_coin_foreground),
    AI_GAUGE(".IconAiGauge", R.string.app_icon_gauge, R.mipmap.ic_launcher_ai_gauge_foreground),
    AI_HOURGLASS(".IconAiHourglass", R.string.app_icon_hourglass, R.mipmap.ic_launcher_ai_hourglass_foreground),
    AI_REFRESH_RING(".IconAiRefreshRing", R.string.app_icon_refresh_ring, R.mipmap.ic_launcher_ai_refresh_ring_foreground),
    AI_BATTERY(".IconAiBattery", R.string.app_icon_battery, R.mipmap.ic_launcher_ai_battery_foreground);

    companion object {
        var pending: AppIcon? = null
            private set

        fun select(icon: AppIcon) {
            pending = icon
        }

        // Launcher alias changes can close the activity, so wait until it leaves the foreground.
        fun applyPending(context: Context) {
            val icon = pending ?: return
            if (icon != current(context)) apply(context, icon)
            pending = null
        }

        private fun component(context: Context, icon: AppIcon) =
            ComponentName(context, UsageLimitsActivity::class.java.name.substringBeforeLast('.') + icon.alias)

        fun current(context: Context): AppIcon = entries.firstOrNull {
            context.packageManager.getComponentEnabledSetting(component(context, it)) ==
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
        } ?: CURRENT

        fun apply(context: Context, icon: AppIcon) {
            val manager = context.packageManager
            manager.setComponentEnabledSetting(component(context, icon),
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED, PackageManager.DONT_KILL_APP)
            entries.filterNot { it == icon }.forEach {
                manager.setComponentEnabledSetting(component(context, it),
                    PackageManager.COMPONENT_ENABLED_STATE_DISABLED, PackageManager.DONT_KILL_APP)
            }
        }
    }
}

@Composable
fun AppIconTile(icon: AppIcon, size: Dp = 56.dp) {
    Box(Modifier.size(size).clip(RoundedCornerShape(size / 4)).background(Color(0xFF191715))) {
        Image(painterResource(icon.foreground), null, Modifier.fillMaxSize().graphicsLayer {
            scaleX = 1.5f
            scaleY = 1.5f
        })
    }
}

@Composable
fun AppIconSettings() {
    val context = LocalContext.current
    var selected by remember { mutableStateOf(AppIcon.pending ?: AppIcon.current(context)) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SettingsHeading(R.string.settings_section_app_icon)
        UsageCard {
            AppearanceGrid(AppIcon.entries, maxColumns = 3, minTileWidth = 88.dp) { icon, tile ->
                AppearanceChoice(selected == icon, {
                    AppIcon.select(icon)
                    selected = icon
                }, tile, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    AppIconTile(icon)
                    Text(stringResource(icon.labelRes), style = MaterialTheme.typography.bodySmall,
                        color = UsageColors.Ink, textAlign = TextAlign.Center)
                }
            }
        }
    }
}
