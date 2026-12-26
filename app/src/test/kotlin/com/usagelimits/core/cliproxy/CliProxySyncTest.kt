package com.usagelimits.core.cliproxy

import android.Manifest
import android.app.Application
import android.app.NotificationManager
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import com.usagelimits.core.cliproxy.CliProxyAccountEntry.Status
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.sync.CreditSyncEngine
import com.usagelimits.core.sync.FullSync
import com.usagelimits.core.sync.NotificationPublisher
import com.usagelimits.core.sync.RATE_LIMITED_PAUSE_MESSAGE
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.UsageResult
import com.usagelimits.providers.credits.CreditRegistry
import com.usagelimits.providers.scriptedHttp
import com.usagelimits.statusicon.StatusIconPublisher
import com.usagelimits.widget.WidgetDataBuilder
import com.usagelimits.widget.withHiddenIds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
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
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.CoroutineContext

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
        assertEquals(
            "nothing else about the server is stored with it",
            mapOf(
                "source" to "cliproxy", "cliproxyCredentials" to "[\"a\"]", "stableId" to "uuid-one", "workspace" to "org-one",
            ),
            added.attributes,
        )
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
            assertEquals(CliProxyConnectResult.Answered(outcome), app.sync.test())
            assertEquals("$outcome: rows", rows, app.db.accountDao().getAll())
            assertEquals("$outcome: readings", readings, app.db.usageSnapshotDao().getAll())
            assertEquals("$outcome: calls", calls, app.server.calls.size)
        }
    }

    @Test fun `a rejected key is sent once over parallel and later passes and after a restart`() = run { app ->
        // In memory, so that a started pass runs without a pause up to the lock or to its client.
        val store = CliProxyStore(MemoryPreferences())
        val clients = AtomicInteger()
        val sync = app.newSync(store) { clients.incrementAndGet() }
        app.server.add()
        sync.connect(CliProxyTestApp.ADDRESS, CliProxyTestServer.KEY)
        val before = app.server.lists.get()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.server.held = ScriptedServer.LIST
        clients.set(0)
        val first = async(start = CoroutineStart.UNDISPATCHED) { sync.sync(automatic = false) }
        app.server.arrived.receive()
        val others = List(3) { async(start = CoroutineStart.UNDISPATCHED) { sync.sync(automatic = false) } }
        assertEquals("the other passes wait for the first", 1, clients.get())
        app.server.releaseAll()
        first.await()
        others.awaitAll()
        app.server.held = null

        sync.sync(automatic = false)
        app.newSync(store).sync(automatic = false)
        app.newSync(store).sync(automatic = true)
        assertEquals("list requests", before + 1, app.server.lists.get())
        val state = sync.state.first()
        assertTrue(state.held)
        assertEquals(CliProxyOutcome.KEY_REJECTED, state.outcome)
    }

    @Test fun `a rejected key that cannot be stored still holds`() = run { app ->
        app.connect()
        val before = app.server.lists.get()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.storage.writeFailure = IOException("no storage")
        app.pass()
        app.pass()
        assertEquals("list requests", before + 1, app.server.lists.get())
        assertTrue(app.state().held)
        assertEquals(CliProxyOutcome.KEY_REJECTED, app.state().outcome)
    }

    @Test fun `a ban that cannot be stored ends after 30 minutes`() = run { app ->
        app.connect()
        val before = app.server.lists.get()
        app.server.listAnswer = MockResponse().setResponseCode(403).setBody("""{"error":"IP banned"}""")
        app.storage.writeFailure = IOException("no storage")
        app.pass()
        app.now += 29 * 60_000L
        val held = app.sync.sync(automatic = false).single()
        assertEquals("held", before + 1, app.server.lists.get())
        assertEquals("the reason is told", CliProxyMessage.BANNED.sentence, held.message)
        assertEquals(CliProxyOutcome.BANNED, app.state().outcome)

        app.now += 60_000L
        app.server.listAnswer = null
        app.storage.writeFailure = null
        app.sync.sync(automatic = true)
        assertEquals("over", before + 2, app.server.lists.get())
        assertEquals(CliProxyOutcome.COMPLETE, app.state().outcome)
        assertFalse(app.state().held)
    }

    @Test fun `a key that is lost or unreadable is told until it can be read again`() = run { app ->
        app.connect()
        assertFalse(app.state().keyUnavailable)
        app.credentials.unreadable = true
        assertEquals("The stored key could not be read. Enter it again.", app.sync.sync(automatic = false).single().message)
        assertTrue("unreadable", app.state().keyUnavailable)
        app.credentials.unreadable = false
        app.pass()
        assertFalse("readable again", app.state().keyUnavailable)

        app.credentials.items.remove(CliProxySync.KEY_REFERENCE)
        assertTrue("absent, before any attempt", app.state().keyUnavailable)
        app.connect()
        assertFalse("a new key", app.state().keyUnavailable)
    }

    @Test fun `a key without a server is deleted once and only when the state can be read`() = run { app ->
        suspend fun storeKey() =
            app.credentials.save(CliProxySync.KEY_REFERENCE, OAuthCredentials("synthetic", null, null, null))
        storeKey()
        app.storage.readFailure = IOException("no storage")
        app.pass()
        assertEquals("the state is unknown", 1, app.credentials.items.size)
        app.storage.readFailure = null
        app.pass()
        assertEquals("no server", 0, app.credentials.items.size)
        storeKey()
        app.pass()
        assertEquals("once per process", 1, app.credentials.items.size)
    }

    @Test fun `a cancelled pass is no attempt`() = run { app ->
        app.connect()
        app.now += 30 * 60_000L
        app.server.held = ScriptedServer.LIST
        var ended: Result<Any>? = null
        val pass = launch(start = CoroutineStart.UNDISPATCHED) { ended = runCatching { app.sync.sync(automatic = true) } }
        app.server.arrived.receive()
        pass.cancelAndJoin()
        assertTrue("passed on, got $ended", ended?.exceptionOrNull() is CancellationException)
        assertTrue(app.sync.isDue(emptyList(), 30, app.now))
    }

    @Test fun `a key no header can carry is refused before anything is sent`() = run { app ->
        val lists = app.server.lists.get()
        for (key in listOf("synthetic\u00a0key", "synthetic\u200bkey")) {
            assertEquals(CliProxyConnectResult.KeyInvalid, app.connect(key))
        }
        assertEquals(CliProxyConnectResult.KeyMissing, app.connect(" "))
        assertEquals(lists, app.server.lists.get())
    }

    @Test fun `a replaced file that cannot be identified hides nothing and is found later`() = run { app ->
        app.server.add("a", organization = "org-one")
        app.server.add("b", organization = "org-two")
        app.connect()
        val before = app.repository.accounts().associate { it.attributes["workspace"] to it.localId }
        assertEquals(setOf("org-one", "org-two"), before.keys)

        app.server.files = listOf(app.server.entry("b"), app.server.entry("c"))
        app.pass()
        assertEquals(before, app.repository.accounts().associate { it.attributes["workspace"] to it.localId })

        app.server.identities["index-c"] = "uuid-one" to "org-one"
        app.pass()
        assertEquals(before, app.repository.accounts().associate { it.attributes["workspace"] to it.localId })
        val found = app.repository.account(before.getValue("org-one"))!!
        assertEquals("""["c"]""", found.attributes["cliproxyCredentials"])
    }

    @Test fun `a replaced file without an address hides nothing and is found later`() = run { app ->
        app.server.add("a")
        app.connect()
        val added = app.repository.accounts().single()
        app.server.files = listOf(app.server.entry("c", email = null))
        app.pass()
        assertEquals("kept", listOf(added.localId), app.repository.accounts().map { it.localId })

        app.server.identities["index-c"] = "uuid-one" to "org-one"
        app.pass()
        val found = app.repository.allAccounts().single()
        assertEquals(added.localId, found.localId)
        assertFalse(found.isCliProxyHidden)
        assertEquals("[\"c\"]", found.attributes["cliproxyCredentials"])
    }

    @Test fun `a restored entry gets no second one while its file cannot be identified`() = run { app ->
        val restored = app.repository.upsertFromLogin(ProviderId.CLAUDE, "uuid-one", null, null, null, emptyMap())
        app.server.files = listOf(app.server.entry("a"))
        app.connect()
        assertEquals("kept", listOf(restored.localId), app.repository.allAccounts().map { it.localId })

        app.server.identities["index-a"] = "uuid-one" to "org-one"
        app.pass()
        val synced = app.repository.allAccounts().single()
        assertEquals(restored.localId, synced.localId)
        assertTrue(synced.isCliProxy)
    }

    @Test fun `a file that lost its address turns out to be another account`() = lostAddress(same = false)

    @Test fun `a file that lost its address turns out to be the same account`() = lostAddress(same = true)

    private fun lostAddress(same: Boolean) = run { app ->
        app.server.add("a")
        app.connect()
        val row = app.repository.accounts().single()
        val history = app.repository.history(row.localId)
        fun usageReads() = app.server.calls.count { it.second == ProviderEndpoints.Claude.USAGE_URL }
        val reads = usageReads()
        app.server.identities.clear()
        app.server.files = listOf(app.server.entry("a", email = null))
        app.pass()
        assertEquals("no usage is read for a kept file", reads, usageReads())
        assertEquals("nothing is written to its entry", listOf(row), app.repository.accounts())
        assertEquals(history, app.repository.history(row.localId))

        app.server.identities["index-a"] = if (same) "uuid-one" to "org-one" else "uuid-two" to "org-two"
        app.pass()
        val visible = app.repository.accounts().single()
        if (same) {
            assertEquals(row.localId, visible.localId)
            assertEquals(1, app.repository.allAccounts().size)
        } else {
            assertNotEquals(row.localId, visible.localId)
            assertEquals(row.localId, app.repository.allAccounts().single { it.isCliProxyHidden }.localId)
            assertEquals("the history stays its own", history, app.repository.history(row.localId))
        }
    }

    @Test fun `file names of another server say nothing`() = run { app ->
        app.server.add("a", account = "uuid-one")
        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.connect()
        val (ada, bob) = app.repository.accounts().sortedBy { it.email }
        app.sync.removeAccount(bob.localId)
        val rows = app.db.accountDao().getAll()
        val document = app.store.read()
        val other = "${CliProxyTestApp.ADDRESS}/other"
        app.server.identities.clear()
        app.server.files = listOf(
            app.server.entry("a", email = "cleo@example.test"), app.server.entry("b", email = "dora@example.test"),
        )

        app.storage.writeFailure = IOException("no storage")
        assertEquals(CliProxyConnectResult.StorageFailed, app.connect(address = other))
        assertEquals("nothing changed", rows, app.db.accountDao().getAll())
        assertEquals(document, app.store.read())
        app.storage.writeFailure = null

        var atWrite: List<String?>? = null
        app.storage.beforeWrite = {
            atWrite = app.repository.allAccounts().map { it.attributes["cliproxyCredentials"] }
        }
        app.connect(address = other)
        assertEquals("the ids go before the address is stored", listOf(null), atWrite)
        assertEquals("both files are new accounts", 2, app.repository.accounts().size)
        assertTrue(app.repository.accounts().none { it.localId == ada.localId })
        val record = app.store.read().removals.single()
        assertEquals(emptyList<String>(), record.credentialIds)
        assertEquals("uuid-two", record.identity.stableId)
    }

    @Test fun `leaving after another address was saved still replaces the accounts`() = run { app ->
        app.server.add("a")
        app.connect()
        app.server.files = emptyList()
        app.server.add("z", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.server.held = ProviderEndpoints.Claude.PROFILE_URL
        val calls = app.server.calls.size
        val connecting = launch(start = CoroutineStart.UNDISPATCHED) {
            app.connect(address = "${CliProxyTestApp.ADDRESS}/other")
        }
        app.server.arrived.receive()
        connecting.cancelAndJoin()
        assertEquals(listOf("bob@example.test"), app.repository.accounts().map { it.email })
        assertEquals("no usage is read", calls + 1, app.server.calls.size)
    }

    @Test fun `an undecided direct account is one entry and stays on an incomplete list`() = run { app ->
        app.signIn(organization = null)
        app.server.add("a", organization = "org-one")
        app.server.add("b", organization = "org-two")
        app.connect()
        assertEquals("one entry for two organizations", listOf(Status.DIRECT), app.statuses())
        app.server.listAnswer = MockResponse().setBody("""{"files":[],"has_more":true}""")
        app.pass()
        assertEquals("incomplete list", listOf(Status.DIRECT), app.statuses())
    }

    @Test fun `a first partial reading beside a failed relay leaves the connection unknown`() = run { app ->
        val row = app.repository.upsertFromLogin(ProviderId.CODEX, "cliproxy:one", null, null, null, emptyMap())
            .copy(credentialReference = "cliproxy:none", attributes = mapOf("source" to "cliproxy"))
        app.repository.saveAccount(row)
        app.engine.syncRelayed(row, automatic = false, store = { it() }) {
            UsageResult(emptyList(), status = SnapshotStatus.PARTIAL, errorMessage = CliProxyMessage.RELAY_FAILED.sentence)
        }
        assertEquals(ConnectionStatus.UNKNOWN, app.repository.snapshot(row.localId)!!.connectionStatus)
    }

    @Test fun `a dismissed standing notification does not return with its account`() = run { app ->
        shadowOf(app.context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = app.context.getSystemService(NotificationManager::class.java)
        val alerts = NotificationPublisher(
            app.context, app.settings, app.db.notificationDao(), now = { app.now }, transactions = app.transactions,
        )
        /** Dismisses what is there and says whether something new is posted. */
        suspend fun posts(): Boolean {
            manager.cancelAll()
            alerts.publishFor(app.repository::accountUsageOnce)
            return manager.activeNotifications.isNotEmpty()
        }
        app.server.add(needsSignIn = true)
        app.connect()
        assertTrue("the sign-in is needed", posts())
        val files = app.server.files
        app.server.files = emptyList()
        app.pass()
        assertFalse("hidden", posts())
        app.server.files = files
        app.pass()
        assertFalse("the same finding again", posts())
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

    @Test fun `removing the server ends a connect that asks who an account is`() =
        removalEndsConnect(ProviderEndpoints.Claude.PROFILE_URL)

    @Test fun `removing the server ends a connect that reads an account`() =
        removalEndsConnect(ProviderEndpoints.Claude.USAGE_URL)

    @Test fun `removing the server ends a connect that waits for the list`() = removalEndsConnect(ScriptedServer.LIST)

    /** The request to [held] is never answered. */
    private fun removalEndsConnect(held: String) = run { app ->
        app.server.add()
        app.server.held = held
        val connecting = async(start = CoroutineStart.UNDISPATCHED) { app.connect() }
        app.server.arrived.receive()
        app.sync.removeServer()
        assertEquals(CliProxyConnectResult.Removed, connecting.await())
        app.assertNoServer()
    }

    private suspend fun CliProxyTestApp.assertNoServer() {
        assertEquals(emptyList<Any>(), repository.allAccounts())
        assertEquals(CliProxyDocument(), store.read())
        assertTrue(credentials.items.isEmpty())
    }

    @Test fun `a connect that is about to store its server while one is removed stores nothing`() = run { app ->
        app.connect()
        val steps = Any()
        var released = false
        val waiting = CompletableDeferred<Unit>()
        // Runs the connect in place, one step at a time. The step that starts after the list was
        // answered ends where it waits for the lock the removal holds.
        val inPlace = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) {
                synchronized(steps) {
                    val answered = released
                    block.run()
                    if (answered) waiting.complete(Unit)
                }
            }
        }
        app.server.held = ScriptedServer.LIST
        var connecting: Deferred<CliProxyConnectResult>? = null
        app.storage.beforeWrite = {
            connecting = async(inPlace) { app.connect(address = "${CliProxyTestApp.ADDRESS}/other") }
            app.server.arrived.receive()
            // Waits until the step that sent the request has ended.
            synchronized(steps) { released = true }
            app.server.releaseAll()
            waiting.await()
        }
        app.sync.removeServer()
        assertEquals(CliProxyConnectResult.Removed, connecting!!.await())
        app.assertNoServer()
    }

    @Test fun `a server that hangs holds up neither its removal nor the next connection`() = run { app ->
        app.connect()
        app.server.held = ScriptedServer.LIST
        val pass = async(start = CoroutineStart.UNDISPATCHED) { app.sync.sync(automatic = false) }
        app.server.arrived.receive()
        val test = async(start = CoroutineStart.UNDISPATCHED) { app.sync.test() }
        app.sync.removeServer()
        // The held list is still not answered.
        assertEquals("no failure is told", emptyList<Any>(), pass.await())
        assertNull(test.await())
        app.server.held = null
        app.server.add()
        assertEquals(
            CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE),
            app.connect(address = "${CliProxyTestApp.ADDRESS}/other"),
        )
        assertEquals(1, app.repository.accounts().size)
    }

    @Test fun `a refresh goes on with the direct accounts when a hanging server is removed`() = run { app ->
        val own = app.signIn()
        app.connect()
        app.server.held = ScriptedServer.LIST
        val refresh = async(start = CoroutineStart.UNDISPATCHED) { app.fullSync().all { } }
        app.server.arrived.receive()
        app.sync.removeServer()
        val outcome = refresh.await().single()
        assertEquals(own.localId, outcome.accountId)
        assertTrue(outcome.success)
        assertEquals(1, app.repository.snapshot(own.localId)!!.windows.size)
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
        val caller = Thread.currentThread()
        app.connect()
        assertNotEquals("parse the profile away from the settings caller", caller, checkNotNull(app.direct.profileThread))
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
        val published = CompletableDeferred<Boolean>()
        val publications = AtomicInteger()
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            app.fullSync().all {
                publications.incrementAndGet()
                published.complete(app.repository.snapshot(own.localId) != null)
            }
        }
        app.server.arrived.receive()
        assertTrue("published with the direct reading", published.await())
        assertFalse(refresh.isCompleted)

        app.server.releaseAll()
        assertTrue(refresh.await().single { it.accountId == own.localId }.success)
        assertEquals("the caller publishes the rest", 1, publications.get())
    }

    private fun CliProxyTestApp.fullSync() = FullSync(
        repository, engine,
        CreditSyncEngine(CreditRepository(db.creditDao()), MemoryCredentialStore(), CreditRegistry(scriptedHttp(200 to "{}"))),
        sync,
    )

    @Test fun `without a server only the caller publishes`() = run { app ->
        val own = app.signIn()
        // The server part waits for this lock before it looks for a leftover key, so it is still
        // running when the direct accounts are read.
        val gate = CompletableDeferred<Unit>()
        val holding = launch(start = CoroutineStart.UNDISPATCHED) { app.rows.exclusively { gate.await() } }
        // Both parts read the state once, or something is published.
        val decided = CompletableDeferred<Unit>()
        val reads = AtomicInteger()
        app.storage.onRead = { if (reads.incrementAndGet() == 2) decided.complete(Unit) }
        val publications = AtomicInteger()
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            app.fullSync().all {
                publications.incrementAndGet()
                decided.complete(Unit)
            }
        }
        try {
            decided.await()
        } finally {
            gate.complete(Unit)
        }
        holding.join()
        assertTrue(refresh.await().single { it.accountId == own.localId }.success)
        assertEquals(0, publications.get())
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

    @Test fun `a key that cannot be read right now is not lost with a failed save`() = run { app ->
        app.connect()
        val key = app.credentials.items.toMap()
        val before = app.store.read()
        app.credentials.loadFailure = IllegalStateException("locked")
        app.storage.writeFailure = IOException("no storage")
        assertEquals(CliProxyConnectResult.StorageFailed, app.connect("other"))
        assertEquals("the key of the server that stays", key, app.credentials.items)
        app.storage.writeFailure = null
        assertEquals("nothing is written", CliProxyConnectResult.StorageFailed, app.connect("other"))
        assertEquals(key, app.credentials.items)
        assertEquals(before, app.store.read())

        app.credentials.loadFailure = null
        app.credentials.unreadable = true
        assertEquals("one that can never be decrypted is replaced",
            CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE), app.connect("other"))
        assertEquals("other", app.credentials.items.getValue(CliProxySync.KEY_REFERENCE).accessToken)
    }

    @Test fun `a refresh of one account that was not read says what the pass ended with`() = run { app ->
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.listAnswer = MockResponse().setBody("""{"files":[],"has_more":true}""")
        val incomplete = app.sync.syncAccount(id)
        assertEquals(CliProxyMessage.INCOMPLETE.sentence, incomplete.message)
        assertEquals("told as a failure of the server", CliProxySync.SERVER_ID, incomplete.accountId)

        app.server.listAnswer = null
        app.server.files = listOf(app.server.entry("c", email = null))
        val kept = app.sync.syncAccount(id)
        assertEquals(id, kept.accountId)
        assertNull("the list was complete, so there is nothing to tell", kept.message)
        assertEquals(1, app.repository.accounts().size)
    }

    @Test fun `whatever changes accounts outside a refresh is published`() = run { app ->
        app.server.add()
        app.connect()
        assertEquals("connecting", 1, app.published.get())
        app.server.files = emptyList()
        app.sync.test()
        assertEquals("a test that hid an account", 2, app.published.get())
        app.sync.removeServer()
        assertEquals("removing the server", 3, app.published.get())
    }

    @Test fun `a key stays while the stored server cannot be decoded`() = run { app ->
        app.credentials.save(CliProxySync.KEY_REFERENCE, OAuthCredentials("synthetic", null, null, null))
        app.storage.edit { it[stringPreferencesKey("document")] = "{" }
        app.pass()
        assertEquals(setOf(CliProxySync.KEY_REFERENCE), app.credentials.items.keys)
    }

    @Test fun `a held pass fails only when the user asked for it`() = run { app ->
        app.connect()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        app.pass()
        assertEquals("automatic", emptyList<Any>(), app.sync.sync(automatic = true))
        assertEquals("manual", CliProxyMessage.KEY_REJECTED.sentence, app.sync.sync(automatic = false).single().message)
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

    private suspend fun CliProxyTestApp.isDue() = sync.isDue(repository.accountUsageOnce(), 30, now)

    @Test fun `an account whose first reading was cancelled is due`() = run { app ->
        app.server.add()
        app.server.held = ProviderEndpoints.Claude.USAGE_URL
        val connecting = launch(start = CoroutineStart.UNDISPATCHED) { app.connect() }
        app.server.arrived.receive()
        connecting.cancelAndJoin()
        assertNull(app.repository.accountUsageOnce().single().snapshot)
        assertTrue("never read", app.isDue())

        app.server.listAnswer = MockResponse().setResponseCode(500)
        app.pass()
        assertFalse("the server stopped the last pass", app.isDue())
        app.now += 30 * 60_000L
        assertTrue("an interval later", app.isDue())
    }

    @Test fun `a refresh of one account does not make the others look read`() = run { app ->
        app.server.add("a")
        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.connect()
        app.now += 31 * 60_000L
        app.sync.syncAccount(app.repository.accounts().first().localId)
        assertTrue("the other one is old", app.isDue())
        app.pass()
        assertFalse("both were read", app.isDue())
    }

    @Test fun `an account no pass can read causes one pass per interval`() = run { app ->
        app.server.add()
        app.connect()
        app.server.files = listOf(app.server.entry("c", email = null))
        app.now += 31 * 60_000L
        app.pass()
        assertEquals("kept", 1, app.repository.accounts().size)
        assertFalse(app.isDue())
        app.now += 30 * 60_000L
        assertTrue(app.isDue())
    }

    @Test fun `a server that keeps failing causes one pass per interval`() = run { app ->
        app.server.add()
        app.connect()
        app.server.listAnswer = MockResponse().setResponseCode(500)
        app.now += 30 * 60_000L
        repeat(2) {
            assertTrue(app.isDue())
            app.pass()
            assertFalse("just tried", app.isDue())
            app.now += 29 * 60_000L
            assertFalse("within the interval", app.isDue())
            app.now += 60_000L
        }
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
            accountsManuallyOrdered = false,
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

    private fun CliProxyTestApp.usageReads() = server.calls.count { it.second == ProviderEndpoints.Claude.USAGE_URL }

    @Test fun `the usage of a replaced file never lands in the history of the old account`() = run { app ->
        app.server.tier = "default_claude_pro"
        app.server.add(writtenAt = "one")
        app.connect()
        val old = app.repository.accounts().single()
        val plan = checkNotNull(old.plan)
        val history = app.repository.history(old.localId)
        val windows = app.repository.snapshot(old.localId)!!.windows
        val reads = app.usageReads()

        // Another organization's sign-in is stored under the same name, and nobody can say so yet.
        app.server.tier = "default_claude_max_5x"
        app.server.files = listOf(app.server.entry("a", writtenAt = "two"))
        app.server.identities.clear()
        app.server.usedPercent = 77
        app.pass()
        assertEquals("nothing is added or hidden", listOf(old.localId), app.repository.accounts().map { it.localId })
        assertEquals("the plan can be that of the other account", plan, app.repository.accounts().single().plan)
        assertEquals("no usage is read", reads, app.usageReads())
        assertEquals(history, app.repository.history(old.localId))
        val reading = app.repository.snapshot(old.localId)!!
        assertEquals("the failure of the identity request", "Provider is having trouble (500)", reading.errorMessage)
        assertEquals(windows, reading.windows)

        app.server.identities["index-a"] = "uuid-one" to "org-two"
        app.pass()
        val new = app.repository.accounts().single()
        assertNotEquals(old.localId, new.localId)
        assertEquals("org-two", new.attributes["workspace"])
        assertNotEquals(plan, new.plan)
        assertEquals(23.0, app.repository.snapshot(new.localId)!!.windows.single().remainingPercent!!, 0.0)
        assertEquals("the old history stays its own", history, app.repository.history(old.localId))
        assertTrue(app.repository.allAccounts().single { it.localId == old.localId }.isCliProxyHidden)
    }

    @Test fun `an Antigravity account without a project says so until the server knows one`() = run { app ->
        app.server.type = "antigravity"
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        fun quotaReads() = app.server.calls.count { it.second in ProviderEndpoints.Antigravity.QUOTA_URLS }
        val reading = app.repository.snapshot(id)!!
        assertEquals(CliProxyMessage.PROJECT_MISSING.sentence, reading.errorMessage)
        assertEquals("not a sign-in problem", ConnectionStatus.UNKNOWN, reading.connectionStatus)
        assertEquals(0, quotaReads())

        app.server.project = "project-one"
        app.server.files = listOf(app.server.entry("a"))
        app.pass()
        assertEquals(1, app.repository.snapshot(id)!!.windows.size)
        assertNull(app.repository.snapshot(id)!!.errorMessage)
    }

    @Test fun `a refresh of one account stores the sign-in the others need and reads only its own usage`() = run { app ->
        app.server.add("a")
        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.server.add("c", account = "uuid-three", organization = "org-three", email = "cleo@example.test")
        app.connect()
        val (ada, bob) = app.repository.accounts().sortedBy { it.email }
        app.server.files = listOf(
            app.server.entry("a"), app.server.entry("b", needsSignIn = true, email = "bob@example.test"),
            app.server.entry("c", email = "cleo@example.test"),
        )
        val reads = app.usageReads()
        app.now += 60_000
        val outcome = app.sync.syncAccount(ada.localId)
        assertEquals(ada.localId, outcome.accountId)
        assertTrue(outcome.success)
        assertEquals("only the requested account is read", reads + 1, app.usageReads())
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, app.repository.snapshot(bob.localId)!!.connectionStatus)
    }

    @Test fun `a list whose accounts cannot be stored is no success and is tried again`() = run { app ->
        app.server.add("a")
        app.accounts.failNextWrite = true
        assertEquals("connect", CliProxyConnectResult.AccountsNotStored, app.connect())
        assertEquals("the server stays connected", CliProxyTestApp.ADDRESS, app.state().address)
        assertEquals(emptyList<Any>(), app.repository.allAccounts())
        app.pass()
        assertEquals("the next pass", 1, app.repository.accounts().size)

        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        val rows = app.db.accountDao().getAll()
        app.accounts.failNextWrite = true
        assertEquals("test", CliProxyConnectResult.AccountsNotStored, app.sync.test())
        for (automatic in listOf(false, true)) {
            app.accounts.failNextWrite = true
            val outcome = app.sync.sync(automatic).single()
            assertFalse("automatic $automatic", outcome.success)
            assertEquals(CLIPROXY_ACCOUNTS_NOT_STORED, outcome.message)
            assertTrue(outcome.accountsNotStored)
        }
        app.storage.writeFailure = IOException("no storage")
        assertEquals("the state stored with them", CliProxyConnectResult.AccountsNotStored, app.sync.test())
        app.storage.writeFailure = null
        assertEquals("the accounts stay as they are", rows, app.db.accountDao().getAll())

        app.pass()
        assertTrue(app.sync.removeAccount(app.repository.accounts().first { it.email == "bob@example.test" }.localId))
        app.accounts.failNextWrite = true
        val removed = app.state().accounts.single { it.status == Status.REMOVED }
        assertEquals("restore", CliProxyConnectResult.AccountsNotStored, app.sync.restoreAccount(removed.id))
        app.pass()
        assertEquals(2, app.repository.accounts().size)
    }

    @Test fun `two organizations of one address are told apart in settings, also after a removal`() = run { app ->
        app.server.add("a", organization = "org-4f2a")
        app.connect()
        assertEquals("nothing to tell apart", listOf(null), app.state().accounts.map { it.suffix })
        app.server.add("b", organization = "org-91bc")
        app.pass()
        assertEquals(setOf("…4f2a", "…91bc"), app.state().accounts.mapTo(HashSet()) { it.suffix })
        app.sync.removeAccount(app.repository.accounts().first { it.attributes["workspace"] == "org-91bc" }.localId)
        assertEquals(
            mapOf(Status.SYNCED to "…4f2a", Status.REMOVED to "…91bc"),
            app.state().accounts.associate { it.status to it.suffix },
        )
    }

    /** An older direct account of org-one, which has no stored organization. */
    private suspend fun CliProxyTestApp.olderDirect(): String {
        direct.profile = ProviderProfile("uuid-one", "ada@example.test", null, "Pro", mapOf("workspace" to "org-one"))
        return signIn(organization = null).localId
    }

    @Test fun `an older direct account does not take its other organization`() = run { app ->
        val own = app.olderDirect()
        app.server.add("b", organization = "org-two")
        app.connect()
        val (synced, direct) = app.repository.allAccounts().partition { it.isCliProxy }
        assertEquals("org-two", synced.single().attributes["workspace"])
        assertEquals(own, direct.single().localId)
        assertEquals("org-one", direct.single().attributes["workspace"])
        app.pass()
        assertEquals("the organization is read once", 1, app.direct.profileReads.get())
        assertEquals(2, app.repository.accounts().size)
    }

    @Test fun `an older direct account stays the only entry of its own organization`() = run { app ->
        val own = app.olderDirect()
        app.server.add("a", organization = "org-one")
        app.connect()
        val account = app.repository.allAccounts().single()
        assertEquals(own, account.localId)
        assertEquals("org-one", account.attributes["workspace"])
        assertEquals(listOf(Status.DIRECT), app.statuses())
    }

    @Test fun `an older direct account whose organization cannot be read stays one entry`() = run { app ->
        val own = app.olderDirect()
        app.direct.profileFailure = ProviderException.Offline()
        app.server.add("b", organization = "org-two")
        app.connect()
        assertEquals("it was asked for", 1, app.direct.profileReads.get())
        assertEquals(own, app.repository.allAccounts().single().localId)
        assertEquals(listOf(Status.DIRECT), app.statuses())
    }

    @Test fun `a refresh of one direct account brings the accounts of the server without reading them`() = run { app ->
        val own = app.signIn()
        app.connect()
        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.server.add("c", account = "uuid-three", organization = "org-three", needsSignIn = true, email = "cleo@example.test")
        val outcome = app.fullSync().account(own.localId) { }
        assertEquals(own.localId, outcome.accountId)
        assertTrue(outcome.success)
        val synced = app.repository.accounts().filter { it.isCliProxy }.associateBy { it.email }
        assertEquals(setOf("bob@example.test", "cleo@example.test"), synced.keys)
        assertEquals("no usage is read", 0, app.usageReads())
        assertNull(app.repository.snapshot(synced.getValue("bob@example.test").localId))
        assertEquals(
            ConnectionStatus.RECONNECT_REQUIRED,
            app.repository.snapshot(synced.getValue("cleo@example.test").localId)!!.connectionStatus,
        )
    }

    @Test fun `a refresh of one direct account does not wait for a server that hangs`() = run { app ->
        val own = app.signIn()
        app.connect()
        app.server.held = ScriptedServer.LIST
        val published = CompletableDeferred<Boolean>()
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            app.fullSync().account(own.localId) { published.complete(app.repository.snapshot(own.localId) != null) }
        }
        app.server.arrived.receive()
        assertTrue("published with the reading", published.await())
        assertFalse(refresh.isCompleted)
        app.server.releaseAll()
        assertEquals(own.localId, refresh.await().accountId)
    }

    @Test fun `a refresh of one direct account sends a rejected key once and tells it only after a good reading`() = run { app ->
        val own = app.signIn()
        app.connect()
        val before = app.server.lists.get()
        app.server.listAnswer = MockResponse().setResponseCode(401)
        repeat(2) {
            val outcome = app.fullSync().account(own.localId) { }
            assertEquals(CliProxySync.SERVER_ID, outcome.accountId)
            assertEquals(CliProxyMessage.KEY_REJECTED.sentence, outcome.message)
        }
        assertEquals("list requests", before + 1, app.server.lists.get())
        assertEquals("the account was read", 1, app.repository.snapshot(own.localId)!!.windows.size)

        app.direct.expired = true
        assertEquals("its own failure counts first", own.localId, app.fullSync().account(own.localId) { }.accountId)
    }

    @Test fun `without a server a refresh of one account waits for nothing and publishes nothing itself`() = run { app ->
        val own = app.signIn()
        val publications = AtomicInteger()
        // Any work for the server would wait for this lock.
        app.rows.exclusively {
            assertTrue(app.fullSync().account(own.localId) { publications.incrementAndGet() }.success)
        }
        assertEquals(0, publications.get())
        assertEquals(0, app.server.lists.get())
    }

    @Test fun `a replaced Claude file whose profile names no organization is not read`() = run { app ->
        app.server.add(writtenAt = "one")
        app.connect()
        val old = app.repository.accounts().single()
        val history = app.repository.history(old.localId)
        val reads = app.usageReads()

        app.server.files = listOf(app.server.entry("a", writtenAt = "two"))
        // An empty organization counts as missing.
        app.server.identities["index-a"] = "uuid-one" to ""
        app.server.usedPercent = 77
        app.pass()
        assertEquals("no usage is read", reads, app.usageReads())
        assertEquals(listOf(old.localId), app.repository.accounts().map { it.localId })
        assertEquals(history, app.repository.history(old.localId))
        assertEquals("Unexpected response from provider", app.repository.snapshot(old.localId)!!.errorMessage)

        app.server.identities["index-a"] = "uuid-one" to "org-two"
        app.pass()
        val new = app.repository.accounts().single()
        assertNotEquals("another organization", old.localId, new.localId)
        assertEquals(history, app.repository.history(old.localId))
    }

    @Test fun `an identity failure is stored during a pause and leaves its deadline`() = run { app ->
        app.server.add(writtenAt = "one")
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.usageAnswer = app.server.delivered(429, "")
        app.pass()
        val paused = app.repository.snapshot(id)!!
        assertEquals(RATE_LIMITED_PAUSE_MESSAGE, paused.errorMessage)
        val deadline = checkNotNull(app.repository.backgroundNotBefore(id))
        val reads = app.usageReads()

        app.server.files = listOf(app.server.entry("a", writtenAt = "two"))
        val answers = listOf(
            app.server.delivered(500, "") to "Provider is having trouble (500)",
            app.server.delivered(429, "") to RATE_LIMITED_PAUSE_MESSAGE,
        )
        for ((answer, message) in answers) {
            app.server.identityAnswer = answer
            app.now += 60_000
            app.sync.sync(automatic = true)
            val reading = app.repository.snapshot(id)!!
            assertEquals(message, reading.errorMessage)
            assertEquals(message, app.now, reading.lastAttemptAt)
            assertEquals(message, paused.windows, reading.windows)
            assertEquals("$message: deadline", deadline, app.repository.backgroundNotBefore(id))
        }
        assertEquals("no usage is read", reads, app.usageReads())
    }

    @Test fun `a missing Google project is told during a pause`() = run { app ->
        app.server.type = "antigravity"
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        val deadline = app.now + 3_600_000
        app.repository.saveFailure(id, RATE_LIMITED_PAUSE_MESSAGE, app.now, backgroundNotBefore = deadline)
        app.now += 60_000
        app.sync.sync(automatic = true)
        assertEquals(CliProxyMessage.PROJECT_MISSING.sentence, app.repository.snapshot(id)!!.errorMessage)
        assertEquals(deadline, app.repository.backgroundNotBefore(id))
    }

    @Test fun `a profile without an account id still names the organization of its address`() = run { app ->
        app.signIn(organization = null)
        app.direct.profile = ProviderProfile("Ada@Example.test", "Ada@Example.test", null, "Pro", mapOf("workspace" to "org-one"))
        app.server.add("b", organization = "org-two")
        app.connect()
        assertEquals(setOf("org-one", "org-two"), app.repository.accounts().mapTo(HashSet()) { it.attributes["workspace"] })
        app.pass()
        assertEquals("it is not read again", 1, app.direct.profileReads.get())
        assertEquals(2, app.repository.accounts().size)
    }

    @Test fun `a profile of another address says nothing about the account`() = run { app ->
        val own = app.signIn(organization = null)
        app.direct.profile = ProviderProfile("eve@example.test", "eve@example.test", null, "Pro", mapOf("workspace" to "org-one"))
        app.server.add("b", organization = "org-two")
        app.connect()
        assertEquals(1, app.direct.profileReads.get())
        assertEquals(listOf(own), app.repository.allAccounts())
    }

    @Test fun `refreshing one account takes back the sign-in another one no longer needs`() = run { app ->
        app.server.add("a")
        app.server.add("b", account = "uuid-two", organization = "org-two", email = "bob@example.test")
        app.connect()
        val (ada, bob) = app.repository.accounts().sortedBy { it.email }
        val files = app.server.files
        app.server.files = listOf(files[0], app.server.entry("b", needsSignIn = true, email = "bob@example.test"))
        app.pass()
        val needed = app.repository.snapshot(bob.localId)!!
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, needed.connectionStatus)
        assertEquals(1, needed.windows.size)

        app.server.files = files
        app.now += 60_000
        app.sync.syncAccount(ada.localId)
        assertEquals(
            "only the hint goes",
            needed.copy(connectionStatus = ConnectionStatus.UNKNOWN, errorMessage = null), app.repository.snapshot(bob.localId),
        )
        assertEquals(listOf(Status.SYNCED, Status.SYNCED), app.statuses())
    }

    @Test fun `an automatic pass during a pause takes back a sign-in that is no longer needed`() = run { app ->
        app.server.add()
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.usageAnswer = app.server.delivered(429, "")
        app.pass()
        val deadline = checkNotNull(app.repository.backgroundNotBefore(id))
        app.server.files = listOf(app.server.entry("a", needsSignIn = true))
        app.pass()
        val needed = app.repository.snapshot(id)!!
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, needed.connectionStatus)
        val reads = app.usageReads()

        app.server.files = listOf(app.server.entry("a"))
        app.now += 60_000
        app.sync.sync(automatic = true)
        assertEquals("the pause holds", reads, app.usageReads())
        assertEquals(needed.copy(connectionStatus = ConnectionStatus.UNKNOWN, errorMessage = null), app.repository.snapshot(id))
        assertEquals(deadline, app.repository.backgroundNotBefore(id))
    }

    @Test fun `a file that is not confirmed does not take a needed sign-in back`() = run { app ->
        app.server.add(writtenAt = "one")
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.files = listOf(app.server.entry("a", needsSignIn = true, writtenAt = "one"))
        app.pass()
        app.server.files = listOf(app.server.entry("a", writtenAt = "two"))
        app.server.identityAnswer = app.server.delivered(500, "")
        app.pass()
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, app.repository.snapshot(id)!!.connectionStatus)
        assertEquals("settings say the same", listOf(Status.NEEDS_SIGN_IN), app.statuses())

        app.server.identityAnswer = null
        app.pass()
        assertEquals(ConnectionStatus.CONNECTED, app.repository.snapshot(id)!!.connectionStatus)
        assertEquals(listOf(Status.SYNCED), app.statuses())
    }

    @Test fun `a file nobody could identify does not take a needed sign-in back`() = run { app ->
        app.server.add(needsSignIn = true)
        val identity = app.server.identities.getValue("index-a")
        app.server.identities.clear()
        app.connect()
        val id = app.repository.accounts().single().localId
        assertTrue("nothing is remembered", app.store.read().remembered.isEmpty())

        app.server.files = listOf(app.server.entry("a"))
        app.server.usageAnswer = app.server.delivered(500, "")
        app.pass()
        assertEquals("the file is still its own", listOf(id), app.repository.accounts().map { it.localId })
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, app.repository.snapshot(id)!!.connectionStatus)
        assertEquals("settings say the same", listOf(Status.NEEDS_SIGN_IN), app.statuses())

        app.server.usageAnswer = null
        app.pass()
        assertEquals("a reading decides", ConnectionStatus.CONNECTED, app.repository.snapshot(id)!!.connectionStatus)
        app.server.identities["index-a"] = identity
        app.pass()
        assertEquals("identified", listOf(Status.SYNCED), app.statuses())
    }

    @Test fun `a needed sign-in is still known when a hidden account comes back unidentified`() = run { app ->
        app.server.add(needsSignIn = true)
        val identity = app.server.identities.getValue("index-a")
        app.server.identities.clear()
        app.connect()
        val id = app.repository.accounts().single().localId

        app.server.files = listOf(app.server.entry("a", disabled = true, needsSignIn = true))
        app.pass()
        assertEquals(listOf(Status.HIDDEN), app.statuses())

        app.server.files = listOf(app.server.entry("a"))
        app.server.usageAnswer = app.server.delivered(500, "")
        app.pass()
        assertEquals("the same account is back", listOf(id), app.repository.accounts().map { it.localId })
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, app.repository.snapshot(id)!!.connectionStatus)
        assertEquals("settings say the same", listOf(Status.NEEDS_SIGN_IN), app.statuses())

        app.server.identities["index-a"] = identity
        app.pass()
        assertEquals("identified", listOf(Status.SYNCED), app.statuses())
    }

    @Test fun `a refused identity request says nothing about the sign-in`() = run { app ->
        app.server.add(writtenAt = "one")
        app.connect()
        val id = app.repository.accounts().single().localId
        app.server.files = listOf(app.server.entry("a", needsSignIn = true, writtenAt = "one"))
        app.pass()
        app.server.files = listOf(app.server.entry("a", writtenAt = "two"))
        app.server.identityAnswer = app.server.delivered(403, "")
        app.pass()
        val reading = app.repository.snapshot(id)!!
        assertEquals("Access denied for this account", reading.errorMessage)
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED, reading.connectionStatus)
    }
}
