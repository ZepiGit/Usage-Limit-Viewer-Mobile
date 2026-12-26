package com.usagelimits.core.cliproxy

import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.backup.AndroidBackup
import com.usagelimits.core.backup.BackupCipher
import com.usagelimits.core.backup.BackupDocument
import com.usagelimits.core.backup.BackupSettingsData
import com.usagelimits.core.backup.BackupUsage
import com.usagelimits.core.backup.BackupWidget
import com.usagelimits.core.backup.usageRef
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.database.WidgetConfigEntity
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.sync.NotificationPublisher
import com.usagelimits.core.sync.Publication
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.shortDigest
import com.usagelimits.widget.WidgetTextTone
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** Signing in directly and restoring a backup beside the accounts of a CLIProxyAPI server. */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
class DirectSignInTest {
    @get:Rule val folder = TemporaryFolder()

    private fun run(test: suspend (CliProxyTestApp) -> Unit) = runBlocking {
        CliProxyTestApp(folder.root).use { app -> withTimeout(60_000) { test(app) } }
    }

    private suspend fun CliProxyTestApp.hideAll() {
        server.files = emptyList()
        pass()
        assertEquals(emptyList<Any>(), repository.accounts())
    }

    @Test fun `a synced account becomes direct with its row history and pin`() = takesOver(hidden = false)

    @Test fun `a hidden account becomes direct and visible`() = takesOver(hidden = true)

    private fun takesOver(hidden: Boolean) = run { app ->
        app.server.add()
        app.connect()
        val synced = app.repository.accounts().single()
        app.settings.setPinnedAccounts(listOf(synced.localId))
        val history = app.repository.history(synced.localId)
        if (hidden) app.hideAll()

        app.signIn()

        val direct = app.repository.accounts().single()
        assertEquals(synced.localId, direct.localId)
        assertEquals("uuid-one", direct.externalAccountId)
        assertEquals(mapOf("workspace" to "org-one"), direct.attributes)
        assertNotEquals("cliproxy:none", direct.credentialReference)
        assertEquals("direct-token", app.credentials.items.getValue(direct.credentialReference).accessToken)
        assertTrue(history.isNotEmpty())
        assertEquals(history, app.repository.history(direct.localId))
        assertEquals(listOf(direct.localId), app.settings.settings.first().pinnedAccountIds)

        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        assertEquals(listOf(direct.localId), app.repository.allAccounts().map { it.localId })
    }

    /** Dismisses what is there, evaluates the alerts and returns what that posts. */
    private suspend fun CliProxyTestApp.posted(): List<String> {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        NotificationPublisher(context, settings, db.notificationDao(), now = { now }, transactions = transactions)
            .publishFor(repository::accountUsageOnce)
        return manager.activeNotifications.map { it.notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString() }
    }

