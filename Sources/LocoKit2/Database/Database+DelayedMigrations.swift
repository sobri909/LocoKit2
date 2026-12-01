//
//  Database+DelayedMigrations.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 12/1/25.
//

import Foundation
import GRDB

extension Database {
    public func addDelayedMigrations(to migrator: inout DatabaseMigrator) {
        migrator.registerMigration("Place.source") { db in
            try? db.alter(table: "Place") { table in
                table.add(column: "source", .text).notNull().defaults(to: "LocoKit2").indexed()
            }
        }
        
        migrator.registerMigration("TimelineItemBase_currentItem_index") { db in
            try? db.create(
                index: "TimelineItemBase_on_deleted_disabled_endDate",
                on: "TimelineItemBase",
                columns: ["deleted", "disabled", "endDate"]
            )
        }
        
        migrator.registerMigration("Place.lastVisitDate") { db in
            try? db.alter(table: "Place") { table in
                table.add(column: "lastVisitDate", .datetime)
            }
        }

        migrator.registerMigration("TimelineItemBase_visits_index") { db in
            try? db.create(
                index: "TimelineItemBase_on_isVisit_deleted_disabled_startDate",
                on: "TimelineItemBase",
                columns: ["isVisit", "deleted", "disabled", "startDate"]
            )
        }

        migrator.registerMigration("LocomotionSample.heartRate") { db in
            try? db.alter(table: "LocomotionSample") { table in
                table.add(column: "heartRate", .double)
            }
        }

        migrator.registerMigration("TimelineItemBase.locked") { db in
            try? db.alter(table: "TimelineItemBase") { table in
                table.add(column: "locked", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("disabled_state_auto_sync") { db in
            // drop old constraint triggers (existing beta testers have these from shipped builds)
            try? db.execute(sql: "DROP TRIGGER IF EXISTS LocomotionSample_BEFORE_INSERT_disabled_check")
            try? db.execute(sql: "DROP TRIGGER IF EXISTS LocomotionSample_BEFORE_UPDATE_disabled_check")
            try? db.execute(sql: "DROP TRIGGER IF EXISTS TimelineItemBase_BEFORE_UPDATE_disabled_check")

            // the replacement regime: item→sample cascade + sample-side guards, from the registry
            try? Database.createTriggers(family: .disabledSync, in: db)
        }

        migrator.registerMigration("sample_deleted_item_guard") { db in
            // prevent assigning samples to deleted items
            try? Database.createTriggers(family: .deletedGuards, in: db)
        }

        migrator.registerMigration("orphan_samples_from_deleted_items") { db in
            // BIG-367: One-time cleanup — orphan samples pointing to deleted items
            // so that BIG-115 orphan adoption can re-home them to active items
            let count = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM LocomotionSample
                WHERE timelineItemId IN (SELECT id FROM TimelineItemBase WHERE deleted = 1)
                """) ?? 0

            if count > 0 {
                Log.info("Orphaning \(count) samples from deleted items", subsystem: .database)
                try db.execute(sql: """
                    UPDATE LocomotionSample SET timelineItemId = NULL
                    WHERE timelineItemId IN (SELECT id FROM TimelineItemBase WHERE deleted = 1)
                    """)
            }
        }

        migrator.registerMigration("LocomotionSample.nullableSecondsFromGMT") { db in
            // BIG-341: Make secondsFromGMT nullable for pre-2019 samples
            Log.info("Starting LocomotionSample table rebuild (BIG-341)", subsystem: .database)
            let start = Date()

            // Table rebuilds go through the helper, which puts back what SQLite drops with the
            // table (triggers, explicit indexes) and renames the derived indexes that keep a
            // `_new_` prefix after the rename. See Database+SchemaRegistry.swift (BIG-748).
            // explicit column names to prevent position-based mismatch (BIG-382)
            do {
            try Database.rebuildTable("LocomotionSample", in: db, define: Database.defineLocomotionSampleTable) { newTable in
                """
                INSERT INTO \(newTable)
                (id, lastSaved, rtreeId, date, source, sourceVersion, secondsFromGMT,
                 movingState, recordingState, disabled, timelineItemId,
                 latitude, longitude, altitude, horizontalAccuracy, verticalAccuracy,
                 speed, course, stepHz, xyAcceleration, zAcceleration,
                 heartRate, classifiedActivityType, confirmedActivityType)
                SELECT
                 id, lastSaved, rtreeId, date, source, sourceVersion, secondsFromGMT,
                 movingState, recordingState, disabled, timelineItemId,
                 latitude, longitude, altitude, horizontalAccuracy, verticalAccuracy,
                 speed, course, stepHz, xyAcceleration, zAcceleration,
                 heartRate, classifiedActivityType, confirmedActivityType
                FROM LocomotionSample
                """
            }
            } catch {
                // rethrow: GRDB rolls the migration back and retries next launch. A half-done
                // rebuild must never commit (the old per-step try? could do exactly that).
                Log.error("LocomotionSample table rebuild failed: \(error)", subsystem: .database)
                throw error
            }

            Log.info("LocomotionSample table rebuild completed in \(String(format: "%.1f", -start.timeIntervalSinceNow))s", subsystem: .database)
        }

        // BIG-748: as shipped (2026-06 → 2026-09) this rebuild did NOT recreate the table's
        // trigger, so every install lost TimelineItemVisit_AFTER_UPDATE_lastSaved_UNCHANGED and
        // kept three `TimelineItemVisit_new_on_*` indexes. Now routed through the helper (fresh
        // installs come out right); existing installs are repaired by schema_registry_repair below.
        migrator.registerMigration("TimelineItemVisit.nullableCoordinates") { db in
            // recreate table with nullable coordinates and constraint,
            // copying data with null island coordinates converted to NULL.
            // Explicit column list (BIG-382): the definition has since grown locality +
            // countryCode, so on a fresh install the new table is wider than the eleven columns
            // that existed when this migration shipped — a positional INSERT … SELECT threw
            // there, and the old per-step `try?` dropped and renamed regardless (BIG-748).
            do {
            try Database.rebuildTable("TimelineItemVisit", in: db, define: Database.defineTimelineItemVisitTable) { newTable in
                """
                INSERT INTO \(newTable)
                (itemId, lastSaved, latitude, longitude, radiusMean, radiusSD,
                 placeId, confirmedPlace, uncertainPlace, customTitle, streetAddress)
                SELECT
                    itemId,
                    lastSaved,
                    CASE WHEN latitude = 0 AND longitude = 0 THEN NULL ELSE latitude END,
                    CASE WHEN latitude = 0 AND longitude = 0 THEN NULL ELSE longitude END,
                    radiusMean,
                    radiusSD,
                    placeId,
                    confirmedPlace,
                    uncertainPlace,
                    customTitle,
                    streetAddress
                FROM TimelineItemVisit
                """
            }
            } catch {
                Log.error("TimelineItemVisit table rebuild failed: \(error)", subsystem: .database)
                throw error
            }
        }

        migrator.registerMigration("LocomotionSample_lastSaved_index") { db in
            // index for efficient incremental backup queries
            try? db.create(
                index: "LocomotionSample_on_lastSaved",
                on: "LocomotionSample",
                columns: ["lastSaved"]
            )
        }

        migrator.registerMigration("ImportState") { db in
            // singleton table for tracking partial import state
            // presence of row = partial import in progress, blocks other modifications
            try? db.create(table: "ImportState") { table in
                table.primaryKey("id", .integer)
                    .check { $0 == 1 }  // singleton
                table.column("exportId", .text)
                table.column("startedAt", .datetime).notNull()
                table.column("phase", .text).notNull()
                table.column("processedSampleFiles", .text)  // JSON array
                table.column("localCopyPath", .text)
            }
        }

        migrator.registerMigration("OldLocoKitImportState") { db in
            // singleton table for tracking old LocoKit import state (for resume on interruption)
            try? db.create(table: "OldLocoKitImportState") { table in
                table.primaryKey("id", .integer)
                    .check { $0 == 1 }  // singleton
                table.column("startedAt", .datetime).notNull()
                table.column("phase", .text).notNull()
                table.column("lastProcessedSampleRowId", .integer)
                // BIG-598 escape valve (mirrored in the OldLocoKitImportState.escapeValve alter below)
                table.column("noProgressAttemptCount", .integer).notNull().defaults(to: 0)
                table.column("lastError", .text)
                table.column("acknowledged", .boolean).notNull().defaults(to: false)
            }
        }
        
        // BIG-379: table rebuild leaves indexes with _new_ prefix (SQLite doesn't rename them)
        migrator.registerMigration("LocomotionSample_fix_rtreeId_index") { db in
            // drop stale _new_ prefixed index left by table rebuild rename
            try? db.execute(sql: "DROP INDEX IF EXISTS LocomotionSample_new_on_rtreeId")
            try? db.create(
                index: "LocomotionSample_on_rtreeId",
                on: "LocomotionSample",
                columns: ["rtreeId"]
            )
        }

        // BIG-306: Drift profile learning for Trust Factor
        migrator.registerMigration("DriftProfile") { db in
            try? db.create(table: "DriftProfile") { table in
                Database.defineDriftProfileTable(table)
            }

            // fresh installs already have this from "Initial lastSaved triggers"; IF NOT EXISTS
            try? Database.createTrigger(named: "DriftProfile_AFTER_UPDATE_lastSaved_UNCHANGED", in: db)
        }

        // BIG-598: escape-valve fields for the v3-import loop (attempt counter + last error
        // + acknowledged). Existing installs get them here; fresh installs get them from the
        // OldLocoKitImportState create block above.
        migrator.registerMigration("OldLocoKitImportState.escapeValve") { db in
            try? db.alter(table: "OldLocoKitImportState") { table in
                table.add(column: "noProgressAttemptCount", .integer).notNull().defaults(to: 0)
                table.add(column: "lastError", .text)
                table.add(column: "acknowledged", .boolean).notNull().defaults(to: false)
            }
        }

        // BIG-455: per-visit geocode fields (streetAddress already existed; locality +
        // countryCode make placeless visits reachable by city/country search, and give
        // trip geo-bucketing an edge-visit path that works without a Place). Existing
        // installs get them here; fresh installs get them from defineTimelineItemVisitTable.
        migrator.registerMigration("TimelineItemVisit.geocodeFields") { db in
            try? db.alter(table: "TimelineItemVisit") { table in
                table.add(column: "locality", .text).indexed()
                table.add(column: "countryCode", .text).indexed()
            }
        }

        migrator.registerMigration("DailyRecordingStats") { db in
            try? db.create(table: "DailyRecordingStats") { table in
                Database.defineDailyRecordingStatsTable(table)
            }
        }

        // BIG-459: restore the Foursquare V2 string category id dropped at AT4 design time.
        // Existing installs get it here; fresh installs get it from the Place create block.
        migrator.registerMigration("Place.foursquareCategoryV2Id") { db in
            try? db.alter(table: "Place") { table in
                table.add(column: "foursquareCategoryV2Id", .text)
            }
        }

        // BIG-513: user override for the resolved place category. Stores a
        // PlaceCategory rawValue. Existing installs get it here; fresh installs
        // get it from the Place create block.
        migrator.registerMigration("Place.userCategory") { db in
            try? db.alter(table: "Place") { table in
                table.add(column: "userCategory", .text)
            }
        }

        // BIG-748: bring every existing install's schema back to the registry — restores the
        // visit table's lastSaved trigger (lost by the nullableCoordinates rebuild), renames the
        // seven `_new_`-prefixed indexes both rebuilds left behind, and recreates any explicit
        // index or LocoKit2 trigger that is missing. Idempotent; a no-op on a fresh install.
        // foreignKeyChecks: .immediate — no table is dropped or renamed here, so the migration
        // can skip GRDB's deferred whole-database foreign-key scan (a large share of the cost on
        // big DBs: 76.6 s with it vs the index rebuilds alone on a 7.5M-sample copy).
        // Never throws out: this sits upstream of every Arc migration, and a repair that could
        // not complete is reported by the audit, not allowed to block the chain.
        // BIG-792: as shipped in 1.7.1 this ran the repair inside a catch-all, so a CREATE INDEX
        // that failed on a full disk (after its DROP had succeeded) was tolerated and COMMITTED,
        // leaving a 7 GB samples table with no index on timelineItemId and nothing able to see
        // it. The repair now runs at launch, after migrations, outside the migrator
        // (`Database.repairSchemaIfNeeded()`), so it can neither block later migrations nor
        // commit a half-state. Kept as an identifier so applied lists stay valid; a no-op.
        migrator.registerMigration("schema_registry_repair", foreignKeyChecks: .immediate) { _ in }

        // BIG-399: resume state for the old-app backup-set importer. Its own singleton, never
        // the JSON restore's ImportState (no collision between two interrupted imports).
        // foreignKeyChecks: .immediate — a new table with no foreign keys, nothing dropped or
        // renamed. Registered without it, a 13 Pro logged "Migrations completed in 93.1s" for
        // this one migration (2026-09-29), attributed to GRDB's deferred whole-database
        // foreign-key scan, the only large cost on that path.
        migrator.registerMigration("OldAppBackupImportState", foreignKeyChecks: .immediate) { db in
            try? db.create(table: "OldAppBackupImportState") { table in
                table.primaryKey("id", .integer)
                    .check { $0 == 1 }  // singleton
                table.column("startedAt", .datetime).notNull()
                table.column("sourceBookmark", .blob).notNull()
                table.column("processedWeekStems", .text).notNull().defaults(to: "[]")
                table.column("totalWeekCount", .integer).notNull().defaults(to: 0)
                table.column("cutoffDate", .datetime)
                table.column("noProgressAttemptCount", .integer).notNull().defaults(to: 0)
                table.column("lastError", .text)
                table.column("acknowledged", .boolean).notNull().defaults(to: false)
            }
        }

        // BIG-399: development builds created the table before it had a cutoffDate; this brings
        // those installs to the shape above, and returns early everywhere else. The ALTER is not
        // wrapped in try?: it only runs where the column is missing, so a failure there is real
        // and must not be recorded as applied (BIG-792's shape).
        migrator.registerMigration("OldAppBackupImportState.cutoffDate", foreignKeyChecks: .immediate) { db in
            guard try db.tableExists("OldAppBackupImportState") else { return }
            let columns = try db.columns(in: "OldAppBackupImportState").map(\.name)
            guard !columns.contains("cutoffDate") else { return }
            try db.alter(table: "OldAppBackupImportState") { table in
                table.add(column: "cutoffDate", .datetime)
            }
        }

        // BIG-963: when HealthKit stats were last fetched for an item's current date range. Every
        // existing item starts nil, so each day's stats are fetched again the first time it is opened
        // in the foreground: that is also what catches items whose stats were never fetched because
        // their samples were last refreshed in the background. The trigger that clears it when a
        // date moves is a registry entry (sample-dates family) and reaches existing installs through
        // the launch-time schema repair, which runs after this.
        // foreignKeyChecks: .immediate — a column add, nothing dropped or renamed. Not wrapped in
        // try?: it only runs where the column is missing, so a failure there is real (BIG-792).
        migrator.registerMigration("TimelineItemBase.healthUpdated", foreignKeyChecks: .immediate) { db in
            let columns = try db.columns(in: "TimelineItemBase").map(\.name)
            guard !columns.contains("healthUpdated") else { return }
            try db.alter(table: "TimelineItemBase") { table in
                table.add(column: "healthUpdated", .datetime)
            }
        }

        // BIG-1062: `isDataGap` stored on the item (a trip whose every sample is recording-off), so a
        // row read without its samples can say whether it is a gap. Three steps in this one
        // transaction, so no install ever holds the column without its values or its values without
        // their keepers:
        //   1. the column, nullable with DEFAULT 0. SQLite gives every existing row the default
        //      without rewriting it, so no item's lastSaved is re-stamped (which would re-export
        //      every item at the next backup);
        //   2. the fill, which marks the rows the rule calls gaps and writes no other row;
        //   3. the sample triggers that keep it from here on (registry entries, the data-gap family;
        //      the launch-time repair would also create them, a moment later and outside this
        //      transaction).
        // The fill is the cost: an index seek and usually one sample row per trip, about seven
        // seconds cold on a 4.3 GB database (measured on the fleet's Mac mini; phones unmeasured).
        // foreignKeyChecks: .immediate — a column add, nothing dropped or renamed. Not wrapped in
        // try?: a failure here is real and must leave the migration unrecorded, to run again whole
        // at the next launch (BIG-792). Until it lands, READS still work (rows decode with a nil
        // isDataGap and `TimelineItem.isDataGap` answers from samples alone), but every INSERT of
        // an item row fails: GRDB's insert names every column of the record, this one included. The
        // same is true of any column-add migration that has not landed; what is different here is
        // that this one also reads the samples index, so it can fail where a bare ALTER would not,
        // and a migration that throws also holds back every migration registered after it. The
        // review's lean (on the ticket) is to move the fill out of the migration for that reason.
        migrator.registerMigration("TimelineItemBase.isDataGap", foreignKeyChecks: .immediate) { db in
            let columns = try db.columns(in: "TimelineItemBase").map(\.name)
            if !columns.contains("isDataGap") {
                try db.alter(table: "TimelineItemBase") { table in
                    table.add(column: "isDataGap", .boolean).defaults(to: false)
                }
            }
            let started = Date()
            let marked = try Database.fillDataGapFlags(in: db)
            Log.info("TimelineItemBase.isDataGap: fill wrote \(marked) row(s) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s", subsystem: .database)
            try Database.createTriggers(family: .dataGap, in: db)
        }
    }
}
