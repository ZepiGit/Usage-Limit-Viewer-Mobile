package com.usagelimits.widget

import android.content.Context
import android.content.res.Resources
import android.graphics.Paint
import android.graphics.Typeface
import androidx.core.util.TypedValueCompat
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.GlanceTheme
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalSize
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.LinearProgressIndicator
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.actionRunCallback
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.lazy.LazyColumn
import androidx.glance.appwidget.lazy.itemsIndexed
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.layout.fillMaxHeight
import androidx.glance.text.FontFamily
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import com.usagelimits.R
import com.usagelimits.UsageLimitsActivity
import com.usagelimits.navigation.ExternalRequest
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.model.claudeCodeMood
import com.usagelimits.core.model.withPercentSign
import com.usagelimits.ui.ClaudeCodeBrand
import com.usagelimits.ui.ProviderIconCatalog
import com.usagelimits.ui.ProviderIconChoice
import com.usagelimits.ui.claudeCodeStillBitmap
import com.usagelimits.core.time.Countdown
import com.usagelimits.core.time.CountdownTexts
import com.usagelimits.ui.percentSideCaptionRes
import com.usagelimits.ui.percentSideWordRes
import com.usagelimits.ui.text.ResourceCountdownTexts
import kotlinx.coroutines.flow.first
import kotlin.math.ceil
import kotlin.math.roundToInt

/**
 * The style of the widget being composed: its panel and the ink derived from it.
 *
 * Every colour a widget draws comes from here, never from a constant. Glance runs in the
 * launcher's process and cannot read the app's Compose theme, and the panel is the user's
 * per-widget choice, so the palette has to travel with the composition. See [WidgetStyle]
 * for how the ink follows the panel.
 */
internal val LocalWidgetStyle = staticCompositionLocalOf { WidgetStyle() }

/**
 * The percent mode this widget renders its figures in. Provided once by each widget's
 * composition root from the observed settings — never read at the call site, so no figure can
 * drift from the mode its neighbours show.
 */
internal val LocalPercentMode = staticCompositionLocalOf { PercentDisplay.LEFT }

/**
 * The zone this widget formats its local times in. Provided by each widget's composition root
 * from the observed view, so a zone change that reaches the view redraws every stamp in it.
 */
internal val LocalWidgetZone = staticCompositionLocalOf<java.time.ZoneId> { java.time.ZoneId.systemDefault() }

/**
 * A usage bar.
 *
 * Glance's own LinearProgressIndicator fills the width it is given, so the bar is correct at
 * every launcher grid size. The previous hand-rolled version took a fixed dp width, which was
 * wider than a tile actually gets: the fill was clipped, and anything above roughly half
 * remaining painted as a full bar — a confidently wrong number on the home screen.
 *
 * The fill length follows the displayed figure: remaining in LEFT, used in USED, where an
 * exhausted window is the full bar. The ink comes from the presentation's fill state — grey when
 * stale, bare track when failed or unknown — except the USED exhausted case, which fills in the
 * data hue rather than vanishing beside a "100%" figure.
 */
@Composable
internal fun UsageBar(row: WidgetRow, modifier: GlanceModifier = GlanceModifier, validity: Severity? = null, height: Dp = 4.dp) {
    val style = LocalWidgetStyle.current
    val mode = LocalPercentMode.current
    val p = row.presentation(validity, mode)
    val fill = style.fill(p.fillState)
    val fraction = if (fill == null) 0f else (p.fill ?: 0.0).toFloat()

    LinearProgressIndicator(
        progress = fraction,
        modifier = modifier.height(height),
        color = ColorProvider(fill ?: style.track),
        backgroundColor = ColorProvider(style.track),
    )
}

/**
 * Goes through the exhausted-aware token, not the bare remaining figure, so an exhausted window
 * with no usable percentage still reads "100%" in USED beside the bar [UsageBar] fills for it.
 */
@Composable
private fun percentText(row: WidgetRow): String =
    withPercentSign(row.presentation(null, LocalPercentMode.current).token)

/** Text on a widget, with figures in the system monospace face. */
internal fun widgetText(color: Color, size: Int, weight: FontWeight = FontWeight.Normal, mono: Boolean = false) = TextStyle(
    color = ColorProvider(color),
    fontSize = size.sp,
    fontWeight = weight,
    fontFamily = if (mono) FontFamily.Monospace else null,
)

