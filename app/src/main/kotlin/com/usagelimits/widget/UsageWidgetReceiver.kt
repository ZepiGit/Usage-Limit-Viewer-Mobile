package com.usagelimits.widget

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.sync.SyncWorker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/**
 * The receiver every placeable widget shares.
 *
 * The system calls [onUpdate] when a widget is placed, when the device boots, when the app is
 * updated, and — because every provider XML declares `updatePeriodMillis` — on its own clock
 * roughly every thirty minutes. That clock is the one update path this app does not own: it
 * needs no WorkManager job of ours to have run, survives the process being killed, and fires
 * inside Doze maintenance windows. Before it existed, every repaint depended on the app's own
 * periodic sync having run, and a home screen on a phone that deferred that sync showed the
 * numbers from the moment the widget was placed, for as long as it stayed there.
 *
 * Glance's `onUpdate` repaints from the cache. That is right for a placement and for a boot,
 * and it is not enough on the periodic tick: a repaint of a cache nobody has refreshed is the
 * same old number. So the tick also asks for a sync — but only when the cache has aged past
 * the user's interval or a reset has passed since it was fetched (`SyncWorker.cacheNeedsSync`),
 * because the same callback fires when a widget is dropped, and that must not cost a provider
 * round trip a minute after the last one. The fetch itself goes through WorkManager rather
 * than running here: a receiver has seconds, not a token refresh plus five provider calls.
 *
 * A time-zone change moves no cached reading and no presentation boundary, yet every reset and
 * "As of" stamp a widget shows is local wall-clock time formatted when it renders. Without a
 * repaint the home screen kept the old zone's times until the system's next tick or a sync.
 * The zone broadcast is declared on one receiver in the manifest, so a change asks for one
 * repaint of every widget, through the app's own presentation event.
 */
abstract class UsageWidgetReceiver : GlanceAppWidgetReceiver() {

    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        super.onUpdate(context, appWidgetManager, appWidgetIds)
        SyncWorker.syncIfCacheAged(context)
    }

    /** A removed widget takes its saved settings with it; the row is keyed by the system widget id. */
    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        val dao = (context.applicationContext as UsageLimitsApp).container.widgetConfigDao
        // No goAsync() here: Glance's onDeleted has already taken the broadcast's pending result
        // (glance-appwidget 1.2.0), and a second call returns null. A row left behind by a
        // process that dies in these few milliseconds is harmless.
        CoroutineScope(Dispatchers.Main.immediate).launch {
            appWidgetIds.forEach { dao.delete(it) }
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        if (intent.action != Intent.ACTION_TIMEZONE_CHANGED) return
        val container = (context.applicationContext as UsageLimitsApp).container
        // The broadcast stays open until the publication has run. It suspends for its storage
        // reads, so it starts on the main thread, as it does from the view model.
        val pending = goAsync()
        CoroutineScope(Dispatchers.Main.immediate).launch {
            try {
                container.publication.presentationChanged()
            } finally {
                pending.finish()
            }
        }
    }
}
