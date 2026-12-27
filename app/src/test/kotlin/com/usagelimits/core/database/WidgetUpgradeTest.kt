package com.usagelimits.core.database

import android.app.Application
import android.database.sqlite.SQLiteDatabase
import androidx.test.core.app.ApplicationProvider
import java.io.File
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
@org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.LEGACY)
class WidgetUpgradeTest {
    @Test fun `a widget on version 12 loses its conflicting mode but keeps every other setting`() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Application>()
        context.deleteDatabase("usage_limits.db")
        val file = context.getDatabasePath("usage_limits.db")
        file.parentFile!!.mkdirs()
        val schema = JSONObject(File("schemas/com.usagelimits.core.database.UsageLimitsDatabase/12.json").readText()).getJSONObject("database")
        SQLiteDatabase.openOrCreateDatabase(file, null).use { db ->
            val entities = schema.getJSONArray("entities")
            for (i in 0 until entities.length()) {
                val table = entities.getJSONObject(i)
                val name = table.getString("tableName")
                db.execSQL(table.getString("createSql").replace("\${TABLE_NAME}", name))
                val indices = table.getJSONArray("indices")
                for (j in 0 until indices.length()) db.execSQL(indices.getJSONObject(j).getString("createSql").replace("\${TABLE_NAME}", name))
            }
            val setup = schema.getJSONArray("setupQueries")
            for (i in 0 until setup.length()) db.execSQL(setup.getString(i))
            db.execSQL("INSERT INTO accounts(localId, provider, externalAccountId, credentialReference, createdAt, attributesJson, sortOrder) VALUES('kept', 'codex', 'external', 'test-only', 1, '{}', 0)")
            db.execSQL(
                "INSERT INTO widget_configs(appWidgetId, scope, accountId, provider, updatedAt, transparent, " +
                    "customAccountIdsJson, layoutMetricsJson, backgroundArgb, backgroundOpacity, textTone, percentDisplay) " +
                    "VALUES(33, 'CUSTOM', 'kept', 'codex', 987654321, 1, '[\"second\",\"kept\"]', " +
                    "'{\"pw\":73,\"ph\":81,\"lw\":97,\"lh\":61}', -16711936, 65, 'LIGHT', 'USED')",
            )
            db.version = 12
        }
        val upgraded = UsageLimitsDatabase.build(context)
        try {
            val config = upgraded.widgetConfigDao().get(33)!!
            assertEquals(33, config.appWidgetId)
            assertEquals("CUSTOM", config.scope)
            assertEquals("kept", config.accountId)
            assertEquals("codex", config.provider)
            assertEquals(987654321L, config.updatedAt)
            assertTrue(config.transparent)
            assertEquals("[\"second\",\"kept\"]", config.customAccountIdsJson)
            assertEquals("{\"pw\":73,\"ph\":81,\"lw\":97,\"lh\":61}", config.layoutMetricsJson)
            assertEquals(-16711936, config.backgroundArgb)
            assertEquals(65, config.backgroundOpacity)
            assertEquals("LIGHT", config.textTone)
            upgraded.openHelper.readableDatabase.query("PRAGMA table_info(widget_configs)").use { columns ->
                val name = columns.getColumnIndexOrThrow("name")
                while (columns.moveToNext()) assertNotEquals("percentDisplay", columns.getString(name))
            }
        } finally { upgraded.close(); context.deleteDatabase("usage_limits.db") }
    }
}
