package com.usagelimits.core.cliproxy

import android.app.Application
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.AccountDao
import com.usagelimits.core.database.AccountEntity
import com.usagelimits.core.database.RoomTransactionRunner
import com.usagelimits.core.database.UsageLimitsDatabase
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.UsageResult
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.RecordedRequest
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/** The storage, sync and sign-in of the app against a scripted CLIProxyAPI server. */
internal class CliProxyTestApp(val folder: File) : Closeable {
    val context: Application = ApplicationProvider.getApplicationContext()
    private val job = SupervisorJob()

    @Volatile
    var now = 1_800_000_000_000L

    val db = Room.inMemoryDatabaseBuilder(context, UsageLimitsDatabase::class.java).build()
    val transactions = RoomTransactionRunner(db)
    val accounts = TestAccounts(db.accountDao())
    val repository = UsageRepository(
        accounts, db.usageSnapshotDao(), transactions = transactions, nowMs = { now },
    )
    val settings = SettingsStore(preferences("settings"))
    val storage = TestPreferences(preferences("server"))
    val store = CliProxyStore(storage)
    val credentials = TestCredentials()
    val direct = DirectClaude()
    val engine = SyncEngine(repository, credentials, ProviderRegistry(mapOf(ProviderId.CLAUDE to direct)), { now })
    val rows = CliProxyRows(repository, credentials)
    val signIn = DirectSignIn(
        repository, credentials, rows, transactions, db.widgetConfigDao(), settings::replaceAccounts, { now },
    )
    val server = ScriptedServer()
    private val proxy = CliProxyTestServer().also { it.server.dispatcher = server }
    val published = AtomicInteger()

    /** Runs the deletion of synced accounts, as the app's notifications do. */
    @Volatile
    var removing: suspend (Set<String>, suspend () -> Boolean) -> Boolean = { _, delete -> delete() }
    val sync = newSync()

    /** What the app builds at its start. A second one is the app after a restart. */
    fun newSync(store: CliProxyStore = this.store, onClient: () -> Unit = {}) = CliProxySync(
        store, credentials, repository, rows, transactions, engine,
        forgetAccounts = settings::forgetAccounts,
        removeWithNotifications = { ids, delete -> removing(ids, delete) },
        publish = { published.incrementAndGet() },
        nowMs = { now },
        newClient = { address, key, maySend, report ->
            onClient()
            proxy.client(key, maySend, report, address.base)
        },
    )

    private fun preferences(name: String) =
        PreferenceDataStoreFactory.create(scope = CoroutineScope(job + Dispatchers.IO)) {
            File(folder, "$name.preferences_pb")
        }

    suspend fun connect(key: String = CliProxyTestServer.KEY, address: String = ADDRESS) = sync.connect(address, key)

    /** A minute later, so that a new reading is a new point of the history. */
    suspend fun pass() = sync.also { now += 60_000 }.sync(automatic = false)

    suspend fun state() = sync.state.first()

    suspend fun signIn(
        account: String = "uuid-one", organization: String? = "org-one", email: String = "ada@example.test",
    ): ProviderAccount = signIn.store(
        ProviderId.CLAUDE,
        ProviderProfile(account, email, null, "Pro", organization?.let { mapOf("workspace" to it) }.orEmpty()),
        OAuthCredentials("direct-token", null, null, null),
    )

    override fun close() {
        server.releaseAll()
        proxy.close()
        runBlocking { job.cancelAndJoin() }
        db.close()
    }

    companion object {
        const val ADDRESS = "https://proxy.example.test"
    }
}

/** The account table, whose next write can fail. */
internal class TestAccounts(private val table: AccountDao) : AccountDao by table {
    @Volatile
    var failNextWrite = false

    override suspend fun upsert(account: AccountEntity) {
        if (failNextWrite) {
            failNextWrite = false
            throw IOException("no storage")
        }
        table.upsert(account)
    }
}

/** The state file of the server, which can fail and tells when it is written. */
internal class TestPreferences(private val file: DataStore<Preferences>) : DataStore<Preferences> {
    @Volatile
    var readFailure: Exception? = null

