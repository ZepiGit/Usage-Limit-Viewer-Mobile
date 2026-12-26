package com.usagelimits.feature.overview

import android.content.res.Resources
import androidx.annotation.StringRes
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CliProxyMessage
import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.overviewOrder
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ReadingValidity
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.model.presentation
import com.usagelimits.core.model.readingValidity
import com.usagelimits.core.model.title
import com.usagelimits.core.notifications.NotificationEvaluator
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.core.sync.RATE_LIMITED_PAUSE_MESSAGE
import com.usagelimits.core.sync.RateLimitCooldown
import com.usagelimits.core.time.Countdown
import com.usagelimits.core.time.CountdownTexts
import com.usagelimits.feature.UsageUiState
import com.usagelimits.feature.accounts.signInMessage
import com.usagelimits.feature.settings.usageSyncStatus
import com.usagelimits.ui.AppIcons
import com.usagelimits.core.model.claudeCodeMoodAt
import com.usagelimits.ui.FigureSlot
import com.usagelimits.ui.ProviderLogo
import com.usagelimits.ui.components.InkButton
import com.usagelimits.ui.components.adaptiveGrid
import com.usagelimits.ui.components.LargeTextFontScale
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.SkeletonBar
import com.usagelimits.ui.components.Spinner
import com.usagelimits.ui.components.TextAction
import com.usagelimits.ui.components.FadingFigure
import com.usagelimits.ui.components.FadingLabel
import com.usagelimits.ui.components.segmentLegends
import com.usagelimits.ui.components.ConflictingAvailabilityNote
import com.usagelimits.ui.components.SegmentLegend
import com.usagelimits.ui.components.UsageBar
import com.usagelimits.ui.percentFlipLabelRes
import com.usagelimits.ui.percentSpokenClauseRes
import com.usagelimits.ui.text.percentFigure
import com.usagelimits.ui.text.rememberCountdownTexts
import com.usagelimits.ui.text.textWithResetStamp
import com.usagelimits.ui.text.windowLabelRes
import com.usagelimits.ui.theme.LocalUsagePalette
import com.usagelimits.ui.theme.UsagePalette
import com.usagelimits.ui.theme.SeverityPalette
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageMotion
import com.usagelimits.ui.theme.UsageType
import com.usagelimits.ui.theme.itemMotion
import java.time.ZoneId
import java.util.Locale
import sh.calvin.reorderable.rememberReorderableLazyListState

/** The gap between Overview's blocks; the List rows inside one card touch. */
internal val BlockGap = 12.dp
private val CardRadius = 8.dp

/**
 * Overview: a shared header and rank, a filterable List or unfiltered Dials, and optional Credits.
 *
 * The ranking, the filters and the header come from [overviewAt] at [nowMs] in [zone], so the
 * screen and the shared vectors cannot disagree. With no accounts the screen is C1: the fixed
 * brand mark and an add path for each account type, no chips. Until the store has answered it is
 * a skeleton; a filter that matches nothing says so inside the card. These states stay distinct.
 */
