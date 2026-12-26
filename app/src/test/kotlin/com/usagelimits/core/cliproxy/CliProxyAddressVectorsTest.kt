package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The address rules, proven against the vector file the Swift suite reads too. */
class CliProxyAddressVectorsTest {

    @Serializable
    private data class VectorFile(
        val description: String,
        val trimRule: String,
        val cutRule: String,
        val characterRule: String,
        val schemeRule: String,
        val authorityRule: String,
        val hostRule: String,
        val portRule: String,
        val pathRule: String,
        val baseRule: String,
        val schema: String,
        val cases: List<Case>,
    )

    @Serializable
    private data class Case(val name: String, val input: String, val base: String?, val error: Error?)

    @Serializable
    private enum class Error(val model: CliProxyAddress.Error) {
        @SerialName("empty") EMPTY(CliProxyAddress.Error.EMPTY),
        @SerialName("invalid") INVALID(CliProxyAddress.Error.INVALID),
        @SerialName("insecure") INSECURE(CliProxyAddress.Error.INSECURE),
        @SerialName("credentials") CREDENTIALS(CliProxyAddress.Error.CREDENTIALS),
    }

    private val cases =
        SharedVectors.parse(SharedVectors.file("cliproxy-address.json").readText(), VectorFile.serializer()).cases

    @Test
    fun `every shared address gives the expected base or error`() {
        assertTrue("the address vector file holds no cases", cases.isNotEmpty())
        for (case in cases) {
            assertTrue("${case.name}: exactly one of base and error", (case.base == null) != (case.error == null))
            when (val parsed = CliProxyAddress.parse(case.input)) {
                is CliProxyAddress.Parsed.Valid -> {
                    assertEquals("${case.name}: error", case.error, null)
                    assertEquals("${case.name}: base", case.base, parsed.address.base)
                }
                is CliProxyAddress.Parsed.Invalid -> {
                    assertEquals("${case.name}: error", case.error?.model, parsed.error)
                }
            }
        }
    }

    @Test
    fun `a parsed base parses to itself`() {
        for (base in cases.mapNotNull { it.base }) {
            val parsed = CliProxyAddress.parse(base) as? CliProxyAddress.Parsed.Valid
            assertEquals(base, parsed?.address?.base)
        }
    }
}
