package com.usagelimits.core.database

import android.content.Context
import androidx.room.Database
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.migration.Migration
import androidx.room.withTransaction
import androidx.sqlite.db.SupportSQLiteDatabase

/**
 * Local cache for account metadata, current and historical usage, and widget config.
 *
 * By construction this database holds nothing sensitive: tokens live in the Keystore-backed
 * credential store instead, so a Room export or a debug inspection cannot leak credentials.
 */
@Database(
    entities = [
        AccountEntity::class,
        UsageSnapshotEntity::class,
        NotificationEventEntity::class,
        NotificationStateEntity::class,
        WidgetConfigEntity::class,
        CreditAccountEntity::class,
        CreditSnapshotEntity::class,
        UsageSampleEntity::class,
    ],
    version = 16,
    exportSchema = true,
)
abstract class UsageLimitsDatabase : RoomDatabase() {

    abstract fun accountDao(): AccountDao
    abstract fun usageSnapshotDao(): UsageSnapshotDao
    abstract fun widgetConfigDao(): WidgetConfigDao

    abstract fun notificationDao(): NotificationDao

    abstract fun creditDao(): CreditDao

    companion object {
        private const val DATABASE_NAME = "usage_limits.db"

        // Version 9 is the oldest a release has written.
        private val MIGRATION_9_10 = object : Migration(9, 10) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE usage_snapshots ADD COLUMN lastAttemptAt INTEGER")
            }
        }

        /**
         * The Credit Viewer's two tables. Purely additive and empty, so nothing a user already
         * has can change: no existing table is touched.
         */
        private val MIGRATION_10_11 = object : Migration(10, 11) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL(
                    "CREATE TABLE IF NOT EXISTS `credit_accounts` (`id` TEXT NOT NULL, `provider` TEXT NOT NULL, " +
                        "`label` TEXT NOT NULL, `credentialReference` TEXT NOT NULL, `attributesJson` TEXT NOT NULL, " +
                        "`sortOrder` INTEGER NOT NULL, `createdAt` INTEGER NOT NULL, PRIMARY KEY(`id`))",
                )
                db.execSQL(
                    "CREATE TABLE IF NOT EXISTS `credit_snapshots` (`accountId` TEXT NOT NULL, " +
                        "`balancesJson` TEXT NOT NULL, `fetchedAt` INTEGER NOT NULL, `lastAttemptAt` INTEGER NOT NULL, " +
                        "`status` TEXT NOT NULL, `error` TEXT, PRIMARY KEY(`accountId`), " +
                        "FOREIGN KEY(`accountId`) REFERENCES `credit_accounts`(`id`) ON UPDATE NO ACTION ON DELETE CASCADE )",
                )
            }
        }

        /**
         * Version 12 allowed a placed widget to keep its own choice of showing percentages as
         * left or used. Version 13 removed this choice.
         *
         * The column was nullable with no default, matching the entity: null meant "follow the
         * app setting", so every widget already on a home screen kept tracking it rather than
         * being pinned.
         */
        private val MIGRATION_11_12 = object : Migration(11, 12) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE widget_configs ADD COLUMN percentDisplay TEXT")
            }
        }

        /** Every widget follows the app mode; recreate the table for SQLite on minSdk 26. */
        private val MIGRATION_12_13 = object : Migration(12, 13) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL(
                    """
                    CREATE TABLE widget_configs_new (
                        appWidgetId INTEGER NOT NULL,
                        scope TEXT NOT NULL,
                        accountId TEXT,
                        provider TEXT,
                        updatedAt INTEGER NOT NULL,
                        transparent INTEGER NOT NULL DEFAULT 0,
                        customAccountIdsJson TEXT NOT NULL DEFAULT '[]',
                        layoutMetricsJson TEXT NOT NULL DEFAULT '{}',
                        backgroundArgb INTEGER NOT NULL DEFAULT -15790322,
                        backgroundOpacity INTEGER NOT NULL DEFAULT 100,
                        textTone TEXT NOT NULL DEFAULT 'AUTO',
                        PRIMARY KEY(appWidgetId)
                    )
                    """.trimIndent(),
                )
                db.execSQL(
                    """
                    INSERT INTO widget_configs_new (
                        appWidgetId, scope, accountId, provider, updatedAt, transparent,
                        customAccountIdsJson, layoutMetricsJson, backgroundArgb, backgroundOpacity, textTone
                    )
                    SELECT appWidgetId, scope, accountId, provider, updatedAt, transparent,
                        customAccountIdsJson, layoutMetricsJson, backgroundArgb, backgroundOpacity, textTone
                    FROM widget_configs
                    """.trimIndent(),
                )
                db.execSQL("DROP TABLE widget_configs")
                db.execSQL("ALTER TABLE widget_configs_new RENAME TO widget_configs")
            }
        }

        private val MIGRATION_13_14 = object : Migration(13, 14) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE usage_snapshots ADD COLUMN backgroundNotBefore INTEGER")
                db.execSQL("ALTER TABLE credit_snapshots ADD COLUMN backgroundNotBefore INTEGER")
            }
        }

        private val MIGRATION_14_15 = object : Migration(14, 15) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE accounts ADD COLUMN pendingResetConfirmationAt INTEGER")
            }
        }

        /** Start empty: a legacy snapshot can contain windows retained from an older read. */
        private val MIGRATION_15_16 = object : Migration(15, 16) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS usage_samples (
                        accountId TEXT NOT NULL,
                        fetchedAt INTEGER NOT NULL,
                        windowId TEXT NOT NULL,
                        resetAt INTEGER,
                        usedPercent REAL NOT NULL,
                        PRIMARY KEY(accountId, fetchedAt, windowId),
                        FOREIGN KEY(accountId) REFERENCES accounts(localId)
                            ON UPDATE NO ACTION ON DELETE CASCADE
                    )
                    """.trimIndent(),
                )
            }
        }

        fun build(context: Context): UsageLimitsDatabase =
            Room.databaseBuilder(
                context.applicationContext,
                UsageLimitsDatabase::class.java,
                DATABASE_NAME,
            ).addMigrations(
                MIGRATION_9_10,
                MIGRATION_10_11,
                MIGRATION_11_12,
                MIGRATION_12_13,
                MIGRATION_13_14,
                MIGRATION_14_15,
                MIGRATION_15_16,
            ).build()
    }
}

/**
 * The real transaction scope, backed by Room.
 *
 * `withTransaction` serialises against every other write on this database, which is what makes
 * the repository's read-then-write pairs atomic: a delete issued while a sync is mid-pair runs
 * as its own transaction and cannot interleave inside this one.
 */
class RoomTransactionRunner(private val database: UsageLimitsDatabase) : TransactionRunner {
    override suspend fun <T> inTransaction(block: suspend () -> T): T =
        database.withTransaction { block() }
}
