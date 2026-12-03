package com.usagelimits.core.update

/**
 * A stable release version, `MAJOR.MINOR.PATCH`, compared numerically.
 *
 * The release workflow's own rule: a release version is three unsigned numeric components, no
 * more and no fewer. Prerelease and otherwise suffixed versions (`v0.5.2-beta.1`) are not
 * versions here, so a build carrying them never offers or receives updates.
 */
internal data class ReleaseVersion(val major: Int, val minor: Int, val patch: Int) : Comparable<ReleaseVersion> {
    override fun compareTo(other: ReleaseVersion): Int = when {
        major != other.major -> major.compareTo(other.major)
        minor != other.minor -> minor.compareTo(other.minor)
        else -> patch.compareTo(other.patch)
    }

    override fun toString(): String = "$major.$minor.$patch"

    companion object {
        private val VERSION = Regex("""(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)""")

        fun parse(text: String): ReleaseVersion? {
            val (major, minor, patch) = VERSION.matchEntire(text.trim())?.destructured ?: return null
            return ReleaseVersion(
                major.toIntOrNull() ?: return null,
                minor.toIntOrNull() ?: return null,
                patch.toIntOrNull() ?: return null,
            )
        }

        fun fromTag(tag: String): ReleaseVersion? =
            if (tag.startsWith('v')) parse(tag.substring(1)) else null
    }
}