@Composable
fun OverviewScreen(
    state: UsageUiState,
    nowMs: Long,
    onRefresh: () -> Unit,
    onAccountClick: (String) -> Unit,
    onAddAccount: () -> Unit,
    onPercentDisplayChange: (PercentDisplay) -> Unit,
    modifier: Modifier = Modifier,
    zone: ZoneId = ZoneId.systemDefault(),
    filter: OverviewFilter = OverviewFilter.ALL,
    onFilterChange: (OverviewFilter) -> Unit = {},
    onCreditClick: (String) -> Unit = {},
    onAddCredit: () -> Unit = {},
    onManageCredits: (() -> Unit)? = null,
    isCurrentDestination: Boolean = true,
    onRetryStorage: () -> Unit = onRefresh,
    onReorder: (List<String>) -> Unit = {},
    onAutomaticOrder: () -> Unit = {},
    onSyncCliProxy: () -> Unit = {},
) {
    val listState = rememberLazyListState()
    val compactCredits = state.settings.showCompactCredits(state.credits)
    // The loading placeholder has neither credits nor saved preferences yet; it must not reset a restored expansion.
    val canExpand = !state.loaded || (compactCredits && state.settings.overviewShowCredits)
    var creditsExpanded by rememberSaveable(isCurrentDestination, canExpand) {
        mutableStateOf(false)
    }
    // Content arriving for the first time replaces the skeleton in one cut. It is not a list
    // change, and its fade-in would leave the list blank for the delay, right after launch.
    // Items take the list motion from the composition after that.
    var contentShown by remember { mutableStateOf(false) }
    SideEffect { if (state.loaded) contentShown = true }
    val listMotion = if (contentShown) UsageMotion.current else UsageMotion.Reduced

    val dials = state.settings.overviewLayout == OverviewLayout.DIALS
    val hasAccounts = state.loaded && state.accounts.isNotEmpty()
    val canArrange = state.loaded && !state.accountStorageUnreadable && state.accounts.size >= 2
    // End the session on exit, but keep the actions row in the saved list's index count.
    var arrangement by remember(canArrange, isCurrentDestination, state.orderFailure) { mutableStateOf<OverviewArrangement?>(null) }
    var pending by remember(state.orderFailure) { mutableStateOf<List<String>?>(null) }
    var switchingToAutomatic by remember(state.orderFailure) { mutableStateOf(false) }
    val session = arrangement
    val save by rememberUpdatedState(onReorder)
    val manual = state.settings.accountsManuallyOrdered && !switchingToAutomatic
    val activeFilter = if (dials || session != null) OverviewFilter.ALL else filter
    val ordered = remember(state.accounts, pending) { pending?.let(state.accounts::arrangedBy) ?: state.accounts }
    val boundary = remember(ordered, nowMs, zone, state.staleAfterMs) {
        ordered.nextOverviewBoundary(nowMs, zone, state.staleAfterMs, emptyList())
    }
    // The next boundary also identifies the interval when the system clock moves backwards.
    val presentationTime = remember(ordered, zone, state.staleAfterMs, boundary) { nowMs }
    val projection = remember(ordered, activeFilter, presentationTime, zone, state.staleAfterMs, manual, pending != null) {
        ordered.overviewAt(activeFilter, presentationTime, zone, state.staleAfterMs, manual || pending != null)
    }
    LaunchedEffect(state.accounts, session, state.settings.accountsManuallyOrdered, pending, switchingToAutomatic) {
        session?.sync(state.accounts)
        if (manual && ordered == state.accounts) pending = null
        if (!state.settings.accountsManuallyOrdered) switchingToAutomatic = false
    }
    val reorderState = if (session != null) rememberReorderableLazyListState(listState) { from, to ->
        session.cross(from.key.toString(), to.key.toString())
    } else null
    val showList = !dials && session == null
    val identities = if (dials || session != null) remember(state.accounts) {
        dialIdentities(state.accounts.map { it.account })
    } else emptyMap()
    val arrangementLabels = if (session != null) remember(state.accounts) {
        uniqueArrangementLabels(state.accounts)
    } else emptyMap()
    val lines = if (showList) listWindowLines(projection.entries, state.settings.percentDisplay, presentationTime, zone, state.staleAfterMs) else emptyMap()

    BoxWithConstraints(modifier.fillMaxSize().background(UsageColors.Ground)) {
        val columns = if (showList) rememberGridColumns(lines, constraints.maxWidth) else null
        val contentWidth = maxWidth - 32.dp
        val grid = if (dials && session == null) adaptiveGrid(contentWidth, LocalDensity.current.fontScale, 2, 134.dp, BlockGap) else null
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp),
        ) {
            item(key = "header") {
                OverviewHeader(state, projection, nowMs, zone, contentWidth, showModeChip = hasAccounts,
                    onRefresh = onRefresh, onPercentDisplayChange = onPercentDisplayChange)
            }
            if (canArrange) {
                item(key = "reorder-actions") {
                    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                        if (session == null) {
                            TextAction(stringResource(R.string.overview_reorder), {
                                val initial = if (activeFilter == OverviewFilter.ALL) projection.entries.map { it.usage }
                                    else ordered.overviewOrder(manual || pending != null, nowMs)
                                onFilterChange(OverviewFilter.ALL)
                                arrangement = OverviewArrangement(initial) { ids ->
                                    pending = ids
                                    save(ids)
                                }
                            }, color = UsageColors.Muted)
                        } else {
                            if (manual) TextAction(stringResource(R.string.overview_automatic_order), {
                                pending = null
                                switchingToAutomatic = true
                                arrangement = null
                                onAutomaticOrder()
                            }, color = UsageColors.Muted)
                            TextAction(stringResource(R.string.action_done), { arrangement = null })
                        }
                    }
                }
            }
            if (session != null && reorderState != null) {
                arrangeAccounts(session, identities, arrangementLabels, reorderState, listMotion)
                return@LazyColumn
            }

            // Until the first emission `accounts` is empty only because nothing has arrived, so the
            // final layout is drawn in grey rather than flashing the empty state.
            if (!state.loaded && !state.accountStorageUnreadable) {
                item(key = "loading") { ListSkeleton(Modifier.padding(top = BlockGap)) }
                return@LazyColumn
            }

            fun credits() = overviewCredits(
                state.credits, nowMs, state.staleAfterMs, state.settings.syncIntervalMinutes,
                compactCredits, creditsExpanded, listMotion,
                onExpand = { creditsExpanded = true }, onCollapse = { creditsExpanded = false },
                onAdd = onAddCredit, onManage = onManageCredits, onSelect = onCreditClick, onRetry = onRefresh,
            )
            if (state.settings.creditsFirst) credits()

            if (state.accountStorageUnreadable) {
                item(key = "storage-error") {
                    com.usagelimits.feature.accounts.AccountStorageError(onRetryStorage, Modifier.padding(top = BlockGap))
                }
            }
            if (state.accounts.isEmpty()) {
                if (!state.accountStorageUnreadable) {
                    item(key = "empty") {
                        EmptyOverview(onAddAccount, onAddCredit, onSyncCliProxy, itemMotion(listMotion).padding(top = BlockGap),
                            hasCredits = state.credits.isNotEmpty(),
                            showAddCredit = !state.settings.overviewShowCredits || (compactCredits && !creditsExpanded))
                    }
                }
            } else if (grid != null) {
                overviewDials(projection.entries, identities, state.settings.percentDisplay, state.settings.syncIntervalMinutes,
                    nowMs, zone, state.staleAfterMs, grid,
                    listMotion, onAccountClick, onAddAccount)
            } else {
                item(key = "filters") {
                    FilterChips(filter, projection.attentionCount, onFilterChange, itemMotion(listMotion).padding(top = 4.dp))
                }
                accountList(projection.entries, state.settings.showSubscriptionTier, state.settings.syncIntervalMinutes,
                    state.isRefreshing, nowMs, zone, lines, checkNotNull(columns), listMotion, onRefresh, onAccountClick)
                item(key = "caption") {
                    Text(stringResource(R.string.overview_headline_caption), itemMotion(listMotion).padding(top = BlockGap),
                        style = MaterialTheme.typography.bodySmall, color = UsageColors.Faint)
                }
                item(key = "add-account") {
                    OutlineButton(stringResource(R.string.overview_add_account), onAddAccount,
                        itemMotion(listMotion).padding(top = BlockGap).fillMaxWidth(),
                        leading = { Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(20.dp)) })
                }
            }
            if (hasAccounts) {
                item(key = "sync-cliproxy") {
                    OutlineButton(stringResource(R.string.overview_sync_cliproxy), onSyncCliProxy,
                        itemMotion(listMotion).padding(top = BlockGap).fillMaxWidth(),
                        leading = { Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(20.dp)) })
                }
            }

            if (state.settings.overviewShowCredits && !state.settings.creditsFirst) credits()
            if (dials && hasAccounts) {
                item(key = "dials-caption") {
                    Text(stringResource(R.string.overview_dials_caption), itemMotion(listMotion).padding(top = BlockGap),
                        style = MaterialTheme.typography.bodySmall, color = UsageColors.Faint)
                }
            }
        }
    }
}

@Composable
internal fun OverviewLayoutPreview(
    accounts: List<AccountUsage>, credits: List<CreditEntry>, settings: AppSettings, nowMs: Long, zone: ZoneId,
) {
    val state = UsageUiState(accounts = accounts, settings = settings)
    val entries = accounts.overviewAt(OverviewFilter.ALL, nowMs, zone, state.staleAfterMs, settings.accountsManuallyOrdered).entries
    if (settings.creditsFirst) OverviewCreditsPreview(credits, settings, nowMs, state.staleAfterMs)
    if (settings.overviewLayout == OverviewLayout.DIALS) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val grid = adaptiveGrid(maxWidth, LocalDensity.current.fontScale, 2, 134.dp, BlockGap)
            Column(verticalArrangement = Arrangement.spacedBy(BlockGap)) {
                for (row in entries.chunked(grid.columns)) {
                    Row(Modifier.fillMaxWidth().padding(horizontal = grid.inset(row.size)),
                        horizontalArrangement = Arrangement.spacedBy(BlockGap)) {
                        for (entry in row) {
                            key(entry.usage.account.localId) {
                                OverviewDialTile(entry, settings.percentDisplay, settings.syncIntervalMinutes, nowMs, zone, state.staleAfterMs,
                                    Modifier.weight(1f), compact = true)
                            }
                        }
                    }
                }
            }
        }
    } else {
        val lines = listWindowLines(entries, settings.percentDisplay, nowMs, zone, state.staleAfterMs)
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val columns = rememberGridColumns(lines, constraints.maxWidth, compact = true)
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                for ((index, entry) in entries.withIndex()) {
                    if (index > 0) RuleDivider()
                    key(entry.usage.account.localId) {
                        OverviewAccountRow(entry.usage, settings.showSubscriptionTier, settings.syncIntervalMinutes, nowMs, zone,
                            lines.getValue(entry.usage.account.localId).groups, columns,
                            MaterialTheme.shapes.medium, compact = true)
                    }
                }
            }
        }
    }
    if (settings.overviewShowCredits && !settings.creditsFirst) OverviewCreditsPreview(credits, settings, nowMs, state.staleAfterMs)
}

