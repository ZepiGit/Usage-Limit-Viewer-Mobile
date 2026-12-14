package com.usagelimits.core.update

import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build

internal data class WhatsNew(val show: Boolean, val stored: Int)

internal fun whatsNew(previous: Int?, current: Int, legacyUpgrade: Boolean): WhatsNew = WhatsNew(
    show = if (previous == null) legacyUpgrade else current > previous,
    stored = maxOf(previous ?: current, current),
)

/** Device-local marker; never part of SettingsStore backup/export data. */
internal class WhatsNewMarker(private val preferences: SharedPreferences) {
    constructor(context: Context) : this(
        context.applicationContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
    )

    /** Claims before rendering so rotation, process recreation and repeated starts cannot replay it. */
    fun claim(current: Int, packageInfo: PackageInfo): Boolean =
        claim(current, packageInfo.isLegacyUpgrade())

    internal fun claim(current: Int, legacyUpgrade: Boolean): Boolean {
        val previous = if (preferences.contains(KEY_BUILD)) preferences.getInt(KEY_BUILD, current) else null
        val result = whatsNew(previous, current, legacyUpgrade)
        if (previous == null || result.stored > previous) {
            preferences.edit().putInt(KEY_BUILD, result.stored).apply()
        }
        return result.show
    }

    private companion object {
        const val PREFERENCES = "whats_new_marker"
        const val KEY_BUILD = "last_seen_build_code"
    }
}

internal fun PackageInfo.isLegacyUpgrade(): Boolean = lastUpdateTime > firstInstallTime

internal fun PackageManager.packageInfoFor(packageName: String): PackageInfo =
    if (Build.VERSION.SDK_INT >= 33) getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
    else @Suppress("DEPRECATION") getPackageInfo(packageName, 0)
