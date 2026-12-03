package com.usagelimits.core.settings

import androidx.datastore.preferences.core.mutablePreferencesOf
import androidx.datastore.preferences.core.stringSetPreferencesKey
import com.usagelimits.core.model.ProviderId
import com.usagelimits.ui.ProviderIconCatalog
import org.junit.Assert.*
import org.junit.Test

class ProviderIconsTest {
    @Test fun `two logo families share one provider and have the requested defaults`() {
        assertEquals(12, ProviderId.entries.size)
        assertEquals("claudecode-color", ProviderIconCatalog.selected(ProviderId.CLAUDE, null).id)
        assertEquals("gemini-color", ProviderIconCatalog.selected(ProviderId.ANTIGRAVITY, null).id)
        assertEquals(6, ProviderIconCatalog.choices(ProviderId.CLAUDE).size)
        assertEquals(6, ProviderIconCatalog.choices(ProviderId.ANTIGRAVITY).size)
        assertEquals(listOf("devin-color", "devin"), ProviderIconCatalog.choices(ProviderId.DEVIN).map { it.id })
        assertEquals(listOf("meta-color", "meta"), ProviderIconCatalog.choices(ProviderId.META).map { it.id })
        assertEquals(listOf("zai", "zai-text", "chatglm-color"), ProviderIconCatalog.choices(ProviderId.ZAI).map { it.id })
        assertEquals(listOf("opencode", "opencode-text"), ProviderIconCatalog.choices(ProviderId.OPENCODE).map { it.id })
        assertEquals(listOf("ollama"), ProviderIconCatalog.choices(ProviderId.OLLAMA).map { it.id })
        assertEquals(listOf("minimax-color", "minimax"), ProviderIconCatalog.choices(ProviderId.MINIMAX).map { it.id })
        assertEquals("minimax-color", ProviderIconCatalog.selected(ProviderId.MINIMAX, null).id)
        assertEquals(listOf("ccode-color", "ccode"), ProviderIconCatalog.choices(ProviderId.CCODE).map { it.id })
        assertEquals("ccode-color", ProviderIconCatalog.selected(ProviderId.CCODE, null).id)
        assertEquals("ollama", ProviderIconCatalog.selected(ProviderId.OLLAMA, "deleted-variant").id)
        assertEquals(33, ProviderId.entries.sumOf { ProviderIconCatalog.choices(it).size })
    }

    @Test fun `stored selections remain independent and unknown icons fall back safely`() {
        val settings = mutablePreferencesOf(stringSetPreferencesKey("provider_icons") to setOf(
            "claude:claude-color", "antigravity:antigravity-color", "codex:openai-text")).toSettings()
        assertEquals("claude-color", ProviderIconCatalog.selected(ProviderId.CLAUDE, settings.providerIcons["claude"]).id)
        assertEquals("antigravity-color", ProviderIconCatalog.selected(ProviderId.ANTIGRAVITY, settings.providerIcons["antigravity"]).id)
        assertEquals("openai-text", ProviderIconCatalog.selected(ProviderId.CODEX, settings.providerIcons["codex"]).id)
        assertEquals("claudecode-color", ProviderIconCatalog.selected(ProviderId.CLAUDE, "deleted-variant").id)
        assertTrue(mutablePreferencesOf().toSettings().providerIcons.isEmpty())
    }
}