internal enum class OverviewWork { WINDOW, WIDTH, ROW, GROUP, GRID_FIT }
internal val LocalOverviewWork = staticCompositionLocalOf<((OverviewWork) -> Unit)?> { null }

private class WindowText(
    val resources: Resources, val locale: Locale, val texts: CountdownTexts, val palette: UsagePalette,
    val work: ((OverviewWork) -> Unit)?,
)

private class PreparedWindows(
    val entry: OverviewEntry, val nextReset: Long?, val stale: Boolean, val groups: Map<String?, List<WindowLine>>,
)

/** A single generation: a new reading for one account keeps the other rows and their measurements. */
private class WindowCache {
    var rows: Map<String, PreparedWindows> = emptyMap()
}

@Composable
private fun listWindowLines(
    entries: List<OverviewEntry>, mode: PercentDisplay, nowMs: Long, zone: ZoneId, staleAfterMs: Long,
): Map<String, PreparedWindows> {
    val configuration = LocalConfiguration.current
    val resources = LocalResources.current
    val texts = rememberCountdownTexts()
    val palette = LocalUsagePalette.current
    val work = LocalOverviewWork.current
    val text = remember(configuration, resources, texts, palette, work) {
        WindowText(resources, configuration.locales[0], texts, palette, work)
    }
    val dayEnd = remember(nowMs, zone) { nextLocalDayStart(nowMs, zone) }
    val cache = remember(text, zone, dayEnd, mode) { WindowCache() }
    return remember(entries, cache, nowMs, staleAfterMs) {
        entries.associate { entry ->
            val id = entry.usage.account.localId
            val snapshot = entry.usage.snapshot
            val stale = snapshot?.status == SnapshotStatus.FAILED || snapshot?.isStaleAt(nowMs, staleAfterMs) == true
            val nextReset = snapshot?.windows?.minOfOrNull { it.resetAt?.takeIf { it > nowMs } ?: Long.MAX_VALUE }
            val old = cache.rows[id]
            val row = if (old != null && old.entry == entry && old.nextReset == nextReset && old.stale == stale) old
                else {
                    val lines = text.windowLines(entry, mode, nowMs, zone, stale)
                    work?.invoke(OverviewWork.GROUP)
                    PreparedWindows(entry, nextReset, stale, lines.groupBy { it.group })
                }
            id to row
        }.also { cache.rows = it }
    }
}

/** Between these boundaries absolute stamps, the refresh estimate, mood and validity are identical. */
@Composable
internal fun rememberRowTime(usage: AccountUsage, nowMs: Long, zone: ZoneId, interval: Int, staleAfterMs: Long): Long {
    val snapshot = usage.snapshot
    val estimate = RefreshEstimate(snapshot?.lastAttemptAt, interval, usage.backgroundNotBefore, nowMs)
    val nextReset = snapshot?.windows?.minOfOrNull { it.resetAt?.takeIf { it > nowMs } ?: Long.MAX_VALUE }
    return remember(usage, zone, nextLocalDayStart(nowMs, zone), nextReset, snapshot?.isStaleAt(nowMs, staleAfterMs),
        estimate.nextAt, estimate.cooldownUntil) { nowMs }
}

/**
 * The List card. Each row is its own lazy item, so a row that moves in the rank takes the list's
 * item motion; together they draw one card: the first rounds the top, the last the bottom.
 */
private fun LazyListScope.accountList(
    entries: List<OverviewEntry>,
    showTier: Boolean,
    interval: Int,
    refreshing: Boolean,
    nowMs: Long,
    zone: ZoneId,
    lines: Map<String, PreparedWindows>,
    columns: GridColumns,
    listMotion: UsageMotion,
    onRefresh: () -> Unit,
    onAccountClick: (String) -> Unit,
) {
    if (entries.isEmpty()) {
        item(key = "no-match") {
            Box(
                itemMotion(listMotion).padding(top = BlockGap).fillMaxWidth().heightIn(min = 56.dp)
                    .clip(MaterialTheme.shapes.medium).background(UsageColors.Surface).padding(horizontal = 16.dp, vertical = 12.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                Text(stringResource(R.string.overview_no_match), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
            }
        }
        return
    }
    itemsIndexed(entries, key = { _, entry -> "usage-${entry.usage.account.localId}" },
        contentType = { _, _ -> "overview-account" }) { index, entry ->
        val first = index == 0
        val last = index == entries.lastIndex
        val shape = remember(first, last) {
            RoundedCornerShape(
                topStart = if (first) CardRadius else 0.dp, topEnd = if (first) CardRadius else 0.dp,
                bottomStart = if (last) CardRadius else 0.dp, bottomEnd = if (last) CardRadius else 0.dp,
            )
        }
        Column(itemMotion(listMotion).padding(top = if (first) BlockGap else 0.dp)) {
            if (!first) Box(Modifier.fillMaxWidth().background(UsageColors.Surface).padding(horizontal = 16.dp)) { RuleDivider() }
            val id = entry.usage.account.localId
            val row = lines.getValue(id)
            val usage = row.entry.usage
            val time = rememberRowTime(usage, nowMs, zone, interval, Severity.staleAfterMs(interval))
            val retry = usage.snapshot?.status == SnapshotStatus.FAILED &&
                usage.snapshot.connectionStatus != ConnectionStatus.RECONNECT_REQUIRED
            OverviewAccountRow(usage, showTier, interval, time, zone, row.groups, columns,
                shape, onRefresh.takeIf { retry }, retry && refreshing) { onAccountClick(id) }
        }
    }
}

@Composable
private fun OverviewHeader(
    state: UsageUiState,
    projection: OverviewProjection,
    nowMs: Long,
    zone: ZoneId,
    contentWidth: Dp,
    showModeChip: Boolean,
    onRefresh: () -> Unit,
    onPercentDisplayChange: (PercentDisplay) -> Unit,
) {
    val subtitle = when {
        state.accountStorageUnreadable -> null
        !state.loaded -> AnnotatedString(stringResource(R.string.overview_loading_usage))
        state.accounts.isEmpty() -> AnnotatedString(stringResource(R.string.overview_no_accounts_yet))
        else -> headerSubtitle(projection, nowMs, zone)
    }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
            itemVerticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.app_name), Modifier.padding(end = 8.dp).semantics { heading() },
                style = MaterialTheme.typography.headlineLarge, color = UsageColors.Ink)
            FlowRow(itemVerticalAlignment = Alignment.CenterVertically) {
                if (showModeChip) ModeChip(state.settings.percentDisplay, contentWidth, onPercentDisplayChange)
                RefreshAction(state.isRefreshing, onRefresh)
            }
        }
        val style = MaterialTheme.typography.bodySmall
        if (state.isRefreshing) {
            // The shorter progress message must not lift the list under the user's finger.
            val width = with(LocalDensity.current) { contentWidth.roundToPx().coerceAtLeast(0) }
            val lines = subtitle?.let {
                rememberTextMeasurer().measure(it, style, constraints = Constraints(maxWidth = width)).lineCount
            } ?: 1
            Text(stringResource(R.string.overview_refreshing), style = style, color = UsageColors.Faint, minLines = lines)
        } else if (subtitle != null) {
            Text(subtitle, style = style, color = UsageColors.Faint)
        } else {
            Spacer(Modifier.height(with(LocalDensity.current) { style.lineHeight.toDp() }))
        }
    }
}

