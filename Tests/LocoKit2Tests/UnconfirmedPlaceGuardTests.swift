//
//  UnconfirmedPlaceGuardTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-19
//
//  BIG-1132: assignPlace(_:confirm:uncertain:) decides on the visit's row as stored, not on the copy it
//  is called on. The auto-assigner calls it on a day list's copy, which can be a second or more behind the
//  database; a diff against that copy wrote its pick over a place the user had just confirmed. And the
//  user's confirms (Confirm All among them) are made on such copies too; a diff against one confirmed a
//  look's later pick the user never saw, or broke the schema's check when a look had made the row
//  uncertain. Each case below calls it on a copy taken BEFORE the row changed, as those callers would.
//  Real schema and triggers, on the simulator's test host.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class UnconfirmedPlaceGuardTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    /// Made-up places, a few metres apart: names and places from nothing real.
    private struct Fixture {
        let visitId: String
        let wrong: Place   // the copy's place: X
        let pick: Place    // what a look would pick: A
        let other: Place   // a third: the user's confirm, or another look's pick
    }

    private func makeFixture() async throws -> Fixture {
        let start = TimelineTestFixtures.freshWindow()
        let centre = CLLocationCoordinate2D(latitude: -33.8, longitude: 151.2 + Double.random(in: 0..<0.5))
        return try await Database.pool.write { db in
            let item = try TimelineTestFixtures.makeItem(isVisit: true, start: start, count: 5, at: centre, db: db)
            var wrong = Place(coordinate: centre, name: "Test Place X")
            var pick = Place(coordinate: centre, name: "Test Place A")
            var other = Place(coordinate: centre, name: "Test Place C")
            try wrong.insert(db)
            try pick.insert(db)
            try other.insert(db)
            // the copy's state: X, unconfirmed, uncertain
            guard var visit = try TimelineItemVisit.fetchOne(db, id: item.id) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) {
                $0.placeId = wrong.id
                $0.confirmedPlace = false
                $0.uncertainPlace = true
            }
            return Fixture(visitId: item.id, wrong: wrong, pick: pick, other: other)
        }
    }

    private func copy(_ id: String) async throws -> TimelineItemVisit {
        let visit = try await Database.pool.read { try TimelineItemVisit.fetchOne($0, id: id) }
        return try XCTUnwrap(visit)
    }

    private func row(_ id: String) async throws -> TimelineItemVisit? {
        try await Database.pool.read { try TimelineItemVisit.fetchOne($0, id: id) }
    }

    private func requireRow(_ id: String) async throws -> TimelineItemVisit {
        let fetched = try await row(id)
        return try XCTUnwrap(fetched, "the visit's row is gone")
    }

    private func setStale(_ place: Place, _ stale: Bool) async throws {
        try await Database.pool.write { db in
            try Place.filter(Place.Columns.id == place.id).updateAll(db, Place.Columns.isStale.set(to: stale))
        }
    }

    /// The place as the database holds it. `markStale()` writes a diff against the copy it is called on
    /// (a known quirk, older than BIG-1132), and a `Place` made in memory says `isStale = true`, so a stale
    /// mark from such a copy writes nothing; the ranking hands `assignPlace` places read from the database.
    private func fetchedPlace(_ place: Place) async throws -> Place {
        let fetched = try await Database.pool.read { try Place.fetchOne($0, id: place.id) }
        return try XCTUnwrap(fetched)
    }

    private func isStale(_ place: Place) async throws -> Bool {
        try await Database.pool.read { try Bool.fetchOne($0, sql: "SELECT isStale FROM Place WHERE id = ?", arguments: [place.id]) } ?? false
    }

    // MARK: - Refused

    /// The user confirmed C after the copy was taken: the look's pick must not land on a confirmed row.
    func testAStaleCopyDoesNotOverwriteAConfirmedRow() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        await (try await copy(f.visitId)).assignPlace(f.other, confirm: true)

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.other.id, "the user's confirmed place was overwritten")
        XCTAssertTrue(after.confirmedPlace)
        XCTAssertEqual(outcome, .refused)
    }

    /// The user gave the visit a custom title after the copy was taken (which clears its place): the look
    /// must not put a place back beside the title.
    func testAStaleCopyDoesNotPlaceATitledRow() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) {
                $0.customTitle = "Test Title"
                $0.clearPlace()
            }
        }

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.customTitle, "Test Title")
        XCTAssertNil(after.placeId, "a place was written beside the custom title")
        XCTAssertEqual(outcome, .refused)
    }

    /// Another writer gave the visit another unconfirmed place after the copy was taken: the look made on
    /// the older copy must not overwrite it.
    func testAStaleCopyDoesNotOverwriteARePlacedRow() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.placeId = f.other.id }
        }

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.other.id, "a newer place was overwritten from an older copy")
        XCTAssertFalse(after.confirmedPlace)
        XCTAssertEqual(outcome, .refused)
    }

    /// The user confirmed the copy's own place: the place check alone would let the look through, so this
    /// is the confirmed check by itself. The look must not move a confirmed row to its pick.
    func testAStaleCopyDoesNotMoveARowConfirmedOnItsOwnPlace() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        await (try await copy(f.visitId)).assignPlace(f.wrong, confirm: true)

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.wrong.id, "a place the user confirmed was moved by a look")
        XCTAssertTrue(after.confirmedPlace)
        XCTAssertEqual(outcome, .refused)
    }

    /// A title given with the place left in the row (not the app's own path, which clears the place):
    /// the title check by itself, since the place check would let it through.
    func testAStaleCopyDoesNotPlaceARowTitledOnItsOwnPlace() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.customTitle = "Test Title" }
        }

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.customTitle, "Test Title", "the title was cleared by a look")
        XCTAssertEqual(after.placeId, f.wrong.id)
        XCTAssertEqual(outcome, .refused)
    }

    /// The visit's row is gone: nothing to write, and that is a refusal, not a failure.
    func testAGoneRowIsRefusedNotFailed() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        _ = try await Database.pool.write { try TimelineItemVisit.deleteOne($0, id: f.visitId) }

        let outcome = await stale.assignPlace(f.pick, confirm: false, uncertain: true)

        let after = try await row(f.visitId)
        XCTAssertNil(after, "a write recreated the row")
        XCTAssertEqual(outcome, .refused)
    }

    // MARK: - Nothing to change

    /// The row already has the pick with the same uncertainty: no UPDATE, no stale mark, no processing.
    func testAnAssignmentThatChangesNothingWritesNothing() async throws {
        let f = try await makeFixture()
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.placeId = f.pick.id; $0.uncertainPlace = true }
        }
        let current = try await copy(f.visitId)
        try await setStale(f.pick, false)
        let pick = try await fetchedPlace(f.pick)
        let savedBefore = current.lastSaved

        let outcome = await current.assignPlace(pick, confirm: false, uncertain: true)

        // the stale mark runs in a task of its own after a write: give it time to land if it was started
        try await Task.sleep(for: .seconds(1.5))
        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.lastSaved, savedBefore, "the row was written")
        let pickStale = try await isStale(f.pick)
        XCTAssertFalse(pickStale, "a look that changed nothing marked the place stale")
        XCTAssertEqual(outcome, .unchanged)
    }

    // MARK: - Guards: what still writes

    /// The ordinary case: the copy is the row, the pick is new. Written, and the new place marked stale.
    func testAnUnconfirmedAssignmentOnACurrentCopyIsWritten() async throws {
        let f = try await makeFixture()
        let current = try await copy(f.visitId)
        try await setStale(f.pick, false)
        let pick = try await fetchedPlace(f.pick)

        let outcome = await current.assignPlace(pick, confirm: false, uncertain: false)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.pick.id)
        XCTAssertFalse(after.confirmedPlace)
        XCTAssertFalse(after.uncertainPlace)
        XCTAssertEqual(outcome, .written(previousPlaceId: f.wrong.id))
        var pickStale = false
        for _ in 0..<20 where !pickStale {
            try await Task.sleep(for: .milliseconds(100))
            pickStale = try await isStale(f.pick)
        }
        XCTAssertTrue(pickStale, "the new place was not marked stale")
    }

    /// A confirming assignment is the user's choice: it writes the place it was given, confirmed and
    /// certain, whatever the row holds (here a place the user confirmed after the copy was taken), and
    /// reports the place the row held as the previous one, not the copy's.
    func testAConfirmingAssignmentWritesItsPlaceOverWhateverTheRowHolds() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        await (try await copy(f.visitId)).assignPlace(f.other, confirm: true)

        let outcome = await stale.assignPlace(f.pick, confirm: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.pick.id)
        XCTAssertTrue(after.confirmedPlace)
        XCTAssertFalse(after.uncertainPlace)
        XCTAssertEqual(outcome, .written(previousPlaceId: f.other.id), "the previous place was not the row's")
    }

    // MARK: - Confirming on the row as stored

    /// Sets a place's visit count in the database. A confirm recomputes the stats of a displaced place
    /// with fewer than 30 visits at once, which clears its stale mark again, so a test of the mark gives
    /// the displaced place 30.
    private func setVisitCount(_ place: Place, _ count: Int) async throws {
        try await Database.pool.write { db in
            try Place.filter(Place.Columns.id == place.id).updateAll(db, Place.Columns.visitCount.set(to: count))
        }
    }

    /// The user confirms the place they were shown (X, on a copy taken before) after a look wrote another
    /// place (A) as certain: the row ends on X, confirmed, and A, the place displaced, is marked stale.
    func testAConfirmFromAStaleCopyWritesTheShownPlaceOverALooksPick() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        // a look's write after the copy was taken: A, unconfirmed, certain
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.placeId = f.pick.id; $0.uncertainPlace = false }
        }
        try await setVisitCount(f.pick, 30)
        try await setStale(f.pick, false)
        let shown = try await fetchedPlace(f.wrong)

        let outcome = await stale.assignPlace(shown, confirm: true)

        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.wrong.id, "the row ended on a place the user was not shown")
        XCTAssertTrue(after.confirmedPlace)
        XCTAssertFalse(after.uncertainPlace)
        XCTAssertEqual(outcome, .written(previousPlaceId: f.pick.id))
        var pickStale = false
        for _ in 0..<20 where !pickStale {
            try await Task.sleep(for: .milliseconds(100))
            pickStale = try await isStale(f.pick)
        }
        XCTAssertTrue(pickStale, "the displaced place was not marked stale")
    }

    private func visitCount(_ place: Place) async throws -> Int? {
        try await Database.pool.read { try Int.fetchOne($0, sql: "SELECT visitCount FROM Place WHERE id = ?", arguments: [place.id]) }
    }

    /// The user confirms C from a copy that shows X, after a look wrote A on the row. A confirm recomputes
    /// at once the stats of the place it displaced when it has fewer than 30 visits: that must be A, the
    /// row's, not X, the copy's. Both are given a visit count no recompute would leave (neither holds the
    /// visit any more), so a recompute shows as the count going to 0.
    func testAConfirmFromAStaleCopyRecomputesTheDisplacedPlaceNotTheCopys() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        // a look's write after the copy was taken: A, unconfirmed, certain
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.placeId = f.pick.id; $0.uncertainPlace = false }
        }
        try await setVisitCount(f.pick, 5)
        try await setVisitCount(f.wrong, 7)
        // neither stale beforehand, so nothing else has a reason to recompute either
        try await setStale(f.pick, false)
        try await setStale(f.wrong, false)
        let chosen = try await fetchedPlace(f.other)

        let outcome = await stale.assignPlace(chosen, confirm: true)

        XCTAssertEqual(outcome, .written(previousPlaceId: f.pick.id))
        var pickCount = try await visitCount(f.pick)
        for _ in 0..<30 where pickCount != 0 {
            try await Task.sleep(for: .milliseconds(100))
            pickCount = try await visitCount(f.pick)
        }
        XCTAssertEqual(pickCount, 0, "the displaced place's stats were not recomputed")
        let wrongCount = try await visitCount(f.wrong)
        XCTAssertEqual(wrongCount, 7, "the copy's place was recomputed, though the confirm did not displace it")
    }

    /// The copy is certain on X; a look then kept X but made the row uncertain. Confirming from the copy
    /// must succeed: a diff against the copy would set only the confirmed flag, and the schema refuses a
    /// row both confirmed and uncertain.
    func testAConfirmAfterALookMadeTheRowUncertainSucceeds() async throws {
        let f = try await makeFixture()
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.uncertainPlace = false }
        }
        let stale = try await copy(f.visitId)
        // a look's write after the copy was taken: the same place, now uncertain
        try await Database.pool.write { db in
            guard var visit = try TimelineItemVisit.fetchOne(db, id: f.visitId) else { throw TimelineError.itemNotFound }
            try visit.updateChanges(db) { $0.uncertainPlace = true }
        }

        let outcome = await stale.assignPlace(f.wrong, confirm: true)

        XCTAssertEqual(outcome, .written(previousPlaceId: f.wrong.id), "the confirm did not write")
        let after = try await requireRow(f.visitId)
        XCTAssertEqual(after.placeId, f.wrong.id)
        XCTAssertTrue(after.confirmedPlace, "the user's confirm was lost")
        XCTAssertFalse(after.uncertainPlace)
    }

    /// The visit's row is gone when the user confirms: nothing is written, and it is a refusal, not a
    /// failure.
    func testAConfirmOnAGoneRowIsRefusedNotFailed() async throws {
        let f = try await makeFixture()
        let stale = try await copy(f.visitId)
        _ = try await Database.pool.write { try TimelineItemVisit.deleteOne($0, id: f.visitId) }

        let outcome = await stale.assignPlace(f.wrong, confirm: true)

        let after = try await row(f.visitId)
        XCTAssertNil(after, "a write recreated the row")
        XCTAssertEqual(outcome, .refused)
    }
}
