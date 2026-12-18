package com.usagelimits.ui

import androidx.compose.runtime.BroadcastFrameClock
import com.usagelimits.core.model.ClaudeCameoVariant.PEEK_LEFT
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ClaudeCameoStateTest {
    private val frames = BroadcastFrameClock()

    private fun TestScope.cameo() = ClaudeCameoState(nowMs = { currentTime }, roll = { 0 })

    private fun TestScope.open(state: ClaudeCameoState) {
        state.started()
        state.play(this, motionAllowed = true, animateFigure = true) { true }
    }

    private fun TestScope.frameAfter(ms: Long) {
        advanceTimeBy(ms)
        runCurrent()
        frames.sendFrame(currentTime * 1_000_000L)
        runCurrent()
    }

    @Test fun `cold start and rotation do not count as returns from the background`() = runTest(frames) {
        val state = cameo()
        open(state)
        frameAfter(600)
        assertNull("cold start", state.active)
        state.stopped(changingConfigurations = true)
        open(state)
        frameAfter(600)
        assertNull("recreated activity", state.active)
        state.stopped(changingConfigurations = false)
        open(state)
        frameAfter(600)
        assertEquals("real return", PEEK_LEFT, state.active)
        state.stopped(changingConfigurations = false)
        runCurrent()
    }

    @Test fun `twenty minutes are counted from the end of the peek not its first frame`() = runTest(frames) {
        val state = cameo()
        state.started()
        state.stopped(changingConfigurations = false)
        open(state)
        frameAfter(600)
        assertEquals(PEEK_LEFT, state.active)
        frameAfter(2_499)
        assertEquals(PEEK_LEFT, state.active)
        frameAfter(1)
        assertNull(state.active)

        state.stopped(changingConfigurations = false)
        advanceTimeBy(20 * 60_000L - 2_500)
        open(state)
        frameAfter(600)
        assertNull("twenty minutes since the first frame is too soon", state.active)
        state.stopped(changingConfigurations = false)
        advanceTimeBy(2_500 - 600L)
        open(state)
        frameAfter(600)
        assertEquals("cooldown has expired", PEEK_LEFT, state.active)
        frameAfter(2_500)
    }

    @Test fun `stopping before the first frame cancels the delay without spending the cooldown`() = runTest(frames) {
        val state = cameo()
        state.started()
        state.stopped(changingConfigurations = false)
        open(state)
        advanceTimeBy(599)
        state.stopped(changingConfigurations = false)
        frameAfter(1)
        assertNull(state.active)
        open(state)
        frameAfter(600)
        assertEquals(PEEK_LEFT, state.active)
        frameAfter(2_500)
    }

    @Test fun `a peek advances at most thirty times a second and stops immediately on background`() = runTest(frames) {
        val state = cameo()
        state.started()
        state.stopped(changingConfigurations = false)
        open(state)
        frameAfter(600)
        assertEquals(PEEK_LEFT, state.active)
        frameAfter(16)
        assertEquals(0L, state.elapsedNanos)
        frameAfter(18)
        assertEquals(33_333_333L, state.elapsedNanos)
        state.stopped(changingConfigurations = false)
        assertNull(state.active)
        runCurrent()
        assertFalse("no animation awaits another frame", frames.hasAwaiters)
    }
}
