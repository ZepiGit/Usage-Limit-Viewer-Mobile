package com.usagelimits.core.backup

import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.notifications.AlertPolicy
import com.usagelimits.core.settings.AppSettings
import java.security.GeneralSecurityException
import kotlinx.serialization.Serializable
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class BackupRulesTest {
    @Serializable
    private data class Vectors(val description: String, val cases: List<Case>)

    @Serializable
    private data class Case(
        val name: String,
        val version: Int,
        val password: String,
        val label: String,
        val threshold: String,
        val valid: Boolean,
    )

    @Test fun `shared validation vectors`() {
        val vectors = SharedVectors.parse(SharedVectors.file("backup.json").readText(), Vectors.serializer()).cases
        assertTrue(vectors.isNotEmpty())
        vectors.forEach { vector ->
            val actual = vector.version == BackupRules.VERSION && BackupRules.password(vector.password) &&
                BackupRules.label(vector.label) && BackupRules.threshold(vector.threshold)
            assertEquals(vector.name, vector.valid, actual)
        }
    }

    private val usage = ProviderAccount(
        "old-local-id", ProviderId.KIMI, "intl:person", "person@example.com", "Private", "plan-not-exported",
        "credential-not-exported", 12, 14, mapOf("region" to "intl", "auth" to "raw-token-not-exported"),
    )
    private val credit = CreditAccount(
        "credit-moonshot-9854d87e646df67a-cn", CreditProviderId.MOONSHOT, "Studio", "credit-secret-reference",
        mapOf("region" to "cn", "lowThreshold" to "4.50", "other" to "arbitrary-not-exported"),
    )
    private val settings = AppSettings(
        pinnedAccountIds = listOf(creditPinId(credit.id), usage.localId),
        mutedAccountIds = setOf(usage.localId),
        showCreditPinsOnLockScreen = true,
        alertPolicy = AlertPolicy(
            quietHoursEnabled = true, notifyOnLowCredit = true,
            providerOverrides = mapOf("credit:moonshot" to true), accountOverrides = mapOf(creditPinId(credit.id) to false),
        ),
    )
    private val document = BackupDocument.capture(listOf(usage), listOf(credit), settings, emptyList())

    @Test fun `stored v1 archive restores policy and re-encodes byte for byte`() {
        val bytes = requireNotNull(javaClass.getResource("/backup-v1.json")).readBytes()
        val archive = BackupDocument.decode(bytes)
        assertArrayEquals(bytes, archive.encode())
        val current = AppSettings(alertPolicy = AlertPolicy(accountOverrides = mapOf("other" to false, "new" to false)))
        val restored = archive.settings.restore(mapOf("usage-0" to "new", "credit:0" to "credit:local"), current)
        assertEquals(listOf("credit:local", "new"), restored.pinnedAccountIds)
        assertEquals(mapOf("kimi" to "kimi-text"), restored.providerIcons)
        with(restored.alertPolicy) {
            assertTrue(quietHoursEnabled)
            assertEquals(1357, quietStartMinute)
            assertEquals(408, quietEndMinute)
            assertTrue(notifyOnLowCredit)
            assertEquals(mapOf("kimi" to false, "credit:moonshot" to true), providerOverrides)
            assertEquals(mapOf("other" to false, "new" to true, "credit:local" to false), accountOverrides)
        }
    }

    @Test fun `restored pins leave the free places to synced accounts and hidden ones always stay`() {
        val saved = BackupSettingsData.capture(AppSettings(), emptyMap())
            .copy(pins = listOf(usageRef(0), usageRef(1)))
        val ids = mapOf(usageRef(0) to "a", usageRef(1) to "b", usageRef(2) to "matched")
        val current = AppSettings(pinnedAccountIds = listOf("local", "matched", "s1", "h", "s2"))
        val restored = saved.restore(ids, current, synced = setOf("matched", "s1", "s2"), hidden = setOf("h"))
        assertEquals(listOf("a", "b", "s1", "h"), restored.pinnedAccountIds)
    }

    @Test fun `capture drops obsolete icons and rules without losing active selections`() {
        val stale = settings.copy(
            providerIcons = mapOf("kimi" to "kimi-text", "codex" to "kimi", "removed" to "openai"),
            mutedAccountIds = setOf(usage.localId, "removed", creditPinId(credit.id)),
            alertPolicy = settings.alertPolicy.copy(
                providerOverrides = mapOf("kimi" to false, "credit:moonshot" to true, "removed" to true,
                    "credit:removed" to true, "moonshot" to false),
                accountOverrides = settings.alertPolicy.accountOverrides + ("removed" to true),
            ),
        )
        val captured = BackupDocument.capture(listOf(usage), listOf(credit), stale, emptyList())
        val saved = BackupDocument.decode(captured.encode()).settings
        assertEquals(mapOf("kimi" to "kimi-text"), saved.providerIcons)
        assertEquals(setOf(usageRef(0)), saved.muted)
        assertEquals(mapOf("kimi" to false, "credit:moonshot" to true), saved.policy.providerOverrides)
        assertEquals(mapOf(creditRef(0) to false), saved.policy.accountOverrides)
    }

    @Test fun `invalid local labels fall back to masked email null or the credit provider`() {
        val accounts = listOf(
            usage.copy(displayName = "Private\nName"),
            usage.copy(localId = "other", externalAccountId = "intl:other", displayName = "é".repeat(129), email = "not-an-email"),
        )
        val captured = BackupDocument.capture(accounts, listOf(credit.copy(label = "\t")), settings, emptyList())
        val saved = BackupDocument.decode(captured.encode())
        assertEquals(listOf("p***@example.com", null), saved.usage.map { it.label })
        assertEquals(credit.provider.displayName, saved.credits.single().label)
    }

    @Test fun `encrypted round trip carries only allowlisted metadata and remaps references`() {
        val plain = document.encode()
        for (excluded in listOf(usage.localId, usage.email!!, usage.plan!!, usage.credentialReference,
            credit.credentialReference, "raw-token-not-exported", "arbitrary-not-exported", "showCreditPinsOnLockScreen")) {
            assertFalse(plain.decodeToString().contains(excluded))
        }
        val encrypted = BackupCipher.encrypt(plain, "mein sicheres Passwort")
        val recovered = BackupCipher.decrypt(BackupCipher.read(encrypted.inputStream()), "mein sicheres Passwort")
        assertArrayEquals(plain, recovered)
        val copy = BackupDocument.decode(recovered)
        assertEquals(document, copy)
        assertEquals(ProviderRegion.INTL.id, copy.usage.single().region)
        assertEquals(ProviderRegion.CN.id, copy.credits.single().region)
        assertEquals("4.50", copy.credits.single().threshold)
        val restored = copy.settings.restore(mapOf(usageRef(0) to "new", creditRef(0) to "credit:other"), AppSettings())
        assertEquals(listOf("credit:other", "new"), restored.pinnedAccountIds)
        assertEquals(setOf("new"), restored.mutedAccountIds)
        assertEquals(mapOf("credit:other" to false), restored.alertPolicy.accountOverrides)
        assertEquals(settings.alertPolicy.providerOverrides, restored.alertPolicy.providerOverrides)
        assertFalse(restored.showCreditPinsOnLockScreen)
    }

    @Test fun `tamper and wrong password fail authentication`() {
        val encrypted = BackupCipher.encrypt(document.encode(), "abcdefghijkl")
        assertThrows(GeneralSecurityException::class.java) { BackupCipher.decrypt(encrypted, "different-pass") }
        encrypted[encrypted.lastIndex] = (encrypted.last().toInt() xor 1).toByte()
        assertThrows(GeneralSecurityException::class.java) { BackupCipher.decrypt(encrypted, "abcdefghijkl") }
    }

    @Test fun `oversized streams bad headers duplicate fields and unsupported versions are rejected`() {
        assertThrows(IllegalArgumentException::class.java) { BackupCipher.read(ByteArray(1_100_000).inputStream()) }
        assertThrows(IllegalArgumentException::class.java) { BackupCipher.decrypt(ByteArray(96), "abcdefghijkl") }
        val text = document.encode().decodeToString()
        for (replacement in listOf("\"version\":2", "\"version\":1,\"token\":\"secret\"", "\"version\":1,\"version\":1")) {
            assertThrows(IllegalArgumentException::class.java) {
                BackupDocument.decode(text.replace("\"version\":1", replacement).encodeToByteArray())
            }
        }
    }

    @Test fun `rejects invalid scope duplicate identities and dangling references`() {
        val row = document.credits.single()
        val invalid = listOf(
            document.copy(credits = listOf(row.copy(teamId = "unexpected"))),
            document.copy(credits = listOf(row.copy(keyDigest = "invalid"))),
            document.copy(credits = listOf(row.copy(threshold = "1e999999999"))),
            document.copy(usage = listOf(document.usage.single().copy(region = ProviderRegion.CN.id))),
            document.copy(usage = document.usage + document.usage),
            document.copy(settings = document.settings.copy(pins = listOf("credit:missing"))),
        )
        for (bad in invalid) assertThrows(IllegalArgumentException::class.java) { bad.validate() }
    }

    @Test fun `import rejects malformed labels icons and policy instead of cleaning them`() {
        val text = requireNotNull(javaClass.getResource("/backup-v1.json")).readText()
        val changes = listOf(
            "\"Private\"" to "\"Private\\nName\"",
            "\"Studio\"" to "\" \"",
            "\"kimi-text\"" to "\"openai\"",
            "\"kimi\":\"kimi-text\"" to "\"removed\":\"kimi-text\"",
            "\"credit:moonshot\":true" to "\"credit:removed\":true",
            "\"usage-0\":true" to "\"usage-1\":true",
            "\"quietStartMinute\":1357" to "\"quietStartMinute\":1440",
            "\"quietEndMinute\":408" to "\"quietEndMinute\":-1",
            "\"quietHoursEnabled\":true," to "",
            "\"notifyOnLowCredit\":true" to "\"notifyOnLowCredit\":\"true\"",
            "\"quietEndMinute\":408" to "\"quietEndMinute\":408,\"quietEndMinute\":408",
            "\"policy\":{" to "\"policy\":{\"extra\":true,",
        )
        for ((original, replacement) in changes) {
            assertThrows("$original -> $replacement", IllegalArgumentException::class.java) {
                BackupDocument.decode(text.replace(original, replacement).encodeToByteArray())
            }
        }
    }
}
