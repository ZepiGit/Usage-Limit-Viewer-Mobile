package com.usagelimits.core.credits

import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** Reads the same hand-computed credit account ids as the iOS suite. */
class CreditAccountIdentityVectorsTest {
    @Serializable
    private data class VectorFile(val description: String, val schema: String, val cases: List<Vector>)

    @Serializable
    private data class Vector(
        val name: String,
        val provider: String,
        val key: String,
        val region: String?,
        val teamId: String?,
        val expected: String,
    )

    private fun parse(text: String): List<Vector> =
        SharedVectors.parse(text, VectorFile.serializer()).cases.also { require(it.isNotEmpty()) }

    @Test fun `credit account ids match the ids shared with iOS`() {
        for (vector in parse(SharedVectors.file("credit-account-identity.json").readText())) {
            val provider = CreditProviderId.entries.single { it.id == vector.provider }
            val region = vector.region?.let { raw -> ProviderRegion.entries.single { it.id == raw } } ?: ProviderRegion.INTL
            assertEquals(vector.name, vector.expected, CreditAccountService.accountId(provider, vector.key, region, vector.teamId))
        }
    }

    @Test fun `an unknown key, an empty file and an empty case list fail instead of skipping coverage`() {
        assertThrows(SerializationException::class.java) {
            parse("""{"description":"","schema":"","cases":[],"vectors":[]}""")
        }
        assertThrows(SerializationException::class.java) {
            parse(
                """{"description":"","schema":"","cases":[{"name":"n","provider":"xai","key":"k","region":null,""" +
                    """"teamId":null,"expected":"e","team":"t"}]}""",
            )
        }
        assertThrows(SerializationException::class.java) { parse("") }
        assertThrows(IllegalArgumentException::class.java) {
            parse("""{"description":"","schema":"","cases":[]}""")
        }
    }
}
