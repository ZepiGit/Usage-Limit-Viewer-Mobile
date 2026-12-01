package com.usagelimits.feature

import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** The Resets timeline's cut against `shared/test-vectors/upcoming-resets.json`, which iOS reads too. */
class UpcomingResetsVectorsTest {
    @Serializable private data class VectorFile(val description: String, val vectors: List<Vector>)

    @Serializable private data class Vector(
        val name: String,
        val now: Long,
        val windows: List<Window>,
        val listed: List<String>,
    )

    @Serializable private data class Window(val id: String, val resetAt: Long?)

    private fun parse(text: String): List<Vector> {
        val vectors = SharedVectors.parse(text, VectorFile.serializer()).vectors
        require(vectors.isNotEmpty()) { "the upcoming resets vector file holds no vectors" }
        return vectors
    }

    @Test
    fun `the timeline lists only resets strictly after now, in the order given`() {
        for (vector in parse(SharedVectors.file("upcoming-resets.json").readText())) {
            val windows = vector.windows.map {
                UsageWindow(
                    id = it.id,
                    label = "5h limit",
                    category = WindowCategory.FIVE_HOUR,
                    usedPercent = 40.0,
                    periodSeconds = 18_000,
                    resetAt = it.resetAt,
                    exhausted = false,
                )
            }
            assertEquals(vector.name, vector.listed,
                windows.filter { it.upcomingResetAt(vector.now) != null }.map { it.id })
        }
    }

    @Test
    fun `a renamed key fails the suite instead of skipping the vector`() {
        val renamed = """
            {"description": "", "vectors": [{"name": "x", "now": 0,
              "windows": [{"id": "a", "reset": 1}], "listed": ["a"]}]}
        """.trimIndent()
        assertThrows(SerializationException::class.java) { parse(renamed) }
    }

    @Test
    fun `an empty vector list fails the suite`() {
        assertThrows(IllegalArgumentException::class.java) {
            parse("""{"description": "", "vectors": []}""")
        }
    }
}
