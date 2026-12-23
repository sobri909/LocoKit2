//
//  ClassifyOnePassTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-23
//
//  BIG-614: `classifySamples()` wrote the samples' types and then decided the trip's uncertainty from a
//  trip row that had no classified type yet (a stored trip's row was typed by `updateFrom(samples:)`,
//  later), and `updateUncertainty(from:)` reads no type as uncertain. A never-classified trip therefore
//  needed two classify passes, with an `updateFrom` between them, to stop being uncertain. These hand
//  the write half (`apply(combinedResults:perSampleResults:)`) results directly, since no model exists
//  in a test, and read the stored rows after one call. The combined result is always the per-type mean
//  of the per-sample results, as the classifier computes it.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class ClassifyOnePassTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let walking: [ActivityType: Double] = [.walking: 0.9, .stationary: 0.1]
    private static let stationary: [ActivityType: Double] = [.stationary: 0.9, .walking: 0.1]
    private static let cycling: [ActivityType: Double] = [.cycling: 0.9, .walking: 0.1]

    /// The fault's own case: a trip with no type on its row or its samples, one pass, confident results.
    func testNeverClassifiedTripIsTypedAndCertainAfterOnePass() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let before = try await Self.tripRow(item.id)
        XCTAssertNil(before?.classifiedActivityType, "staging: the trip row must start with no classified type")
        XCTAssertEqual(before?.uncertainActivityType, true, "staging: the trip must start uncertain")

        let (combined, perSample) = Self.results(for: item) { _ in Self.walking }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking, "one pass must leave the trip row typed")
        XCTAssertEqual(after?.uncertainActivityType, false, "one pass with a confident result must leave the trip certain")

        let storedTypes = try await Self.storedSampleTypes(item.id)
        XCTAssertEqual(storedTypes, Array(repeating: ActivityType.walking, count: Self.pointCount), "every sample must be typed")

        // the item in hand carries the same type and flag, and reads as certain and not confirmed
        XCTAssertEqual(item.trip?.classifiedActivityType, .walking)
        XCTAssertEqual(item.trip?.uncertainActivityType, false)
        XCTAssertTrue(item.assignmentCertain)
        XCTAssertFalse(item.assignmentConfirmed)
    }

    /// The `updateFrom` and the second pass that used to be needed find nothing left to do: `updateFrom`
    /// agrees with the type the pass set, and a second pass with the same results changes no row.
    func testUpdateFromAndSecondPassWriteNothingMore() async throws {
        var item = try await Self.stageTrip(confirmed: nil)
        let itemId = item.id

        // one stationary sample then nine walking: combined walking 0.82
        let (combined, perSample) = Self.results(for: item) { index in index == 0 ? Self.stationary : Self.walking }
        XCTAssertEqual(combined.bestMatch?.activityType, .walking, "staging")
        XCTAssertGreaterThan(combined.bestMatch?.score ?? 0, 0.75, "staging: the combined result must be over the line")

        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let afterOnePass = try await Self.tripRow(itemId)
        XCTAssertEqual(afterOnePass?.classifiedActivityType, .walking)
        XCTAssertEqual(afterOnePass?.uncertainActivityType, false)

        let flagged = try await Database.pool.read { db in try TimelineItemBase.fetchOne(db, key: itemId)?.samplesChanged }
        XCTAssertEqual(flagged, true, "typing samples must still mark the item for updateFrom")

        // updateFrom on a fresh fetch recomputes the row from the stored samples
        let fetched = try await TimelineItem.fetchItem(itemId: itemId, includeSamples: true)
        var refetched = try XCTUnwrap(fetched)
        let freshSamples = try XCTUnwrap(refetched.samples)
        await refetched.updateFrom(samples: freshSamples)

        let afterUpdateFrom = try await Self.tripRow(itemId)
        XCTAssertEqual(afterUpdateFrom?.classifiedActivityType, .walking, "updateFrom must agree with the type the pass set")
        XCTAssertEqual(afterUpdateFrom?.uncertainActivityType, false, "updateFrom must leave the flag as the pass set it")

        // a second pass with the same results: no row changes at all
        let changesBefore = try await Database.pool.write { $0.totalChangesCount }
        await refetched.apply(combinedResults: combined, perSampleResults: perSample)
        let changesAfter = try await Database.pool.write { $0.totalChangesCount }
        XCTAssertEqual(changesAfter - changesBefore, 0, "a second pass with the same results must write nothing")
    }

    /// A trip whose row already has a type is retyped by the pass that retypes its samples.
    func testAlreadyTypedTripIsRetypedInTheSamePass() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let (firstCombined, firstPerSample) = Self.results(for: item) { _ in Self.cycling }
        await item.apply(combinedResults: firstCombined, perSampleResults: firstPerSample)
        let typed = try await Self.tripRow(item.id)
        XCTAssertEqual(typed?.classifiedActivityType, .cycling, "staging: the row must be typed cycling first")

        let (combined, perSample) = Self.results(for: item) { _ in Self.walking }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking, "the row's type must follow the samples in the same pass")
        XCTAssertEqual(after?.uncertainActivityType, false)
        let storedTypes = try await Self.storedSampleTypes(item.id)
        XCTAssertEqual(storedTypes, Array(repeating: ActivityType.walking, count: Self.pointCount))
    }

    /// The row's type prefers a moving type over a stationary majority, as `update(from:)` does. Six
    /// stationary samples and four walking average to stationary 0.58, so the trip stays uncertain.
    func testStationaryMajorityStillTakesTheMovingType() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let (combined, perSample) = Self.results(for: item) { index in index < 6 ? Self.stationary : Self.walking }
        XCTAssertEqual(combined.bestMatch?.activityType, .stationary, "staging")
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking)
        XCTAssertEqual(after?.uncertainActivityType, true, "a best score under 0.75 must leave the trip uncertain")
    }

    /// Under the 0.75 line the trip is typed and stays uncertain: the line itself is unchanged.
    func testLowScoreLeavesTripTypedAndUncertain() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let (combined, perSample) = Self.results(for: item) { _ in [.walking: 0.6, .cycling: 0.4] }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking)
        XCTAssertEqual(after?.uncertainActivityType, true, "a best score under 0.75 must leave the trip uncertain")
    }

    /// A sample whose result has no best match stays untyped; the others are typed and type the row.
    func testSamplesWithNoBestMatchStayUntyped() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let (combined, perSample) = Self.results(for: item) { index in index < 5 ? Self.walking : [.walking: 0, .stationary: 0] }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let storedTypes = try await Self.storedSampleTypes(item.id)
        let expected: [ActivityType?] = Array(repeating: .walking, count: 5) + Array(repeating: nil, count: 5)
        XCTAssertEqual(storedTypes, expected, "only samples with a best match are typed")

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking, "the row is typed from the samples that were")
        XCTAssertEqual(after?.uncertainActivityType, true, "a combined score of 0.45 leaves it uncertain")
    }

    /// A confirmed trip keeps its confirmed type and stays certain; its samples and the row's
    /// classified type are still written (which also shows the write committed).
    func testConfirmedTripKeepsItsTypeAndStaysCertain() async throws {
        var item = try await Self.stageTrip(confirmed: .cycling)

        let (combined, perSample) = Self.results(for: item) { _ in Self.walking }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let storedTypes = try await Self.storedSampleTypes(item.id)
        XCTAssertEqual(storedTypes, Array(repeating: ActivityType.walking, count: Self.pointCount), "the write must have committed")

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .walking)
        XCTAssertEqual(after?.confirmedActivityType, .cycling)
        XCTAssertEqual(after?.activityType, .cycling)
        XCTAssertEqual(after?.uncertainActivityType, false)
    }

    /// With no moving type among the samples, stationary takes a tie with bogus (the lower raw value).
    func testStationaryTakesATieWhenNothingMoves() async throws {
        var item = try await Self.stageTrip(confirmed: nil)

        let (combined, perSample) = Self.results(for: item) { index in index < 5 ? [.bogus: 0.9] : [.stationary: 0.9] }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let storedTypes = try await Self.storedSampleTypes(item.id)
        let expected: [ActivityType?] = Array(repeating: .bogus, count: 5) + Array(repeating: .stationary, count: 5)
        XCTAssertEqual(storedTypes, expected, "staging: five bogus samples and five stationary")

        let after = try await Self.tripRow(item.id)
        XCTAssertEqual(after?.classifiedActivityType, .stationary, "a tie among non-moving types must go to stationary")
    }

    /// A visit has no trip row: its samples are typed, and there is no trip to type.
    func testVisitSamplesAreTyped() async throws {
        let start = TimelineTestFixtures.freshWindow()
        let visitId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeItem(
                isVisit: true, start: start, count: 5,
                at: CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55), db: db
            ).id
        }
        let fetched = try await TimelineItem.fetchItem(itemId: visitId, includeSamples: true)
        var item = try XCTUnwrap(fetched)

        let (combined, perSample) = Self.results(for: item) { _ in [.stationary: 0.95, .walking: 0.05] }
        await item.apply(combinedResults: combined, perSampleResults: perSample)

        let storedTypes = try await Self.storedSampleTypes(visitId)
        XCTAssertEqual(storedTypes, Array(repeating: ActivityType.stationary, count: 5))
        XCTAssertNil(item.trip)
        XCTAssertNotNil(item.visit)
    }

    /// The trip's type is a mode, and a tie goes to the lower raw value whatever the order of the
    /// samples. Ten ties, each in three orders: hash order would have to fall right thirty times.
    func testModeBreaksTiesByRawValue() {
        let pairs: [(ActivityType, ActivityType)] = [
            (.walking, .cycling), (.car, .bus), (.running, .train), (.cycling, .car), (.walking, .running),
            (.airplane, .boat), (.bus, .tram), (.train, .metro), (.stationary, .walking), (.taxi, .scooter)
        ]
        for (first, second) in pairs {
            let lower = first.rawValue < second.rawValue ? first : second
            let orders: [[ActivityType]] = [
                Array(repeating: first, count: 3) + Array(repeating: second, count: 3),
                Array(repeating: second, count: 3) + Array(repeating: first, count: 3),
                [first, second, first, second, first, second]
            ]
            for types in orders {
                XCTAssertEqual(types.mode(), lower, "a tie between \(first) and \(second) must go to the lower raw value")
            }
        }

        // no tie: the majority wins, whichever raw value it has
        XCTAssertEqual([ActivityType.car, .car, .walking].mode(), .car)
        XCTAssertEqual([ActivityType.walking, .car, .car].mode(), .car)
        XCTAssertNil([ActivityType]().mode())
    }

    // MARK: - Staging

    private static let pointCount = 10

    /// A trip of ten samples 20 s apart over about 500 m, untyped, fetched with its samples.
    private static func stageTrip(confirmed: ActivityType?) async throws -> TimelineItem {
        let start = TimelineTestFixtures.freshWindow()
        let points: [CLLocationCoordinate2D] = (0..<pointCount).map { index in
            CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55 + Double(index) * 0.0005)
        }
        let tripId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeTrip(start: start, interval: 20, points: points, type: confirmed, db: db).id
        }
        let fetched = try await TimelineItem.fetchItem(itemId: tripId, includeSamples: true)
        let item = try XCTUnwrap(fetched)
        XCTAssertEqual(item.samples?.count, pointCount, "staging: the trip must be fetched with its samples")
        return item
    }

    private static func results(_ scores: [ActivityType: Double]) -> ClassifierResults {
        ClassifierResults(resultItems: scores.map { ClassifierResultItem(name: $0.key, score: $0.value) })
    }

    /// Per-sample results from `scores(index)`, in date order, and their combined result: the mean
    /// score per type over the samples, a type a sample did not score counting as 0
    /// (`ActivityClassifier.results(for:timeout:)`).
    private static func results(for item: TimelineItem, scores: (Int) -> [ActivityType: Double]) -> (ClassifierResults, [String: ClassifierResults]) {
        let samples = (item.samples ?? []).sorted { $0.date < $1.date }
        var perSample: [String: ClassifierResults] = [:]
        var totals: [ActivityType: Double] = [:]
        for (index, sample) in samples.enumerated() {
            let sampleScores = scores(index)
            perSample[sample.id] = results(sampleScores)
            for (type, score) in sampleScores {
                totals[type, default: 0] += score
            }
        }
        let combined = totals.mapValues { $0 / Double(max(samples.count, 1)) }
        return (results(combined), perSample)
    }

    private static func tripRow(_ itemId: String) async throws -> TimelineItemTrip? {
        try await Database.pool.read { db in
            try TimelineItemTrip.filter(TimelineItemTrip.Columns.itemId == itemId).fetchOne(db)
        }
    }

    private static func storedSampleTypes(_ itemId: String) async throws -> [ActivityType?] {
        try await Database.pool.read { db in
            try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == itemId)
                .order(LocomotionSample.Columns.date.asc)
                .fetchAll(db)
                .map(\.classifiedActivityType)
        }
    }
}
