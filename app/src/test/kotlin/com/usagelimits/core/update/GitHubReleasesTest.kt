package com.usagelimits.core.update

import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.scriptedHttp
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

/**
 * The release asset contract, against a fixture modelled on the real published v0.5.2 response
 * (six assets, `browser_download_url`s, `./`-prefixed SHA256SUMS names).
 */
class GitHubReleasesTest {

    private fun fixture(
        tag: String,
        assets: List<String>,
        draft: Boolean = false,
        prerelease: Boolean = false,
    ): String {
        val items = assets.joinToString(",\n") { name ->
            """{"name": "$name", "browser_download_url": "https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/releases/download/$tag/$name"}"""
        }
        return """{"tag_name": "$tag", "draft": $draft, "prerelease": $prerelease, "assets": [$items]}"""
    }

    /** The six real v0.5.2 assets. */
    private val v052 = fixture(
        "v0.5.2",
        listOf(
            "RELEASE-METADATA.txt",
            "SHA256SUMS",
            "UsageLimits-0.5.2-ios-unsigned.xcarchive.zip",
            "UsageLimits-0.5.2-mapping.txt",
            "UsageLimits-0.5.2.aab",
            "UsageLimits-0.5.2.apk",
        ),
    )

    private val apkUrl = "https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/releases/download/v0.5.2"

    @Test fun `the published v0_5_2 release qualifies with its apk and checksums assets`() {
        val release = parseLatestRelease(v052)!!
        assertEquals(ReleaseVersion(0, 5, 2), release.version)
        assertEquals("UsageLimits-0.5.2.apk", release.apkName)
        assertEquals("$apkUrl/UsageLimits-0.5.2.apk", release.apkUrl)
        assertEquals("$apkUrl/SHA256SUMS", release.checksumsUrl)
    }

    @Test fun `a draft, a prerelease and a suffixed tag do not qualify`() {
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("SHA256SUMS", "UsageLimits-0.5.2.apk"), draft = true)))
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("SHA256SUMS", "UsageLimits-0.5.2.apk"), prerelease = true)))
        assertNull(parseLatestRelease(fixture("v0.6.0-rc.1", listOf("SHA256SUMS", "UsageLimits-0.6.0.apk"))))
    }

    @Test fun `a second apk-named asset makes the choice ambiguous`() {
        // A checksum sidecar of the APK contains "apk" in its name and would make the one
        // installable asset ambiguous to a substring rule.
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("SHA256SUMS", "UsageLimits-0.5.2.apk", "UsageLimits-0.5.2.apk.sha256"))))
    }

    @Test fun `an apk-named asset that is not an apk does not qualify`() {
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("SHA256SUMS", "UsageLimits-0.5.2.apks"))))
    }

    @Test fun `a release without the SHA256SUMS asset does not qualify`() {
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("RELEASE-METADATA.txt", "UsageLimits-0.5.2.apk"))))
    }

    @Test fun `a plaintext download url does not qualify`() {
        assertNull(parseLatestRelease(v052.replace("https://github.com", "http://github.com")))
    }

    @Test fun `an apk asset name must be a file name, not a path`() {
        assertNull(parseLatestRelease(fixture("v0.5.2", listOf("SHA256SUMS", "nested/UsageLimits-0.5.2.apk"))))
    }

    @Test fun `a release with no assets does not qualify`() {
        assertNull(parseLatestRelease(fixture("v0.5.2", emptyList())))
    }

    private val sums = """
        9b13ee3efede80ae97fa16f2ba38a7594977aed8d6b0a9beefe80335e180430b  ./RELEASE-METADATA.txt
        be4fd902d6173a971972c4b79e53792c2d0c2e7edd0043df5abb8172f11bf891  ./UsageLimits-0.5.2-ios-unsigned.xcarchive.zip
        88e92bfc40e2d9b3b9fc43b42308a1b683494a0c4760d08622db01ebf4b3e2dd  ./UsageLimits-0.5.2-mapping.txt
        8a7d3102f3b2e8970b2fd0ad81c48ae5e4c7452c6d59db59c38f61c81d62e266  ./UsageLimits-0.5.2.aab
        b08557b7255f8a61e2d00b55862493e7db3eb4456639d7c0ea9662788661799c  ./UsageLimits-0.5.2.apk
    """.trimIndent()

    private val apkHash = "b08557b7255f8a61e2d00b55862493e7db3eb4456639d7c0ea9662788661799c"

    @Test fun `sha256For reads the real v0_5_2 line`() {
        assertEquals(apkHash, sha256For(sums, "UsageLimits-0.5.2.apk"))
    }

    @Test fun `sha256For accepts the asterisk form, names without dot slash and uppercase hex`() {
        assertEquals(apkHash, sha256For("$apkHash *./UsageLimits-0.5.2.apk", "UsageLimits-0.5.2.apk"))
        assertEquals(apkHash, sha256For("$apkHash  UsageLimits-0.5.2.apk", "UsageLimits-0.5.2.apk"))
        assertEquals(apkHash, sha256For("${apkHash.uppercase()}  UsageLimits-0.5.2.apk", "UsageLimits-0.5.2.apk"))
    }

    @Test fun `a missing name is null and conflicting hashes are null`() {
        assertNull(sha256For(sums, "UsageLimits-0.5.3.apk"))
        val conflicting = sums + "\n" +
            "1111111111111111111111111111111111111111111111111111111111111111  ./UsageLimits-0.5.2.apk"
        assertNull(sha256For(conflicting, "UsageLimits-0.5.2.apk"))
    }

    @Test fun `identical duplicate lines are tolerated`() {
        val duplicated = sums + "\n" + sums.lineSequence().last()
        assertEquals(apkHash, sha256For(duplicated, "UsageLimits-0.5.2.apk"))
    }

    @Test fun `the silent check asks once, with the release media type, and never retries`() {
        val seen = mutableListOf<RecordedRequest>()
        var clients = 0
        val source = GitHubUpdateSource {
            clients++
            scriptedHttp(503 to "", seen = seen)
        }
        assertEquals("no client before the first check", 0, clients)

        assertThrows(ProviderException.ServerError::class.java) { runBlocking { source.latest() } }

        assertEquals(1, seen.size)
        val request = seen.single().request
        assertEquals("https://api.github.com/repos/ZepiGit/Usage-Limit-Viewer-Mobile/releases/latest", request.url.toString())
        assertEquals("application/vnd.github+json", request.header("Accept"))
        assertNull(request.header("X-GitHub-Api-Version"))
    }
}
