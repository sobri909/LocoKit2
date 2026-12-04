//
//  DeletedItemSampleImportTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-04
//
//  BIG-1058: what a restore does with a week file that holds samples of an item the backup says is
//  deleted. A backup gets into that state when an item is deleted together with its samples (edge
//  healing removing a misplaced data gap): the item's file is rewritten, since the item row was saved,
//  and the week's sample file is not, since a deleted sample leaves no newer `lastSaved` behind.
//  Before this, the first such sample raised in `LocomotionSample_BEFORE_INSERT_deleted_check`, which
//  failed its batch of up to 1,000 samples, and `ImportManager` then skipped the rest of that week's file.
//

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class DeletedItemSampleImportTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let coordinate = CLLocationCoordinate2D(latitude: -36.8485, longitude: 174.7633)

    private static func sample(at date: Date, recordingState: RecordingState, itemId: String) -> LocomotionSample {
        let location = CLLocation(
            coordinate: coordinate, altitude: 10, horizontalAccuracy: 10, verticalAccuracy: 10,
            course: 0, speed: 0, timestamp: date
        )
        var sample = LocomotionSample(date: date, movingState: .stationary, recordingState: recordingState, location: location)
        sample.timelineItemId = itemId
        return sample
    }

    /// One batch as a backup's week file can hold it: the two markers of a data gap that has since been
    /// deleted, a recorded sample that names the same deleted item, and a sample of a live visit. The
    /// batch goes in without an error; the markers are left out, the recorded sample is kept as an
    /// orphan under the deleted item's id, and the visit's sample is unaffected.
    func testSamplesOfADeletedItemDoNotFailTheBatch() async throws {
        let start = TimelineTestFixtures.freshWindow()

        // the database as the restore's item phase leaves it: a live visit, and the gap stored as deleted
        let (visitId, gapId, markers) = try await Database.pool.write { db in
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 3, at: Self.coordinate, db: db)
            let gap = try TimelineTestFixtures.makeDataGap(start: start.addingTimeInterval(3600), duration: 3600, at: Self.coordinate, db: db)
            let gapSamples = LocomotionSample.filter(LocomotionSample.Columns.timelineItemId == gap.id)
            let markers = try gapSamples.order(LocomotionSample.Columns.date).fetchAll(db)
            try gapSamples.deleteAll(db)
            guard var base = try TimelineItemBase.fetchOne(db, key: gap.id) else { throw TimelineError.itemNotFound }
            try base.updateChanges(db) { $0.deleted = true }
            return (visit.id, gap.id, markers)
        }
        XCTAssertEqual(markers.count, 2, "staging: the gap's two markers, as the week file still holds them")
        XCTAssertEqual(markers.map(\.timelineItemId), [gapId, gapId], "staging: each names the gap")

        let recorded = Self.sample(at: start.addingTimeInterval(90 * 60), recordingState: .recording, itemId: gapId)
        let ofTheVisit = Self.sample(at: start.addingTimeInterval(10 * 60), recordingState: .recording, itemId: visitId)
        let batch = markers + [recorded, ofTheVisit]

        let result = try await Database.pool.write { db in
            try SampleImportProcessor.processBatch(
                samples: batch,
                validItemIds: [visitId, gapId],
                itemDisabledStates: [visitId: false, gapId: false],
                db: db
            )
        }

        XCTAssertEqual(result.deletedGapMarkerCount, 2, "the two markers are counted as left out")
        XCTAssertEqual(result.insertedCount, 2, "the other two samples are inserted")
        XCTAssertEqual(result.orphans[gapId]?.map(\.id), [recorded.id], "the recorded sample is an orphan under the deleted item's id")
        XCTAssertEqual(result.orphanCount, 1)

        let stored = try await Database.pool.read { db in
            try LocomotionSample.filter(batch.map(\.id).contains(LocomotionSample.Columns.id)).fetchAll(db)
        }
        let storedById = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        for marker in markers {
            XCTAssertNil(storedById[marker.id], "a deleted gap's marker is not in the database")
        }
        XCTAssertNotNil(storedById[recorded.id], "the recorded sample is in the database")
        XCTAssertNil(storedById[recorded.id]?.timelineItemId, "with no item")
        XCTAssertEqual(storedById[ofTheVisit.id]?.timelineItemId, visitId, "the live visit's sample went to the visit")
    }
}