/**
 * The header's words: the claim (attention or room), then the next reset; either may be missing,
 * and with neither there is no subtitle. The reset uses the app's absolute stamp, in [zone].
 */
@Composable
private fun headerSubtitle(projection: OverviewProjection, nowMs: Long, zone: ZoneId): AnnotatedString? {
    val header = projection.header
    val claim = when (header.kind) {
        OverviewHeaderKind.ATTENTION ->
            pluralStringResource(R.plurals.overview_need_attention, projection.attentionCount, projection.attentionCount)
        OverviewHeaderKind.ROOM -> stringResource(R.string.overview_all_have_room)
        OverviewHeaderKind.RESET_ONLY, OverviewHeaderKind.NONE -> null
    }
    val texts = rememberCountdownTexts()
    val stamp = header.resetAt?.let { Countdown.absoluteResetStamp(it, nowMs, zone, currentLocale(), texts) }
    if (stamp == null) return claim?.let(::AnnotatedString)
    val subtitle = if (claim == null) stringResource(R.string.overview_next_reset, stamp)
        else stringResource(R.string.overview_claim_next_reset, claim, stamp)
    return textWithResetStamp(subtitle, stamp)
}

@Composable
private fun currentLocale(): Locale = LocalConfiguration.current.locales[0]

/**
 * The display chip: what the figures count now ("% left"). One focus stop whose label says what a
 * tap switches to; touch, keyboard and screen reader reach the same action. It writes the one
 * stored choice Settings writes too.
 */
@Composable
private fun ModeChip(mode: PercentDisplay, contentWidth: Dp, onPercentDisplayChange: (PercentDisplay) -> Unit) {
    val flipTo = if (mode == PercentDisplay.USED) PercentDisplay.LEFT else PercentDisplay.USED
    val flipLabel = stringResource(percentFlipLabelRes(mode))
    val used = stringResource(R.string.overview_mode_used)
    val left = stringResource(R.string.overview_mode_left)
    val shown = if (mode == PercentDisplay.USED) used else left
    val style = MaterialTheme.typography.labelMedium
    val measurer = rememberTextMeasurer()
    val labelWidth = with(LocalDensity.current) {
        maxOf(measurer.measure(used, style).size.width, measurer.measure(left, style).size.width).toDp()
    }
    val interaction = remember { MutableInteractionSource() }
    Box(
        Modifier
            .heightIn(min = 48.dp).widthIn(min = 48.dp)
            .clickable(interaction, indication = null, role = Role.Button) { onPercentDisplayChange(flipTo) }
            .clearAndSetSemantics {
                contentDescription = flipLabel
                stateDescription = shown
                role = Role.Button
                onClick(label = flipLabel) { onPercentDisplayChange(flipTo); true }
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier.heightIn(min = 32.dp).clip(MaterialTheme.shapes.small)
                .border(BorderStroke(1.dp, UsageColors.Control), MaterialTheme.shapes.small)
                .indication(interaction, ripple())
                .padding(horizontal = 10.dp, vertical = 4.dp).widthIn(min = labelWidth),
            contentAlignment = Alignment.Center,
        ) {
            // In step with the figures: the old side's word leaves with the old figures.
            if (labelWidth + 20.dp <= contentWidth) {
                FadingLabel(shown, style, UsageColors.Muted)
            } else {
                // On very narrow windows wrap instead of losing the side of the percentage.
                Text(shown, style = style, color = UsageColors.Muted, textAlign = TextAlign.Center)
            }
        }
    }
}

