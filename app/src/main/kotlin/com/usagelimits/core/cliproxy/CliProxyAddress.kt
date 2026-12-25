package com.usagelimits.core.cliproxy

/**
 * The one trim of everything a user, a server or a provider gives: space, tab, LF and CR only.
 * [String.trim] without characters takes more, and not the same ones as Swift.
 */
internal fun String.trimmed(): String = trim(' ', '\t', '\n', '\r')

/**
 * The checked address of a CLIProxyAPI server: https, no credentials, no query, no trailing slash.
 *
 * Only [parse] makes one, so whoever holds an address may send the management key to it. The rules
 * are those of `shared/test-vectors/cliproxy-address.json` and work on the string instead of a
 * platform URL parser, so both apps agree on every input.
 */
@JvmInline
internal value class CliProxyAddress private constructor(val base: String) {

    enum class Error { EMPTY, INVALID, INSECURE, CREDENTIALS }

    sealed interface Parsed {
        data class Valid(val address: CliProxyAddress) : Parsed
        data class Invalid(val error: Error) : Parsed
    }

    companion object {
        private const val HTTPS_PORT = 443
        private const val MAX_HOST_LENGTH = 253
        private const val MAX_LABEL_LENGTH = 63
        private const val IPV6_GROUPS = 8

        fun parse(input: String): Parsed {
            val trimmed = input.trimmed()
            if (trimmed.isEmpty()) return Parsed.Invalid(Error.EMPTY)

            val end = trimmed.indexOfAny(charArrayOf('#', '?'))
            val address = if (end < 0) trimmed else trimmed.substring(0, end)
            if (address.isEmpty() || address.any { it !in '!'..'~' || it == '\\' }) return Parsed.Invalid(Error.INVALID)

            val schemeEnd = address.indexOf("://")
            val rest = if (schemeEnd >= 0) {
                when (address.substring(0, schemeEnd).lowercase()) {
                    "https" -> address.substring(schemeEnd + 3)
                    "http" -> return Parsed.Invalid(Error.INSECURE)
                    else -> return Parsed.Invalid(Error.INVALID)
                }
            } else {
                if (address.startsWith("http:", ignoreCase = true) || address.startsWith("https:", ignoreCase = true)) {
                    return Parsed.Invalid(Error.INVALID)
                }
                address
            }

            val authority = rest.substringBefore('/')
            if ('@' in authority) return Parsed.Invalid(Error.CREDENTIALS)
            val origin = origin(authority) ?: return Parsed.Invalid(Error.INVALID)
            val prefix = prefix(rest.substring(authority.length)) ?: return Parsed.Invalid(Error.INVALID)
            return Parsed.Valid(CliProxyAddress("https://$origin$prefix"))
        }

        /** `host[:port]` as the base writes it, or null when [authority] is anything else. */
        private fun origin(authority: String): String? {
            val hostEnd = if (authority.startsWith('[')) authority.indexOf(']') + 1 else authority.substringBefore(':').length
            val host = authority.substring(0, hostEnd).lowercase()
            val valid = if (host.startsWith('[')) isIpv6(host.substring(1, host.length - 1)) else isHostName(host)
            if (!valid) return null

            val rest = authority.substring(hostEnd)
            if (rest.isEmpty()) return host
            if (!rest.startsWith(':')) return null
            val digits = rest.substring(1)
            if (digits.length !in 1..5 || !digits.all { it in '0'..'9' }) return null
            return when (val port = digits.toInt()) {
                !in 1..65535 -> null
                HTTPS_PORT -> host
                else -> "$host:$port"
            }
        }

        private fun isHostName(host: String): Boolean {
            val labels = host.split('.')
            val wellFormed = host.length <= MAX_HOST_LENGTH && labels.all { label ->
                label.length in 1..MAX_LABEL_LENGTH && !label.startsWith('-') && !label.endsWith('-') &&
                    label.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }
            }
            if (!wellFormed) return false
            // URL parsers read such a host as a number, so anything but plain dotted decimal could
            // reach another machine than the one the user sees.
            val numeric = labels.last().all { it in '0'..'9' } || labels.last().startsWith("0x")
            return !numeric || (labels.size == 4 && labels.all(::isIpv4Number))
        }

        private fun isIpv4Number(label: String): Boolean =
            label.length <= 3 && label.all { it in '0'..'9' } &&
                (label.length == 1 || !label.startsWith('0')) && label.toInt() <= 255

        private fun isIpv6(address: String): Boolean {
            val gap = address.indexOf("::")
            if (gap < 0) return address.split(':').let { it.size == IPV6_GROUPS && it.all(::isIpv6Group) }
            // Searching from the next character also finds the second gap in ":::".
            if (address.indexOf("::", gap + 1) >= 0) return false
            val groups = listOf(address.substring(0, gap), address.substring(gap + 2))
                .filter { it.isNotEmpty() }
                .flatMap { it.split(':') }
            return groups.size < IPV6_GROUPS && groups.all(::isIpv6Group)
        }

        private fun isIpv6Group(group: String): Boolean =
            group.length in 1..4 && group.all { it in '0'..'9' || it in 'a'..'f' }

        /** The reverse proxy prefix in front of the management page or API, or null when it is invalid. */
        private fun prefix(path: String): String? {
            val segments = path.split('/').filter { it.isNotEmpty() }
            val cut = segments.indices.firstOrNull { index ->
                val segment = segments[index]
                segment.equals("management.html", ignoreCase = true) ||
                    ((segment.equals("v0", ignoreCase = true) || segment.equals("v8", ignoreCase = true)) &&
                        segments.getOrNull(index + 1).equals("management", ignoreCase = true))
            } ?: segments.size
            val kept = segments.subList(0, cut)
            return if (kept.all(::isPrefixSegment)) kept.joinToString("") { "/$it" } else null
        }

        private fun isPrefixSegment(segment: String): Boolean =
            segment != "." && segment != ".." &&
                segment.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it in "._~-" }
    }
}
