//
//  DataGapConfirmedTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-19
//
//  BIG-701: a data gap has nothing to confirm. `assignmentConfirmed` answers true for one, as
//  `assignmentCertain` already did, so a gap nobody has touched is in neither confirm list and nothing
//  can stamp the classifier's guess onto it. A recorded trip with no confirmed type is the control:
//  it is still unconfirmed.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class DataGapConfirmedTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let here = CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55)
    private static let there = CLLocationCoordinate2D(latitude: 13.76, longitude: 100.56)

    func testAnUntouchedGapIsConfirmedWithItsSamplesLoaded() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let gapId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeDataGap(start: window, duration: 39 * 60, at: Self.here, db: db).id
        }

        let fetched = try await TimelineItem.fetchItem(itemId: gapId, includeSamples: true)
        let gap = try XCTUnwrap(fetched)
        XCTAssertNotNil(gap.samples, "staging: fetched with samples")
        XCTAssertTrue(try gap.isDataGap, "staging: the item is a data gap")
        XCTAssertNil(gap.trip?.confirmedActivityType, "staging: nobody confirmed a type on it")

        XCTAssertTrue(gap.assignmentCertain, "a gap was already certain")
        XCTAssertTrue(gap.assignmentConfirmed, "a gap has nothing to confirm")
    }

    func testAnUntouchedGapIsConfirmedFromTheStoredColumn() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let gapId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeDataGap(start: window, duration: 39 * 60, at: Self.here, db: db).id
        }

        let fetched = try await TimelineItem.fetchItem(itemId: gapId, includeSamples: false)
        let gap = try XCTUnwrap(fetched)
        XCTAssertNil(gap.samples, "staging: fetched without samples")
        XCTAssertNil(gap.trip?.confirmedActivityType, "staging: nobody confirmed a type on it")

        XCTAssertTrue(gap.assignmentConfirmed, "the stored column answers for a gap fetched without samples")
    }

    func testARecordedTripWithNoConfirmedTypeIsStillUnconfirmed() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let tripId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeTrip(start: window, interval: 60, points: [Self.here, Self.there, Self.here], type: nil, db: db).id
        }

        for includeSamples in [true, false] {
            let fetched = try await TimelineItem.fetchItem(itemId: tripId, includeSamples: includeSamples)
            let trip = try XCTUnwrap(fetched)
            XCTAssertFalse(try trip.isDataGap, "staging: a recorded trip is not a gap")
            XCTAssertFalse(trip.assignmentConfirmed, "a recorded trip waits for its type to be confirmed")
        }
    }

}
