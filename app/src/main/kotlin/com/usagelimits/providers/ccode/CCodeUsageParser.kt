package com.usagelimits.providers.ccode

import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.model.planLabel
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.time.Instants
import kotlinx.serialization.json.JsonObject

/**
 * Reads CCode's `GET /v1/limits` and the plan of `GET /v1/key` (https://ccode.si/docs/api).
 *
 * The provider passes the required top-level `windows` object. Unknown window names are
 * ignored. The `5h` alias applies only if `five_hour` is absent or null; a non-object entry
 * for `five_hour` omits that window instead.
 *
 * The three windows count dollars: `used` of `limit`, both JSON numbers or numeric strings.
 * `used / limit` is preferred over the whole-number `percent` because it is more precise, but
 * when the dollar figures are present and unusable (a zero limit, a negative figure) the share
 * stays unknown instead of falling back. Dollars are metered after each request, so `used`
 * can pass `limit`: that reads as exhausted at 100 %, deliberately not as an out-of-range
 * unknown. When a dollar figure is missing, a non-negative `percent` stands in, clamped to
 * 100.
 *
 * `resets_at` is an ISO timestamp; `null` (a window that has not started) or an unparseable
 * value means no reset time, and the window keeps its figures. `tiers`, `models` (per-model
 * caps), `limited` and `plan` of the limits call are not read; the plan name comes from
 * `GET /v1/key` (`plan`: `free`, `starter` or `pro`), fed through [planLabel].
 */
object CCodeUsageParser {

    private class Spec(val id: String, val label: String, val seconds: Long, vararg val keys: String)

    private val windowSpecs = listOf(
        Spec("ccode-five_hour", "5h limit", 5 * 3_600L, "five_hour", "5h"),
        Spec("ccode-weekly", "Weekly", 7 * 86_400L, "weekly"),
        Spec("ccode-monthly", "Monthly", 30 * 86_400L, "monthly"),
    )

    fun parse(windows: JsonObject): List<UsageWindow> {
        return windowSpecs.mapNotNull { spec ->
            val entry = JsonSupport.obj(windows, *spec.keys) ?: return@mapNotNull null
            val used = usedPercent(entry)
            UsageWindow(
                id = spec.id,
                label = spec.label,
                category = WindowCategory.fromPeriodSeconds(spec.seconds),
                usedPercent = used,
                periodSeconds = spec.seconds,
                resetAt = Instants.parse(JsonSupport.string(entry, "resets_at")),
                exhausted = used == 100.0,
            )
        }
    }

    fun plan(key: JsonObject): String? = planLabel(JsonSupport.string(key, "plan"))

    private fun usedPercent(entry: JsonObject): Double? {
        val used = JsonSupport.double(entry, "used")
        val limit = JsonSupport.double(entry, "limit")
        if (used != null && limit != null) {
            return if (limit > 0.0 && used >= 0.0) minOf(used / limit * 100.0, 100.0) else null
        }
        return JsonSupport.double(entry, "percent")?.takeIf { it >= 0.0 }?.let { minOf(it, 100.0) }
    }
}