@Composable
private fun RefreshAction(refreshing: Boolean, onRefresh: () -> Unit) {
    val interaction = remember { MutableInteractionSource() }
    Box(
        modifier = Modifier
            .size(48.dp)
            // The 48dp square takes the press, corners included; the highlight alone is round,
            // as an icon action's is.
            .clickable(interaction, indication = null, enabled = !refreshing, role = Role.Button, onClick = onRefresh)
            .clip(CircleShape)
            .indication(interaction, ripple()),
        contentAlignment = Alignment.Center,
    ) {
        // The icon gives way to the spinner in the same slot, and back, rather than cutting.
        Crossfade(refreshing, animationSpec = UsageMotion.current.stateChange(), label = "refresh") { busy ->
            if (busy) {
                val status = stringResource(R.string.overview_refreshing)
                Box(Modifier.size(20.dp).semantics { contentDescription = status }, contentAlignment = Alignment.Center) {
                    Spinner()
                }
            } else {
                Icon(
                    imageVector = Icons.Default.Refresh,
                    contentDescription = stringResource(R.string.overview_refresh_usage),
                    tint = UsageColors.Muted,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
    }
}

/** All · Needs attention · n · Resets today: single select, wrapping on narrow widths. */
@Composable
private fun FilterChips(selected: OverviewFilter, attentionCount: Int, onSelect: (OverviewFilter) -> Unit, modifier: Modifier) {
    FlowRow(modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.spacedBy(8.dp),
        itemVerticalAlignment = Alignment.CenterVertically) {
        for (option in OverviewFilter.entries) {
            val label = when (option) {
                OverviewFilter.ALL -> stringResource(R.string.overview_filter_all)
                OverviewFilter.NEEDS_ATTENTION -> stringResource(R.string.overview_filter_attention)
                OverviewFilter.RESETS_TODAY -> stringResource(R.string.overview_filter_resets_today)
            }
            FilterChip(label, count = attentionCount.takeIf { option == OverviewFilter.NEEDS_ATTENTION && it > 0 },
                selected = selected == option) { onSelect(option) }
        }
    }
}

@Composable
private fun FilterChip(label: String, count: Int?, selected: Boolean, onClick: () -> Unit) {
    val interaction = remember { MutableInteractionSource() }
    val motion = UsageMotion.current
    // Read only while drawing: the fill fades without recomposing the chip.
    val selection by animateFloatAsState(if (selected) 1f else 0f, motion.stateChange(), label = "chip")
    val shape = MaterialTheme.shapes.medium
    Box(
        Modifier
            .selectable(selected, interactionSource = interaction, indication = null, role = Role.RadioButton, onClick = onClick)
            // 8dp above and below keep a 48dp target around the 32dp chip.
            .widthIn(min = 48.dp).padding(vertical = 8.dp),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            Modifier.heightIn(min = 32.dp).clip(shape)
                .drawChipFill(UsageColors.Raised) { if (motion.enabled) selection else if (selected) 1f else 0f }
                .border(1.dp, if (selected) UsageColors.Muted else UsageColors.Rule, shape)
                .indication(interaction, ripple())
                .padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            val style = if (selected) MaterialTheme.typography.labelLarge else MaterialTheme.typography.bodyMedium
            val color = if (selected) UsageColors.Ink else UsageColors.Muted
            Text(label, Modifier.weight(1f, fill = false), style = style, color = color)
            if (count != null) Text(count.toString(), style = if (selected) UsageType.Figure else UsageType.Regular, color = color)
        }
    }
}

private fun Modifier.drawChipFill(color: androidx.compose.ui.graphics.Color, alpha: () -> Float) =
    drawBehind { drawRect(color, alpha = alpha()) }

/**
 * One account in the List card: logo, title, mark and chevron, then one line per window, the
 * headline emphasised. An expired sign-in keeps its last figures in faint and says so; a failed,
 * partial or paused reading keeps its stored message; an old or failed account greys its figures.
 */
@Composable
private fun OverviewAccountRow(
    usage: AccountUsage,
    showTier: Boolean,
    interval: Int,
    nowMs: Long,
    zone: ZoneId,
    groups: Map<String?, List<WindowLine>>,
    columns: GridColumns,
    shape: Shape,
    onRetry: (() -> Unit)? = null,
    refreshing: Boolean = false,
    compact: Boolean = false,
    onClick: (() -> Unit)? = null,
) {
    LocalOverviewWork.current?.invoke(OverviewWork.ROW)
    val snapshot = usage.snapshot
    val expired = snapshot?.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED
    val severity = snapshot?.severityAt(nowMs, Severity.staleAfterMs(interval)) ?: Severity.STALE
    val windows = snapshot?.windows.orEmpty()
    val interaction = remember { MutableInteractionSource() }
    Column(
        Modifier
            .fillMaxWidth()
            // The whole row takes the press; its highlight is drawn inside the card's shape.
            .then(if (onClick == null) Modifier else Modifier.clickable(interaction, indication = null, role = Role.Button, onClick = onClick))
            .clip(shape)
            .background(UsageColors.Surface)
            .then(if (onClick == null) Modifier else Modifier.indication(interaction, ripple()))
            .padding(horizontal = if (compact) 8.dp else 16.dp, vertical = if (compact) 8.dp else 14.dp),
        verticalArrangement = Arrangement.spacedBy(if (compact) 5.dp else 8.dp),
    ) {
        val logoSize = if (compact) 20.dp else 28.dp
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = logoSize)) {
            ProviderLogo(usage.account.provider, Modifier.size(logoSize),
                if (compact) FigureSlot.LIST_PREVIEW else FigureSlot.LIST_ROW, snapshot.claudeCodeMoodAt(nowMs),
                accountId = usage.account.localId)
            Spacer(Modifier.width(if (compact) 8.dp else 10.dp))
            // Title and mark take the free width, so the chevron ends every row at the same x.
            Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    usage.account.title(showTier),
                    Modifier.weight(1f, fill = false),
                    style = MaterialTheme.typography.titleMedium.copy(
                        fontSize = if (compact) 13.sp else 15.sp, lineHeight = if (compact) 18.sp else 20.sp),
                    color = UsageColors.Ink,
                )
                Spacer(Modifier.width(8.dp))
                AccountMark(usage, expired, if (compact) 7.dp else 8.dp)
            }
            if (onClick != null) {
                Icon(AppIcons.ChevronRight, contentDescription = null, tint = UsageColors.Faint, modifier = Modifier.size(20.dp))
            }
        }
        val indent = columns.indent
        Column(Modifier.padding(start = indent), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (!compact) {
                Text(usage.account.overviewListLabel,
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.Faint)
            }
            val message = storedStatusMessage(usage, nowMs, hasWindows = windows.isNotEmpty())
            if (windows.isEmpty()) {
                val fallback = if (!expired && snapshot?.status == SnapshotStatus.FAILED) {
                    SeverityPalette.labelRes(Severity.ERROR)
                } else R.string.overview_no_usage_data
                Text(message ?: stringResource(fallback),
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            } else {
                // Flag retained figures before the grid can push their status below the fold.
                if (!expired && message == null &&
                    (severity == Severity.STALE || severity == Severity.ERROR || severity == Severity.UNKNOWN)) {
                    Text(stringResource(SeverityPalette.labelRes(severity)), style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
                }
                WindowGrid(groups, columns)
            }
            if (expired) {
                Text(stringResource(usage.account.signInLostRes),
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.NegativeText)
            }
            if (windows.isNotEmpty() && message != null) {
                Text(message, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            }
            val restricted = snapshot?.restrictedWindows.orEmpty()
            if (restricted.isNotEmpty()) {
                Text(stringResource(R.string.restricted_windows, restricted.joinToString { it.label }),
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            }
            val credits = snapshot?.heldResetCredits ?: 0
            if (credits > 0) {
                Text("${stringResource(R.string.reset_credits_title)} · ${stringResource(R.string.reset_credits_available_count, credits)}",
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            }
            if (!compact) {
                Text(usageSyncStatus(usage, nowMs, interval, zone),
                    style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            }
            if (snapshot?.status == SnapshotStatus.FAILED && !expired && onRetry != null) {
                TextAction(stringResource(R.string.action_retry), onRetry, color = UsageColors.Muted, enabled = !refreshing)
            }
        }
    }
}

/**
 * The 8dp account mark: the windows' scope verdict, an expired sign-in overriding it. Above 50%
 * left no mark; above 20 a hollow amber ring; above 0 filled amber; exhausted or expired filled red.
 * A scoped pool running dry reads as limited, not as the whole account exhausted. It speaks its state.
 */
@Composable
private fun AccountMark(usage: AccountUsage, expired: Boolean, size: Dp) {
    val mark = if (expired) Severity.ERROR else usage.snapshot?.quotaSeverity ?: Severity.UNKNOWN
    if (mark == Severity.HEALTHY || mark == Severity.UNKNOWN) return
    val label = if (expired) stringResource(usage.account.reconnectLabelRes) else stringResource(SeverityPalette.labelRes(mark))
    val color = SeverityPalette.accent(mark)
    Box(
        Modifier.size(size).semantics { contentDescription = label }
            .then(if (mark == Severity.MEDIUM) Modifier.border(1.5.dp, color, CircleShape) else Modifier.clip(CircleShape).background(color)),
    )
}

/** What one window line shows, worked out once so the grid can size its columns from every line. */
private class WindowLine(
    val window: UsageWindow,
    val label: String,
    val figure: String,
    val figureColor: androidx.compose.ui.graphics.Color,
    val stamp: String?,
    val presentation: com.usagelimits.core.model.WindowPresentation,
    val emphasised: Boolean,
    val spoken: String,
    /** The reported breakdown, one legend per segment; empty when the provider gives none. */
    val legends: List<String>,
    /** The reading is current: not expired, failed, old or past its reset. */
    val current: Boolean,
    /** The figure in the other display mode, so the column fits both and a flip keeps the layout. */
    val otherFigure: String,
) {
    val id: String get() = window.id
    val group: String? get() = window.group
}

/**
 * Every window of one account as grid lines: label | flexible 4dp bar | figure | reset stamp.
 *
 * The columns are shared by every line of every row in the card ([GridColumns]): the label column
 * is as wide as the widest label (58dp at least), the figure column as the widest figure (42dp at
 * least) and the stamp column as the widest stamp (66dp at least), and the bar takes what is left,
 * 24dp at least. So within the card every bar starts and every figure ends at the same place,
 * whether a stamp reads "14:05" or "Thu 02:49". When that does not fit the width, the windows
 * stack instead of cutting a column (see [WindowLines]).
 */
/** The window lines of one row, worked out once, so the card can size its columns from every row. */
private fun WindowText.windowLines(
    entry: OverviewEntry, mode: PercentDisplay, nowMs: Long, zone: ZoneId, stale: Boolean,
): List<WindowLine> {
    val snapshot = entry.usage.snapshot ?: return emptyList()
    val expired = snapshot.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED
    val other = if (mode == PercentDisplay.LEFT) PercentDisplay.USED else PercentDisplay.LEFT
    val spokenSide = resources.getString(percentSpokenClauseRes(mode))
    val staleWord = resources.getString(SeverityPalette.labelRes(Severity.STALE))
    val conflictNote = resources.getString(R.string.usage_conflicting_availability)
    return snapshot.windows.map { window ->
        work?.invoke(OverviewWork.WINDOW)
        val validity = when {
            stale || expired -> ReadingValidity.STALE
            else -> window.readingValidity(stale = false, fetchedAt = snapshot.fetchedAt, nowMs = nowMs)
        }
        val severity = if (validity == ReadingValidity.CURRENT) window.severity else Severity.STALE
        val p = window.presentation(validity, mode)
        val figure = percentFigure(p.token, resources)
        val otherFigure = percentFigure(window.presentation(validity, other).token, resources)
        val label = windowLabel(window, resources)
        val headline = window.id == entry.headlineWindowId
        val stamp = resetStamp(window, validity, nowMs, zone, locale, texts)
        // A pool's windows can share a label ("Weekly" in two pools), so the pool is spoken with it.
        val amount = if (p.hasFigure) "$figure $spokenSide" else resources.getString(SeverityPalette.labelRes(Severity.UNKNOWN))
        val reading = listOfNotNull(window.group, "$label, $amount").joinToString(", ")
        val legends = segmentLegends(window, resources)
        val spoken = (listOfNotNull(
            if (headline) resources.getString(R.string.overview_headline_spoken, reading) else reading,
            stamp,
            staleWord.takeIf { validity == ReadingValidity.STALE && !expired },
        ) + legends + listOfNotNull(conflictNote.takeIf { window.hasConflictingAvailability })).joinToString(", ")
        WindowLine(
            window = window, label = label, figure = figure, legends = legends, otherFigure = otherFigure,
            current = validity == ReadingValidity.CURRENT && !expired,
            figureColor = when {
                !p.hasFigure || expired -> palette.Faint
                !headline -> palette.Muted
                else -> palette.figureColor(severity)
            },
            stamp = stamp, presentation = p, emphasised = headline && !expired, spoken = spoken,
        )
    }
}

/**
 * The widths, in px, of the widest label, figure and stamp across every row of the card. Each
 * row's grid takes at least these, so bars start and figures end in one column card-wide.
 */
private data class GridColumns(
    val label: Int, val figure: Int, val stamp: Int, val compact: Boolean,
    val labelStyle: TextStyle, val headlineStyle: TextStyle, val figureStyle: TextStyle,
    val indent: Dp, val gap: Dp, val available: Dp, val fits: Boolean,
)

@Composable
private fun rememberGridColumns(rows: Map<String, PreparedWindows>, widthPx: Int, compact: Boolean = false): GridColumns {
    val measurer = rememberTextMeasurer()
    val stampStyle = UsageType.Stamp
    val typography = MaterialTheme.typography
    val labelStyle = if (compact) typography.bodySmall.copy(fontSize = 11.sp, lineHeight = 14.sp) else typography.bodySmall
    val headlineStyle = labelStyle.copy(fontWeight = typography.labelMedium.fontWeight)
    val gridFigure = UsageType.GridFigure
    val figureStyle = if (compact) gridFigure.copy(fontSize = 11.sp, lineHeight = 14.sp) else gridFigure
    val work = LocalOverviewWork.current
    val density = LocalDensity.current
    val widths = remember(measurer, LocalConfiguration.current, work) {
        android.util.LruCache<Pair<String, TextStyle>, Int>(512)
    }
    fun width(text: String, style: TextStyle): Int {
        val key = text to style
        widths.get(key)?.let { return it }
        work?.invoke(OverviewWork.WIDTH)
        return measurer.measure(text, style, maxLines = 1, softWrap = false).size.width.also { widths.put(key, it) }
    }
    val columns = remember(rows, widths, widthPx, density, compact, labelStyle, headlineStyle, figureStyle, stampStyle) {
        with(density) {
            var label = (if (compact) 50.dp else 58.dp).roundToPx()
            var figure = (if (compact) 34.dp else 42.dp).roundToPx()
            var stamp = if (compact) 0 else 66.dp.roundToPx()
            for (row in rows.values) for (group in row.groups.values) for (line in group) {
                label = maxOf(label, width(line.label, if (line.emphasised) headlineStyle else labelStyle))
                // Reserve both sides so a mode flip never moves the bars or changes the stacking breakpoint.
                figure = maxOf(figure, width(line.figure, figureStyle), width(line.otherFigure, figureStyle))
                if (!compact && line.stamp != null) stamp = maxOf(stamp, width(line.stamp, stampStyle))
            }
            work?.invoke(OverviewWork.GRID_FIT)
            val indent = when {
                fontScale >= LargeTextFontScale -> 0.dp
                compact -> 28.dp
                else -> 38.dp
            }
            // Subtract each inset in pixels, just as LazyColumn and the row's padding modifiers do.
            val padding = if (compact) 2 * 8.dp.roundToPx() else 4 * 16.dp.roundToPx()
            val available = (widthPx - padding - indent.roundToPx()).coerceAtLeast(0)
            val gap = if (compact) 8.dp else 10.dp
            val gaps = if (compact) 2 else 3
            val fits = label + 24.dp.roundToPx() + figure + stamp + gaps * gap.roundToPx() <= available
            GridColumns(label, figure, stamp, compact, labelStyle, headlineStyle, figureStyle,
                indent, gap, available.toDp(), fits)
        }
    }
    return remember(columns) { columns }
}

@Composable
private fun WindowGrid(groups: Map<String?, List<WindowLine>>, columns: GridColumns) {
    // Ungrouped windows first, as the account's own limits; then each pool under its name, so two
    // pools whose windows share a label ("Weekly") do not look alike.
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        groups[null]?.let { WindowLines(it, columns) }
        for ((group, pool) in groups) {
            if (group == null) continue
            Text(group, Modifier.padding(top = 2.dp), style = MaterialTheme.typography.labelMedium, color = UsageColors.Muted)
            WindowLines(pool, columns)
        }
    }
}

/**
 * Window lines in the card's shared columns, each followed by its breakdown and a blocked-limit
 * note when it has them. When the four columns do not fit (a narrow window, a large font) every
 * window stacks instead: label and figure on one line, the bar, then the stamp, all readable.
 */
@Composable
private fun WindowLines(lines: List<WindowLine>, columns: GridColumns) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        for (line in lines) {
            key(line.id) {
                if (columns.fits) GridLine(line, columns) else StackedLine(line, columns, columns.available)
                if (line.legends.isNotEmpty()) {
                    SegmentLegend(line.window, line.legends, Modifier.clearAndSetSemantics {}, current = line.current)
                }
                if (line.window.hasConflictingAvailability) ConflictingAvailabilityNote(Modifier.clearAndSetSemantics {})
            }
        }
    }
}

/** The label: it carries the whole line for a screen reader; the other cells are silent. */
@Composable
private fun LineLabel(line: WindowLine, columns: GridColumns, modifier: Modifier = Modifier, maxLines: Int = 1) {
    Text(line.label, modifier.semantics(mergeDescendants = true) { contentDescription = line.spoken },
        style = if (line.emphasised) columns.headlineStyle else columns.labelStyle,
        color = if (line.emphasised) UsageColors.Ink else UsageColors.Faint,
        maxLines = maxLines, overflow = TextOverflow.Ellipsis)
}

/**
 * The quota bar, always from the window's presentation: it follows the display mode and the
 * reading's validity. Off the headline it recedes, its fill at 40 % over the track. A reported
 * breakdown is not drawn here; it stays as the legend under the line (the detail draws its bar).
 */
@Composable
private fun LineBar(line: WindowLine, columns: GridColumns, modifier: Modifier = Modifier) {
    UsageBar(line.presentation, modifier.clearAndSetSemantics {}.alpha(if (line.emphasised) 1f else 0.4f),
        height = if (columns.compact) 3.dp else 4.dp)
}

/**
 * The figure's fade is keyed on the reading, not the display mode:
 * - [FigureFade.MEASURED]: the window has a figure, whether or not it is blocked;
 * - [FigureFade.BLOCKED]: blocked and without a measurement, so one mode shows "—" and the other "100%";
 * - [FigureFade.UNKNOWN]: neither.
 *
 * A pure mode change stays in one state and fades with the chip. A reading that gains or loses its
 * figure changes state, blocked or not, and the figure is replaced at once.
 */
internal enum class FigureFade { MEASURED, BLOCKED, UNKNOWN }

internal fun figureFade(hasMeasurement: Boolean, blocked: Boolean): FigureFade = when {
    hasMeasurement -> FigureFade.MEASURED
    blocked -> FigureFade.BLOCKED
    else -> FigureFade.UNKNOWN
}

@Composable
private fun LineFigure(line: WindowLine, columns: GridColumns) {
    key(figureFade(line.window.remainingPercent != null, line.presentation.exhausted)) {
        FadingFigure(line.figure, line.figureColor, columns.figureStyle, SilentCell)
    }
}

/**
 * A cell a screen reader does not reach, because the label's line already says it: its text
 * stays in its own node, hidden, and is not merged into the pressable row's description.
 */
private val SilentCell = Modifier.semantics(mergeDescendants = true) { hideFromAccessibility() }

/** The reset stamp: drawn as text, silent, as the label's line speaks it. */
@Composable
private fun LineStamp(line: WindowLine, modifier: Modifier = Modifier, align: TextAlign = TextAlign.End) {
    Text(line.stamp ?: "", modifier.then(SilentCell), style = UsageType.Stamp,
        color = UsageColors.Faint, textAlign = align)
}

/** One window as the hand-off's grid line: label | bar | figure | stamp, in the card's columns. */
@Composable
private fun GridLine(line: WindowLine, columns: GridColumns) {
    Layout(content = {
        LineLabel(line, columns)
        LineBar(line, columns)
        LineFigure(line, columns)
        if (!columns.compact) LineStamp(line)
    }) { measurables, constraints ->
        val gap = columns.gap.roundToPx()
        val width = constraints.maxWidth
        val gaps = if (columns.compact) 2 else 3
        val barWidth = width - columns.label - columns.figure - columns.stamp - gaps * gap
        val label = measurables[0].measure(Constraints.fixedWidth(columns.label))
        val bar = measurables[1].measure(Constraints.fixedWidth(barWidth))
        // A figure measures its text, not the column; then its right edge can stay fixed.
        val figure = measurables[2].measure(Constraints(maxWidth = columns.figure))
        val stamp = measurables.getOrNull(3)?.measure(Constraints.fixedWidth(columns.stamp))
        val h = maxOf(label.height, bar.height, figure.height, stamp?.height ?: 0)
        layout(width, h) {
            label.placeRelative(0, (h - label.height) / 2)
            bar.placeRelative(columns.label + gap, (h - bar.height) / 2)
            figure.placeRelative(columns.label + barWidth + 2 * gap + columns.figure - figure.width,
                (h - figure.height) / 2)
            stamp?.placeRelative(width - columns.stamp, (h - stamp.height) / 2)
        }
    }
}

/** One window stacked, when the columns do not fit: label and figure, the bar, then the stamp. */
@Composable
private fun StackedLine(line: WindowLine, columns: GridColumns, available: Dp) {
    val density = LocalDensity.current
    val figureWidth = with(density) { columns.figure.toDp() }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (available - figureWidth - columns.gap < 58.dp * density.fontScale) {
            LineLabel(line, columns, maxLines = Int.MAX_VALUE)
            Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) { LineFigure(line, columns) }
        } else {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(columns.gap),
                verticalAlignment = Alignment.CenterVertically) {
                LineLabel(line, columns, Modifier.weight(1f), maxLines = Int.MAX_VALUE)
                Box(Modifier.width(figureWidth), contentAlignment = Alignment.CenterEnd) { LineFigure(line, columns) }
            }
        }
        LineBar(line, columns, Modifier.fillMaxWidth())
        if (!columns.compact && line.stamp != null) LineStamp(line, Modifier.fillMaxWidth(), align = TextAlign.Start)
    }
}

