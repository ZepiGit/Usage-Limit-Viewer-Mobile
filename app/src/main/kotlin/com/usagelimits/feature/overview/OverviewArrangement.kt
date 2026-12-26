package com.usagelimits.feature.overview

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.arrangedBy
import com.usagelimits.ui.AppIcons
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageMotion
import com.usagelimits.ui.theme.itemMotion
import sh.calvin.reorderable.ReorderableItem
import sh.calvin.reorderable.ReorderableLazyListState

internal fun List<AccountUsage>.arrangedBy(ids: List<String>): List<AccountUsage> =
    arrangedBy(ids) { it.account.localId }

/** A move across a neighbour changes the draft; only releasing the handle commits it. */
internal class OverviewArrangement(initial: List<AccountUsage>, private val save: (List<String>) -> Unit) {
    var rows by mutableStateOf(initial)
        private set
    private var dragged: String? = null
    private var before: List<AccountUsage>? = null

    fun sync(accounts: List<AccountUsage>) {
        val original = before
        if (original != null) {
            before = accounts.arrangedBy(original.map { it.account.localId })
            if (accounts.none { it.account.localId == dragged }) {
                rows = checkNotNull(before)
                before = null
                dragged = null
                return
            }
        }
        rows = accounts.arrangedBy(rows.map { it.account.localId })
    }

    fun begin(id: String) {
        dragged = id
        before = rows
    }

    fun cross(id: String, target: String) {
        if (id == dragged) move(id, rows.indexOfFirst { it.account.localId == target })
    }

    fun drop(id: String) {
        if (id != dragged) return
        dragged = null
        if (before != rows) save(rows.map { it.account.localId })
        before = null
    }

    fun step(id: String, delta: Int): Boolean {
        if (dragged != null || !move(id, rows.indexOfFirst { it.account.localId == id } + delta)) return false
        save(rows.map { it.account.localId })
        return true
    }

    private fun move(id: String, target: Int): Boolean {
        val from = rows.indexOfFirst { it.account.localId == id }
        if (from < 0 || target !in rows.indices || from == target) return false
        rows = rows.toMutableList().apply { add(target, removeAt(from)) }
        return true
    }
}

/** A distinct List label is more useful than a number for an account without an address. */
internal fun uniqueArrangementLabels(accounts: List<AccountUsage>): Map<String, String> = buildMap {
    for ((provider, siblings) in accounts.groupBy { it.account.provider }) {
        for ((label, matches) in siblings.groupBy { it.account.overviewListLabel }) {
            val account = matches.singleOrNull()?.account ?: continue
            if (!label.trim().equals(provider.displayName, ignoreCase = true)) put(account.localId, label)
        }
    }
}

internal fun LazyListScope.arrangeAccounts(
    arrangement: OverviewArrangement,
    identities: Map<String, DialIdentity>,
    labels: Map<String, String>,
    reorderState: ReorderableLazyListState,
    motion: UsageMotion,
) {
    val rows = arrangement.rows
    itemsIndexed(rows, key = { _, row -> row.account.localId }, contentType = { _, _ -> "arrange-account" }) { index, usage ->
        val account = usage.account
        val id = account.localId
        ReorderableItem(reorderState, key = id, animateItemModifier = itemMotion(motion, sequenced = false)) {
            Row(
                Modifier.fillMaxWidth().padding(top = BlockGap).clip(MaterialTheme.shapes.medium)
                    .background(UsageColors.Surface).padding(start = 16.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                val provider = account.provider.displayName
                val identity = labels[id] ?: identities[id]?.label()
                Column(Modifier.weight(1f)) {
                    Text(provider, style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
                    if (identity != null) Text(identity, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
                }
                val name = stringResource(R.string.overview_move_account, if (identity == null) provider else "$provider $identity")
                val up = stringResource(R.string.overview_move_up)
                val down = stringResource(R.string.overview_move_down)
                Box(
                    Modifier.size(48.dp).draggableHandle(
                        onDragStarted = { arrangement.begin(id) }, onDragStopped = { arrangement.drop(id) },
                    ).semantics {
                        contentDescription = name
                        customActions = buildList {
                            if (index > 0) add(CustomAccessibilityAction(up) { arrangement.step(id, -1) })
                            if (index < rows.lastIndex) add(CustomAccessibilityAction(down) { arrangement.step(id, 1) })
                        }
                    },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(AppIcons.DragHandle, contentDescription = null, tint = UsageColors.Muted)
                }
            }
        }
    }
}
