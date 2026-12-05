package com.usagelimits.feature.credits

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The low-balance field as typed: what clears the figure, what is kept, and what blocks Save. */
class ThresholdInputTest {

    private fun amount(text: String): String =
        ((parseThreshold(text) as? ThresholdInput.Value) ?: error("not a value: '$text'")).amount.toPlainString()

    @Test
    fun `an empty or blank field clears the figure`() {
        assertEquals(ThresholdInput.Blank, parseThreshold(""))
        assertEquals(ThresholdInput.Blank, parseThreshold("   "))
    }

    @Test
    fun `a German comma reads as the decimal mark and padding is ignored`() {
        assertEquals("2.5", amount("2,5"))
        assertEquals("2.5", amount("2.5"))
        assertEquals("3", amount(" 3 "))
    }

    @Test
    fun `zero, negative and junk are invalid`() {
        for (text in listOf("0", "0,0", "-1", "abc", "1,2,3", "12abc")) {
            assertTrue("'$text' is invalid", parseThreshold(text) === ThresholdInput.Invalid)
        }
    }
}