/** Fit bold monospace figures in pixels, then invert the host's nonlinear sp scaling. */
internal fun fittedMonoSize(text: String, sizeSp: Float, maxWidth: Dp, resources: Resources): Float {
    val metrics = resources.displayMetrics
    val available = maxWidth.value * metrics.density
    val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        textSize = TypedValueCompat.spToPx(sizeSp, metrics)
    }
    val width = paint.measureText(text)
    if (width <= available) return sizeSp
    // TextView rounds glyph advances. Check again at the smaller size rather than scaling widths linearly.
    paint.textSize = (paint.textSize * available / width).toInt().toFloat()
    while (paint.textSize > 1f && paint.measureText(text) > available) paint.textSize -= 1f
    return TypedValueCompat.pxToSp(paint.textSize, metrics)
}

/** The panel's corner: the launcher's own radius where the system states it, 16dp before API 31. */
internal fun GlanceModifier.panelCorner(): GlanceModifier =
    if (android.os.Build.VERSION.SDK_INT >= 31) cornerRadius(android.R.dimen.system_app_widget_background_radius)
    else cornerRadius(16.dp)

/** A 6dp severity dot. */
@Composable
internal fun SeverityDot(color: Color, size: Dp = 6.dp) {
    Box(GlanceModifier.size(size).cornerRadius(size / 2).background(color)) {}
}

/** A 1dp hairline in the track colour, between tiles. */
@Composable
private fun TileDivider(height: Dp = 36.dp) {
    Box(GlanceModifier.width(1.dp).height(height).background(LocalWidgetStyle.current.track)) {}
}

/** "As of 14:50", or nothing when the widget has never been fed. */
private fun asOf(updatedAt: Long?, zone: java.time.ZoneId, texts: CountdownTexts): String? =
    updatedAt?.let { Countdown.asOfLabel(it, zone, nowMs = System.currentTimeMillis(), texts = texts) }

/**
 * The refresh control both list widgets carry: a bare glyph in a touch target.
 *
 * The glyph is tinted with the widget's ink rather than shipped white: on a light panel a
 * white arrow is invisible.
 */
@Composable
internal fun RefreshChip(touchSize: Dp) {
    val style = LocalWidgetStyle.current
    Box(
        modifier = GlanceModifier
            .size(touchSize)
            .clickable(actionRunCallback<RefreshWidgetAction>()),
        contentAlignment = Alignment.Center,
    ) {
        Image(
            ImageProvider(R.drawable.ic_refresh),
            androidx.glance.LocalContext.current.resources.getString(R.string.widget_refresh),
            modifier = GlanceModifier.size(16.dp),
            colorFilter = ColorFilter.tint(ColorProvider(style.textSecondary)),
        )
    }
}

/**
 * The compact 1×4 widget: a glanceable row of summary numbers.
 *
 * The launcher may supply any width from the declared 180 dp up, and four labelled tiles
 * cannot survive the narrow end — so the content is chosen by the width actually available
 * (see [WidgetLayout.compactLayout]): the full four tiles when they fit, two metrics when two
 * fit, and one focused readout below that. Every layout names the account its numbers come
 * from where the width allows: the summary belongs to the account leading the snapshot, and
 * when that leadership legitimately changes — a closest-resets or most-critical scope follows
 * the data — a tile with no name on it makes the change look like the content swapped at
 * random.
 */
class CompactUsageWidget : GlanceAppWidget() {

