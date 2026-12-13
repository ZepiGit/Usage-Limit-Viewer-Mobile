package com.usagelimits.core.backup

import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.creditPinId
import com.usagelimits.providers.shortDigest
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json


internal object BackupRules {
    const val VERSION = 1
    private val decimal = Regex("[0-9]+(?:\\.[0-9]+)?")

    fun password(value: String): Boolean = value.length <= 256 && value.isNotBlank() &&
        value.encodeToByteArray().size in 12..256

    fun label(value: String, limit: Int = 256): Boolean = value.length <= limit && value.isNotBlank() &&
        value.none { it.code < 32 || it.code == 127 } && value.encodeToByteArray().size <= limit

    fun threshold(value: String): Boolean = value.length <= 170 && decimal.matches(value) && value.any { it in '1'..'9' }
}

/** References in settings and widgets are local to this file, never database or Keystore keys. */
internal fun usageRef(index: Int) = "usage-$index"
internal fun creditRef(index: Int) = creditPinId(index.toString())

@Serializable
internal data class BackupUsage(
    val provider: String,
    val externalId: String,
    val label: String?,
    val region: String?,
) {
    constructor(account: ProviderAccount) : this(account.provider.id, account.externalAccountId,
        account.displayName?.takeIf { BackupRules.label(it) }
            ?: account.maskedEmail?.takeIf { it != account.email && BackupRules.label(it) },
        account.backupRegion()?.id)

    val providerId get() = requireNotNull(ProviderId.fromId(provider))
    val regionValue get() = region?.let(::backupRegionValue)
    fun validate() {
        val id = providerId
        require(BackupRules.label(externalId, 512))
        require(label == null || BackupRules.label(label))
        val options = ProviderRegion.options(id)
        if (options.isEmpty()) require(region == null) else {
            require(regionValue in options)
            val alternate = options.single { it != ProviderRegion.default(id) }
            require(externalId.startsWith("${alternate.id}:") == (regionValue == alternate))
        }
    }
}

private fun backupRegionValue(id: String) = requireNotNull(ProviderRegion.entries.firstOrNull { it.id == id })

internal fun ProviderAccount.backupRegion(): ProviderRegion? =
    if (ProviderRegion.options(provider).isEmpty()) null else ProviderRegion.from(attributes[ProviderRegion.KEY], provider)

@Serializable
internal data class BackupCredit(
    val provider: String,
    val keyDigest: String,
    val label: String,
    val region: String,
    val teamId: String?,
    val threshold: String?,
) {
    constructor(account: CreditAccount) : this(account.provider.id, account.id.removePrefix("credit-${account.provider.id}-").substringBefore('-'),
        account.label.takeIf { BackupRules.label(it) } ?: account.provider.displayName,
        account.region.id, account.teamId, account.attributes[CreditAccount.LOW_THRESHOLD_KEY])

    val providerId get() = requireNotNull(CreditProviderId.fromId(provider))
    val regionValue get() = backupRegionValue(region)
    val identity: String get() = CreditAccount.idFor(providerId, keyDigest, regionValue, teamId?.let(::shortDigest))

    fun validate() {
        val id = providerId
        val scope = regionValue
        require(keyDigest.matches(Regex("[0-9a-f]{16}")))
        require(BackupRules.label(label))
        require(id.hasRegion || scope == ProviderRegion.INTL)
        require(teamId == null || (id.acceptsTeamId && teamId.matches(Regex("[A-Za-z0-9_-]{1,128}"))))
        require(threshold == null || BackupRules.threshold(threshold))
    }
}

@Serializable
internal data class BackupDocument(
    val version: Int,
    val usage: List<BackupUsage>,
    val credits: List<BackupCredit>,
    val settings: BackupSettingsData,
    val widgets: List<BackupWidget>,
) {
    fun validate() {
        require(version == BackupRules.VERSION)
        require(usage.size <= 256 && credits.size <= 256 && widgets.size <= 128)
        usage.forEach { it.validate() }
        credits.forEach { it.validate() }
        require(usage.distinctBy { it.provider to it.externalId }.size == usage.size)
        require(credits.distinctBy { it.identity }.size == credits.size)
        val accounts = usage.indices.mapTo(mutableSetOf(), ::usageRef)
        credits.indices.mapTo(accounts, ::creditRef)
        widgets.forEach { it.validate(accounts) }
        require(widgets.distinctBy { it.kind to it.slot }.size == widgets.size)
        settings.validate(accounts)
    }

    fun encode(): ByteArray {
        validate()
        return json.encodeToString(this).encodeToByteArray()
    }

    companion object {
        private val json = Json { encodeDefaults = true }

        fun decode(bytes: ByteArray): BackupDocument {
            val text = bytes.decodeToString(throwOnInvalidSequence = true)
            val document = json.decodeFromString<BackupDocument>(text)
            document.validate()
            // V1 has one canonical writer. Reject duplicate keys and coerced primitive values.
            require(json.encodeToString(document) == text)
            return document
        }

        fun capture(
            usage: List<ProviderAccount>,
            credits: List<CreditAccount>,
            settings: com.usagelimits.core.settings.AppSettings,
            widgets: List<BackupWidget>,
        ): BackupDocument {
            val references = usage.indices.associate { usage[it].localId to usageRef(it) } +
                credits.indices.associate { creditPinId(credits[it].id) to creditRef(it) }
            return BackupDocument(
                BackupRules.VERSION, usage.map(::BackupUsage), credits.map(::BackupCredit),
                BackupSettingsData.capture(settings, references), widgets,
            )
        }
    }
}