    /** An account from a backup, which has no sign-in. */
    private suspend fun CliProxyTestApp.restored(): ProviderAccount {
        val document = BackupDocument(
            1, listOf(BackupUsage("claude", "uuid-one", null, null)), emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap()), emptyList(),
        )
        backup(this).applyDocument(document, emptyMap())
        return repository.accounts().single()
    }

    @Test fun `the missing sign-in of a restored account is not said about the one on the server`() = run { app ->
        val id = app.restored().localId
        assertFalse(app.engine.syncAccount(id).success)
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, app.repository.snapshot(id)!!.connectionStatus)
        assertEquals(listOf("uuid-one needs to be reconnected"), app.posted())

        app.server.add()
        app.server.usageAnswer = app.server.delivered(429, "")
        app.connect()
        assertTrue("taken over", app.repository.account(id)!!.isCliProxy)
        assertEquals("the server's sign-in works", emptyList<String>(), app.posted())
        val reading = app.repository.snapshot(id)!!
        assertEquals(SnapshotStatus.FAILED, reading.status)
        assertEquals(ConnectionStatus.UNKNOWN, reading.connectionStatus)

        app.server.files = listOf(app.server.entry("a", needsSignIn = true))
        app.pass()
        assertEquals("a real one", listOf("a***@example.test needs a new sign-in in CLIProxyAPI"), app.posted())
    }

    @Test fun `a direct reading that ends after the server took over the account is not stored`() = run { app ->
        val before = app.restored()
        app.server.add()
        app.connect()
        assertTrue("taken over", app.repository.account(before.localId)!!.isCliProxy)
        val reading = app.repository.snapshot(before.localId)!!
        app.now += 60_000

        // The refresh read the row before it was taken over.
        assertFalse(app.engine.syncAccount(before).success)
        assertEquals("a failure", reading, app.repository.snapshot(before.localId))
        app.credentials.save(before.credentialReference, OAuthCredentials("direct-token", null, null, null))
        assertTrue(app.engine.syncAccount(before).success)
        assertEquals("a success", reading, app.repository.snapshot(before.localId))
    }

    @Test fun `a sign-in needed on the server is not said about the direct one that replaces it`() = run { app ->
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.files = listOf(app.server.entry("a", needsSignIn = true))
        app.pass()
        val synced = app.repository.snapshot(id)!!
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, synced.connectionStatus)
        assertEquals(SnapshotStatus.FAILED, synced.status)
        assertEquals(1, synced.windows.size)
        assertEquals(listOf("a***@example.test needs a new sign-in in CLIProxyAPI"), app.posted())

        assertEquals(id, app.signIn().localId)
        assertEquals("before the next read", emptyList<String>(), app.posted())
        assertEquals(
            "only the connection and the message go",
            synced.copy(connectionStatus = ConnectionStatus.UNKNOWN, errorMessage = null), app.repository.snapshot(id),
        )

        app.direct.expired = true
        assertFalse(app.engine.syncAccount(id).success)
        assertEquals("a real expiry", listOf("a***@example.test needs to be reconnected"), app.posted())
        val expired = app.repository.snapshot(id)
        app.signIn()
        assertEquals("from direct to direct nothing changes", expired, app.repository.snapshot(id))
    }

    @Test fun `a failed credential write leaves every row as it was`() = run { app ->
        app.server.add()
        app.connect()
        app.hideAll()
        val before = app.db.accountDao().getAll()
        val stored = app.credentials.items.toMap()
        app.credentials.failure = IllegalStateException("no storage")
        assertNotNull(runCatching { app.signIn() }.exceptionOrNull())
        assertNotNull(runCatching { app.signIn("uuid-two", "org-two", "bob@example.test") }.exceptionOrNull())
        assertEquals(before, app.db.accountDao().getAll())
        assertEquals(stored, app.credentials.items)
    }

    @Test fun `an unsigned row that is the same account hands over its id pins and widgets`() = run { app ->
        val email = "ada@example.test"
        suspend fun codex(external: String, label: String?) = app.repository.upsertFromLogin(
            ProviderId.CODEX, external, null, label, null, emptyMap(),
        )
        // The other member of the workspace holds the plain id, so the sign-in needs the longer one.
        codex("workspace-one", "b***@example.test")
        val unsigned = codex("workspace-one/${shortDigest(email)}", null)
        val synced = app.repository.upsertFromLogin(ProviderId.CODEX, "cliproxy:one", email, null, null, emptyMap())
        app.repository.saveAccount(
            synced.copy(
                credentialReference = "cliproxy:none",
                attributes = mapOf("source" to "cliproxy", "workspace" to "workspace-one", "cliproxyCredentials" to "[]"),
            ),
        )
        app.settings.setPinnedAccounts(listOf(unsigned.localId))
        app.db.widgetConfigDao().upsert(
            WidgetConfigEntity(7, WidgetScope.ACCOUNT.name, unsigned.localId, null, 0,
                customAccountIdsJson = """["${unsigned.localId}","${synced.localId}"]"""),
        )

        val account = app.signIn.store(
            ProviderId.CODEX,
            ProviderProfile("workspace-one", email, null, "Plus", mapOf("chatgpt_account_id" to "workspace-one")),
            OAuthCredentials("direct-token", null, null, null),
        )

        assertEquals(synced.localId, account.localId)
        assertEquals(unsigned.externalAccountId, account.externalAccountId)
        assertEquals(2, app.repository.allAccounts().size)
        assertEquals(listOf(synced.localId), app.settings.settings.first().pinnedAccountIds)
        val widget = app.db.widgetConfigDao().get(7)!!
        assertEquals(synced.localId, widget.accountId)
        assertEquals("""["${synced.localId}"]""", widget.customAccountIdsJson)
    }

    private suspend fun CliProxyTestApp.codexWithoutWorkspace() = signIn.store(
        ProviderId.CODEX, ProviderProfile("user-one", "ada@example.test", null, "Plus"),
        OAuthCredentials("direct-token", null, null, null),
    )

    @Test fun `the user id of a restored Codex account is not stored as its workspace`() = run { app ->
        val document = BackupDocument(
            1, listOf(BackupUsage("codex", "user-one", null, null)), emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap()), emptyList(),
        )
        backup(app).applyDocument(document, emptyMap())
        val restored = app.repository.accounts().single()

        val account = app.codexWithoutWorkspace()

        assertEquals(restored.localId, account.localId)
        assertEquals(emptyMap<String, String>(), account.attributes)
    }

    @Test fun `a Codex sign-in without a workspace keeps the one of its entry`() = run { app ->
        val synced = app.repository.upsertFromLogin(
            ProviderId.CODEX, "cliproxy:one", "ada@example.test", null, null,
            mapOf("source" to "cliproxy", "workspace" to "workspace-one", "chatgpt_account_id" to "workspace-one"),
        )
        val account = app.codexWithoutWorkspace()
        assertEquals(synced.localId, account.localId)
        assertEquals(mapOf("chatgpt_account_id" to "workspace-one"), account.attributes)
    }

    private fun backup(app: CliProxyTestApp) = AndroidBackup(
        app.context, app.db, app.settings,
        object : Publication {
            override suspend fun cacheMoved() = Unit
            override suspend fun presentationChanged() = Unit
            override suspend fun notificationsAllowedAgain() = Unit
        },
        app.repository, CreditRepository(app.db.creditDao(), transactions = app.transactions), app.rows,
    )

    @Test fun `a backup leaves out synced accounts and is otherwise the same`() = run { app ->
        val own = app.signIn("uuid-two", "org-two", "bob@example.test")
        app.settings.setPinnedAccounts(listOf(own.localId))
        val password = "synthetic password"
        suspend fun exported() = BackupCipher.decrypt(
            BackupCipher.read(backup(app).export(password).inputStream()), password,
        )
        val without = exported()
        assertArrayEquals(
            BackupDocument.capture(listOf(own), emptyList(), app.settings.settings.first(), emptyList()).encode(), without,
        )

        app.server.add()
        app.connect()
        val synced = app.repository.accounts().single { it.isCliProxy }
        app.settings.setPinnedAccounts(listOf(own.localId, synced.localId))
        app.settings.setAccountNotifications(synced.localId, false)
        app.settings.updateAlertPolicy { it.copy(accountOverrides = mapOf(synced.localId to true)) }
        assertArrayEquals(without, exported())
    }

    @Test fun `a restored custom widget keeps the synced accounts of the placed one`() = run { app ->
        app.server.add("a")
        app.server.add("b", account = "uuid-two", organization = "org-two")
        app.connect()
        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        val (hidden, visible) = app.repository.allAccounts().partition { it.isCliProxyHidden }
        val h = hidden.single().localId
        val s = visible.single().localId
        val own = app.signIn("uuid-three", "org-three", "bob@example.test").localId
        suspend fun place(id: Int, scope: WidgetScope) = app.db.widgetConfigDao().upsert(
            WidgetConfigEntity(id, scope.name, s, null, 0, customAccountIdsJson = "[\"$s\",\"$own\",\"$h\"]"),
        )
        place(1, WidgetScope.CUSTOM)
        place(2, WidgetScope.ACCOUNT)
        place(3, WidgetScope.CUSTOM)
        fun saved(slot: Int, scope: WidgetScope, custom: List<String>) = BackupWidget(
            "MiniRingsWidget", slot, scope, null, null, custom, null, 0xff000000.toInt(), 100, WidgetTextTone.AUTO,
        )
        val document = BackupDocument(
            1, listOf(BackupUsage("claude", "uuid-three", null, null)), emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap()),
            listOf(
                saved(0, WidgetScope.CUSTOM, listOf(usageRef(0))),
                saved(1, WidgetScope.CUSTOM, listOf(usageRef(0))),
                saved(2, WidgetScope.ALL_ACCOUNTS, emptyList()),
            ),
        )

        backup(app).applyDocument(document, mapOf("MiniRingsWidget" to listOf(1, 2, 3)))

        suspend fun custom(id: Int) = app.db.widgetConfigDao().get(id)!!.customAccountIdsJson
        assertEquals("[\"$own\",\"$s\",\"$h\"]", custom(1))
        assertEquals("the placed one was not custom", "[\"$own\"]", custom(2))
        assertEquals("the restored one is not custom", "[]", custom(3))
    }

    @Test fun `a restore gives a synced entry to the account that names its organization`() = run { app ->
        app.server.add("b", organization = "org-two")
        app.connect()
        val synced = app.repository.accounts().single()
        app.db.widgetConfigDao().upsert(WidgetConfigEntity(1, WidgetScope.CUSTOM.name, null, null, 0))
        val document = BackupDocument(
            1,
            listOf(
                BackupUsage("claude", "uuid-one", "First", null),
                BackupUsage("claude", "uuid-one/${shortDigest("org-two")}", "Second", null),
            ),
            emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap())
                .copy(pins = listOf(usageRef(1), usageRef(0)), muted = setOf(usageRef(0))),
            listOf(
                BackupWidget(
                    "MiniRingsWidget", 0, WidgetScope.CUSTOM, null, null, listOf(usageRef(0), usageRef(1)), null,
                    0xff000000.toInt(), 100, WidgetTextTone.AUTO,
                ),
            ),
        )

        assertEquals(1, backup(app).applyDocument(document, mapOf("MiniRingsWidget" to listOf(1))).newAccounts)

        val first = app.repository.allAccounts().single { it.localId != synced.localId }
        assertEquals("uuid-one", first.externalAccountId)
        assertEquals("First", first.displayName)
        assertEquals(synced, app.repository.account(synced.localId))
        val settings = app.settings.settings.first()
        assertEquals(listOf(synced.localId, first.localId), settings.pinnedAccountIds)
        assertEquals(setOf(first.localId), settings.mutedAccountIds)
        assertEquals(
            "[\"${first.localId}\",\"${synced.localId}\"]", app.db.widgetConfigDao().get(1)!!.customAccountIdsJson,
        )

        // The new entry is the other organization, so the server fills it in instead of adding a third.
        app.server.add("a", organization = "org-one")
        app.pass()
        assertEquals(
            mapOf(first.localId to "org-one", synced.localId to "org-two"),
            app.repository.accounts().associate { it.localId to it.attributes["workspace"] },
        )
    }

    @Test fun `a restore keeps synced and hidden rows and points to the one it matches`() = run { app ->
        app.server.add("a")
        app.server.add("b", account = "uuid-two", organization = "org-two")
        app.connect()
        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        val before = app.db.accountDao().getAll()
        val hidden = app.repository.allAccounts().single { it.isCliProxyHidden }
        val document = BackupDocument(
            1,
            listOf(BackupUsage("claude", "uuid-two", null, null), BackupUsage("claude", "uuid-three", null, null)),
            emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap()).copy(pins = listOf(usageRef(0))),
            emptyList(),
        )

        assertEquals(1, backup(app).applyDocument(document, emptyMap()).newAccounts)

        assertEquals(before, app.db.accountDao().getAll().take(2))
        assertEquals(listOf(hidden.localId), app.settings.settings.first().pinnedAccountIds)
        // The backup knows nothing about synced accounts, so those it does not match keep their pins.
        val visible = app.repository.accounts().first { it.isCliProxy }
        val own = app.signIn("uuid-four", "org-four", "cleo@example.test")
        app.settings.setPinnedAccounts(listOf(own.localId, hidden.localId, visible.localId))
        val other = document.copy(
            usage = document.usage.drop(1), settings = document.settings.copy(pins = listOf(usageRef(0))),
        )
        backup(app).applyDocument(other, emptyMap())
        val restored = app.repository.accounts().single { it.externalAccountId == "uuid-three" }
        assertEquals(
            listOf(restored.localId, hidden.localId, visible.localId), app.settings.settings.first().pinnedAccountIds,
        )
        // The new row has no sign-in, so a sync takes it over.
        val unsigned = app.repository.accounts().single { it.externalAccountId == "uuid-three" }
        app.server.add("c", account = "uuid-three", organization = "org-three")
        app.pass()
        assertTrue(app.repository.account(unsigned.localId)!!.isCliProxy)
    }

    @Test fun `a sign-in without an account id keeps the one the server gave`() = run { app ->
        app.server.add("a")
        app.connect()
        val synced = app.repository.accounts().single()
        // A profile without an id is stored under its address.
        repeat(2) {
            val direct = app.signIn(account = "ada@example.test", organization = null)
            assertEquals(synced.localId, direct.localId)
            assertEquals("ada@example.test", direct.externalAccountId)
            assertEquals(mapOf("stableId" to "uuid-one"), app.repository.account(direct.localId)!!.attributes)
        }

        app.server.files = emptyList()
        app.server.add("b", account = "uuid-two", organization = "org-two")
        app.pass()
        val (server, own) = app.repository.allAccounts().partition { it.isCliProxy }
        assertEquals(listOf(synced.localId), own.map { it.localId })
        assertEquals("another account of the same address", "uuid-two", server.single().attributes["stableId"])
    }

    @Test fun `a restore leaves out a Codex account whose id another member holds`() = run { app ->
        val bob = app.signIn.store(
            ProviderId.CODEX,
            ProviderProfile("workspace-one", "bob@example.test", null, "Plus", mapOf("chatgpt_account_id" to "workspace-one")),
            OAuthCredentials("direct-token", null, null, null),
        )
        fun saved(slot: Int, scope: WidgetScope, account: String?, custom: List<String>) = BackupWidget(
            "MiniRingsWidget", slot, scope, account, null, custom, null, 0xff000000.toInt(), 100, WidgetTextTone.AUTO,
        )
        val settings = BackupSettingsData.capture(AppSettings(), emptyMap())
        val document = BackupDocument(
            1,
            listOf(
                BackupUsage("codex", "workspace-one", "a***@example.test", null),
                BackupUsage("claude", "uuid-three", null, null),
            ),
            emptyList(),
            settings.copy(
                pins = listOf(usageRef(0), usageRef(1)), muted = setOf(usageRef(0)),
                policy = settings.policy.copy(accountOverrides = mapOf(usageRef(0) to false, usageRef(1) to false)),
            ),
            listOf(
                saved(0, WidgetScope.ACCOUNT, usageRef(0), emptyList()),
                saved(1, WidgetScope.CUSTOM, null, listOf(usageRef(0), usageRef(1))),
            ),
        )

        val result = backup(app).applyDocument(document, mapOf("MiniRingsWidget" to listOf(1, 2)))

        assertEquals(1, result.leftOutAccounts)
        assertEquals(1, result.newAccounts)
        assertEquals("the other member is unchanged", bob, app.repository.account(bob.localId))
        val claude = app.repository.allAccounts().single { it.localId != bob.localId }
        assertEquals("uuid-three", claude.externalAccountId)
        val restored = app.settings.settings.first()
        assertEquals(listOf(claude.localId), restored.pinnedAccountIds)
        assertEquals(emptySet<String>(), restored.mutedAccountIds)
        assertEquals(mapOf(claude.localId to false), restored.alertPolicy.accountOverrides)
        assertEquals("no layout without its account", null, app.db.widgetConfigDao().get(1))
        assertEquals("[\"${claude.localId}\"]", app.db.widgetConfigDao().get(2)!!.customAccountIdsJson)
    }

    @Test fun `an account id that appears or is missing makes no second entry`() = run { app ->
        val ada = app.signIn(account = "ada@example.test", organization = null)
        assertEquals("the id appears", ada.localId, app.signIn().localId)
        val stored = app.repository.account(ada.localId)!!
        assertEquals("ada@example.test", stored.externalAccountId)
        assertEquals(mapOf("stableId" to "uuid-one", "workspace" to "org-one"), stored.attributes)

        val bob = app.signIn("uuid-two", "org-two", "bob@example.test")
        val again = app.signIn(account = "bob@example.test", organization = null, email = "bob@example.test")
        assertEquals("the id is missing", bob.localId, again.localId)
        assertEquals("uuid-two", again.externalAccountId)
        assertEquals(2, app.repository.allAccounts().size)

        app.signIn("uuid-three", "org-three")
        assertEquals("another id is another account", 3, app.repository.allAccounts().size)
    }

    @Test fun `a restore finds an account stored under its address and one stored under its id`() = run { app ->
        suspend fun store(provider: ProviderId, id: String, email: String) = app.signIn.store(
            provider, ProviderProfile(id, email, null, null), OAuthCredentials("direct-token", null, null, null),
        )
        // Without an id first, so it is stored under the address with the id beside it.
        store(ProviderId.XAI, "ada@example.test", "ada@example.test")
        val grok = store(ProviderId.XAI, "sub-a", "ada@example.test")
        assertEquals("ada@example.test", grok.externalAccountId)
        val google = store(ProviderId.ANTIGRAVITY, "google-one", "bob@example.test")
        val document = BackupDocument(
            1,
            listOf(BackupUsage("xai", "sub-a", "Work", null), BackupUsage("antigravity", "bob@example.test", null, null)),
            emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap())
                .copy(pins = listOf(usageRef(1), usageRef(0)), muted = setOf(usageRef(0))),
            emptyList(),
        )

        assertEquals(0, backup(app).applyDocument(document, emptyMap()).newAccounts)

        assertEquals(listOf(grok, google), app.repository.allAccounts())
        val settings = app.settings.settings.first()
        assertEquals(listOf(google.localId, grok.localId), settings.pinnedAccountIds)
        assertEquals(setOf(grok.localId), settings.mutedAccountIds)
    }

    @Test fun `a sign-in that could be a direct or a synced account changes neither`() = run { app ->
        val ada = app.signIn()
        app.server.add("b", account = "uuid-two", organization = "org-two")
        app.connect()
        val before = app.repository.allAccounts()
        assertEquals(2, before.size)
        val key = app.credentials.items.getValue(ada.credentialReference)

        val new = app.signIn.store(
            ProviderId.CLAUDE, ProviderProfile("ada@example.test", "ada@example.test", null, "Pro"),
            OAuthCredentials("other-token", null, null, null),
        )

        assertEquals("the credential of the first account stays", key, app.credentials.items.getValue(ada.credentialReference))
        assertEquals(before, app.repository.allAccounts().filter { it.localId != new.localId })
        assertEquals(3, app.repository.allAccounts().size)
    }

    @Test fun `two restored Codex members with the same masked address are both taken over`() = run { app ->
        val digested = "workspace-one/${shortDigest("amy@example.test")}"
        val document = BackupDocument(
            1,
            listOf(
                BackupUsage("codex", "workspace-one", "a***@example.test", null),
                BackupUsage("codex", digested, "a***@example.test", null),
            ),
            emptyList(), BackupSettingsData.capture(AppSettings(), emptyMap()), emptyList(),
        )
        assertEquals(2, backup(app).applyDocument(document, emptyMap()).newAccounts)
        val restored = app.repository.allAccounts().associate { it.externalAccountId to it.localId }

        app.server.type = "codex"
        app.server.workspace = "workspace-one"
        app.server.files = listOf(
            app.server.entry("a", email = "amy@example.test"), app.server.entry("b", email = "ada@example.test"),
        )
        app.connect()

        assertEquals(
            mapOf("ada@example.test" to restored["workspace-one"], "amy@example.test" to restored[digested]),
            app.repository.allAccounts().associate { it.email to it.localId },
        )
        assertTrue(app.repository.accounts().all { it.isCliProxy })
    }

    @Test fun `an account stored under its address keeps its credential when another one could be meant`() = run { app ->
        suspend fun signInWithoutId(token: String) = app.signIn.store(
            ProviderId.CLAUDE, ProviderProfile("ada@example.test", "ada@example.test", null, "Pro"),
            OAuthCredentials(token, null, null, null),
        )
        // The id comes from the server, the external id stays the address.
        app.server.add("a")
        app.connect()
        val ada = signInWithoutId("first-token")
        assertEquals("ada@example.test", ada.externalAccountId)
        assertEquals("uuid-one", ada.attributes["stableId"])
        app.server.files = emptyList()
        app.server.add("b", account = "uuid-two", organization = "org-two")
        app.pass()
        val before = app.repository.allAccounts()
        assertEquals(2, before.size)

        val new = signInWithoutId("second-token")

        assertFalse("a third entry", new.localId in before.map { it.localId })
        assertEquals("first-token", app.credentials.items.getValue(ada.credentialReference).accessToken)
        assertEquals(before, app.repository.allAccounts().filter { it.localId != new.localId })
        // No external id is left for a fourth one.
        val stored = app.repository.allAccounts()
        assertTrue(runCatching { signInWithoutId("third-token") }.exceptionOrNull() is ProviderException.AmbiguousAccount)
        assertEquals(stored, app.repository.allAccounts())
        assertEquals("first-token", app.credentials.items.getValue(ada.credentialReference).accessToken)
    }

    @Test fun `a sign-in that could be one of two direct accounts changes neither`() = run { app ->
        suspend fun signInWithoutId(token: String, organization: String?) = app.signIn.store(
            ProviderId.CLAUDE,
            ProviderProfile(
                "ada@example.test", "ada@example.test", null, "Pro",
                organization?.let { mapOf("workspace" to it) }.orEmpty(),
            ),
            OAuthCredentials(token, null, null, null),
        )
        val first = signInWithoutId("first-token", "org-one")
        val second = app.signIn(account = "uuid-two", organization = "org-two")
        val before = app.repository.allAccounts()
        assertEquals(2, before.size)

        val new = signInWithoutId("new-token", null)

        assertEquals("first-token", app.credentials.items.getValue(first.credentialReference).accessToken)
        assertEquals("direct-token", app.credentials.items.getValue(second.credentialReference).accessToken)
        assertFalse("a third entry", new.localId in before.map { it.localId })
        assertEquals(before, app.repository.allAccounts().filter { it.localId != new.localId })
    }

    @Test fun `a restore of a provider no server syncs compares the whole external id only`() = run { app ->
        val own = app.signIn.store(
            ProviderId.DEVIN, ProviderProfile("user-one", "ada@example.test", null, null),
            OAuthCredentials("direct-token", null, null, null),
        )
        val document = BackupDocument(
            1, listOf(BackupUsage("devin", "ada@example.test", null, null)), emptyList(),
            BackupSettingsData.capture(AppSettings(), emptyMap()), emptyList(),
        )
        assertEquals(1, backup(app).applyDocument(document, emptyMap()).newAccounts)
        assertEquals(own, app.repository.account(own.localId))
        assertEquals(2, app.repository.allAccounts().size)
    }
}
