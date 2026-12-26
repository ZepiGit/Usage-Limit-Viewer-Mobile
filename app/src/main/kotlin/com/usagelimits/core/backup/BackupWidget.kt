package com.usagelimits.core.backup

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import com.usagelimits.core.database.WidgetConfigEntity
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.widget.CreditsWidgetReceiver
import com.usagelimits.widget.WidgetMetrics
import com.usagelimits.widget.WidgetStyle
import com.usagelimits.widget.WidgetTextTone
import com.usagelimits.widget.WidgetUpdater
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** Android assigns new widget ids on a new device. Match by receiver and placement order instead. */
internal fun widgetSlots(context: Context): Map<String, List<Int>> {
    val manager = AppWidgetManager.getInstance(context)
    return configurableWidgets.associate { widget ->
        widget.name to manager.getAppWidgetIds(ComponentName(context, widget.receiver)).sorted()
    }
}

private val configurableWidgets get() = WidgetUpdater.allWidgets.filterNot { it.receiver == CreditsWidgetReceiver::class.java }

@Serializable
internal data class BackupWidget(
    val kind: String,
    val slot: Int,
    val scope: WidgetScope,
    val account: String?,
    val provider: ProviderId?,
    val custom: List<String>,
    val metrics: List<Float>?,
    val backgroundArgb: Int,
    val opacity: Int,
    val tone: WidgetTextTone,
) {
    fun validate(accounts: Set<String>) {
        require(configurableWidgets.any { it.name == kind } && slot in 0..127)
        require(account == null || (account in accounts && account.startsWith("usage-")))
        require(custom.size <= accounts.size && custom.distinct().size == custom.size && custom.all { it in accounts && it.startsWith("usage-") })
        when (scope) {
            WidgetScope.ACCOUNT -> require(account != null)
            WidgetScope.PROVIDER -> require(provider != null)
            WidgetScope.CUSTOM -> require(custom.isNotEmpty())
            else -> Unit
        }
        require(opacity in 0..100 && backgroundArgb ushr 24 == 255)
        require(metrics == null || (metrics.size == 4 && metrics.all { it.isFinite() && it in 1f..4096f }))
    }

    /**
     * An export leaves the [synced] accounts out, so a custom selection keeps those of the [placed]
     * widget, hidden ones too. Null when no selected account was restored, because the widget would
     * otherwise show all of them.
     */
    fun restore(
        widgetId: Int, ids: Map<String, String>, now: Long, placed: WidgetConfigEntity?, synced: Set<String>,
    ): WidgetConfigEntity? {
        val accountId = account?.let(ids::get)
        val selected = custom.mapNotNull(ids::get)
        if (scope == WidgetScope.ACCOUNT && accountId == null) return null
        if (scope == WidgetScope.CUSTOM && selected.isEmpty()) return null
        return WidgetConfigEntity(
            appWidgetId = widgetId,
            scope = scope.name,
            accountId = accountId,
            provider = provider?.id,
            updatedAt = now,
            transparent = opacity == 0,
            customAccountIdsJson = Json.encodeToString((selected + keptFrom(placed, synced)).distinct()),
            layoutMetricsJson = metrics?.let { WidgetMetrics(it[0], it[1], it[2], it[3]).toJson() } ?: "{}",
            backgroundArgb = backgroundArgb,
            backgroundOpacity = opacity,
            textTone = tone.name,
        )
    }

    private fun keptFrom(placed: WidgetConfigEntity?, synced: Set<String>): List<String> =
        if (placed == null || scope != WidgetScope.CUSTOM || WidgetScope.fromName(placed.scope) != WidgetScope.CUSTOM) {
            emptyList()
        } else {
            customIds(placed).filter { it in synced }
        }

    companion object {
        private fun customIds(config: WidgetConfigEntity): List<String> = try {
            Json.decodeFromString<List<String>>(config.customAccountIdsJson)
        } catch (_: IllegalArgumentException) {
            emptyList()
        }

        fun capture(
            configs: List<WidgetConfigEntity>,
            slots: Map<String, List<Int>>,
            accounts: Map<String, String>,
        ): List<BackupWidget> {
            val byId = configs.associateBy { it.appWidgetId }
            return buildList {
                for ((kind, placements) in slots) placements.forEachIndexed { index, id ->
                    val config = byId[id] ?: return@forEachIndexed
                    val scope = WidgetScope.fromName(config.scope)
                    val account = accounts[config.accountId]
                    val provider = ProviderId.fromId(config.provider)
                    val custom = customIds(config).mapNotNull(accounts::get).distinct()
                    // An unavailable selection must not silently become All accounts.
                    if (scope == WidgetScope.ACCOUNT && account == null ||
                        scope == WidgetScope.PROVIDER && provider == null ||
                        scope == WidgetScope.CUSTOM && custom.isEmpty()
                    ) return@forEachIndexed
                    val metrics = WidgetMetrics.fromJson(config.layoutMetricsJson)?.let {
                        listOf(it.portraitWidth, it.portraitHeight, it.landscapeWidth, it.landscapeHeight)
                            .takeIf { sizes -> sizes.all { size -> size in 1f..4096f } }
                    }
                    val style = WidgetStyle.fromStored(config.backgroundArgb, config.backgroundOpacity, config.transparent, config.textTone)
                    add(BackupWidget(kind, index, scope, account, provider, custom, metrics,
                        style.background.argb or 0xff000000.toInt(), style.background.clampedOpacity, style.textTone))
                }
            }
        }
    }
}
