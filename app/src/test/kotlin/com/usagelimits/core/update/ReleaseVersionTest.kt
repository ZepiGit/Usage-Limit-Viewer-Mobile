package com.usagelimits.core.update

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ReleaseVersionTest {

    @Test fun `parse accepts three numeric components`() {
        assertEquals(ReleaseVersion(0, 5, 2), ReleaseVersion.parse("0.5.2"))
        assertEquals(ReleaseVersion(1, 0, 0), ReleaseVersion.parse("1.0.0"))
    }

    @Test fun `parse rejects versions the release workflow would refuse`() {
        listOf("0.5", "0.5.2.1", "00.5.2", "0.5.2-beta.1", "v0.5.2", "2147483648.5.2", "").forEach { text ->
            assertNull("parse($text) must be null", ReleaseVersion.parse(text))
        }
    }

    @Test fun `fromTag reads the tag form only`() {
        assertEquals(ReleaseVersion(0, 5, 3), ReleaseVersion.fromTag("v0.5.3"))
        assertNull("a bare version is not a tag", ReleaseVersion.fromTag("0.5.3"))
    }

    @Test fun `ordering is numeric, not lexicographic`() {
        assertTrue(ReleaseVersion(0, 5, 10) > ReleaseVersion(0, 5, 9))
        assertTrue(ReleaseVersion(1, 0, 0) > ReleaseVersion(0, 99, 99))
    }

    @Test fun `equal versions are not newer`() {
        assertTrue(ReleaseVersion(0, 5, 2) <= ReleaseVersion(0, 5, 2))
        assertTrue(ReleaseVersion(0, 5, 2).compareTo(ReleaseVersion(0, 5, 2)) == 0)
    }
}
