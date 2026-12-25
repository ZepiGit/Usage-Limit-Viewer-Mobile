package com.usagelimits.core.cliproxy

import android.Manifest
import android.app.Application
import android.app.NotificationManager
import com.usagelimits.core.cliproxy.CliProxyAccountEntry.Status
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.sync.CreditSyncEngine
import com.usagelimits.core.sync.FullSync
import com.usagelimits.core.sync.NotificationPublisher
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.credits.CreditRegistry
import com.usagelimits.providers.scriptedHttp
import com.usagelimits.statusicon.StatusIconPublisher
import com.usagelimits.widget.WidgetDataBuilder
import com.usagelimits.widget.withHiddenIds
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
class CliProxySyncTest {
    @get:Rule val folder = TemporaryFolder()

    /** The time limit only fails a hung test. */
    private fun run(test: suspend CoroutineScope.(CliProxyTestApp) -> Unit) = runBlocking {
        CliProxyTestApp(folder.root).use { app -> withTimeout(60_000) { test(app) } }
    }

    private suspend fun CliProxyTestApp.statuses() = state().accounts.map { it.status }

    @Test fun `an account that is disabled deleted and enabled again keeps its row history and pin`() = run { app ->
        app.server.add()
        assertEquals(CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE), app.connect())
        val added = app.repository.accounts().single()
        assertTrue(added.isCliProxy)
        assertEquals("cliproxy:none", added.credentialReference)
        assertEquals(58.0, app.repository.snapshot(added.localId)!!.windows.single().remainingPercent!!, 0.0)
        app.settings.setPinnedAccounts(listOf(added.localId))
        app.settings.setAccountNotifications(added.localId, false)
        val first = app.repository.history(added.localId)
        assertEquals(1, first.size)