    @Volatile
    var writeFailure: Exception? = null

    /** Runs at the start of every read. */
    @Volatile
    var onRead: () -> Unit = {}

    /** Runs once, before the next write. */
    @Volatile
    var beforeWrite: (suspend () -> Unit)? = null

    override val data: Flow<Preferences> = flow {
        onRead()
        readFailure?.let { throw it }
        emitAll(file.data)
    }

    override suspend fun updateData(transform: suspend (t: Preferences) -> Preferences): Preferences {
        beforeWrite?.let {
            beforeWrite = null
            it()
        }
        writeFailure?.let { throw it }
        return file.updateData(transform)
    }
}

/** Preferences in memory. A read never suspends, so what follows it runs at once. */
internal class MemoryPreferences : DataStore<Preferences> {
    private val current = MutableStateFlow(emptyPreferences())
    private val lock = Mutex()
    override val data: Flow<Preferences> = current
    override suspend fun updateData(transform: suspend (t: Preferences) -> Preferences): Preferences =
        lock.withLock { transform(current.value).also { current.value = it } }
}

internal class TestCredentials(private val memory: MemoryCredentialStore = MemoryCredentialStore()) :
    CredentialStore by memory {
    val items get() = memory.items
    val loaded = CopyOnWriteArrayList<String>()

    @Volatile
    var failure: Exception? = null

    /** Entries cannot be read right now. */
    @Volatile
    var loadFailure: Exception? = null

    /** Entries are there but cannot be decrypted. */
    @Volatile
    var unreadable = false

    override suspend fun load(reference: String): OAuthCredentials? {
        loaded += reference
        loadFailure?.let { throw it }
        if (unreadable) return null
        return memory.load(reference)
    }

    override suspend fun save(reference: String, credentials: OAuthCredentials) {
        failure?.let { throw it }
        memory.save(reference, credentials)
    }

    override suspend fun delete(reference: String) {
        failure?.let { throw it }
        memory.delete(reference)
    }
}

/** The provider client of the accounts that are signed in in the app. */
internal class DirectClaude : UsageProvider {
    @Volatile
    var profile = ProviderProfile("uuid-one", "ada@example.test", null, "Pro")

    /** Reading the profile fails. */
    @Volatile
    var profileFailure: Exception? = null
    val profileReads = AtomicInteger()
    var profileThread: Thread? = null

    /** The provider answers every request of the sign-in with 401. */
    @Volatile
    var expired = false

    /** Runs before a usage request is answered. */
    @Volatile
    var beforeUsage: suspend () -> Unit = {}

    override val providerId = ProviderId.CLAUDE
    override suspend fun beginLogin(): LoginChallenge = error("No sign-in here")
    override suspend fun completeLogin(challenge: LoginChallenge, userInput: String?): OAuthCredentials =
        error("No sign-in here")
    override suspend fun refresh(credentials: OAuthCredentials): OAuthCredentials =
        if (expired) throw ProviderException.Unauthorized() else error("Nothing expires here")
    override suspend fun fetchProfile(credentials: OAuthCredentials): ProviderProfile {
        profileThread = Thread.currentThread()
        profileReads.incrementAndGet()
        profileFailure?.let { throw it }
        return profile
    }
    override suspend fun fetchUsage(account: ProviderAccount, credentials: OAuthCredentials): UsageResult {
        beforeUsage()
        if (expired) throw ProviderException.Unauthorized()
        return UsageResult(
            listOf(UsageWindow("direct", "Direct", WindowCategory.WEEKLY, 10.0, 604_800, null, exhausted = false)),
        )
    }
}

/** Answers the list from [files] and every call from [identities] and [usedPercent]. */
internal class ScriptedServer : Dispatcher() {
    @Volatile
    var files: List<JsonObject> = emptyList()

    /** Replaces the list answer. */
    @Volatile
    var listAnswer: MockResponse? = null

