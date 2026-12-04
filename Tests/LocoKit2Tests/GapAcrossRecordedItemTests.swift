//
//  GapAcrossRecordedItemTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-04
//
//  BIG-1058: `createDataGapItem` writes no gap across recorded data. Two items that overlap each other
//  by more than the direct-connect threshold are not linked to each other (each is outside the other's
//  nearest-item search), and a heal of the later one could then reach back past the earlier one to the
//  item before it and write a gap across the earlier one. Which heal ran first decided it.
//

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class GapAcrossRecordedItemTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let coordinate = CLLocationCoordinate2D(latitude: -36.8485, longitude: 174.7633)

    private struct Staged {
        let start: Date
        let first: String
        let earlier: String
        let later: String
    }

    /// first (visit, minutes 0…4) · earlier (visit, minutes 5…104) and later (trip, minutes 60…119):
    /// `earlier` and `later` overlap by 44 minutes. None linked.
    private static func stageAnOverlappingPair() async throws -> Staged {
        let start = TimelineTestFixtures.freshWindow()
        return try await Database.pool.write { db in
            let first = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: coordinate, db: db)
            let earlier = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(5 * 60), count: 100, at: coordinate, db: db)
            let later = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(60 * 60), count: 60, at: coordinate, db: db)
            return Staged(start: start, first: first.id, earlier: earlier.id, later: later.id)
        }
    }

    /// Every live item in the staged window: the three staged ones and no gap, with the edges the two
    /// heal orders must both end on.
    private static func assertNoGapAndTheSameEdges(_ staged: Staged, file: StaticString = #filePath, line: UInt = #line) async throws {
        let bases = try await Database.pool.read { db in
            try TimelineItemBase
                .filter(TimelineItemBase.Columns.deleted == false)
                .filter(TimelineItemBase.Columns.startDate >= staged.start.addingTimeInterval(-3600))
                .filter(TimelineItemBase.Columns.startDate < staged.start.addingTimeInterval(4 * 3600))
                .fetchAll(db)
        }
        XCTAssertEqual(Set(bases.map(\.id)), [staged.first, staged.earlier, staged.later], "the three staged items and nothing else: no gap was written", file: file, line: line)
        XCTAssertEqual(bases.filter { $0.isDataGap == true }.count, 0, "none of them a data gap", file: file, line: line)

        let byId = Dictionary(uniqueKeysWithValues: bases.map { ($0.id, $0) })
        XCTAssertEqual(byId[staged.first]?.nextItemId, staged.earlier, "the first item leads to the earlier of the pair, a minute after it", file: file, line: line)
        XCTAssertEqual(byId[staged.earlier]?.previousItemId, staged.first, file: file, line: line)
        XCTAssertNil(byId[staged.earlier]?.nextItemId, "the earlier item's next edge stays nil: the later one overlaps it by more than the threshold", file: file, line: line)
        XCTAssertNil(byId[staged.later]?.previousItemId, "and the later item's previous edge stays nil", file: file, line: line)
    }

    /// The later item healed first: its nearest previous candidate is the first item, an hour back, and
    /// the range between them lies across the earlier item's first 55 minutes. No gap is written.
    func testHealingTheLaterItemFirstWritesNoGapAcrossTheEarlierOne() async throws {
        let staged = try await Self.stageAnOverlappingPair()

        for _ in 0..<2 {
            try await TimelineProcessor.healEdges(itemId: staged.later)
            try await TimelineProcessor.healEdges(itemId: staged.earlier)
            try await TimelineProcessor.healEdges(itemId: staged.first)
        }

        try await Self.assertNoGapAndTheSameEdges(staged)
    }

    /// The other order ends in the same place.
    func testHealingTheEarlierItemFirstEndsTheSame() async throws {
        let staged = try await Self.stageAnOverlappingPair()

        for _ in 0..<2 {
            try await TimelineProcessor.healEdges(itemId: staged.first)
            try await TimelineProcessor.healEdges(itemId: staged.earlier)
            try await TimelineProcessor.healEdges(itemId: staged.later)
        }

        try await Self.assertNoGapAndTheSameEdges(staged)
    }

    /// The ticket's 2023-11-19 shape: the same pair with a stored gap between them, linked earlier →
    /// gap → later, its markers at the later item's start and the earlier item's end. Healing the gap
    /// removes it (it starts 44 minutes before its previous item ends) and heals both of the pair; no
    /// gap is written in its place, then or on the passes after.
    func testAMisplacedGapBetweenAnOverlappingPairIsRemovedAndNotRewritten() async throws {
        let staged = try await Self.stageAnOverlappingPair()
        let gapId = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: staged.start.addingTimeInterval(60 * 60), duration: 44 * 60, at: Self.coordinate, db: db)
            try TimelineTestFixtures.link(db, staged.earlier, gap.id, staged.later)
            return gap.id
        }

        try await TimelineProcessor.healEdges(itemId: gapId)

        let gapDeleted = try await Database.pool.read { db in
            try TimelineItemBase.fetchOne(db, key: gapId)?.deleted
        }
        XCTAssertEqual(gapDeleted, true, "the gap between the overlapping pair is deleted")
        try await Self.assertNoGapAndTheSameEdges(staged)

        for _ in 0..<2 {
            try await TimelineProcessor.healEdges(itemId: staged.later)
            try await TimelineProcessor.healEdges(itemId: staged.earlier)
            try await TimelineProcessor.healEdges(itemId: staged.first)
        }
        try await Self.assertNoGapAndTheSameEdges(staged)
    }

    /// Only recorded data stops a gap. Another data gap lying across an hour of the range does not, and
    /// neither does an item with no samples left that still has its dates.
    func testAGapOrAnEmptiedItemAcrossTheRangeDoesNotStopTheGap() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (firstId, secondId) = try await Database.pool.write { db in
            let first = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: Self.coordinate, db: db)
            let second = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(240 * 60), count: 30, at: Self.coordinate, db: db)
            _ = try TimelineTestFixtures.makeDataGap(start: start.addingTimeInterval(30 * 60), duration: 60 * 60, at: Self.coordinate, db: db)
            // an item across minutes 120…179 whose samples are then deleted outright, which leaves its dates
            let emptied = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(120 * 60), count: 60, at: Self.coordinate, db: db)
            try LocomotionSample.filter(LocomotionSample.Columns.timelineItemId == emptied.id).deleteAll(db)
            return (first.id, second.id)
        }
        let acrossTheRange = try await Database.pool.read { db in
            try TimelineItemBase
                .filter(TimelineItemBase.Columns.deleted == false)
                .filter(TimelineItemBase.Columns.startDate > start.addingTimeInterval(10 * 60))
                .filter(TimelineItemBase.Columns.endDate < start.addingTimeInterval(200 * 60))
                .fetchCount(db)
        }
        XCTAssertEqual(acrossTheRange, 2, "staging: the gap and the emptied item both still have their dates inside the range")
        guard let first = try await TimelineItem.fetchItem(itemId: firstId, includeSamples: false),
              let second = try await TimelineItem.fetchItem(itemId: secondId, includeSamples: false) else {
            return XCTFail("staging: items not found")
        }

        let written = try await TimelineProcessor.createDataGapItem(between: first, and: second)

        XCTAssertTrue(written, "neither a data gap nor an emptied item across the range stops the gap")
    }

    /// Asked for a gap between two items the wrong way round (the second ends before the first starts),
    /// `createDataGapItem` writes nothing: the range would cover both of them.
    func testAGapIsNotWrittenTheWrongWayRound() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let (earlierId, laterId) = try await Database.pool.write { db in
            let earlier = try TimelineTestFixtures.makeItem(isVisit: false, start: start, count: 40, at: Self.coordinate, db: db)
            let later = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(40 * 60), count: 25, at: Self.coordinate, db: db)
            return (earlier.id, later.id)
        }
        guard let earlier = try await TimelineItem.fetchItem(itemId: earlierId, includeSamples: false),
              let later = try await TimelineItem.fetchItem(itemId: laterId, includeSamples: false) else {
            return XCTFail("staging: items not found")
        }

        let written = try await TimelineProcessor.createDataGapItem(between: later, and: earlier)

        XCTAssertFalse(written, "no gap from the later item's end back to the earlier item's start")
        let (earlierNow, laterNow) = try await Database.pool.read { db in
            (try TimelineItemBase.fetchOne(db, key: earlierId), try TimelineItemBase.fetchOne(db, key: laterId))
        }
        XCTAssertNil(earlierNow?.previousItemId, "the earlier item's edges are untouched")
        XCTAssertNil(laterNow?.nextItemId, "and the later item's")
    }

    /// The threshold from both sides, with a third item lying across the far end of the range: ten
    /// minutes of overlap is what edge steals leave and does not stop the gap; sixteen does.
    func testAThirdItemStopsTheGapOnlyPastTheThreshold() async throws {
        for (overlapMinutes, expected) in [(10, true), (16, false)] {
            let start = TimelineTestFixtures.freshWindow()
            let (firstId, secondId) = try await Database.pool.write { db in
                // first: minutes 0…4; second: from minute 120; third: ends 20 minutes into `second`
                // and starts `overlapMinutes` before it
                let first = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: Self.coordinate, db: db)
                let second = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(120 * 60), count: 30, at: Self.coordinate, db: db)
                _ = try TimelineTestFixtures.makeItem(isVisit: false, start: start.addingTimeInterval(Double(120 - overlapMinutes) * 60), count: overlapMinutes + 21, at: Self.coordinate, db: db)
                return (first.id, second.id)
            }
            guard let first = try await TimelineItem.fetchItem(itemId: firstId, includeSamples: false),
                  let second = try await TimelineItem.fetchItem(itemId: secondId, includeSamples: false) else {
                return XCTFail("staging: items not found")
            }

            let written = try await TimelineProcessor.createDataGapItem(between: first, and: second)

            XCTAssertEqual(written, expected, "a third item across \(overlapMinutes) minutes of the range")
        }
    }
}
