//
//  TimelineProcessor+DataGaps.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 16/03/2025.
//

import Foundation
import CoreLocation
import GRDB

@TimelineActor
extension TimelineProcessor {
    
    // MARK: - Data Gap Creation
    
    /// Writes a data gap item between `firstItem` and `secondItem` and links all three. Returns `false`,
    /// writing nothing, when either item's edge has moved since the caller read it (BIG-793): two edge
    /// heals can decide the same gap from reads that completed before either wrote, since the actor only
    /// serialises between suspension points, and the second write would create a twin that the edge
    /// triggers then leave dangling. The writer queue is serial, so a re-read inside the write sees the
    /// other heal's edges. A changed edge is compared against the caller's read, not against nil, so a
    /// heal that read the nearest item's existing farther neighbour (the steal case) still proceeds.
    ///
    /// Also returns `false`, writing nothing, when the gap would lie across recorded data (BIG-1058): a
    /// live item that holds at least one recorded sample (so not a data gap, and not an emptied item)
    /// and that the gap's range would overlap by more than the direct-connect threshold. A gap says nothing was recorded between its two ends. Two ways a heal
    /// could ask for one that is wrong about that: the two items given the wrong way round, the second
    /// ending before the first starts, so that the range covers both of them (how a stored wrong-way gap
    /// was written, before edge heals kept to their own side); and a third item lying across the range,
    /// which a heal's nearest-item search passes over when that item overlaps the healed one by more
    /// than the threshold. The caller's edge then stays nil. An overlap within the threshold is what
    /// edge steals leave at an item's ends all the time, and does not stop a gap.
    ///
    /// A refused pair is asked for again at every heal of either item for as long as the item across
    /// them stays, so the test runs in a read before any write is opened, and again inside the write
    /// for a request that passed the read; the refusal is logged once per pair per process.
    @discardableResult
    static func createDataGapItem(between firstItem: TimelineItem, and secondItem: TimelineItem) async throws -> Bool {
        // block data gap creation during partial import to prevent corruption
        try await ImportState.guardNotPartialImport()

        guard let firstDateRange = firstItem.dateRange,
              let secondDateRange = secondItem.dateRange else {
            throw TimelineError.invalidItem("Missing date range")
        }
        
        let gapStart = firstDateRange.end
        let gapEnd = secondDateRange.start
        
        let startSample = LocomotionSample.dataGap(date: gapStart)
        let endSample = LocomotionSample.dataGap(date: gapEnd)
        let rangeStart = min(gapStart, gapEnd)
        let rangeEnd = max(gapStart, gapEnd)
        let threshold = edgeHealingThreshold

        let acrossAtRead = try await Database.pool.read { db in
            try recordedItemAcross(rangeStart: rangeStart, rangeEnd: rangeEnd, threshold: threshold, db: db)
        }
        if let acrossAtRead {
            logRefusedGap(between: firstItem, and: secondItem, across: acrossAtRead, rangeStart: rangeStart, rangeEnd: rangeEnd)
            return false
        }

        let (written, across): (Bool, String?) = try await Database.pool.write { db in
            // BIG-793: re-read both edges on the writer queue; bail if another heal has already moved them
            guard let firstFresh = try TimelineItemBase.fetchOne(db, key: firstItem.id),
                  let secondFresh = try TimelineItemBase.fetchOne(db, key: secondItem.id),
                  !firstFresh.deleted, !secondFresh.deleted, !firstFresh.disabled, !secondFresh.disabled else {
                Log.info("createDataGapItem: an endpoint is deleted, disabled or missing; not creating the gap (BIG-793)", subsystem: .timeline)
                return (false, nil)
            }
            if firstFresh.nextItemId != firstItem.base.nextItemId || secondFresh.previousItemId != secondItem.base.previousItemId {
                let short: (String?) -> String = { $0.map { String($0.prefix(8)) } ?? "nil" }
                Log.info("createDataGapItem: edges moved since the heal's read (\(firstItem.debugShortId).next \(short(firstItem.base.nextItemId)) → \(short(firstFresh.nextItemId)), \(secondItem.debugShortId).previous \(short(secondItem.base.previousItemId)) → \(short(secondFresh.previousItemId))); another heal got there first, not creating a twin (BIG-793)", subsystem: .timeline)
                return (false, nil)
            }

            // BIG-1058: no gap across recorded data, read again on the writer queue
            if let across = try recordedItemAcross(rangeStart: rangeStart, rangeEnd: rangeEnd, threshold: threshold, db: db) {
                return (false, across)
            }

            // samples must exist in db before they can be used to create a timeline item
            try startSample.insert(db)
            try endSample.insert(db)
            
            let dbSamples = [startSample, endSample]
            
            var item = try TimelineItem.createItem(from: dbSamples, isVisit: false, db: db)
            try item.base.updateChanges(db) {
                $0.previousItemId = firstItem.id
                $0.nextItemId = secondItem.id
            }
            return (true, nil)
        }

        if let across {
            logRefusedGap(between: firstItem, and: secondItem, across: across, rangeStart: rangeStart, rangeEnd: rangeEnd)
        }
        return written
    }

    /// The id of a live item that holds a recorded sample and overlaps `rangeStart…rangeEnd` by more
    /// than `threshold`, if there is one (BIG-1058).
    private nonisolated static func recordedItemAcross(
        rangeStart: Date, rangeEnd: Date, threshold: TimeInterval, db: GRDB.Database
    ) throws -> String? {
        try TimelineItemBase
            .filter(TimelineItemBase.Columns.deleted == false && TimelineItemBase.Columns.disabled == false)
            .filter(TimelineItemBase.Columns.startDate < rangeEnd && TimelineItemBase.Columns.endDate > rangeStart)
            .fetchAll(db)
            .first { base in
                guard let range = base.dateRange else { return false }
                let overlap = min(range.end, rangeEnd).timeIntervalSince(max(range.start, rangeStart))
                guard overlap > threshold else { return false }
                return try !LocomotionSample
                    .filter(LocomotionSample.Columns.timelineItemId == base.id)
                    .filter(LocomotionSample.Columns.recordingState != RecordingState.off.rawValue)
                    .isEmpty(db)
            }?.id
    }

    private static var refusedGapPairsLogged: Set<String> = []

    private static func logRefusedGap(between firstItem: TimelineItem, and secondItem: TimelineItem, across: String, rangeStart: Date, rangeEnd: Date) {
        if refusedGapPairsLogged.count > 500 { refusedGapPairsLogged.removeAll() }
        guard refusedGapPairsLogged.insert("\(firstItem.id)|\(secondItem.id)").inserted else { return }
        Log.info("createDataGapItem: \(String(across.prefix(8))) lies across the range between \(firstItem.debugShortId) and \(secondItem.debugShortId) (\(rangeStart)…\(rangeEnd)); not creating the gap (BIG-1058)", subsystem: .timeline)
    }
}
