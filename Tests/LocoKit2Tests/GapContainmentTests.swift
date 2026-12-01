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

    // MARK: - Helpers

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