        for (files in listOf(listOf(app.server.entry("a", disabled = true)), emptyList())) {
            app.server.files = files
            app.pass()
            assertEquals(emptyList<Any>(), app.repository.accounts())
            assertEquals(listOf(Status.HIDDEN), app.statuses())
        }

        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        val returned = app.repository.accounts().single()
        assertEquals(added.localId, returned.localId)
        assertEquals(first, app.repository.history(added.localId).take(1))
        assertEquals(2, app.repository.history(added.localId).size)
        val settings = app.settings.settings.first()
        assertEquals(listOf(added.localId), settings.pinnedAccountIds)
        assertEquals(setOf(added.localId), settings.mutedAccountIds)
    }

    @Test fun `no failed or incomplete list changes an account`() = run { app ->
        app.server.add()
        app.connect()
        val rows = app.db.accountDao().getAll()
        val readings = app.db.usageSnapshotDao().getAll()
        val calls = app.server.calls.size
        fun refused(error: String) = MockResponse().setResponseCode(403).setBody("""{"error":"$error"}""")
        val failures = mapOf(
            CliProxyOutcome.KEY_REJECTED to MockResponse().setResponseCode(401),
            CliProxyOutcome.BANNED to refused("IP banned"),
            CliProxyOutcome.REMOTE_DISABLED to refused("remote management disabled"),
            CliProxyOutcome.BLOCKED to refused("no"),
            CliProxyOutcome.NOT_FOUND to MockResponse().setResponseCode(404),
            CliProxyOutcome.REDIRECTED to MockResponse().setResponseCode(302).setHeader("Location", "/elsewhere"),
            CliProxyOutcome.SERVER_ERROR to MockResponse().setResponseCode(500),
            CliProxyOutcome.INVALID_RESPONSE to MockResponse().setBody("[]"),
            CliProxyOutcome.UNREACHABLE to MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST),
            CliProxyOutcome.INCOMPLETE to MockResponse().setBody("""{"files":[],"has_more":true}"""),
        )
        for ((outcome, answer) in failures) {
            app.server.listAnswer = answer
            assertEquals(outcome, app.sync.test())
            assertEquals("$outcome: rows", rows, app.db.accountDao().getAll())
            assertEquals("$outcome: readings", readings, app.db.usageSnapshotDao().getAll())
            assertEquals("$outcome: calls", calls, app.server.calls.size)
        }
    }

    @Test fun `a rejected key is sent once over parallel and later passes and after a restart`() = run { app ->
        app.server.add()
        app.connect()
        val before = app.server.lists.get()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.server.held = ScriptedServer.LIST
        val passes = List(4) { async(start = CoroutineStart.UNDISPATCHED) { app.sync.sync(automatic = false) } }
        app.server.arrived.receive()
        // Enough steps for the other passes to send too, if nothing held them back.
        repeat(50) { app.store.read(); yield() }
        app.server.releaseAll()
        passes.awaitAll()
        app.server.held = null

        app.pass()
        app.newSync().sync(automatic = false)
        app.newSync().sync(automatic = true)
        assertEquals("list requests", before + 1, app.server.lists.get())
        assertTrue(app.state().held)
        assertEquals(CliProxyOutcome.KEY_REJECTED, app.state().outcome)
    }

    @Test fun `a pass of an older server or key writes nothing`() = run { app ->
        app.server.add()
        app.server.held = ProviderEndpoints.Claude.PROFILE_URL
        val connecting = async(start = CoroutineStart.UNDISPATCHED) { app.connect() }
        app.server.arrived.receive()
        val replaced = app.store.read().copy(generation = "newer", address = "${CliProxyTestApp.ADDRESS}/other")
        app.store.update { replaced }
        app.server.releaseAll()
        connecting.await()

        assertEquals(emptyList<Any>(), app.repository.allAccounts())
        assertEquals(replaced, app.store.read())
        assertEquals("nothing follows the identity request", 1, app.server.calls.size)
    }

    @Test fun `removing the server does not wait for a pass and the pass brings nothing back`() = run { app ->
        app.server.add()
        app.server.held = ProviderEndpoints.Claude.PROFILE_URL
        val connecting = async(start = CoroutineStart.UNDISPATCHED) { app.connect() }
        app.server.arrived.receive()
        app.sync.removeServer()
        app.server.releaseAll()
        connecting.await()

        assertEquals(emptyList<Any>(), app.repository.allAccounts())
        assertEquals(CliProxyState(), app.state())
        assertTrue(app.credentials.items.isEmpty())
    }

    @Test fun `a removed account stays away until it is restored`() = run { app ->
        app.server.add()
        app.connect()
        assertTrue(app.sync.removeAccount(app.repository.accounts().single().localId))
        app.pass()
        assertEquals(emptyList<Any>(), app.repository.allAccounts())
        val removed = app.state().accounts.single()
        assertEquals(Status.REMOVED, removed.status)

        app.sync.restoreAccount(removed.id)
        assertEquals(1, app.repository.accounts().size)
        assertEquals(listOf(Status.SYNCED), app.statuses())
    }

    @Test fun `removing the server removes its key accounts and settings and nothing else`() = run { app ->
        val own = app.signIn("uuid-two", "org-two", "bob@example.test")
        app.server.add("a")
        app.server.add("b", account = "uuid-three", organization = "org-three")
        app.connect()
        val synced = app.repository.accounts().filter { it.isCliProxy }.map { it.localId }
        assertEquals(2, synced.size)
        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        app.settings.setPinnedAccounts(synced + own.localId)
        synced.forEach { app.settings.setAccountNotifications(it, false) }
        val lists = app.server.lists.get()

        app.credentials.failure = IllegalStateException("no storage")
        app.sync.removeServer()
        assertEquals("a failed removal can be repeated", CliProxyTestApp.ADDRESS, app.state().address)
        assertEquals(3, app.repository.allAccounts().size)

        app.credentials.failure = null
        app.sync.removeServer()
        assertEquals(listOf(own.localId), app.repository.allAccounts().map { it.localId })
        assertEquals(setOf(own.credentialReference), app.credentials.items.keys)
        assertEquals(CliProxyDocument(), app.store.read())
        val settings = app.settings.settings.first()
        assertEquals(listOf(own.localId), settings.pinnedAccountIds)
        assertEquals(emptySet<String>(), settings.mutedAccountIds)
        app.pass()
        assertEquals(lists, app.server.lists.get())
    }

    @Test fun `an account signed in directly gets no second entry`() = run { app ->
        val own = app.signIn()
        app.server.add()
        app.connect()
        assertEquals(listOf(own), app.repository.allAccounts())
        assertEquals(listOf(Status.DIRECT), app.statuses())
        assertTrue(app.server.calls.none { it.second == ProviderEndpoints.Claude.USAGE_URL })
    }

    @Test fun `a direct claude account without an organization is told apart with its own sign-in`() = run { app ->
        val own = app.signIn(organization = null)
        app.direct.profile = ProviderProfile("uuid-one", "ada@example.test", null, "Pro", mapOf("workspace" to "org-one"))
        app.server.add("a", organization = "org-one")
        app.server.add("b", organization = "org-two")
        app.connect()
        val (direct, synced) = app.repository.accounts().partition { !it.isCliProxy }
        assertEquals("org-one", direct.single { it.localId == own.localId }.attributes["workspace"])
        assertEquals("org-two", synced.single().attributes["workspace"])
    }

    @Test fun `a reading that arrives after a direct sign-in is not stored`() = run { app ->
        app.server.add()
        app.server.held = ProviderEndpoints.Claude.USAGE_URL
        val connecting = async(start = CoroutineStart.UNDISPATCHED) { app.connect() }
        app.server.arrived.receive()
        val own = app.signIn()
        app.server.releaseAll()
        connecting.await()

        assertFalse(app.repository.account(own.localId)!!.isCliProxy)
        assertNull(app.repository.snapshot(own.localId))
    }

    @Test fun `accounts signed in directly are read while the server hangs`() = run { app ->
        val own = app.signIn()
        app.connect()
        app.server.held = ScriptedServer.LIST
        val credits = CreditSyncEngine(CreditRepository(app.db.creditDao()), MemoryCredentialStore(),
            CreditRegistry(scriptedHttp(200 to "{}")))
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            FullSync(app.repository, app.engine, credits, app.sync).all()
        }
        app.server.arrived.receive()
        app.repository.observeAccountUsage().first { usage -> usage.single().snapshot != null }
        assertFalse(refresh.isCompleted)

        app.server.releaseAll()
        assertTrue(refresh.await().single { it.accountId == own.localId }.success)
    }

    @Test fun `an account that needs a sign-in on the server stays visible and sends nothing`() = run { app ->
        app.server.add(needsSignIn = true)
        app.connect()
        val reading = app.repository.snapshot(app.repository.accounts().single().localId)!!
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, reading.connectionStatus)
        assertEquals(CliProxyMessage.SIGN_IN_REQUIRED.sentence, reading.errorMessage)
        assertEquals(listOf(Status.NEEDS_SIGN_IN), app.statuses())
        assertTrue(app.server.calls.isEmpty())
    }

    @Test fun `a synced account is refused before a credential is loaded`() = run { app ->
        app.server.add()
        app.connect()
        val synced = app.repository.accounts().single()
        app.credentials.loaded.clear()
        assertTrue(runCatching { app.engine.validCredentials(synced) }.exceptionOrNull() is ProviderException.Unexpected)
        assertTrue(runCatching { app.engine.validCredentials(synced, "old") }.exceptionOrNull() is ProviderException.Unexpected)
        assertFalse(app.engine.syncAccount(synced).success)
        assertEquals(emptyList<String>(), app.credentials.loaded)
    }

    @Test fun `a failed new key or address keeps the server that works`() = run { app ->
        app.server.add()
        app.connect()
        val before = app.store.read()
        val key = app.credentials.items.toMap()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        assertEquals(CliProxyConnectResult.Answered(CliProxyOutcome.KEY_REJECTED), app.connect("wrong"))
        val lists = app.server.lists.get()
        assertEquals(CliProxyConnectResult.KeyMissing, app.connect("", "${CliProxyTestApp.ADDRESS}/other"))
        assertEquals("nothing was sent", lists, app.server.lists.get())
        app.server.listAnswer = null
        app.credentials.failure = IllegalStateException("no storage")
        assertEquals(CliProxyConnectResult.StorageFailed, app.connect("other"))
        assertEquals(before, app.store.read())
        assertEquals(key, app.credentials.items)
        assertEquals(CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE), app.connect(""))
    }

    @Test fun `a stored key is not sent to another address`() = run { app ->
        app.connect()
        app.store.update { it.copy(address = "${CliProxyTestApp.ADDRESS}/other") }
        val lists = app.server.lists.get()
        assertNull(app.sync.test())
        assertEquals(lists, app.server.lists.get())
    }

    @Test fun `background passes run without any account and only when due`() = run { app ->
        assertFalse("no server", app.sync.isDue(emptyList(), 30, app.now))
        app.connect()
        assertFalse(app.sync.isDue(emptyList(), 30, app.now + 29 * 60_000L))
        assertTrue(app.sync.isDue(emptyList(), 30, app.now + 30 * 60_000L))
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.pass()
        assertFalse("held", app.sync.isDue(emptyList(), 30, app.now + 30 * 60_000L))
    }

    @Test fun `the key is in no file log or state`() = run { app ->
        ShadowLog.clear()
        val key = CliProxyTestServer.KEY
        app.server.add()
        app.credentials.failure = IllegalStateException("cannot store $key")
        assertEquals(CliProxyConnectResult.StorageFailed, app.connect())
        app.credentials.failure = null
        app.connect()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.pass()
        app.credentials.failure = IllegalStateException("cannot delete $key")
        app.sync.removeServer()

        assertEquals(key, app.credentials.items.getValue(CliProxySync.KEY_REFERENCE).accessToken)
        val files = folder.root.walk().filter { it.isFile }.toList()
        assertTrue(files.isNotEmpty())
        for (file in files) assertFalse(file.name, key in file.readBytes().toString(Charsets.ISO_8859_1))
        assertTrue(ShadowLog.getLogs().any { it.tag == "CliProxySync" })
        for (line in ShadowLog.getLogs()) assertFalse(key in "${line.msg} ${line.throwable?.stackTraceToString()}")
        assertFalse(key in "${app.state()} ${app.db.accountDao().getAll()} ${app.db.usageSnapshotDao().getAll()}")
        assertFalse(key in app.credentials.items.toString())
    }

    @Test fun `widgets icons and alerts get no hidden account and old alerts are not repeated`() = run { app ->
        shadowOf(app.context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = app.context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val icons = StatusIconPublisher(app.context, app.settings, app.repository::accountUsageOnce)
        val alerts = NotificationPublisher(
            app.context, app.settings, app.db.notificationDao(), now = { app.now }, transactions = app.transactions,
        )
        suspend fun publish(): Set<String> {
            manager.cancelAll()
            icons.publish(restoreDismissed = true)
            alerts.publishFor(app.repository::accountUsageOnce)
            return manager.activeNotifications.mapTo(mutableSetOf()) { it.notification.channelId }
        }
        app.server.usedPercent = 95
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        app.settings.setPinnedAccounts(listOf(id))
        app.settings.setStatusIconsEnabled(true)
        suspend fun widget() = WidgetDataBuilder.build(
            app.repository.observeAccountUsage().first(), app.now, WidgetScope.ACCOUNT, id, null,
        ).accounts.map { it.accountId }

        val files = app.server.files
        app.server.files = emptyList()
        app.pass()
        assertEquals(emptySet<String>(), publish())
        assertEquals(emptyList<String>(), widget())
        assertNull(app.repository.account(id))

        app.server.files = files
        app.pass()
        assertEquals(setOf(StatusIconPublisher.CHANNEL_ID, NotificationPublisher.CHANNEL_ID), publish())
        assertEquals(listOf(id), widget())
        app.server.files = emptyList()
        app.pass()
        publish()
        app.server.files = files
        app.pass()
        assertEquals("the same dip is not announced again", setOf(StatusIconPublisher.CHANNEL_ID), publish())
    }

    @Test fun `a saved widget keeps a hidden account at its place`() {
        assertEquals(listOf("h", "b", "a"), withHiddenIds(listOf("b", "a"), listOf("h", "a", "b"), setOf("h", "other")))
        assertEquals(listOf("a"), withHiddenIds(listOf("a"), listOf("gone", "a"), setOf("h")))
    }

    @Test fun `unsupported types are counted and only when enabled`() = run { app ->
        fun other(id: String, disabled: Boolean) = buildJsonObject {
            put("id", id); put("type", "gemini"); put("disabled", disabled)
        }
        app.server.files = listOf(other("x", false), other("y", false), other("z", true))
        app.connect()
        assertEquals(listOf(CliProxyUnsupportedType("gemini", 2)), app.state().unsupported)
    }

    @Test fun `the stored key typed again and rejected holds every request back`() = run { app ->
        app.connect()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        assertEquals(CliProxyConnectResult.Answered(CliProxyOutcome.KEY_REJECTED), app.connect())
        val lists = app.server.lists.get()
        app.pass()
        assertEquals(lists, app.server.lists.get())
        assertTrue(app.state().held)
    }
}
