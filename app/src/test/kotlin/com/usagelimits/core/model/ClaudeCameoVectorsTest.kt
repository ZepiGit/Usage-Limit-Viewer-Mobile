package com.usagelimits.core.model

import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ClaudeCameoVectorsTest {
    @Serializable
    private data class Table(val description: String, val cases: List<Case>)

    @Serializable
    private data class Case(
        val name: String,
        val roll: Int,
        val coldStart: Boolean,
        val motionAllowed: Boolean,
        val animateFigure: Boolean,
        val minutesSinceLast: Int?,
        val cameo: String,
    )

    @Test
    fun `foreground decisions match the shared cameo cases`() {
        val cases = SharedVectors.parse(SharedVectors.file("claude-cameo.json").readText(), Table.serializer()).cases
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val result = ClaudeCameoVariant.decide(
                case.roll, case.coldStart, case.motionAllowed, case.animateFigure, case.minutesSinceLast,
            )
            val name = when (result) {
                null -> "none"
                ClaudeCameoVariant.PEEK_LEFT -> "peekLeft"
                ClaudeCameoVariant.PEEK_RIGHT -> "peekRight"
                ClaudeCameoVariant.PEEK_BOTTOM -> "peekBottom"
                ClaudeCameoVariant.WALK_LEFT_TO_RIGHT -> "walkLeftToRight"
                ClaudeCameoVariant.WALK_RIGHT_TO_LEFT -> "walkRightToLeft"
            }
            assertEquals(case.name, case.cameo, name)
        }
    }
}
