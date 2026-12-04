//
//  TimelineProcessor+OrphanAdoption.swift
//  LocoKit2
//
//  Created by Claude on 2026-03-25
//

import Foundation
import GRDB

@TimelineActor
extension TimelineProcessor {

    /// Adopt orphaned samples (timelineItemId = NULL) into existing timeline items
    /// whose date range spans the sample's date, then create individual items for
    /// any remaining orphans that don't fit an existing item.
    public static func adoptOrphanedSamples(dryRun: Bool = false) async throws {
        // quick check: any non-disabled orphans to process?
        let orphanCount = try await Database.pool.read { db in
            try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == nil)
                .filter(LocomotionSample.Columns.disabled == false)
                .fetchCount(db)
        }
        guard orphanCount > 0 else { return }

        Log.info("Found \(orphanCount) orphaned samples (excluding disabled)", subsystem: .timeline)

        // BIG-1058: which items a sample may be adopted into; a condition on the `TimelineItemBase` row
        // of each subquery below, with the outer `LocomotionSample` row in scope. A recorded sample is
        // never adopted into a data gap: the gap's range says nothing was recorded there, so the sample
        // is not the gap's, and one recording-on sample in a gap stopped it being a gap by its samples
        // while it kept the gap's whole range, which made it a container that edge healing's
        // containment move would then empty other items into. Such an orphan gets an item of its own in
        // step 2. A recording-off sample may still go into a gap, which stays a gap with it; turned
        // away, it would become a one-sample gap-shaped item of its own. The stored flag is used where
        // it is set; where it is still NULL (a row the one-time fill has not reached, BIG-1062, which
        // runs unawaited at launch while this runs in startup) the answer is computed by the triggers'
        // own rule.
        let adoptableItem = """
            (LocomotionSample.recordingState = \(RecordingState.off.rawValue)
                OR CASE WHEN isDataGap IS NULL
                    THEN NOT \(Database.isDataGapRule(itemId: "TimelineItemBase.id"))
                    ELSE isDataGap = 0 END)
            """

        // count how many can be adopted into existing items
        let adoptableCount = try await Database.pool.read { [adoptableItem] db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM LocomotionSample
                WHERE timelineItemId IS NULL
                AND disabled = 0
                AND EXISTS (
                    SELECT 1 FROM TimelineItemBase
                    WHERE deleted = 0
                    AND disabled = 0
                    AND startDate <= LocomotionSample.date
                    AND endDate >= LocomotionSample.date
                    AND \(adoptableItem)
                )
                """) ?? 0
        }
        let unadoptableCount = orphanCount - adoptableCount
        Log.info("Orphan breakdown: \(adoptableCount) adoptable, \(unadoptableCount) need new items", subsystem: .timeline)

        if dryRun {
            Log.info("Dry run — no changes made", subsystem: .timeline)
            return
        }

        // Step 1: SQL-level adoption into existing items. Enabled orphans only, the
        // same filter the entry guard and adoptableCount apply: without it, the moment
        // one enabled orphan exists this UPDATE also re-homes the ~17k disabled
        // LocoKit1-era orphans into whatever disabled items span them (224 in one
        // GPX-removal pass on a real device copy, BIG-746) — samples LocoKit1 orphaned
        // on purpose and that are meant to stay put.
        //
        // A recorded sample never goes into a data gap (BIG-1058; `adoptableItem` above, here and in
        // the count).
        if adoptableCount > 0 {
            let adopted = try await Database.pool.write { [adoptableItem] db -> Int in
                try db.execute(sql: """
                    UPDATE LocomotionSample
                    SET timelineItemId = (
                        SELECT id FROM TimelineItemBase
                        WHERE deleted = 0
                        AND disabled = 0
                        AND startDate <= LocomotionSample.date
                        AND endDate >= LocomotionSample.date
                        AND \(adoptableItem)
                        LIMIT 1
                    )
                    WHERE timelineItemId IS NULL
                    AND disabled = 0
                    AND EXISTS (
                        SELECT 1 FROM TimelineItemBase
                        WHERE deleted = 0
                        AND disabled = 0
                        AND startDate <= LocomotionSample.date
                        AND endDate >= LocomotionSample.date
                        AND \(adoptableItem)
                    )
                    """)
                return db.changesCount
            }
            Log.info("Adopted \(adopted) orphaned samples into existing items", subsystem: .timeline)
        }

        // Step 2: Create individual items for remaining non-disabled orphans
        let remainingOrphans = try await Database.pool.read { db in
            try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == nil)
                .filter(LocomotionSample.Columns.disabled == false)
                .order(LocomotionSample.Columns.date)
                .fetchAll(db)
        }

        if !remainingOrphans.isEmpty {
            Log.info("Creating items for \(remainingOrphans.count) remaining orphaned samples", subsystem: .timeline)

            for sample in remainingOrphans {
                let isVisit = sample.movingState == .stationary
                try await Database.pool.write { db in
                    _ = try TimelineItem.createItem(from: [sample], isVisit: isVisit, disabled: sample.disabled, db: db)
                }
            }
        }

        let created = remainingOrphans.count
        Log.info("Orphan adoption complete: \(adoptableCount) adopted, \(created) new items created", subsystem: .timeline)
    }
}
