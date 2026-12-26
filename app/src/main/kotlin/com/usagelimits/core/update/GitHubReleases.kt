package com.usagelimits.core.update

import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.JsonSupport
import kotlinx.serialization.json.JsonObject
import java.io.File

internal const val LATEST_RELEASE_URL = "https://api.github.com/repos/ZepiGit/Usage-Limit-Viewer-Mobile/releases/latest"
internal const val CHECKSUMS_ASSET = "SHA256SUMS"

/** The one asset the update flow needs from a qualifying release. */
internal data class AvailableRelease(
    val version: ReleaseVersion,
    val apkName: String,
    val apkUrl: String,
    val checksumsUrl: String,
)

/**
 * Where [AppUpdates] reads releases from. Kept apart from the policy so tests can script it.
 */
internal interface UpdateSource {
    /** The latest published release if it qualifies (the asset contract), else null. Throws on transport or HTTP failure. */
    suspend fun latest(): AvailableRelease?

    /** The text of the release's SHA256SUMS asset. */
    suspend fun checksums(release: AvailableRelease): String

    /** Streams the APK into [target] and returns the lowercase hex SHA-256 of what it wrote. */
    suspend fun download(release: AvailableRelease, target: File, onProgress: (received: Long, total: Long?) -> Unit): String
}

internal class GitHubUpdateSource(client: () -> HttpClient) : UpdateSource {
    private val http by lazy(client)

    // No X-GitHub-Api-Version: installed versions must keep finding updates for years, and a
    // pinned version that is later retired would fail every check of every old install.
    // Unversioned requests get GitHub's default version, and the fields read here
    // (tag_name, draft, prerelease, assets[].name, assets[].browser_download_url) are stable.
    override suspend fun latest() = parseLatestRelease(
        http.request(LATEST_RELEASE_URL, headers = mapOf("Accept" to "application/vnd.github+json"), retries = 0).body,
    )

    // Default retries: the person is waiting on this one.
    override suspend fun checksums(release: AvailableRelease) = http.request(release.checksumsUrl).body

    override suspend fun download(release: AvailableRelease, target: File, onProgress: (Long, Long?) -> Unit) =
        http.download(release.apkUrl, target, onProgress)
}

/**
 * The release asset contract (docs/release.md "Release artifacts"): the latest release qualifies
 * when it is published and no prerelease, its tag is `v` + a stable version, exactly one asset
 * name contains "apk" and that name ends in ".apk", a `SHA256SUMS` asset exists, and both
 * download URLs are HTTPS. Orion's store entry applies the same "apk" rule, so installed
 * versions and the store can never disagree about which asset is the app.
 *
 * A release that does not qualify is not an error: it offers nothing.
 */
internal fun parseLatestRelease(raw: String): AvailableRelease? {
    val release = JsonSupport.parseObject(raw)
    if (JsonSupport.boolean(release, "draft") == true) return null
    if (JsonSupport.boolean(release, "prerelease") == true) return null
    val version = JsonSupport.string(release, "tag_name")?.let(ReleaseVersion::fromTag) ?: return null
    var apkName: String? = null
    var apkUrl: String? = null
    var checksumsUrl: String? = null
    for (element in JsonSupport.array(release, "assets")) {
        val asset = element as? JsonObject ?: continue
        val name = JsonSupport.string(asset, "name") ?: continue
        when {
            name.contains("apk", ignoreCase = true) -> {
                // The asset name becomes a file name inside the private update cache.
                if (apkName != null || !name.endsWith(".apk", ignoreCase = true) || '/' in name) return null
                apkName = name
                apkUrl = JsonSupport.string(asset, "browser_download_url")
            }
            name == CHECKSUMS_ASSET && checksumsUrl == null ->
                checksumsUrl = JsonSupport.string(asset, "browser_download_url")
        }
    }
    val name = apkName ?: return null
    val download = apkUrl ?: return null
    val checksums = checksumsUrl ?: return null
    if (!download.startsWith("https://") || !checksums.startsWith("https://")) return null
    return AvailableRelease(version, name, download, checksums)
}

private val CHECKSUM_LINE = Regex("""([0-9a-fA-F]{64}) [ *](.+)""")

/**
 * The SHA-256 line of [fileName] in `sha256sum` output, lowercase, or null.
 *
 * `sha256sum` writes `<64 hex><space><space or *><name>` per line; the release workflow writes
 * names as `./name`, and a leading `./` is dropped here. The file must name the APK exactly
 * once: identical duplicate lines are tolerated, conflicting hashes for one name are a broken
 * checksum file and never match.
 */
internal fun sha256For(checksums: String, fileName: String): String? {
    var expected: String? = null
    for (line in checksums.lineSequence()) {
        val (digest, name) = CHECKSUM_LINE.matchEntire(line)?.destructured ?: continue
        if (name.removePrefix("./") != fileName) continue
        val hash = digest.lowercase()
        if (expected != null && expected != hash) return null
        expected = hash
    }
    return expected
}