    /** Replaces the answer to every usage request. */
    @Volatile
    var usageAnswer: MockResponse? = null

    /** Replaces the answer to every identity request. */
    @Volatile
    var identityAnswer: MockResponse? = null

    /** The type of the entries [entry] makes, and their Google project. */
    @Volatile
    var type = "claude"

    @Volatile
    var project: String? = null

    /** The plan and the Codex workspace the list names. */
    @Volatile
    var tier: String? = null

    @Volatile
    var workspace: String? = null

    /** Account and organization by auth index; without an entry the identity request fails. */
    val identities = ConcurrentHashMap<String, Pair<String, String>>()

    @Volatile
    var usedPercent = 42

    val lists = AtomicInteger()

    /** Auth index and url of every call. */
    val calls = CopyOnWriteArrayList<Pair<String, String>>()

    /** Set to hold every request to this url, or the list for [LIST]. */
    @Volatile
    var held: String? = null
    val arrived = Channel<Unit>(Channel.UNLIMITED)
    private val released = CompletableDeferred<Unit>()

    fun releaseAll() = released.complete(Unit)

    private fun holdIf(name: String) {
        if (name != held) return
        arrived.trySend(Unit)
        runBlocking { released.await() }
    }

    override fun dispatch(request: RecordedRequest): MockResponse {
        if (request.path.orEmpty().endsWith("/credentials")) {
            lists.incrementAndGet()
            val answer = listAnswer
            val body = buildJsonObject { put("files", JsonArray(files)) }.toString()
            holdIf(LIST)
            return answer?.clone() ?: MockResponse().setBody(body)
        }
        val payload = Json.parseToJsonElement(request.body.readUtf8()).jsonObject
        val index = payload.getValue("auth_index").jsonPrimitive.content
        val url = payload.getValue("url").jsonPrimitive.content
        calls += index to url
        holdIf(url)
        if (url == ProviderEndpoints.Claude.USAGE_URL) {
            return usageAnswer?.clone() ?: delivered(200, """{"five_hour":{"utilization":$usedPercent}}""")
        }
        if (url in ProviderEndpoints.Antigravity.QUOTA_URLS) {
            return delivered(
                200, """{"groups":[{"displayName":"Pool","buckets":[{"bucketId":"b","window":"5h","remainingFraction":0.5}]}]}""",
            )
        }
        identityAnswer?.let { return it.clone() }
        val (account, organization) = identities[index] ?: return delivered(500, "")
        if (url == ProviderEndpoints.Antigravity.USERINFO_ENDPOINT) return delivered(200, """{"id":"$account"}""")
        return delivered(200, """{"account":{"uuid":"$account"},"organization":{"uuid":"$organization"}}""")
    }

    fun delivered(status: Int, body: String) = MockResponse().setBody(
        buildJsonObject {
            put("status_code", status)
            putJsonObject("header") {}
            put("body", body)
        }.toString(),
    )

    /** Lists one more Claude credential, whose identity request answers with these ids. */
    fun add(
        id: String = "a", account: String = "uuid-one", organization: String = "org-one", needsSignIn: Boolean = false,
        email: String? = "ada@example.test", writtenAt: String? = null,
    ) {
        identities["index-$id"] = account to organization
        files = files + entry(id, needsSignIn = needsSignIn, email = email, writtenAt = writtenAt)
    }

    fun entry(
        id: String, disabled: Boolean = false, needsSignIn: Boolean = false, email: String? = "ada@example.test",
        writtenAt: String? = null,
    ) = buildJsonObject {
        put("id", id)
        put("auth_index", "index-$id")
        put("type", type)
        project?.let { put("project_id", it) }
        tier?.let { put("rate_limit_tier", it) }
        workspace?.let { putJsonObject("id_token") { put("chatgpt_account_id", it) } }
        writtenAt?.let {
            put("source", "file")
            put("modtime", it)
        }
        put("email", email)
        put("disabled", disabled)
        put("requires_sign_in", needsSignIn)
    }

    companion object {
        const val LIST = "list"
    }
}