    // Exact rather than Responsive: the launcher reports the real size, and the tiles share
    // whatever width that is, so the widget stays correct on tablets and unfolded foldables.
    override val sizeMode = SizeMode.Exact

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val views = WidgetUpdater.observe(context, id)
        val initial = views.first()
        provideContent {
            val view by views.collectAsState(initial)
            val snapshot = view.snapshot
            val style = view.style
            val width = LocalSize.current.width.value
            val fontScale = androidx.glance.LocalContext.current.resources.configuration.fontScale
            GlanceTheme {
                CompositionLocalProvider(LocalWidgetStyle provides style, LocalPercentMode provides view.percentDisplay, LocalWidgetZone provides view.zone) {
                    val root = GlanceModifier
                        .fillMaxSize()
                        .panelCorner()
                        .background(style.background.color)
                        .padding(10.dp)
                        .clickable(androidx.glance.appwidget.action.actionStartActivity(ExternalRequest.openOverview(context)))
                    val empty = if (snapshot.accounts.isEmpty()) {
                        snapshot.emptyText(context.resources) ?: context.getString(R.string.widget_no_matching_accounts)
                    } else null
                    if (empty != null) {
                        Column(root) {
                            Text(empty, style = widgetText(style.textSecondary, 12))
                        }
                    } else when (WidgetLayout.compactLayout(width, fontScale)) {
                        WidgetLayout.CompactLayout.FOUR_TILES -> FourTileRow(root, snapshot, style)
                        WidgetLayout.CompactLayout.SUMMARY -> TwoMetricRow(root, snapshot, style)
                        WidgetLayout.CompactLayout.FOCUS -> FocusReadout(root, snapshot, style)
                    }
                }
            }
        }
    }

    /** The full row: 5h, the long horizon, next reset, overall status, refresh. */
    @Composable
    private fun FourTileRow(root: GlanceModifier, snapshot: WidgetSnapshot, style: WidgetStyle) {
        // Leading mode word on every quota label: the tile has no room for a suffix, and a
        // bare figure could be read as either meaning.
        val resources = androidx.glance.LocalContext.current.resources
        val texts = ResourceCountdownTexts(resources)
        val modeWord = resources.getString(percentSideCaptionRes(LocalPercentMode.current))
        Row(modifier = root, verticalAlignment = Alignment.CenterVertically) {
            Tile(
                label = "$modeWord · ${snapshot.summaryLineShort?.labelText(resources) ?: resources.getString(R.string.window_label_five_hour)}",
                value = snapshot.summaryLineShort?.let { percentText(it) } ?: "—",
                row = snapshot.summaryLineShort,
                validity = snapshot.leadValidity,
                showOwner = true,
                owner = snapshot.accounts.firstOrNull()?.let { it.accountLabel ?: it.title },
                modifier = GlanceModifier.defaultWeight(),
            )
            TileDivider()
            Tile(
                // The row already knows what it is. Hardcoding "Weekly" here
                // labelled a monthly credit bucket as a week: the user paced their
                // spending against a reset days away that was actually a month
                // away, while the larger widget beside it, using the row's own
                // label, said "Monthly".
                label = "$modeWord · ${snapshot.summaryLineLong?.labelText(resources) ?: resources.getString(R.string.window_label_weekly)}",
                value = snapshot.summaryLineLong?.let { percentText(it) } ?: "—",
                row = snapshot.summaryLineLong,
                validity = snapshot.leadValidity,
                modifier = GlanceModifier.defaultWeight(),
            )
            TileDivider()
            Tile(
                // A wall-clock instant rather than a countdown: a widget recomposes
                // only when its worker runs, so "in 20m" rendered half an hour ago
                // is not stale but wrong — the limit has already reset.
                label = resources.getString(R.string.widget_next_reset),
                value = nextResetStamp(snapshot, LocalWidgetZone.current, texts) ?: "—",
                row = null,
                // One step down from the percentage tiles so "4:50 PM" stays whole at 420dp.
                valueSize = 14,
                modifier = GlanceModifier.defaultWeight(),
            )
            TileDivider()
            Tile(
                label = snapshot.statusLabel(resources),
                value = resources.getString(statusWordRes(snapshot.overallSeverity)),
                row = null,
                modifier = GlanceModifier.defaultWeight(),
                dot = style.accent(snapshot.overallSeverity),
                warning = if (snapshot.hasPartialUpdate) resources.getString(R.string.widget_sync_issue) else null,
            )
            // No weight: the four tiles share the width and this takes what it
            // needs, rather than a fifth of the row for one glyph.
            RefreshChip(touchSize = 40.dp)
        }
    }

    /** Two metrics when the width fits two tiles: the short summary and the overall status. */
    @Composable
    private fun TwoMetricRow(root: GlanceModifier, snapshot: WidgetSnapshot, style: WidgetStyle) {
        val row = snapshot.summaryLineShort ?: snapshot.summaryLineLong
        val resources = androidx.glance.LocalContext.current.resources
        val modeWord = resources.getString(percentSideCaptionRes(LocalPercentMode.current))
        Row(modifier = root, verticalAlignment = Alignment.CenterVertically) {
            Tile(
                label = row?.let { "$modeWord · ${it.labelText(resources)}" } ?: modeWord,
                value = row?.let { percentText(it) } ?: "—",
                row = row,
                validity = snapshot.leadValidity,
                showOwner = true,
                owner = snapshot.accounts.firstOrNull()?.let { it.accountLabel ?: it.title },
                modifier = GlanceModifier.defaultWeight(),
            )
            TileDivider()
            Tile(
                label = snapshot.statusLabel(resources),
                value = resources.getString(statusWordRes(snapshot.overallSeverity)),
                row = null,
                modifier = GlanceModifier.defaultWeight(),
                dot = style.accent(snapshot.overallSeverity),
                warning = if (snapshot.hasPartialUpdate) resources.getString(R.string.widget_sync_issue) else null,
            )
            RefreshChip(touchSize = 40.dp)
        }
    }

    /** One focused readout: whose numbers, the 5h value with its bar, reset and status. */
    @Composable
    private fun FocusReadout(root: GlanceModifier, snapshot: WidgetSnapshot, style: WidgetStyle) {
        val lead = snapshot.accounts.firstOrNull()
        val row = snapshot.summaryLineShort ?: snapshot.summaryLineLong
        val resources = androidx.glance.LocalContext.current.resources
        val texts = ResourceCountdownTexts(resources)
        val modeWord = resources.getString(percentSideCaptionRes(LocalPercentMode.current))
        Column(modifier = root) {
            Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = lead?.let { it.accountLabel ?: it.title } ?: resources.getString(R.string.app_name),
                    style = widgetText(style.textPrimary, 14, FontWeight.Medium),
                    maxLines = 1,
                    modifier = GlanceModifier.defaultWeight(),
                )
                RefreshChip(touchSize = 32.dp)
            }
            Text(
                text = row?.let { "$modeWord · ${it.labelText(resources)}" } ?: modeWord,
                style = widgetText(style.textSecondary, 11),
                maxLines = 1,
            )
            val value = row?.let { percentText(it) } ?: "—"
            Text(
                text = value,
                style = if (value == "—") widgetText(style.textSecondary, 12)
                else widgetText((snapshot.leadValidity ?: row?.validity)?.let(style::textColor)
                    ?: row?.severity?.let(style::textColor) ?: style.textPrimary, 22, FontWeight.Medium, mono = true),
                maxLines = 1,
            )
            Spacer(GlanceModifier.height(4.dp))
            UsageBar(row ?: WidgetRow("5h limit", WindowCategory.FIVE_HOUR, null, null, Severity.STALE),
                GlanceModifier.fillMaxWidth(), validity = snapshot.leadValidity)
            Spacer(GlanceModifier.height(4.dp))
            Text(
                text = listOfNotNull(
                    nextResetStamp(snapshot, LocalWidgetZone.current, texts),
                    "${snapshot.statusLabel(resources)}: ${resources.getString(statusWordRes(snapshot.overallSeverity))}",
                ).joinToString(" · ").ifEmpty { "—" },
                style = widgetText(style.textSecondary, 11),
                maxLines = 1,
            )
            if (snapshot.hasPartialUpdate) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    SeverityDot(WidgetStyle.Amber)
                    Spacer(GlanceModifier.width(4.dp))
                    Text(resources.getString(R.string.widget_sync_issue), style = widgetText(style.textPrimary, 11))
                }
            }
        }
    }

    /**
     * One tile: a quiet label over a figure, with a 3dp bar for a quota row. Every tile reserves
     * the same owner line and bar slot, so the four figures share a baseline whatever they carry.
     */
    @Composable
    private fun Tile(
        label: String,
        value: String,
        row: WidgetRow?,
        modifier: GlanceModifier = GlanceModifier,
        dot: Color? = null,
        validity: Severity? = null,
        showOwner: Boolean = false,
        owner: String? = null,
        warning: String? = null,
        valueSize: Int = 16,
    ) {
        val style = LocalWidgetStyle.current
        // The account's validity first, then the row's own: a passed reset makes the number
        // as untrustworthy as a stale fetch would.
        val effectiveValidity = validity ?: row?.validity
        Column(modifier = modifier.padding(horizontal = 10.dp)) {
            if (showOwner && owner != null) {
                Text(
                    text = owner,
                    style = widgetText(style.textPrimary, 11, FontWeight.Medium),
                    maxLines = 1,
                )
            } else {
                Spacer(GlanceModifier.height(14.dp))
            }
            Text(
                text = label,
                style = widgetText(style.textSecondary, 11),
                maxLines = 1,
            )
            Spacer(GlanceModifier.height(2.dp))
            when {
                // A word with a dot: the status. Severity is the dot, not a coloured word.
                dot != null -> Row(GlanceModifier.height(22.dp), verticalAlignment = Alignment.CenterVertically) {
                    SeverityDot(dot)
                    Spacer(GlanceModifier.width(6.dp))
                    Text(value, style = widgetText(style.textPrimary, 12), maxLines = 1)
                }
                // A missing value is a quiet dash, not a figure-sized one.
                value == "—" -> Text(value, style = widgetText(style.textSecondary, 12), maxLines = 1, modifier = GlanceModifier.height(22.dp))
                else -> Text(
                    text = value,
                    // Validity outranks decoration here too: the value colour follows the
                    // account's data state, not just the quota severity.
                    style = widgetText(
                        effectiveValidity?.let(style::textColor) ?: row?.let { style.barText(it) } ?: style.textPrimary,
                        valueSize, FontWeight.Medium, mono = true,
                    ),
                    maxLines = 1,
                    modifier = GlanceModifier.height(22.dp),
                )
            }
            Spacer(GlanceModifier.height(3.dp))
            if (row != null) UsageBar(row, GlanceModifier.fillMaxWidth(), validity = effectiveValidity, height = 3.dp)
            else Spacer(GlanceModifier.height(3.dp))
            if (warning != null) {
                Text(warning, style = widgetText(style.textPrimary, 11), maxLines = 1)
            }
        }
    }

}

