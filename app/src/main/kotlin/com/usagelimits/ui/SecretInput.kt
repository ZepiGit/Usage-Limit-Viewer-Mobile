package com.usagelimits.ui

import android.text.InputType
import android.view.View
import android.view.Window
import android.view.WindowManager
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.InterceptPlatformTextInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.PlatformTextInputInterceptor
import androidx.compose.ui.platform.PlatformTextInputMethodRequest
import androidx.compose.ui.platform.PlatformTextInputSession
import java.util.WeakHashMap

/**
 * Counts who needs a protection of a window or view; main thread only. During a screen transition
 * two screens can need it at once, and the one that leaves must not end it for the other. The last
 * one puts back what was there before the first.
 */
private class Protection<T : Any>(private val start: (T) -> Int, private val restore: (T, Int) -> Unit) {
    private class Hold(val before: Int, var holders: Int)

    private val holds = WeakHashMap<T, Hold>()

    fun acquire(target: T) {
        val hold = holds[target] ?: Hold(start(target), 0).also { holds[target] = it }
        hold.holders++
    }

    fun release(target: T) {
        val hold = holds[target] ?: return
        if (--hold.holders > 0) return
        holds.remove(target)
        restore(target, hold.before)
    }
}

private const val SECURE = WindowManager.LayoutParams.FLAG_SECURE

private val secureWindows = Protection<Window>(
    start = { window -> (window.attributes.flags and SECURE).also { window.addFlags(SECURE) } },
    restore = { window, before -> window.setFlags(before, SECURE) },
)

private val rootsWithoutAutofill = Protection<View>(
    start = { root ->
        root.importantForAutofill.also {
            root.importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        }
    },
    restore = { root, before -> root.importantForAutofill = before },
)

/**
 * Keeps the activity's window out of screenshots and the recents preview while this is composed.
 * A dialog has a window and a flag of its own.
 */
@Composable
internal fun SecureWindow() {
    val window = LocalActivity.current?.window ?: return
    DisposableEffect(window) {
        secureWindows.acquire(window)
        onDispose { secureWindows.release(window) }
    }
}

/**
 * Leaves everything on this screen out of what an autofill service gets to see. Marking the field
 * alone would only stop the service from filling it, not from reading it.
 *
 * It is set on the root view, because the Compose view always reports itself as important for
 * autofill, whatever is set on it. The system asks the parents first, and they can exclude it.
 */
@Composable
internal fun NoAutofill() {
    val view = LocalView.current
    DisposableEffect(view) {
        val root = view.rootView
        rootsWithoutAutofill.acquire(root)
        onDispose { rootsWithoutAutofill.release(root) }
    }
}

/** Asks the keyboard neither to suggest nor to learn what is typed into the fields in [content]. */
@Composable
internal fun PrivateTextInput(content: @Composable () -> Unit) =
    InterceptPlatformTextInput(PrivateInputInterceptor, content)

/** Compose has no keyboard option for either flag. */
internal object PrivateInputInterceptor : PlatformTextInputInterceptor {
    override suspend fun interceptStartInputMethod(
        request: PlatformTextInputMethodRequest,
        nextHandler: PlatformTextInputSession,
    ): Nothing = nextHandler.startInputMethod(object : PlatformTextInputMethodRequest {
        override fun createInputConnection(outAttributes: EditorInfo): InputConnection =
            request.createInputConnection(outAttributes).also {
                outAttributes.inputType = outAttributes.inputType or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                outAttributes.imeOptions = outAttributes.imeOptions or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
            }
    })
}
