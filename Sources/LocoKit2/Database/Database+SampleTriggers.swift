//
//  Database+SampleTriggers.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 12/1/25.
//

import GRDB

extension Database {
    func addSampleTriggers(to migrator: inout DatabaseMigrator) {
        migrator.registerMigration("Initial sample triggers") { db in
            try Database.createTriggers(family: .sampleDates, in: db)
            try Database.createTriggers(family: .dataGap, in: db)
        }
    }

    // MARK: - Item date range + dirty flag maintenance

    static let sampleDateTriggers: [TriggerDefinition] = [
        TriggerDefinition(name: "LocomotionSample_AFTER_INSERT_timelineItemId_SET", table: "LocomotionSample", family: .sampleDates, body: """
            AFTER INSERT ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL
            BEGIN
                UPDATE TimelineItemBase
                    SET startDate = CASE
                        WHEN startDate IS NULL THEN NEW.date
                        ELSE MIN(startDate, NEW.date)
                    END,
                    endDate = CASE
                        WHEN endDate IS NULL THEN NEW.date
                        ELSE MAX(endDate, NEW.date)
                    END,
                    samplesChanged = 1
                WHERE id = NEW.timelineItemId;
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_AFTER_UPDATE_timelineItemId_SET", table: "LocomotionSample", family: .sampleDates, body: """
            AFTER UPDATE OF timelineItemId ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL AND OLD.timelineItemId IS NOT NEW.timelineItemId
            BEGIN
                UPDATE TimelineItemBase
                    SET startDate = CASE
                        WHEN startDate IS NULL THEN NEW.date
                        ELSE MIN(startDate, NEW.date)
                    END,
                    endDate = CASE
                        WHEN endDate IS NULL THEN NEW.date
                        ELSE MAX(endDate, NEW.date)
                    END,
                    samplesChanged = 1
                WHERE id = NEW.timelineItemId;
            END;
            """),

        // Recomputes MIN/MAX over the remaining samples, so the LAST sample leaving an item
        // NULLs its dates (moves empty the range; DELETEs do not fire this and fossilise it).
        TriggerDefinition(name: "LocomotionSample_AFTER_UPDATE_timelineItemId_UNSET", table: "LocomotionSample", family: .sampleDates, body: """
            AFTER UPDATE OF timelineItemId ON LocomotionSample
            WHEN OLD.timelineItemId IS NOT NULL AND OLD.timelineItemId IS NOT NEW.timelineItemId
            BEGIN
                UPDATE TimelineItemBase
                SET startDate = (
                    SELECT MIN(date)
                    FROM LocomotionSample
                    WHERE timelineItemId = OLD.timelineItemId
                ),
                endDate = (
                    SELECT MAX(date)
                    FROM LocomotionSample
                    WHERE timelineItemId = OLD.timelineItemId
                ),
                samplesChanged = 1
                WHERE id = OLD.timelineItemId;
            END;
            """),

        // BIG-790: a DELETE is a samples change too. Pruning (the only deleter that leaves the
        // item alive) never marked the item, so a day view that reused its loaded samples kept
        // the deleted ones, and a Confirm built from them rolled back on recordNotFound. Dates
        // are deliberately NOT recomputed here (see the UNSET trigger above); only the flag.
        // `AND samplesChanged = 0` so a prune's hundreds of deletes touch the item row once,
        // not once per sample (the base table's lastSaved trigger fires on every update).
        TriggerDefinition(name: "LocomotionSample_AFTER_DELETE_timelineItemId", table: "LocomotionSample", family: .sampleDates, body: """
            AFTER DELETE ON LocomotionSample
            WHEN OLD.timelineItemId IS NOT NULL
            BEGIN
                UPDATE TimelineItemBase
                SET samplesChanged = 1
                WHERE id = OLD.timelineItemId AND samplesChanged = 0;
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_AFTER_UPDATE_activityType_or_disabled", table: "LocomotionSample", family: .sampleDates, body: """
             AFTER UPDATE OF confirmedActivityType, classifiedActivityType, disabled ON LocomotionSample
             WHEN NEW.timelineItemId IS NOT NULL AND
                 (OLD.confirmedActivityType IS NOT NEW.confirmedActivityType OR
                 OLD.classifiedActivityType IS NOT NEW.classifiedActivityType OR
                 OLD.disabled != NEW.disabled)
             BEGIN
                 UPDATE TimelineItemBase
                 SET samplesChanged = 1
                 WHERE id = NEW.timelineItemId;
             END;
            """),

        // BIG-963: an item's HealthKit stats are sums over its date range, so a range that moves
        // makes them stale, and clearing healthUpdated is what sends the foreground health pass back
        // to fetch them. Per-sample heart rates ride on the same date: a matched rate is a sample
        // column and moves with its sample, and the only samples without one are newly recorded,
        // which always move the end. Deletes leave the dates alone (see above), so pruning doesn't
        // clear it. `NEW.healthUpdated IS NOT NULL` keeps this to one extra row write per check:
        // a recording item's date is already nil, so its every-sample date moves don't fire it.
        TriggerDefinition(name: "TimelineItemBase_AFTER_UPDATE_dates_healthUpdated", table: "TimelineItemBase", family: .sampleDates, requiredColumns: ["healthUpdated"], body: """
            AFTER UPDATE OF startDate, endDate ON TimelineItemBase
            WHEN NEW.healthUpdated IS NOT NULL
                AND (OLD.startDate IS NOT NEW.startDate OR OLD.endDate IS NOT NEW.endDate)
            BEGIN
                UPDATE TimelineItemBase
                SET healthUpdated = NULL
                WHERE id = NEW.id;
            END;
            """),
    ]

    // MARK: - Data gap flag (BIG-1062)

    /// The rule `TimelineItemBase.isDataGap` stores, as SQL over the item whose id is `itemId` (a
    /// column of the row being updated, or a trigger's `NEW.`/`OLD.` value): a trip with at least one
    /// sample and none that is not recording-off. The same rule as `TimelineItem.isDataGap` computes
    /// from loaded samples. Every sample row that names the item counts: samples have no deleted flag,
    /// and an item's samples all carry the item's own `disabled`. To be evaluated inside an UPDATE of
    /// `TimelineItemBase`, where the bare `isVisit` is the item row's own.
    static func isDataGapRule(itemId: String) -> String {
        """
        (isVisit = 0
            AND EXISTS (SELECT 1 FROM LocomotionSample WHERE timelineItemId = \(itemId))
            AND NOT EXISTS (SELECT 1 FROM LocomotionSample
                WHERE timelineItemId = \(itemId) AND recordingState != \(RecordingState.off.rawValue)))
        """
    }

    /// For the item a sample has just joined (an insert with its item set, or a move in). A sample that
    /// is not recording-off settles it without a look at the others: the item is not a gap. That is
    /// the recorder's path, one primary-key seek and no write once the value is 0. A recording-off
    /// sample asks the rule, unless the item is already stored as a gap: it stays one, and asking would
    /// walk every off sample it holds, once per sample joining (quadratic for a large all-off item;
    /// BIG-1062's review). `IS NOT` so a NULL is given a value too, and so nothing is written (and
    /// `lastSaved` not re-stamped) when the value would not change.
    private static func dataGapJoinedSQL(sample: String) -> String {
        """
        UPDATE TimelineItemBase SET isDataGap = 0
            WHERE id = \(sample).timelineItemId
            AND \(sample).recordingState != \(RecordingState.off.rawValue)
            AND isDataGap IS NOT 0;
        UPDATE TimelineItemBase SET isDataGap = \(isDataGapRule(itemId: "\(sample).timelineItemId"))
            WHERE id = \(sample).timelineItemId
            AND \(sample).recordingState = \(RecordingState.off.rawValue)
            AND isDataGap IS NOT 1
            AND isDataGap IS NOT \(isDataGapRule(itemId: "\(sample).timelineItemId"));
        """
    }

    /// For the item a sample has just left (a move away, or a delete). Two statements, each trusting
    /// the stored value for what it is:
    ///   - an item stored as a gap holds only off samples, so a departure can change the answer only
    ///     by emptying it (an item with no samples is not a gap). One index seek; the rule itself
    ///     would walk every remaining off sample, once per departure;
    ///   - an item not stored as a gap can become one only when a sample that was not off leaves a
    ///     trip, so only that departure, or one from a row with no value yet, asks the rule.
    /// Everything else, a visit being pruned or merged away above all, stops before any look at the
    /// samples.
    private static let dataGapLeftSQL = """
        UPDATE TimelineItemBase SET isDataGap = 0
            WHERE id = OLD.timelineItemId
            AND isDataGap = 1
            AND NOT EXISTS (SELECT 1 FROM LocomotionSample WHERE timelineItemId = OLD.timelineItemId);
        UPDATE TimelineItemBase SET isDataGap = \(isDataGapRule(itemId: "OLD.timelineItemId"))
            WHERE id = OLD.timelineItemId
            AND isDataGap IS NOT 1
            AND (isDataGap IS NULL OR (isVisit = 0 AND OLD.recordingState != \(RecordingState.off.rawValue)))
            AND isDataGap IS NOT \(isDataGapRule(itemId: "OLD.timelineItemId"));
        """

    /// The sample side of `TimelineItemBase.isDataGap`: the column is only ever right because every way
    /// a sample row can come to name an item, stop naming it, or change its recording state passes
    /// through one of these. Nothing in Swift writes the column after an item's insert. One way past
    /// them, shared with the sample-date triggers above: an `INSERT OR REPLACE` that displaces a sample
    /// deletes the old row without firing delete triggers (`recursive_triggers` is off). No code
    /// replaces samples.
    static let dataGapTriggers: [TriggerDefinition] = [
        TriggerDefinition(name: "LocomotionSample_AFTER_INSERT_isDataGap", table: "LocomotionSample", family: .dataGap, requiredColumns: ["TimelineItemBase.isDataGap"], body: """
            AFTER INSERT ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL
            BEGIN
                \(dataGapJoinedSQL(sample: "NEW"))
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_AFTER_UPDATE_timelineItemId_isDataGap", table: "LocomotionSample", family: .dataGap, requiredColumns: ["TimelineItemBase.isDataGap"], body: """
            AFTER UPDATE OF timelineItemId ON LocomotionSample
            WHEN OLD.timelineItemId IS NOT NEW.timelineItemId
            BEGIN
                \(dataGapJoinedSQL(sample: "NEW"))
                \(dataGapLeftSQL)
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_AFTER_DELETE_isDataGap", table: "LocomotionSample", family: .dataGap, requiredColumns: ["TimelineItemBase.isDataGap"], body: """
            AFTER DELETE ON LocomotionSample
            WHEN OLD.timelineItemId IS NOT NULL
            BEGIN
                \(dataGapLeftSQL)
            END;
            """),

        // No Swift path changes a stored sample's recordingState (the property is a `let`). This is
        // the schema's own guarantee, for SQL run by hand or by a later repair.
        TriggerDefinition(name: "LocomotionSample_AFTER_UPDATE_recordingState_isDataGap", table: "LocomotionSample", family: .dataGap, requiredColumns: ["TimelineItemBase.isDataGap"], body: """
            AFTER UPDATE OF recordingState ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL AND OLD.recordingState IS NOT NEW.recordingState
            BEGIN
                UPDATE TimelineItemBase SET isDataGap = \(isDataGapRule(itemId: "NEW.timelineItemId"))
                    WHERE id = NEW.timelineItemId
                    AND isDataGap IS NOT \(isDataGapRule(itemId: "NEW.timelineItemId"));
            END;
            """),
    ]

    /// Gives `isDataGap` to rows that existed before the triggers did: marks every item the rule
    /// calls a gap, and clears a mark the rule no longer supports. Rows already right are not written,
    /// so only the gaps' `lastSaved` moves. One index seek and, for most trips, one sample row per
    /// trip: about seven seconds cold on a 4.3 GB database with 31,000 trips (a Mac mini, BIG-1062).
    static func fillDataGapFlags(in db: GRDB.Database) throws -> Int {
        try db.execute(sql: """
            UPDATE TimelineItemBase SET isDataGap = \(isDataGapRule(itemId: "TimelineItemBase.id"))
            WHERE isDataGap IS NOT \(isDataGapRule(itemId: "TimelineItemBase.id"))
            """)
        return db.changesCount
    }

    // MARK: - Disabled state: item→sample cascade + sample-side guards

    /// The regime since `disabled_state_auto_sync`: the item side CASCADES (never aborts) and the
    /// sample side GUARDS. The old item-side check was dropped by that migration and is not in
    /// the registry. Consequence for writers: set the item's `disabled` and let the cascade
    /// flip its samples; flipping a sample's `disabled` while its parent still disagrees ABORTs.

    static let disabledSyncTriggers: [TriggerDefinition] = [
        TriggerDefinition(name: "TimelineItemBase_AFTER_UPDATE_disabled_sync", table: "TimelineItemBase", family: .disabledSync, body: """
            AFTER UPDATE OF disabled ON TimelineItemBase
            WHEN NEW.disabled != OLD.disabled
            BEGIN
                UPDATE LocomotionSample
                SET disabled = NEW.disabled
                WHERE timelineItemId = NEW.id;
            END;
            """),

        // prevent assigning samples with wrong disabled state
        TriggerDefinition(name: "LocomotionSample_BEFORE_INSERT_disabled_check", table: "LocomotionSample", family: .disabledSync, body: """
            BEFORE INSERT ON LocomotionSample
            BEGIN
                SELECT RAISE(ABORT, 'Sample disabled state must match parent item disabled state')
                FROM TimelineItemBase
                WHERE id = NEW.timelineItemId
                AND disabled != NEW.disabled;
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_BEFORE_UPDATE_disabled_check", table: "LocomotionSample", family: .disabledSync, body: """
            BEFORE UPDATE OF disabled, timelineItemId ON LocomotionSample
            BEGIN
                SELECT RAISE(ABORT, 'Sample disabled state must match parent item disabled state')
                FROM TimelineItemBase
                WHERE id = NEW.timelineItemId
                AND disabled != NEW.disabled;
            END;
            """),
    ]

    // MARK: - Deleted item guards

    /// prevent assigning samples to deleted items (`sample_deleted_item_guard`)

    static let deletedGuardTriggers: [TriggerDefinition] = [
        TriggerDefinition(name: "LocomotionSample_BEFORE_INSERT_deleted_check", table: "LocomotionSample", family: .deletedGuards, body: """
            BEFORE INSERT ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL
            BEGIN
                SELECT RAISE(ABORT, 'Cannot assign sample to a deleted item')
                FROM TimelineItemBase
                WHERE id = NEW.timelineItemId
                AND deleted = 1;
            END;
            """),

        TriggerDefinition(name: "LocomotionSample_BEFORE_UPDATE_deleted_check", table: "LocomotionSample", family: .deletedGuards, body: """
            BEFORE UPDATE OF timelineItemId ON LocomotionSample
            WHEN NEW.timelineItemId IS NOT NULL AND OLD.timelineItemId IS NOT NEW.timelineItemId
            BEGIN
                SELECT RAISE(ABORT, 'Cannot assign sample to a deleted item')
                FROM TimelineItemBase
                WHERE id = NEW.timelineItemId
                AND deleted = 1;
            END;
            """),
    ]
}
