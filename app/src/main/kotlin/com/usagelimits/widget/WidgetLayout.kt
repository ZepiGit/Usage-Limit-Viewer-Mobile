package com.usagelimits.widget

object WidgetLayout {
    data class Grid(val columns: Int, val rows: Int) { val capacity: Int get() = columns * rows }

    fun accountColumns(width: Float, height: Float, metrics: WidgetMetrics? = null, fontScale: Float = 1f): Int {
        // Each column needs a 36dp ring, an 8dp gap, 4dp padding and readable label space.
        // A tall host alone cannot make two labelled columns fit a narrow widget.
        val minimumColumn = 48f + 96f * fontScale.coerceAtLeast(1f)
        if (width - 20f < 2 * minimumColumn) return 1
        return if (metrics == null) { if (height >= 240f) 2 else 1 }
        else { val span = metrics.span(width, height); if (span.columns >= 2 && span.rows >= 4) 2 else 1 }
    }

    internal fun miniRows(grid: Grid, accountCount: Int, contentHeightDp: Float): Int {
        val populatedRows = (accountCount.coerceAtMost(grid.capacity) + grid.columns - 1) / grid.columns
        return minOf(populatedRows, (contentHeightDp / 20f).toInt()).coerceAtLeast(1)
    }

    /** What a Mini Rings host draws: rings per row, accounts shown, and whether a "+N more" line follows. */
    data class MiniPlan(val columns: Int, val shown: Int, val overflowLine: Boolean)

    /**
     * Glance Rows and Columns accept at most ten direct children, so a larger grid is clamped.
     * Rings that only the clamp hides are disclosed in a "+N more" line, which takes
     * [overflowLineDp] from the rings. A host that is simply too small for its accounts gets no line.
     */
    internal fun miniPlan(grid: Grid, accountCount: Int, contentHeightDp: Float, overflowLineDp: Float): MiniPlan {
        val clamped = Grid(grid.columns.coerceAtMost(10), grid.rows.coerceAtMost(10))
        fun shown(layout: Grid, heightDp: Float) =
            minOf(accountCount, layout.columns * miniRows(layout, accountCount, heightDp))
        val overflowLine = shown(clamped, contentHeightDp) < shown(grid, contentHeightDp)
        val ringHeight = if (overflowLine) contentHeightDp - overflowLineDp else contentHeightDp
        return MiniPlan(clamped.columns, shown(clamped, ringHeight), overflowLine)
    }

    fun miniGrid(width: Float, height: Float, metrics: WidgetMetrics = WidgetMetrics()): Grid {
        val span = metrics.span(width, height)
        return if (span.landscape) Grid(span.columns * 2, span.rows) else Grid(span.columns, span.rows * 2)
    }

    /**
     * Which content the compact widget lays out at a given width.
     *
     * The compact XML admits 180 dp, but the four-tile row cannot fit it: 20 dp of outer
     * padding, three 8 dp gaps, a 40 dp refresh target and each tile's own 20 dp of padding
     * leave roughly 4 dp of text width per tile — four labels cannot be read in that, and
     * large font scales make it worse before the minimum is even reached. Rather than forbid
     * the resize, the content yields: two metrics when two fit, and one focused readout when
     * not. The budget below is the arithmetic the layout actually obeys, kept pure so the
     * contract is testable without a launcher.
     */
    enum class CompactLayout { FOUR_TILES, SUMMARY, FOCUS }

    /** Horizontal chrome of the compact widget, in dp. */
    private const val OUTER_PADDING_DP = 20f
    private const val GAP_DP = 8f
    private const val REFRESH_TARGET_DP = 40f
    private const val TILE_PADDING_DP = 20f

    /** Widest fixed tile content — a label or value — at unit font scale, in dp. */
    private const val TILE_TEXT_DP = 52f

    fun compactLayout(widthDp: Float, fontScale: Float): CompactLayout {
        val text = TILE_TEXT_DP * fontScale.coerceAtLeast(1f)
        val fourTiles = OUTER_PADDING_DP + REFRESH_TARGET_DP + 3 * GAP_DP + 4 * (TILE_PADDING_DP + text)
        if (widthDp >= fourTiles) return CompactLayout.FOUR_TILES
        val twoTiles = OUTER_PADDING_DP + REFRESH_TARGET_DP + GAP_DP + 2 * (TILE_PADDING_DP + text)
        return if (widthDp >= twoTiles) CompactLayout.SUMMARY else CompactLayout.FOCUS
    }
}
