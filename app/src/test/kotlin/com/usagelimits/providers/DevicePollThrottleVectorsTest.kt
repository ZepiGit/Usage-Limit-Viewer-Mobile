package com.usagelimits.providers

import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** Reads the same hand-computed waits after a throttled device poll as the iOS suite. */
class DevicePollThrottleVectorsTest {
    @Serializable
    private data class VectorFile(val description: String, val schema: String, val cases: List<Vector>)

    @Serializable
    private data class Vector(val name: String, val interval: Long, val throttles: List<Throttle>)

    @Serializable
    private data class Throttle(val retryAfter: Long?, val remaining: Long, val wait: Long, val nextInterval: Long)

    private fun parse(text: String): List<Vector> =
        SharedVectors.parse(text, VectorFile.serializer()).cases.also { cases ->
            require(cases.isNotEmpty() && cases.all { it.throttles.isNotEmpty() })
        }

    @Test fun `waits after HTTP 429 match the waits shared with iOS`() {
        for (vector in parse(SharedVectors.file("device-poll-throttle.json").readText())) {
            var intervalMs = vector.interval * 1_000
            for ((index, throttle) in vector.throttles.withIndex()) {
                val result = throttledWait(throttle.retryAfter?.times(1_000), intervalMs, throttle.remaining * 1_000)
                assertEquals("${vector.name} #$index wait", throttle.wait * 1_000, result.waitMs)
                assertEquals("${vector.name} #$index interval", throttle.nextInterval * 1_000, result.intervalMs)
                intervalMs = result.intervalMs
            }
        }
    }

    @Test fun `an unknown key, an empty file and an empty case list fail instead of skipping coverage`() {
        assertThrows(SerializationException::class.java) {
            parse(
                """{"description":"","schema":"","cases":[{"name":"n","interval":5,"throttles":[""" +
                    """{"retryAfter":null,"remaining":60,"wait":10,"nextInterval":10,"cap":1}]}]}""",
            )
        }
        assertThrows(SerializationException::class.java) { parse("") }
        assertThrows(IllegalArgumentException::class.java) {
            parse("""{"description":"","schema":"","cases":[]}""")
        }
    }
}
