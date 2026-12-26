package com.usagelimits.ui.text

import android.content.Context
import android.content.res.Resources
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CLIPROXY_ACCOUNTS_NOT_STORED
import com.usagelimits.core.cliproxy.CliProxyMessage
import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The sentences of `cliproxy-responses.json`, recognised and translated at the display. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
class CliProxyTextsTest {
    private val resources: Resources get() = ApplicationProvider.getApplicationContext<Context>().resources

    private val sentences = SharedVectors
        .parse(SharedVectors.file("cliproxy-responses.json").readText(), JsonObject.serializer())
        .getValue("messages").jsonObject.values.map { it.jsonPrimitive.content }

    @Test
    fun `every stored sentence reads as itself in English`() {
        assertEquals(CliProxyMessage.entries.size, sentences.size)
        for (sentence in sentences) {
            assertEquals(sentence, storedMessageText(resources, sentence))
            assertEquals("account rows show it too", sentence, safeStatusText(resources, sentence))
        }
    }

    @Test
    @Config(qualifiers = "de")
    fun `every stored sentence has a German text of its own`() {
        val german = sentences.map { sentence ->
            val text = storedMessageText(resources, sentence)
            assertNotEquals("not translated", sentence, text)
            assertEquals("account rows show it too", text, safeStatusText(resources, sentence))
            text
        }
        assertEquals(german.size, german.toSet().size)
        assertEquals("CLIProxyAPI konnte den Anbieter nicht erreichen.",
            storedMessageText(resources, "CLIProxyAPI could not reach the provider."))
    }

    @Test
    @Config(qualifiers = "de")
    fun `a refresh whose accounts could not be stored says so in German`() = assertEquals(
        "Der CLIProxyAPI-Server hat geantwortet, aber dieses Gerät konnte seine Konten nicht speichern. " +
            "Aktualisiere, um es erneut zu versuchen.",
        storedMessageText(resources, CLIPROXY_ACCOUNTS_NOT_STORED),
    )

    @Test
    fun `no English text says expired`() = noTextContains("expired")

    @Test
    @Config(qualifiers = "de")
    fun `no German text says abgelaufen`() = noTextContains("abgelaufen")

    private fun noTextContains(word: String) {
        val texts = R.string::class.java.fields
            .filter { "cliproxy" in it.name || it.name.endsWith("sign_in_needed") }
            .map { it.name to resources.getString(it.getInt(null)) }
        assertTrue("the texts were found", texts.size > sentences.size)
        for ((name, text) in texts) assertFalse("$name: $text", text.contains(word, ignoreCase = true))
    }
}
