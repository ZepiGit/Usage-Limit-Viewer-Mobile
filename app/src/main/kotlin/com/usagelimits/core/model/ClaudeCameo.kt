package com.usagelimits.core.model

/** The decorative Claude Code figure's possible foreground cameos. */
enum class ClaudeCameoVariant {
    PEEK_LEFT,
    PEEK_RIGHT,
    PEEK_BOTTOM,
    WALK_LEFT_TO_RIGHT,
    WALK_RIGHT_TO_LEFT;

    companion object {
        /**
         * Selects one cameo for a foreground opportunity. The cooldown is measured in complete
         * minutes and begins when the preceding cameo finishes.
         */
        fun decide(
            roll: Int,
            coldStart: Boolean,
            motionAllowed: Boolean,
            animateFigure: Boolean,
            minutesSinceLast: Int?,
        ): ClaudeCameoVariant? {
            require(roll in 0..99) { "roll must be in 0..99" }
            if (coldStart || !motionAllowed || !animateFigure || roll >= 20) return null
            if (minutesSinceLast != null && minutesSinceLast < 20) return null
            return when (roll % 5) {
                0 -> PEEK_LEFT
                1 -> PEEK_RIGHT
                2 -> PEEK_BOTTOM
                3 -> WALK_LEFT_TO_RIGHT
                else -> WALK_RIGHT_TO_LEFT
            }
        }
    }
}