@Composable
internal fun resetStamp(window: UsageWindow?, validity: ReadingValidity, nowMs: Long, zone: ZoneId): String? {
    return resetStamp(window, validity, nowMs, zone, currentLocale(), rememberCountdownTexts())
}

private fun resetStamp(
    window: UsageWindow?, validity: ReadingValidity, nowMs: Long, zone: ZoneId, locale: Locale, texts: CountdownTexts,
): String? {
    return if (validity == ReadingValidity.RESET_DUE) texts.resetDue()
        else window?.resetAt?.let { Countdown.absoluteResetStamp(it, nowMs, zone, locale, texts) }
}

internal val ProviderAccount.overviewListLabel: String
    get() = maskedEmail ?: label

/** The short mark of an account whose sign-in is lost; a synced one is repaired on the server. */
@get:StringRes
internal val ProviderAccount.reconnectLabelRes: Int
    get() = if (isCliProxy) R.string.status_sign_in_needed else R.string.status_reconnect

/** The line beside the figures such an account keeps. */
@get:StringRes
internal val ProviderAccount.signInLostRes: Int
    get() = if (isCliProxy) R.string.overview_sign_in_needed else R.string.overview_sign_in_expired

@Composable
internal fun usageErrorMessage(usage: AccountUsage, stored: String, nowMs: Long): String =
    if (stored == RATE_LIMITED_PAUSE_MESSAGE &&
        !RateLimitCooldown.shouldSkip(true, { nowMs }) { usage.backgroundNotBefore }
    ) stringResource(R.string.refresh_previous_limit) else signInMessage(usage.account.provider, stored)

