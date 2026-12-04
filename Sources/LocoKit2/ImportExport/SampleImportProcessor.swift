//
//  SampleImportProcessor.swift
//  LocoKit2
//
//  Created by Claude on 2025-12-06
//

import Foundation
import GRDB

// MARK: - Result Types

public struct SampleBatchResult: Sendable {
    public var orphans: [String: [LocomotionSample]]
    public var scenario2: [String: [LocomotionSample]]
    public var orphanCount: Int
    public var scenario1Count: Int
    public var scenario2Count: Int
    /// samples the batch actually inserted (an `.ignore`'d duplicate is not counted). BIG-399's
    /// importer reports imported-vs-already-present from this; the connection's change count
    /// cannot serve, since triggers inflate it.
    public var insertedCount: Int
    /// recording-off samples left out because their item is stored as deleted (BIG-1058): the two
    /// markers of a data gap that was deleted after the backup's week file was last written
    public var deletedGapMarkerCount: Int

    public init() {
        self.orphans = [:]
        self.scenario2 = [:]
        self.orphanCount = 0
        self.scenario1Count = 0
        self.scenario2Count = 0
        self.insertedCount = 0
        self.deletedGapMarkerCount = 0
    }
}

// MARK: -

public enum SampleImportProcessor {

    /// Process a batch of samples, handling disabled state mismatches and orphan detection.
    ///
    /// - Parameters:
    ///   - samples: The samples to process
    ///   - validItemIds: Set of valid timeline item IDs (samples referencing other IDs are orphaned)
    ///   - itemDisabledStates: Map of item ID to disabled state for mismatch detection
    ///   - orphanOnlyIfEnabled: If true, only treat samples as orphans if they're not disabled (OldLocoKitImporter behavior)
    ///   - db: Database connection for insertion
    /// - Returns: Batch result with orphans, scenario2 samples, and counts
    ///
    /// A sample whose item is stored as deleted is never inserted with that reference (BIG-1058). A
    /// consistent database holds none, since an item cannot be deleted while it holds samples; a backup
    /// can, because a week's sample file is rewritten only when one of its samples has been saved again,
    /// and a sample that was deleted outright leaves nothing to save (edge healing deleting a misplaced
    /// data gap with its two markers: the item's file then says deleted while the week's file still
    /// holds the markers). The insert would raise in `LocomotionSample_BEFORE_INSERT_deleted_check`,
    /// which fails the batch and, in a caller that catches per file, skips the rest of that file. A
    /// recording-off sample of a deleted item is left out; any other is kept and orphaned, as a sample
    /// whose item is missing is. The rule goes by the sample's recording state alone: a deleted gap's
    /// markers are what it is for, and a recording-off sample of any other deleted item is left out too.
    ///
    /// In practice this is `ImportManager`'s restore. The two old-app importers pass `validItemIds`
    /// built from live rows only, so there a deleted item's samples are already orphaned by the check
    /// above this one, its recording-off samples included, as before.
    public static func processBatch(
        samples: [LocomotionSample],
        validItemIds: Set<String>,
        itemDisabledStates: [String: Bool],
        orphanOnlyIfEnabled: Bool = false,
        db: GRDB.Database
    ) throws -> SampleBatchResult {
        var result = SampleBatchResult()

        let referencedItemIds = Set(samples.compactMap(\.timelineItemId))
        let deletedItemIds: Set<String> = referencedItemIds.isEmpty ? [] : try String.fetchSet(db, TimelineItemBase
            .select(\.id)
            .filter { referencedItemIds.contains($0.id) }
            .filter { $0.deleted == true })

        for var sample in samples {
            var scenario2Key: String?
            var orphanKey: String?

            // check for disabled state mismatches
            if let itemId = sample.timelineItemId, let itemDisabled = itemDisabledStates[itemId] {
                if itemDisabled && !sample.disabled {
                    // scenario 1: item disabled, sample enabled → force sample to disabled
                    sample.disabled = true
                    result.scenario1Count += 1

                } else if !itemDisabled && sample.disabled {
                    // scenario 2: item enabled, sample disabled → preserved parent candidate
                    scenario2Key = itemId
                    // orphan from current parent (will be reassigned to preserved parent later)
                    sample.timelineItemId = nil
                }
            }

            // check for orphaned samples (references to missing items)
            if let originalItemId = sample.timelineItemId, !validItemIds.contains(originalItemId) {
                // optionally skip disabled samples for orphan collection (legacy import behavior)
                if !orphanOnlyIfEnabled || !sample.disabled {
                    orphanKey = originalItemId
                }

                // always null the reference for database compliance
                sample.timelineItemId = nil
            }

            // BIG-1058: the item is in the database and deleted (see the doc comment)
            if let deletedItemId = sample.timelineItemId, deletedItemIds.contains(deletedItemId) {
                if sample.recordingState == .off {
                    // what a deleted data gap's markers are. Orphaned, one would be given an item of
                    // its own: the gap back again as a one-sample item
                    result.deletedGapMarkerCount += 1
                    continue
                }
                if !orphanOnlyIfEnabled || !sample.disabled {
                    orphanKey = deletedItemId
                }
                sample.timelineItemId = nil
            }

            try sample.insert(db, onConflict: .ignore)

            // BIG-629: only newly-inserted samples join the rebuild collections. An .ignore'd
            // no-op means the sample already exists in the main db with its own current home —
            // a re-run must not yank it into a freshly-created parent.
            guard db.changesCount == 1 else { continue }
            result.insertedCount += 1

            if let scenario2Key {
                result.scenario2[scenario2Key, default: []].append(sample)
                result.scenario2Count += 1
            }
            if let orphanKey {
                result.orphans[orphanKey, default: []].append(sample)
                result.orphanCount += 1
            }
        }

        return result
    }

    /// Log batch results if there were any issues found.
    /// `orphansExpected`: the old-app backup-set import routinely meets samples whose item file
    /// lives in another set (BIG-399), so it reports orphans at info; everywhere else an orphan
    /// is a fault worth an error line.
    public static func logBatchResults(_ result: SampleBatchResult, orphansExpected: Bool = false) {
        if result.orphanCount > 0 {
            let line = "Orphaned \(result.orphanCount) samples with missing parent items"
            if orphansExpected { Log.info(line, subsystem: .importing) } else { Log.error(line, subsystem: .importing) }
        }
        if result.scenario1Count > 0 {
            Log.info("Normalized \(result.scenario1Count) samples (scenario 1: item.disabled=true, sample.disabled=false)", subsystem: .importing)
        }
        if result.deletedGapMarkerCount > 0 {
            Log.info("Left out \(result.deletedGapMarkerCount) recording-off samples of deleted items (a deleted data gap's markers, BIG-1058)", subsystem: .importing)
        }
        if result.scenario2Count > 0 {
            Log.info("Collected \(result.scenario2Count) samples for preserved parent creation (scenario 2: item.disabled=false, sample.disabled=true)", subsystem: .importing)
        }
    }

    /// Merge batch results into accumulated collections.
    public static func mergeResults(
        _ batchResult: SampleBatchResult,
        into orphans: inout [String: [LocomotionSample]],
        scenario2: inout [String: [LocomotionSample]]
    ) {
        for (itemId, samples) in batchResult.orphans {
            orphans[itemId, default: []].append(contentsOf: samples)
        }
        for (itemId, samples) in batchResult.scenario2 {
            scenario2[itemId, default: []].append(contentsOf: samples)
        }
    }
}
