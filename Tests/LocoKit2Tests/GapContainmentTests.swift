//
//  GapContainmentTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-01
//
//  BIG-1058: two faults in edge healing that together delete an item the user can see.
//
//  1. The nearest-item search behind a nil edge took the closest item on EITHER side. With a longer real
//     gap before an item than the span to the end of the item after it, healing the previous edge chose
//     the item after, and since that is more than the direct-connect threshold away it wrote a "data gap"
//     between the two the wrong way round: a gap item whose two samples sit at the later item's end and
//     the earlier item's start, so its date range covers both. (A real case: a workout imported 101
//     minutes after the last recorded item, with a 25-minute visit after it.)
//  2. The containment move took any live item whose range covers the healed item as its container, a
//     data gap included, so the next heal of the item after moved its samples into that gap and deleted it.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class GapContainmentTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let coordinate = CLLocationCoordinate2D(latitude: -36.8485, longitude: 174.7633)

    // MARK: - 1. which side a nil edge heals toward

    /// The 2025-08-10 shape. `before` ends 101 minutes ahead of `imported` (a locked trip with no edges,
    /// as an import writes one); `after` is a visit that starts a minute after it and ends 64 minutes
    /// after its start. The end nearest to `imported`'s start is `after`'s, on the wrong side.
    func testPreviousEdgeHealsTowardTheItemBeforeNotTheOneAfter() async throws {
        let staged = try await Self.stageImportAfterALongGap()

        try await TimelineProcessor.healEdges(itemId: staged.imported)

        let importedEdges = try await Self.edges(of: staged.imported)
        let gapId = try XCTUnwrap(importedEdges.previous, "the imported trip's previous edge is healed")
        let gap = try await Self.item(gapId)
        XCTAssertTrue(try gap.isDataGap, "101 minutes is past the direct-connect threshold, so the edge is a data gap")
        XCTAssertEqual(gap.base.previousItemId, staged.before, "the gap follows the item before the import")
        XCTAssertEqual(gap.base.nextItemId, staged.imported, "and leads to the import")
        let importedStart = try await Self.item(staged.imported).dateRange?.start
        XCTAssertEqual(gap.dateRange?.end, importedStart, "the gap ends where the import starts")
        XCTAssertEqual(importedEdges.next, staged.after, "the import's next edge is the visit a minute after it")
    }

    /// The same shape through every heal a processing pass makes, twice over: the visit after the import
    /// must still be there with its own samples. On the unfixed code the first pass already loses it:
    /// healing the import writes the backwards gap, and healing the visit straight after moves its samples
    /// into that gap and deletes it.
    func testTheItemAfterAnImportSurvivesTwoHealingPasses() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        // the items an import's own processing touches; `before` is not among them
        let ids = [staged.imported, staged.after, staged.later]

        for _ in 0..<2 {
            for id in ids {
                try await TimelineProcessor.healEdges(itemId: id)
            }
        }

        let after = try await Self.item(staged.after)
        XCTAssertFalse(after.deleted, "the visit after the import is not deleted")
        XCTAssertEqual(after.samples?.count, 25, "and keeps its 25 samples")
        let laterEdges = try await Self.edges(of: staged.later)
        XCTAssertEqual(laterEdges.previous, staged.after, "the trip after that visit links back to it")
    }

    /// The mirror case for a next edge: `imported` ends 101 minutes before `later`, and the item before
    /// it starts only 64 minutes before its end.
    func testNextEdgeHealsTowardTheItemAfterNotTheOneBefore() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (earlier, imported, later) = try await Database.pool.write { db in
            let earlier = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 25, at: Self.coordinate, db: db)
            let imported = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(25 * 60), count: 40, at: Self.coordinate, locked: true, db: db)
            let later = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval((64 + 101) * 60), count: 5, at: Self.coordinate, db: db)
            return (earlier.id, imported.id, later.id)
        }

        try await TimelineProcessor.healEdges(itemId: imported)

        let importedEdges = try await Self.edges(of: imported)
        XCTAssertEqual(importedEdges.previous, earlier, "the import's previous edge is the visit a minute before it")
        let gapId = try XCTUnwrap(importedEdges.next, "the imported trip's next edge is healed")
        let gap = try await Self.item(gapId)
        XCTAssertTrue(try gap.isDataGap)
        XCTAssertEqual(gap.base.previousItemId, imported, "the gap follows the import")
        XCTAssertEqual(gap.base.nextItemId, later, "and leads to the item after it")
    }

    /// Control: an overlap inside the direct-connect threshold still links. `earlier` ends ten minutes
    /// after `item` starts, and nothing else is near.
    func testAShortOverlapStillLinksDirectly() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (earlier, item) = try await Database.pool.write { db in
            let earlier = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 31, at: Self.coordinate, db: db)
            let item = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(20 * 60), count: 30, at: Self.coordinate, locked: true, db: db)
            return (earlier.id, item.id)
        }

        try await TimelineProcessor.healEdges(itemId: item)

        let itemEdges = try await Self.edges(of: item)
        XCTAssertEqual(itemEdges.previous, earlier, "an item ending ten minutes into this one is still its previous item")
    }

    /// A short item with a short item after it: `after` ends 14 minutes after `imported` starts, inside
    /// the direct-connect threshold, so a bound on its end date alone would still take it as the previous
    /// item and link the two backwards. A previous item is one that starts before this one.
    func testAShortItemAfterIsNotTakenAsThePreviousItem() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let importStart = start.addingTimeInterval((4 + 101) * 60)
        let (before, imported, after) = try await Database.pool.write { db in
            let before = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: Self.coordinate, db: db)
            let imported = try TimelineTestFixtures.makeItem(isVisit: false, start: importStart, count: 10, at: Self.coordinate, locked: true, db: db)
            let after = try TimelineTestFixtures.makeItem(isVisit: true, start: importStart.addingTimeInterval(10 * 60), count: 5, at: Self.coordinate, db: db)
            return (before.id, imported.id, after.id)
        }

        try await TimelineProcessor.healEdges(itemId: imported)

        let importedEdges = try await Self.edges(of: imported)
        XCTAssertEqual(importedEdges.next, after, "the visit after the import is its next item")
        let previousId = try XCTUnwrap(importedEdges.previous, "the import's previous edge is healed")
        XCTAssertNotEqual(previousId, after, "and is not also its previous item")
        let gap = try await Self.item(previousId)
        XCTAssertTrue(try gap.isDataGap, "the previous edge is a data gap back to the item 101 minutes before")
        XCTAssertEqual(gap.base.previousItemId, before)
    }

    /// The threshold, pinned from the other side: `earlier` ends sixteen minutes after `item` starts.
    /// It is not a previous item, and no data gap is written over the overlap.
    func testAnOverlapPastTheThresholdNeitherLinksNorWritesAGap() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (earlier, item) = try await Database.pool.write { db in
            let earlier = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 37, at: Self.coordinate, db: db)
            let item = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(20 * 60), count: 30, at: Self.coordinate, locked: true, db: db)
            return (earlier.id, item.id)
        }

        try await TimelineProcessor.healEdges(itemId: item)

        let itemEdges = try await Self.edges(of: item)
        XCTAssertNil(itemEdges.previous, "an item that overlaps this one's start by more than the threshold is not linked")
        let earlierEdges = try await Self.edges(of: earlier)
        XCTAssertNil(earlierEdges.next, "and no gap is written between them")
    }

    // MARK: - 2. what may be a container

    /// An unlocked visit inside a data gap's date range is not moved into the gap.
    func testAnItemInsideADataGapIsNotAbsorbedByIt() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (gap, inside) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: start, duration: 3 * 3600, at: Self.coordinate, db: db)
            let inside = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(3600), count: 10, at: Self.coordinate, db: db)
            return (gap.id, inside.id)
        }

        try await TimelineProcessor.healEdges(itemId: inside)

        let insideItem = try await Self.item(inside)
        XCTAssertFalse(insideItem.deleted, "the visit is not deleted")
        XCTAssertEqual(insideItem.samples?.count, 10, "and keeps its samples")
        let gapItem = try await Self.item(gap)
        XCTAssertEqual(gapItem.samples?.count, 2, "the gap still holds only its two samples")
    }

    /// Control: containment by an ordinary item still moves the samples and deletes the contained item,
    /// as before.
    func testAnItemInsideAnOrdinaryItemIsStillAbsorbed() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (container, inside) = try await Database.pool.write { db in
            let container = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 30, at: Self.coordinate, db: db)
            let inside = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(10 * 60 + 30), count: 3, at: Self.coordinate, db: db)
            return (container.id, inside.id)
        }

        try await TimelineProcessor.healEdges(itemId: inside)

        let insideItem = try await Self.item(inside)
        XCTAssertTrue(insideItem.deleted, "the contained trip is deleted")
        let containerItem = try await Self.item(container)
        XCTAssertEqual(containerItem.samples?.count, 33, "and its three samples are the container's")
    }

    /// With a data gap and an ordinary item both covering the healed item, containment still happens and
    /// the ordinary one is the container. This passes on the old code too in this layout (its unordered
    /// fetch returned the ordinary item), so it does not pin the fault; it is here against a change that
    /// would skip containment whenever a gap is among the covering items.
    func testAnOrdinaryContainerIsUsedWhenAGapAlsoCoversTheItem() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (gap, container, inside) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: start, duration: 3 * 3600, at: Self.coordinate, db: db)
            let container = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(3600), count: 30, at: Self.coordinate, db: db)
            let inside = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(3600 + 10 * 60 + 30), count: 3, at: Self.coordinate, db: db)
            return (gap.id, container.id, inside.id)
        }

        try await TimelineProcessor.healEdges(itemId: inside)

        let insideItem = try await Self.item(inside)
        XCTAssertTrue(insideItem.deleted, "the contained trip is deleted")
        let containerItem = try await Self.item(container)
        XCTAssertEqual(containerItem.samples?.count, 33, "its samples went to the ordinary container")
        let gapItem = try await Self.item(gap)
        XCTAssertEqual(gapItem.samples?.count, 2, "and none to the gap")
    }

    /// The stored state itself, as found in real data: trip → visit → gap → trip, the gap written the
    /// wrong way round by the old search, the trip after the visit unlinked. Two passes over the four
    /// must leave the visit alone. (Which of the visit and the gap the last trip links back to is a tie
    /// on their equal end dates, so it is not asserted.)
    func testTheStoredCycleNoLongerCostsTheVisit() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        guard let visit = try await TimelineItem.fetchItem(itemId: staged.after, includeSamples: false),
              let trip = try await TimelineItem.fetchItem(itemId: staged.imported, includeSamples: false) else {
            return XCTFail("staging: items not found")
        }
        let written = try await TimelineProcessor.createDataGapItem(between: visit, and: trip)
        XCTAssertTrue(written, "staging: the wrong-way gap is written")
        try await Database.pool.write { db in
            try TimelineTestFixtures.link(db, staged.imported, staged.after)
        }
        let visitEdges = try await Self.edges(of: staged.after)
        let gapId = try XCTUnwrap(visitEdges.next, "staging: the visit's next edge is the gap")
        let tripEdges = try await Self.edges(of: staged.imported)
        XCTAssertEqual(tripEdges.previous, gapId, "staging: the trip's previous edge is the gap")
        XCTAssertEqual(tripEdges.next, staged.after, "staging: the trip's next edge is the visit")

        for _ in 0..<2 {
            for id in [staged.imported, staged.after, gapId, staged.later] {
                try await TimelineProcessor.healEdges(itemId: id)
            }
        }

        let after = try await Self.item(staged.after)
        XCTAssertFalse(after.deleted, "the visit inside the wrong-way gap is not deleted")
        XCTAssertEqual(after.samples?.count, 25, "and keeps its 25 samples")
        let laterEdges = try await Self.edges(of: staged.later)
        XCTAssertNotNil(laterEdges.previous, "the trip after the visit gets a previous edge")
    }

    // MARK: - 3. a gap already stored out of place is removed

    /// The rule on date ranges alone, in minutes from an arbitrary instant; the gap runs 100 to 200.
    func testTheMisplacedGapRule() {
        let origin = Date(timeIntervalSince1970: 1_000_000_000)
        func range(_ from: Double, _ to: Double) -> DateInterval {
            DateInterval(start: origin.addingTimeInterval(from * 60), end: origin.addingTimeInterval(to * 60))
        }
        func reason(previous: DateInterval?, next: DateInterval?) -> String? {
            TimelineProcessor.misplacedGapReason(gap: range(100, 200), previous: previous, next: next, threshold: 15 * 60)
        }

        XCTAssertNil(reason(previous: range(50, 100), next: range(200, 250)), "a gap between its two neighbours")
        XCTAssertNil(reason(previous: range(100, 100), next: range(200, 200)), "zero-length neighbours at its two ends")
        XCTAssertNil(reason(previous: range(50, 110), next: range(190, 250)), "ten-minute overlaps are inside the threshold")
        XCTAssertNil(reason(previous: range(50, 115), next: range(185, 250)), "and so is the threshold exactly")
        XCTAssertNil(reason(previous: nil, next: nil), "no neighbours, nothing to compare")

        XCTAssertEqual(reason(previous: range(50, 116), next: nil), "starts 960 s before its previous item ends")
        XCTAssertEqual(reason(previous: nil, next: range(184, 250)), "ends 960 s after its next item starts")
        XCTAssertEqual(reason(previous: range(101, 105), next: nil), "covers its previous item", "a short previous item inside it")
        XCTAssertEqual(reason(previous: nil, next: range(195, 199)), "covers its next item", "a short next item inside it")
        XCTAssertEqual(reason(previous: range(160, 200), next: range(100, 140)), "starts 6000 s before its previous item ends",
                       "written the wrong way round: both neighbours inside it, and the previous one is tested first")
    }

    /// The stored cycle again (trip → visit → gap → trip), healed from the gap: the gap goes, with its
    /// two samples, and the same heal leaves a gap where the recording really stopped, from the item
    /// before the import to the import.
    func testAStoredWrongWayGapIsRemovedAndARightWayGapWritten() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        let gapId = try await Self.stageWrongWayGap(staged)
        let gapSampleIds = try await Self.item(gapId).samples?.map(\.id) ?? []
        XCTAssertEqual(gapSampleIds.count, 2, "staging: the gap holds its two samples")

        try await TimelineProcessor.healEdges(itemId: gapId)

        let oldGap = try await Self.item(gapId)
        XCTAssertTrue(oldGap.deleted, "the wrong-way gap is deleted")
        let leftover = try await Database.pool.read { db in
            try LocomotionSample.filter(gapSampleIds.contains(LocomotionSample.Columns.id)).fetchCount(db)
        }
        XCTAssertEqual(leftover, 0, "and its two samples are deleted with it, not orphaned")

        let after = try await Self.item(staged.after)
        XCTAssertFalse(after.deleted, "the visit it covered is untouched")
        XCTAssertEqual(after.samples?.count, 25, "with its 25 samples")
        let afterEdges = try await Self.edges(of: staged.after)
        XCTAssertEqual(afterEdges.previous, staged.imported, "still after the imported trip")
        XCTAssertEqual(afterEdges.next, staged.later, "and its next edge heals to the trip a minute after it")

        let importedEdges = try await Self.edges(of: staged.imported)
        let newGapId = try XCTUnwrap(importedEdges.previous, "the imported trip has a previous item again")
        let newGap = try await Self.item(newGapId)
        XCTAssertTrue(try newGap.isDataGap, "a data gap")
        XCTAssertEqual(newGap.base.previousItemId, staged.before, "after the item before the import")
        let before = try await Self.item(staged.before)
        let imported = try await Self.item(staged.imported)
        XCTAssertEqual(newGap.dateRange?.start, before.dateRange?.end, "from that item's end")
        XCTAssertEqual(newGap.dateRange?.end, imported.dateRange?.start, "to the import's start")
    }

    /// Control: a gap that sits between its neighbours is healed like any other item and kept.
    func testARightWayGapIsLeftAlone() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        guard let before = try await TimelineItem.fetchItem(itemId: staged.before, includeSamples: false),
              let imported = try await TimelineItem.fetchItem(itemId: staged.imported, includeSamples: false) else {
            return XCTFail("staging: items not found")
        }
        let written = try await TimelineProcessor.createDataGapItem(between: before, and: imported)
        XCTAssertTrue(written, "staging: the gap is written")
        let importedEdges = try await Self.edges(of: staged.imported)
        let gapId = try XCTUnwrap(importedEdges.previous, "staging: the import's previous edge is the gap")

        try await TimelineProcessor.healEdges(itemId: gapId)

        let gap = try await Self.item(gapId)
        XCTAssertFalse(gap.deleted, "the gap is kept")
        XCTAssertEqual(gap.samples?.count, 2, "with its two samples")
        XCTAssertEqual(gap.base.previousItemId, staged.before)
        XCTAssertEqual(gap.base.nextItemId, staged.imported)
    }

    /// A locked gap is never deleted, wherever it sits (an import's own gap is the importer's business).
    /// The lock is read in one place, inside the write.
    func testALockedWrongWayGapIsLeftAlone() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        let gapId = try await Self.stageWrongWayGap(staged)
        try await Database.pool.write { db in
            guard var base = try TimelineItemBase.fetchOne(db, key: gapId) else { throw TimelineError.itemNotFound }
            try base.updateChanges(db) { $0.locked = true }
        }

        try await TimelineProcessor.healEdges(itemId: gapId)

        let gap = try await Self.item(gapId)
        XCTAssertFalse(gap.deleted, "the locked gap is kept")
        XCTAssertEqual(gap.samples?.count, 2, "with its two samples")
    }

    /// A gap with a confirmed activity type on a sample carries the user's instruction to the processor,
    /// and deleting its samples would delete that. It is left alone too, misplaced or not, and that
    /// means exactly as stored: its edges, the wrong-way cycle among them, stay as they are.
    func testAConfirmedWrongWayGapIsLeftAlone() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        let gapId = try await Self.stageWrongWayGap(staged)
        let confirmedId = try await Database.pool.write { db in
            guard var sample = try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == gapId)
                .order(LocomotionSample.Columns.date)
                .fetchOne(db) else { throw TimelineError.itemNotFound }
            try sample.updateChanges(db) { $0.confirmedActivityType = .walking }
            return sample.id
        }

        try await TimelineProcessor.healEdges(itemId: gapId)

        let gap = try await Self.item(gapId)
        XCTAssertFalse(gap.deleted, "the confirmed gap is kept")
        XCTAssertEqual(gap.samples?.count, 2, "with its two samples")
        XCTAssertEqual(gap.samples?.first { $0.id == confirmedId }?.confirmedActivityType, .walking, "and the confirmation")
        XCTAssertEqual(gap.base.previousItemId, staged.after, "its stored edges are untouched: still after the visit")
        XCTAssertEqual(gap.base.nextItemId, staged.imported, "and still leading back to the import")
    }

    /// What the two earlier fixes leave behind once a pass has run over the stored cycle: one gap from
    /// the item before the import to the END of the visit after it, linked before → gap → import, so
    /// right way round and running on over the import and the visit. It goes too, and a gap that stops
    /// at the import's start is written in its place.
    func testAGapThatRunsOnPastItsNextItemIsRemoved() async throws {
        let staged = try await Self.stageImportAfterALongGap()
        let before = try await Self.item(staged.before)
        let after = try await Self.item(staged.after)
        guard let beforeEnd = before.dateRange?.end, let afterEnd = after.dateRange?.end else {
            return XCTFail("staging: date ranges missing")
        }
        let gapId = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: beforeEnd, duration: afterEnd.timeIntervalSince(beforeEnd), at: Self.coordinate, db: db)
            try TimelineTestFixtures.link(db, staged.before, gap.id, staged.imported, staged.after, staged.later)
            return gap.id
        }

        try await TimelineProcessor.healEdges(itemId: gapId)

        let oldGap = try await Self.item(gapId)
        XCTAssertTrue(oldGap.deleted, "the overlong gap is deleted")
        let importedEdges = try await Self.edges(of: staged.imported)
        let newGapId = try XCTUnwrap(importedEdges.previous, "the import has a previous item again")
        let newGap = try await Self.item(newGapId)
        let imported = try await Self.item(staged.imported)
        XCTAssertTrue(try newGap.isDataGap, "a data gap")
        XCTAssertEqual(newGap.base.previousItemId, staged.before)
        XCTAssertEqual(newGap.dateRange?.start, beforeEnd, "from the end of the item before")
        XCTAssertEqual(newGap.dateRange?.end, imported.dateRange?.start, "to the import's start, no further")
        let afterNow = try await Self.item(staged.after)
        XCTAssertFalse(afterNow.deleted, "the visit is untouched")
        XCTAssertEqual(afterNow.samples?.count, 25)
        let afterEdges = try await Self.edges(of: staged.after)
        XCTAssertEqual(afterEdges.previous, staged.imported)
        XCTAssertEqual(afterEdges.next, staged.later)
    }

    // MARK: - 4. what orphan adoption may adopt into

    /// An enabled orphan dated inside a data gap is not adopted into the gap: it gets an item of its
    /// own, and the gap stays a gap by its samples.
    func testAnOrphanInsideADataGapIsNotAdoptedIntoIt() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (gapId, orphanId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: start, duration: 3 * 3600, at: Self.coordinate, db: db)
            let date = start.addingTimeInterval(3600)
            let location = CLLocation(
                coordinate: Self.coordinate, altitude: 10, horizontalAccuracy: 10, verticalAccuracy: 10,
                course: 0, speed: 0, timestamp: date
            )
            let orphan = LocomotionSample(date: date, movingState: .stationary, recordingState: .recording, location: location)
            try orphan.insert(db)
            return (gap.id, orphan.id)
        }

        try await TimelineProcessor.adoptOrphanedSamples()

        let home = try await Database.pool.read { db in
            try LocomotionSample.fetchOne(db, key: orphanId)?.timelineItemId
        }
        XCTAssertNotNil(home, "the orphan is given an item")
        XCTAssertNotEqual(home, gapId, "and it is not the gap")
        let gap = try await Self.item(gapId)
        XCTAssertEqual(gap.samples?.count, 2, "the gap still holds only its two samples")
        XCTAssertTrue(try gap.isDataGap, "and is still a gap")
    }

    /// A recording-off orphan inside a data gap does go into the gap, which stays a gap with it. Turned
    /// away, it would be given a one-sample item of its own, itself gap-shaped.
    func testARecordingOffOrphanInsideADataGapJoinsIt() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (gapId, orphanId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: start, duration: 3 * 3600, at: Self.coordinate, db: db)
            let orphan = Self.orphan(at: start.addingTimeInterval(3600), recordingState: .off)
            try orphan.insert(db)
            return (gap.id, orphan.id)
        }

        try await TimelineProcessor.adoptOrphanedSamples()

        let home = try await Database.pool.read { db in
            try LocomotionSample.fetchOne(db, key: orphanId)?.timelineItemId
        }
        XCTAssertEqual(home, gapId, "the recording-off orphan is adopted into the gap")
        let gap = try await Self.item(gapId)
        XCTAssertEqual(gap.samples?.count, 3, "which holds it beside its two markers")
        XCTAssertTrue(try gap.isDataGap, "and is still a gap")
    }

    /// Rows the one-time fill has not reached have no stored flag (BIG-1062), and the fill runs
    /// unawaited at launch while adoption runs in startup. With the flag NULL the answer is computed:
    /// a gap still takes no recorded orphan, and an ordinary item still adopts one.
    func testAnItemWithNoStoredFlagIsJudgedByItsSamples() async throws {
        let gapStart = TimelineTestFixtures.freshWindow()
        let (gapId, gapOrphanId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: gapStart, duration: 3 * 3600, at: Self.coordinate, db: db)
            let orphan = Self.orphan(at: gapStart.addingTimeInterval(3600), recordingState: .recording)
            try orphan.insert(db)
            return (gap.id, orphan.id)
        }
        let visitStart = TimelineTestFixtures.freshWindow()
        let (visitId, visitOrphanId) = try await Database.pool.write { db in
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: visitStart, count: 10, at: Self.coordinate, db: db)
            let orphan = Self.orphan(at: visitStart.addingTimeInterval(270), recordingState: .recording)
            try orphan.insert(db)
            return (visit.id, orphan.id)
        }
        let unflagged = try await Database.pool.write { db -> Int in
            try TimelineItemBase
                .filter([gapId, visitId].contains(TimelineItemBase.Columns.id))
                .updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: nil))
            return try TimelineItemBase
                .filter([gapId, visitId].contains(TimelineItemBase.Columns.id))
                .filter(TimelineItemBase.Columns.isDataGap == nil)
                .fetchCount(db)
        }
        XCTAssertEqual(unflagged, 2, "staging: neither row has a stored flag")

        try await TimelineProcessor.adoptOrphanedSamples()

        let (gapOrphanHome, visitOrphanHome) = try await Database.pool.read { db in
            (try LocomotionSample.fetchOne(db, key: gapOrphanId)?.timelineItemId,
             try LocomotionSample.fetchOne(db, key: visitOrphanId)?.timelineItemId)
        }
        XCTAssertNotNil(gapOrphanHome, "the orphan inside the gap is given an item")
        XCTAssertNotEqual(gapOrphanHome, gapId, "and it is not the gap, flag or no flag")
        XCTAssertEqual(visitOrphanHome, visitId, "the orphan inside the visit is adopted into it, flag or no flag")
    }

    // MARK: - Helpers

    private static func orphan(at date: Date, recordingState: RecordingState) -> LocomotionSample {
        let location = CLLocation(
            coordinate: coordinate, altitude: 10, horizontalAccuracy: 10, verticalAccuracy: 10,
            course: 0, speed: 0, timestamp: date
        )
        return LocomotionSample(date: date, movingState: .stationary, recordingState: recordingState, location: location)
    }

    /// The stored cycle: imported → after → gap → imported, the gap written from `after` back to
    /// `imported` as the old nearest-item search wrote it. Returns the gap's id.
    private static func stageWrongWayGap(_ staged: Staged) async throws -> String {
        guard let visitEnd = try await item(staged.after).dateRange?.end,
              let tripStart = try await item(staged.imported).dateRange?.start else {
            throw TimelineError.invalidItem("staging: date ranges missing")
        }
        // from fixtures: its two markers at the trip's start and the visit's end, linked visit → gap → trip
        return try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: tripStart, duration: visitEnd.timeIntervalSince(tripStart), at: coordinate, db: db)
            try TimelineTestFixtures.link(db, staged.imported, staged.after, gap.id, staged.imported)
            return gap.id
        }
    }

    private struct Staged {
        let before: String
        let imported: String
        let after: String
        let later: String
    }

    /// before (visit, 5 min) … 101 min … imported (locked trip, 40 samples) · after (visit, 25 samples) ·
    /// later (trip, 3 samples), none linked.
    private static func stageImportAfterALongGap() async throws -> Staged {
        let start = TimelineTestFixtures.freshWindow()
        let importStart = start.addingTimeInterval((4 + 101) * 60)
        return try await Database.pool.write { db in
            let before = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: coordinate, db: db)
            let imported = try TimelineTestFixtures.makeItem(isVisit: false, start: importStart, count: 40, at: coordinate, locked: true, db: db)
            let after = try TimelineTestFixtures.makeItem(isVisit: true, start: importStart.addingTimeInterval(40 * 60), count: 25, at: coordinate, db: db)
            let later = try TimelineTestFixtures.makeItem(isVisit: false, start: importStart.addingTimeInterval(65 * 60), count: 3, at: coordinate, db: db)
            return Staged(before: before.id, imported: imported.id, after: after.id, later: later.id)
        }
    }

    private static func edges(of id: String) async throws -> (previous: String?, next: String?) {
        try await Database.pool.read { db in
            guard let base = try TimelineItemBase.fetchOne(db, key: id) else { throw TimelineError.itemNotFound }
            return (base.previousItemId, base.nextItemId)
        }
    }

    private static func item(_ id: String) async throws -> TimelineItem {
        guard let item = try await TimelineItem.fetchItem(itemId: id, includeSamples: true) else {
            throw TimelineError.itemNotFound
        }
        return item
    }
}
