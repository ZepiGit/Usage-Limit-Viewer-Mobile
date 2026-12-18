package com.usagelimits.ui

import android.os.SystemClock
import androidx.compose.animation.core.EaseInOut
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import com.usagelimits.core.model.ClaudeCameoVariant
import com.usagelimits.core.model.ClaudeCodeMood
import com.usagelimits.core.model.ProviderId
import com.usagelimits.ui.theme.LocalMotionEnabled
import com.usagelimits.ui.theme.UsageColors
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.sin
import kotlin.random.Random

private const val WALK_MS = 3_900L
private const val PEEK_MS = 2_500L
private val FigureSize = 56.dp

private val ClaudeCameoVariant.walks: Boolean
    get() = this == ClaudeCameoVariant.WALK_LEFT_TO_RIGHT || this == ClaudeCameoVariant.WALK_RIGHT_TO_LEFT

/** Keeps the cooldown across main activity recreations, but not across processes. */
internal class ClaudeCameoState(
    private val nowMs: () -> Long = SystemClock::elapsedRealtime,
    private val roll: () -> Int = { Random.nextInt(100) },
) {
    private var returningFromBackground = false
    private var lastEndMs: Long? = null
    private var job: Job? = null
    var opportunity by mutableStateOf(false)
        private set
    var active by mutableStateOf<ClaudeCameoVariant?>(null)
        private set
    var elapsedNanos by mutableLongStateOf(0L)
        private set

    fun started() {
        if (!returningFromBackground) return
        returningFromBackground = false
        opportunity = true
    }

    fun stopped(changingConfigurations: Boolean) {
        returningFromBackground = !changingConfigurations
        cancel()
    }

    fun cancel() {
        job?.cancel()
        finish()
    }

    private fun finish() {
        if (active != null) lastEndMs = nowMs()
        active = null
        opportunity = false
        job = null
    }

    fun play(
        scope: CoroutineScope,
        motionAllowed: Boolean,
        animateFigure: Boolean,
        canShow: () -> Boolean,
    ) {
        if (!opportunity || job != null) return
        val variant = ClaudeCameoVariant.decide(
            roll = roll(), coldStart = false, motionAllowed = motionAllowed, animateFigure = animateFigure,
            minutesSinceLast = lastEndMs?.let { ((nowMs() - it) / 60_000L).toInt() },
        )
        if (variant == null) {
            finish()
            return
        }
        job = scope.launch {
            delay(600)
            // Focus settles after ON_START. A dialog or a late reset claim takes precedence.
            if (canShow()) {
                val start = withFrameNanos { it }
                elapsedNanos = 0L
                active = variant
                val duration = (if (variant.walks) WALK_MS else PEEK_MS) * 1_000_000L
                while (canShow()) {
                    val elapsed = withFrameNanos { it } - start
                    if (elapsed >= duration) break
                    val frame = figureFrameNanos(elapsed)
                    if (frame != elapsedNanos) elapsedNanos = frame
                }
            }
            finish()
        }
    }
}

@Composable
internal fun ClaudeCameoOverlay(
    state: ClaudeCameoState,
    dialogVisible: Boolean,
    claimingHooray: () -> Boolean,
) {
    if (!state.opportunity) return
    val motion = LocalMotionEnabled.current
    val animate = LocalAnimateClaudeCodeIcon.current
    val playback = LocalHoorayPlayback.current
    val window = LocalWindowInfo.current
    fun hoorayBusy() = playback != null && (playback.hasPending || playback.hasActive)
    if (dialogVisible || !motion || !animate || hoorayBusy()) {
        SideEffect { state.cancel() }
        return
    }
    val scope = rememberCoroutineScope()
    SideEffect {
        state.play(scope, motion, animate) { window.isWindowFocused && !claimingHooray() && !hoorayBusy() }
    }
    val variant = state.active ?: return
    val provider = ProviderId.CLAUDE
    val choice = ProviderIconCatalog.selected(provider, LocalProviderIcons.current[provider.id])
    val fill = choice.claudeCodeFill() ?: ClaudeCodeBrand
    val sleepInk = UsageColors.Muted
    val sizePx = with(LocalDensity.current) { FigureSize.toPx() }
    val mood = if (variant.walks) ClaudeCodeMood.WORKING else ClaudeCodeMood.IDLE
    val art = remember(mood, sizePx) { ClaudeCodeArt(mood, sizePx) }
    BoxWithConstraints(
        Modifier.fillMaxSize().clearAndSetSemantics {}.safeDrawingPadding().clipToBounds(),
        contentAlignment = AbsoluteAlignment.TopLeft,
    ) {
        val width = constraints.maxWidth.toFloat()
        val height = constraints.maxHeight.toFloat()
        Spacer(
            Modifier.size(FigureSize).graphicsLayer {
                val ms = state.elapsedNanos / 1_000_000f
                if (variant.walks) {
                    val reverse = variant == ClaudeCameoVariant.WALK_RIGHT_TO_LEFT
                    val progress = (ms / WALK_MS).coerceAtMost(1f)
                    translationX = (width + sizePx) * (if (reverse) 1f - progress else progress) - sizePx
                    translationY = height - sizePx - 2.5.dp.toPx() * sin(PI * (ms % 250f) / 250).toFloat()
                    scaleX = if (reverse) -1f else 1f
                } else {
                    val reveal = EaseInOut.transform((minOf(ms, PEEK_MS - ms) / 500f).coerceIn(0f, 1f))
                    val look = sin(PI * ((ms - 1_700f) / 300f).coerceIn(0f, 1f)).toFloat() * 3.dp.toPx()
                    if (variant == ClaudeCameoVariant.PEEK_BOTTOM) {
                        translationX = width * 2f / 3f - sizePx / 2f
                        translationY = height - sizePx * 0.6f * reveal - look
                    } else {
                        val left = variant == ClaudeCameoVariant.PEEK_LEFT
                        val visible = sizePx * 0.55f * reveal
                        translationX = if (left) visible - sizePx else width - visible
                        translationY = height * 0.6f - sizePx / 2f - look
                        rotationZ = if (left) 12f else -12f
                    }
                }
            }.drawBehind {
                art.draw(this, fill, sleepInk, Offset.Zero, state.elapsedNanos, amplitude = 0.7f)
            },
        )
    }
}
