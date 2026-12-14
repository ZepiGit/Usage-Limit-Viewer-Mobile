package com.usagelimits.core.model

/**
 * What a status icon shows beside its provider glyph. Exactly one of these, never a string or a
 * pixel: the renderer decides how each one looks.
 */
sealed interface StatusIconContent {
    /** The account needs signing in again, or its reading failed: "!" instead of an old number. */
    data object Error : StatusIconContent

    /** The headline is exhausted, in either display mode: its own sign instead of a number. */
    data object Exhausted : StatusIconContent

    /** No headline, or no figure: a dash, never 0 or 100. */
    data object Unknown : StatusIconContent

    /** A figure of 100 on a window that is not exhausted: the glyph alone. */
    data object None : StatusIconContent

    /** A number from 0 to 99, written without a leading zero. */
    data class Figure(val value: Int) : StatusIconContent {
        init {
            require(value in 0..99) { "a status icon figure is 0 to 99, not $value" }
        }
    }
}

/** One status icon: its [content], and whether it is underlined because it may be out of date. */
data class StatusIcon(val content: StatusIconContent, val outdated: Boolean)

/**
 * The status icon for an account whose [headline] presentation is this (null without a usage
 * window), read with [validity], for an account that does or does not [needsReauthentication].
 *
 * Decided in the order the shared vectors state: error, exhausted, unknown, the glyph alone, the
 * figure. The figure is deliberately lossy ("<1" is 0, ">99" is 99, 100 is no number at all), so
 * anything said in words uses the presentation's own token, never this value. [validity] is
 * passed in rather than read from the fill state, because the fill state folds validity and
 * severity together and the icon needs them apart. `StatusIconVectorsTest` proves this against
 * `shared/test-vectors/status-icon.json`, which the Swift twin runs too.
 */
fun statusIcon(headline: WindowPresentation?, validity: ReadingValidity, needsReauthentication: Boolean): StatusIcon {
    val content = when {
        needsReauthentication || validity == ReadingValidity.ERROR -> StatusIconContent.Error
        headline == null -> StatusIconContent.Unknown
        headline.exhausted -> StatusIconContent.Exhausted
        else -> when (headline.token) {
            PERCENT_TOKEN_UNDER_ONE -> StatusIconContent.Figure(0)
            PERCENT_TOKEN_OVER_NINETY_NINE -> StatusIconContent.Figure(99)
            "100" -> StatusIconContent.None
            // The unknown token, and anything else that is not a figure, is the dash.
            else -> headline.token.toIntOrNull()?.takeIf { it in 0..99 }
                ?.let(StatusIconContent::Figure) ?: StatusIconContent.Unknown
        }
    }
    val aged = validity == ReadingValidity.STALE || validity == ReadingValidity.RESET_DUE
    val outdated = aged && (content is StatusIconContent.Figure || content == StatusIconContent.None)
    return StatusIcon(content, outdated)
}

internal enum class CreditPinStatus { FAILED, UNKNOWN, STALE, UNLIMITED, EXHAUSTED, BALANCE }

/** A provider may signal unavailability with a synthetic zero. Never present it as a balance. */
internal class CreditPin(entry: CreditEntry, nowMs: Long, staleAfterMs: Long) {
    val balance = CreditSeverity.worstFirst(entry).firstOrNull()?.takeUnless { it.label == "Unavailable" }
    val severity = balance?.let { CreditSeverity.of(it, entry.account.lowThreshold(it.currency)) } ?: Severity.UNKNOWN
    val resetAt = balance?.resetsAt?.takeIf { reset -> entry.snapshot?.let { it.fetchedAt < reset } == true }
    val status: CreditPinStatus

    init {
        val snapshot = entry.snapshot
        status = when {
            snapshot?.status == CreditStatus.FAILED -> CreditPinStatus.FAILED
            snapshot == null || balance == null -> CreditPinStatus.UNKNOWN
            CreditSeverity.aged(severity, snapshot.fetchedAt, nowMs, staleAfterMs) == Severity.STALE -> CreditPinStatus.STALE
            resetAt != null && resetAt <= nowMs -> CreditPinStatus.STALE
            balance.unlimited -> CreditPinStatus.UNLIMITED
            severity == Severity.EXHAUSTED -> CreditPinStatus.EXHAUSTED
            else -> CreditPinStatus.BALANCE
        }
    }
}

/** How many accounts can be pinned at once. */
const val MAX_PINNED_ACCOUNTS = 3

private const val CREDIT_PIN_PREFIX = "credit:"

/** Android status notifications share one selection; usage ids keep their original spelling. */
fun creditPinId(id: String): String = CREDIT_PIN_PREFIX + id

fun creditAccountId(pinId: String): String? =
    if (pinId.startsWith(CREDIT_PIN_PREFIX)) pinId.substring(CREDIT_PIN_PREFIX.length).ifBlank { null } else null

/**
 * Usage accounts first, then Android credit pins, each in account order rather than pin order.
 * Only prefixed credit ids qualify; the shared usage-only vectors still exclude raw credit ids.
 */
fun pinnedAccountIds(
    enabled: Boolean,
    pinned: List<String>,
    usageAccountIds: List<String>,
    creditAccountIds: List<String> = emptyList(),
): List<String> {
    if (!enabled || pinned.isEmpty()) return emptyList()
    val wanted = pinned.toMutableSet()
    return buildList {
        for (id in usageAccountIds) {
            if (wanted.remove(id)) add(id)
            if (size == MAX_PINNED_ACCOUNTS) return@buildList
        }
        for (id in creditAccountIds) {
            val key = creditPinId(id)
            if (wanted.remove(key)) add(key)
            if (size == MAX_PINNED_ACCOUNTS) return@buildList
        }
    }
}