@Composable
internal fun storedStatusMessage(usage: AccountUsage, nowMs: Long, hasWindows: Boolean): String? {
    val snapshot = usage.snapshot ?: return null
    val stored = snapshot.errorMessage ?: return null
    if (snapshot.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED &&
        stored == NotificationEvaluator.SIGN_IN_EXPIRED_MESSAGE) return null
    val text = usageErrorMessage(usage, stored, nowMs)
    // The line about the needed sign-in already says that the figures are the last known ones.
    if (snapshot.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED &&
        stored == CliProxyMessage.SIGN_IN_REQUIRED.sentence) return text
    return when (snapshot.status) {
        SnapshotStatus.PARTIAL -> stringResource(R.string.error_partial_update, text)
        SnapshotStatus.FAILED -> if (hasWindows) stringResource(R.string.error_showing_last_known, text) else text
        SnapshotStatus.OK -> text
    }
}

@Composable
internal fun windowLabel(window: UsageWindow): String = windowLabel(window, LocalResources.current)

private fun windowLabel(window: UsageWindow, resources: Resources): String {
    val appLabel = windowLabelRes(window.label, window.category, window.scope)
    return when {
        window.scope != UsageScope.GLOBAL -> window.label
        appLabel != null -> resources.getString(appLabel)
        window.group != null && window.category == WindowCategory.FIVE_HOUR -> resources.getString(R.string.window_label_five_hour)
        window.group != null && window.category == WindowCategory.WEEKLY -> resources.getString(R.string.window_label_weekly)
        window.group != null && window.category == WindowCategory.MONTHLY -> resources.getString(R.string.window_label_monthly)
        else -> window.label
    }
}