/** The soonest reset of the leading account as a bare stamp for a tile that says "Next reset" itself. */
internal fun nextResetStamp(
    snapshot: WidgetSnapshot,
    zone: java.time.ZoneId,
    texts: CountdownTexts,
    nowMs: Long = System.currentTimeMillis(),
): String? = snapshot.nextResetAt?.let { Countdown.absoluteResetStamp(it, nowMs, zone, texts = texts) }

/**
 * The width of one account's reset column in Usage Bars: its longest stamp on one line at the
 * current font scale, so "Thu 12:00 AM" keeps its time. Never narrower than the 56dp the column
 * always had, so the bars of an account still line up, and never wider than half the row; a
 * stamp that needs more wraps at its space instead of losing its end.
 */
private fun resetColumnWidth(context: Context, stamps: List<String>, rowWidthDp: Float): Dp {
    val metrics = context.resources.displayMetrics
    val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textSize = TypedValueCompat.spToPx(11f, metrics)
        typeface = Typeface.MONOSPACE
    }
    val longest = (stamps.maxOfOrNull { paint.measureText(it) } ?: 0f) / metrics.density
    return ceil(longest + 1f).coerceAtMost(maxOf(56f, rowWidthDp / 2f)).coerceAtLeast(56f).dp
}

/**
 * The larger 2×4 widget: a header plus one block per account, each with its 5h and weekly bars.
 *
 * A single selected account fills the widget and carries its own refresh control; several
 * scroll, split by hairlines.
 */
class DetailedUsageWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Exact

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        val views = WidgetUpdater.observe(context, id)
        val initial = views.first()
        provideContent {
            val view by views.collectAsState(initial)
            val snapshot = view.snapshot
            val style = view.style
            GlanceTheme {
                CompositionLocalProvider(LocalWidgetStyle provides style, LocalPercentMode provides view.percentDisplay, LocalWidgetZone provides view.zone) {
                    Column(
                        GlanceModifier.fillMaxSize().panelCorner()
                            .background(style.background.color).padding(10.dp)
                            .clickable(androidx.glance.appwidget.action.actionStartActivity(ExternalRequest.openOverview(context))),
                    ) {
                        if (snapshot.accounts.size != 1) {
                            Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Column(GlanceModifier.defaultWeight()) {
                                    Text(context.getString(R.string.app_name), style = widgetText(style.textPrimary, 14, FontWeight.Medium))
                                    Text(
                                        listOfNotNull(
                                            context.resources.getQuantityString(R.plurals.widget_accounts_count, snapshot.accountCount, snapshot.accountCount),
                                            asOf(snapshot.updatedAt, view.zone, ResourceCountdownTexts(context.resources)),
                                        ).joinToString(" · "),
                                        style = widgetText(style.textSecondary, 11), maxLines = 1,
                                    )
                                }
                                RefreshChip(40.dp)
                            }
                            Spacer(GlanceModifier.height(6.dp))
                        }
                        if (snapshot.accounts.isEmpty()) {
                            Text(
                                snapshot.emptyText(context.resources) ?: context.getString(R.string.widget_no_matching_accounts_edit),
                                style = widgetText(style.textSecondary, 12),
                            )
                        } else {
                            LazyColumn(GlanceModifier.fillMaxSize()) {
                                itemsIndexed(snapshot.accounts, itemId = { _, it -> it.accountId.hashCode().toLong() }) { index, account ->
                                    Column {
                                        if (index > 0) {
                                            Spacer(GlanceModifier.height(6.dp))
                                            Box(GlanceModifier.fillMaxWidth().height(1.dp).background(style.track)) {}
                                            Spacer(GlanceModifier.height(6.dp))
                                        }
                                        AccountBlock(context, account, snapshot.accounts.size == 1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Composable
    private fun AccountBlock(context: Context, account: WidgetAccount, single: Boolean) {
        val style = LocalWidgetStyle.current
        val openAccount = androidx.glance.appwidget.action.actionStartActivity(
            android.content.Intent(context, UsageLimitsActivity::class.java).putExtra("accountId", account.accountId),
        )
        // The account's data validity — stale, failed or needing reconnection — outranks the
        // quota decoration on every row this block draws.
        val validity = account.dataValidity
        Column(GlanceModifier.fillMaxWidth().clickable(openAccount)) {
            Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                WidgetLogo(account, 26.dp, gap = 8.dp)
                Column(GlanceModifier.defaultWeight()) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(account.title, maxLines = 1, style = widgetText(style.textPrimary, 14, FontWeight.Medium))
                        if (account.severity != Severity.HEALTHY) {
                            Spacer(GlanceModifier.width(6.dp))
                            SeverityDot(style.accent(account.severity))
                        }
                    }
                    Text(
                        account.accountLabel ?: account.subtitle.orEmpty(), maxLines = 1,
                        style = widgetText(style.textSecondary, 11),
                    )
                }
                if (single) RefreshChip(40.dp)
            }
            if (account.requiresReauthentication || account.severity == Severity.ERROR || account.severity == Severity.STALE) {
                Text(
                    context.getString(when {
                        account.requiresReauthentication && account.signInOnServer -> R.string.status_sign_in_needed
                        account.requiresReauthentication -> R.string.widget_reconnect_account
                        // Never read: there is no last known data to name, only the missing reading.
                        account.severity == Severity.ERROR -> if (account.measured) R.string.widget_update_failed_last_known else R.string.widget_update_failed_no_data
                        else -> if (account.measured) R.string.widget_data_out_of_date else R.string.widget_not_read_yet
                    }),
                    style = widgetText(style.textSecondary, 11),
                )
            }
            if (account.partialUpdate) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    SeverityDot(WidgetStyle.Amber)
                    Spacer(GlanceModifier.width(6.dp))
                    Text(context.getString(R.string.widget_some_limits_not_updated), style = widgetText(style.textPrimary, 11))
                }
            }
            AccountLimitRows(context, account.rows, validity)
        }
    }

    @Composable
    private fun AccountLimitRows(context: Context, rows: List<WidgetRow>, validity: Severity?, stampWidth: Dp? = null) {
        val style = LocalWidgetStyle.current
        val zone = LocalWidgetZone.current
        val width = stampWidth ?: resetColumnWidth(context,
            rows.map { row -> row.resetAt?.let { compactRingReset(context, it, zone) } ?: "—" },
            LocalSize.current.width.value - 20f)
        // Glance truncates a Column after ten direct children. Keep each limit together,
        // and split larger provider lists so neither the block nor a row group hits that cap.
        Column(GlanceModifier.fillMaxWidth()) {
            if (rows.size > 10) {
                val middle = rows.size / 2
                AccountLimitRows(context, rows.subList(0, middle), validity, width)
                AccountLimitRows(context, rows.subList(middle, rows.size), validity, width)
            } else {
                rows.forEach { row ->
                    Column(GlanceModifier.fillMaxWidth()) {
                        Spacer(GlanceModifier.height(6.dp))
                        val p = row.presentation(null, LocalPercentMode.current)
                        val percent = withPercentSign(p.token)
                        val shown = if (!p.hasFigure) percent
                            else "$percent ${context.getString(percentSideWordRes(LocalPercentMode.current))}"
                        val label = row.labelText(context.resources)
                        val metrics = context.resources.displayMetrics
                        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                            textSize = TypedValueCompat.spToPx(12f, metrics)
                            typeface = Typeface.DEFAULT
                        }
                        val labelWidth = paint.measureText(label)
                        paint.typeface = Typeface.MONOSPACE
                        val stacked = labelWidth + paint.measureText(shown) + 8f * metrics.density >
                            (LocalSize.current.width.value - 20f) * metrics.density
                        if (stacked) Text(label, GlanceModifier.fillMaxWidth(), maxLines = 2,
                            style = widgetText(style.textSecondary, 12))
                        Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                            if (!stacked) Text(label, GlanceModifier.defaultWeight(), maxLines = 1,
                                style = widgetText(style.textSecondary, 12))
                            Text(shown, maxLines = 2, style = if (!p.hasFigure) widgetText(style.textSecondary, 12)
                                else widgetText(style.barText(row, validity), 12, FontWeight.Medium, mono = true))
                        }
                        Spacer(GlanceModifier.height(3.dp))
                        Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                            UsageBar(row, GlanceModifier.defaultWeight(), validity = validity)
                            Spacer(GlanceModifier.width(8.dp))
                            Text(
                                row.resetAt?.let { compactRingReset(context, it, zone) } ?: "—", modifier = GlanceModifier.width(width),
                                style = widgetText(style.textSecondary, 11, mono = true),
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * A provider mark. Codex, Grok and Kimi ship white artwork, which vanishes on a light panel, so
 * on one the mark is drawn in the panel's ink instead.
 */
@Composable
internal fun WidgetLogo(account: WidgetAccount, size: Dp, gap: Dp = 0.dp) {
    val provider = ProviderId.fromId(account.providerId) ?: return
    val style = LocalWidgetStyle.current
    val choice = ProviderIconCatalog.selected(provider, account.iconChoiceId)
    val fill = when (choice.id) {
        "claudecode-color" -> ClaudeCodeBrand
        "claudecode" -> style.textPrimary
        else -> null
    }
    val density = androidx.glance.LocalContext.current.resources.displayMetrics.density
    val figurePx = (size.value * density).roundToInt().coerceAtLeast(1)
    val bitmapPx = ceil(figurePx * 1.3).toInt()
    val imageWidth = if (fill == null) size else (bitmapPx / density).dp
    // The envelope fits inside the existing header/ring height. Spend the existing label
    // gap on its width, so particles survive without shrinking the body or moving the text.
    Row(verticalAlignment = Alignment.CenterVertically) {
        Image(
            widgetProviderImage(choice, account, figurePx, bitmapPx, fill, style), null,
            GlanceModifier.size(imageWidth),
            colorFilter = widgetLogoTint(provider, style)?.let { ColorFilter.tint(ColorProvider(it)) },
        )
        if (gap > 0.dp) Spacer(GlanceModifier.width((size + gap - imageWidth).coerceAtLeast(0.dp)))
    }
}

internal fun widgetLogoTint(provider: ProviderId, style: WidgetStyle): Color? =
    if (provider in WHITE_ARTWORK && !style.lightInk) style.textPrimary else null

/** The projected headline is rebuilt by the existing reading/publication/boundary repaint. */
@Composable
private fun widgetProviderImage(
    choice: ProviderIconChoice,
    account: WidgetAccount,
    figurePx: Int,
    bitmapPx: Int,
    fill: Color?,
    style: WidgetStyle,
): ImageProvider {
    if (fill == null) return ImageProvider(choice.drawable)
    val headline = account.representative
    val mood = claudeCodeMood(headline?.remainingPercent, headline?.isExhausted == true)
    val sleepInk = style.textSecondary.toArgb()
    return remember(mood, fill, figurePx, bitmapPx, sleepInk) {
        ImageProvider(claudeCodeStillBitmap(mood, fill.toArgb(), figurePx, bitmapPx, sleepInk))
    }
}

internal fun miniLogoSize(ringSize: Dp, providerId: String): Dp =
    ringSize * if (providerId == ProviderId.CLAUDE.id) 0.575f else 0.46f

private val WHITE_ARTWORK = setOf(
    ProviderId.CODEX, ProviderId.XAI, ProviderId.KIMI,
)

class CompactUsageWidgetReceiver : UsageWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = CompactUsageWidget()
}

class DetailedUsageWidgetReceiver : UsageWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = DetailedUsageWidget()
}