/**
 * C1: no usage accounts yet. The fixed brand mark and a usage-account action; the credit action
 * stays here when Credits is hidden or collapsed without its Add action. No chips to filter.
 */
@Composable
private fun EmptyOverview(
    onAddAccount: () -> Unit,
    onAddCredit: () -> Unit,
    onSyncCliProxy: () -> Unit,
    modifier: Modifier,
    hasCredits: Boolean,
    showAddCredit: Boolean,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(BlockGap)) {
        // The 192dp transparent foreground in a 128dp slot: its safe-zone margin overlaps the edges.
        Box(Modifier.fillMaxWidth().height(128.dp), contentAlignment = Alignment.Center) {
            Image(painterResource(R.drawable.ic_launcher_foreground), contentDescription = null,
                modifier = Modifier.requiredSize(192.dp))
        }
        Text(stringResource(if (hasCredits) R.string.overview_no_usage_accounts_title else R.string.overview_empty_title),
            Modifier.padding(top = 4.dp).semantics { heading() },
            style = MaterialTheme.typography.titleMedium.copy(fontSize = 20.sp, lineHeight = 26.sp), color = UsageColors.Ink)
        Text(stringResource(R.string.overview_empty_body), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
        InkButton(
            stringResource(R.string.overview_add_account), onAddAccount, Modifier.fillMaxWidth(),
            leading = { Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(20.dp)) },
        )
        InkButton(stringResource(R.string.overview_sync_cliproxy), onSyncCliProxy, Modifier.fillMaxWidth(),
            leading = { Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(20.dp)) })
        if (showAddCredit) {
            OutlineButton(stringResource(R.string.overview_track_credit), onAddCredit, Modifier.fillMaxWidth())
        }
    }
}

/** The List card at its real size, in grey, while the store has not answered. */
@Composable
private fun ListSkeleton(modifier: Modifier = Modifier) {
    val loading = stringResource(R.string.overview_loading_usage)
    Column(
        modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium).background(UsageColors.Surface)
            .semantics { contentDescription = loading }
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        repeat(2) { index ->
            if (index > 0) RuleDivider(Modifier.padding(vertical = 4.dp))
            SkeletonBar(16.dp, 0.4f)
            repeat(2) {
                Row(Modifier.padding(start = 38.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    SkeletonBar(12.dp, 0.15f)
                    UsageBar(null, Severity.UNKNOWN, Modifier.weight(1f), height = 4.dp)
                }
            }
        }
    }
}
