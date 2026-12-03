//
//  DataGapColumnTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-01
//
//  BIG-1062: `TimelineItemBase.isDataGap`, the stored form of `TimelineItem.isDataGap` (a trip with at
//  least one sample, every one of them recording-off). The column is kept by four triggers on
//  `LocomotionSample`, given to rows that predate it by a fill that runs outside the migrator, and read
//  by the computed property when an item was fetched without its samples.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class DataGapColumnTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    private static let here = CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55)

    // MARK: - Helpers

    private static func stored(_ itemId: String) async throws -> Bool? {
        try await Database.pool.read { db in
            try XCTUnwrap(try TimelineItemBase.fetchOne(db, key: itemId), "the item row exists").isDataGap
        }
    }

    private static func lastSaved(_ itemId: String) async throws -> Date {
        try await Database.pool.read { db in
            try XCTUnwrap(try TimelineItemBase.fetchOne(db, key: itemId)).lastSaved
        }
    }

    private static func sampleIds(of itemId: String) async throws -> [String] {
        try await Database.pool.read { db in
            try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == itemId)
                .order(LocomotionSample.Columns.date)
                .select(LocomotionSample.Columns.id, as: String.self)
                .fetchAll(db)
        }
    }

    private static func makeSample(at date: Date, recordingState: RecordingState) -> LocomotionSample {
        let location = CLLocation(
            coordinate: here, altitude: 10, horizontalAccuracy: 10, verticalAccuracy: 10,
            course: 0, speed: 0, timestamp: date
        )
        return LocomotionSample(date: date, movingState: .stationary, recordingState: recordingState, location: location)
    }

    /// A sample attached to the item at insert, the way the recorder and the importers attach them.
    @discardableResult
    private static func insertSample(into itemId: String, at date: Date, recordingState: RecordingState) async throws -> String {
        try await Database.pool.write { db in
            var sample = makeSample(at: date, recordingState: recordingState)
            sample.timelineItemId = itemId
            try sample.insert(db)
            return sample.id
        }
    }

    /// A sample with no parent, moved into the item afterwards, the way `createItem` and merges attach them.
    @discardableResult
    private static func assignSample(to itemId: String, at date: Date, recordingState: RecordingState) async throws -> String {
        try await Database.pool.write { db in
            let sample = makeSample(at: date, recordingState: recordingState)
            try sample.insert(db)
            try LocomotionSample.filter(key: sample.id).updateAll(db, LocomotionSample.Columns.timelineItemId.set(to: itemId))
            return sample.id
        }
    }

    private static func move(_ sampleIds: [String], to itemId: String?) async throws {
        try await Database.pool.write { db in
            _ = try LocomotionSample
                .filter(keys: sampleIds)
                .updateAll(db, LocomotionSample.Columns.timelineItemId.set(to: itemId))
        }
    }

    private static func delete(_ sampleIds: [String]) async throws {
        try await Database.pool.write { db in
            _ = try LocomotionSample.filter(keys: sampleIds).deleteAll(db)
        }
    }

    /// Two visits a few hours apart and the data gap edge healing would write between them, made with
    /// `createDataGapItem` itself. Returns the gap's id and its date range.
    private static func stageHealedGap() async throws -> (gap: String, start: Date, end: Date) {
        let window = TimelineTestFixtures.freshWindow()
        let (first, second) = try await Database.pool.write { db in
            let first = try TimelineTestFixtures.makeItem(isVisit: true, start: window, count: 5, at: Self.here, db: db)
            let second = try TimelineTestFixtures.makeItem(isVisit: true, start: window.addingTimeInterval(3 * 3600), count: 5, at: Self.here, db: db)
            return (first, second)
        }
        let created = try await TimelineProcessor.createDataGapItem(between: first, and: second)
        XCTAssertTrue(created, "staging: the gap is written")
        let gapId = try await Database.pool.read { db in
            try XCTUnwrap(try TimelineItemBase.fetchOne(db, key: first.id)?.nextItemId, "staging: the first visit leads to the gap")
        }
        let base = try await Database.pool.read { db in try XCTUnwrap(try TimelineItemBase.fetchOne(db, key: gapId)) }
        return (gapId, try XCTUnwrap(base.startDate), try XCTUnwrap(base.endDate))
    }

    /// A bare trip row with no samples, its column set as given: the shape an import's item phase
    /// leaves until its samples phase runs.
    private static func insertEmptyTrip(isDataGap: Bool?) async throws -> String {
        try await Database.pool.write { db in
            var base = TimelineItemBase(isVisit: false)
            base.isDataGap = isDataGap
            try base.insert(db)
            try TimelineItemTrip(itemId: base.id, samples: []).insert(db)
            return base.id
        }
    }

    // MARK: - The triggers

    /// The architect's test (the ledger's claim 1): a gap made by `createDataGapItem` is stored true;
    /// a sample that is not off makes it false; deleting that sample makes it true again.
    func testHealedGapIsStoredTrueThenFalseWithARecordingSampleThenTrueAgain() async throws {
        let gap = try await Self.stageHealedGap()
        let asCreated = try await Self.stored(gap.gap)
        XCTAssertEqual(asCreated, true, "a gap written by edge healing is stored as one")

        let recording = try await Self.insertSample(into: gap.gap, at: gap.start.addingTimeInterval(60), recordingState: .recording)
        let withRecording = try await Self.stored(gap.gap)
        XCTAssertEqual(withRecording, false, "a sample that is not recording-off makes the item not a gap")

        try await Self.delete([recording])
        let afterDelete = try await Self.stored(gap.gap)
        XCTAssertEqual(afterDelete, true, "with that sample deleted every remaining sample is off again")
    }

    func testOrdinaryItemsAreStoredFalse() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let (visit, trip) = try await Database.pool.write { db in
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: window, count: 3, at: Self.here, db: db)
            let trip = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(3600), count: 3, at: Self.here, db: db)
            return (visit.id, trip.id)
        }
        let storedVisit = try await Self.stored(visit)
        let storedTrip = try await Self.stored(trip)
        XCTAssertEqual(storedVisit, false)
        XCTAssertEqual(storedTrip, false)
    }

    /// The move-in and move-out halves of the timelineItemId trigger, with a sample that is not off.
    func testARecordingSampleMovedInAndOutFlipsTheGap() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let gapId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db).id
        }
        let asMade = try await Self.stored(gapId)
        XCTAssertEqual(asMade, true, "staging: two off samples assigned to a trip make a gap")

        let moved = try await Self.assignSample(to: gapId, at: window.addingTimeInterval(600), recordingState: .recording)
        let withRecording = try await Self.stored(gapId)
        XCTAssertEqual(withRecording, false, "a recording sample moved in makes it not a gap")

        try await Self.move([moved], to: nil)
        let afterMoveOut = try await Self.stored(gapId)
        XCTAssertEqual(afterMoveOut, true, "moved out again, the gap is a gap")
    }

    /// An item with no samples is not a gap by the computed rule, so a gap whose samples have all gone
    /// is stored false, by a move and by a delete.
    func testAnEmptiedGapIsStoredFalse() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let (movedGap, deletedGap) = try await Database.pool.write { db in
            let first = try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db)
            let second = try TimelineTestFixtures.makeDataGap(start: window.addingTimeInterval(7200), duration: 3600, at: Self.here, db: db)
            return (first.id, second.id)
        }

        let movedSamples = try await Self.sampleIds(of: movedGap)
        try await Self.move([movedSamples[0]], to: nil)
        let withOneLeft = try await Self.stored(movedGap)
        XCTAssertEqual(withOneLeft, true, "one off sample still makes a gap")
        try await Self.move([movedSamples[1]], to: nil)
        let movedEmpty = try await Self.stored(movedGap)
        XCTAssertEqual(movedEmpty, false, "a trip with no samples is not a gap")

        let deletedSamples = try await Self.sampleIds(of: deletedGap)
        try await Self.delete(deletedSamples)
        let deletedEmpty = try await Self.stored(deletedGap)
        XCTAssertEqual(deletedEmpty, false, "a trip with no samples is not a gap")
    }

    /// A trip becomes a gap when its samples that are not off leave it and an off one remains.
    func testATripLeftWithOnlyOffSamplesBecomesAGap() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let tripId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeItem(isVisit: false, start: window, count: 3, at: Self.here, db: db).id
        }
        let recordingSamples = try await Self.sampleIds(of: tripId)
        try await Self.insertSample(into: tripId, at: window.addingTimeInterval(600), recordingState: .off)
        let mixed = try await Self.stored(tripId)
        XCTAssertEqual(mixed, false, "staging: an off sample among recording ones leaves a trip a trip")

        try await Self.move([recordingSamples[0]], to: nil)
        let twoLeft = try await Self.stored(tripId)
        XCTAssertEqual(twoLeft, false, "recording samples remain")
        try await Self.delete([recordingSamples[1], recordingSamples[2]])
        let offOnly = try await Self.stored(tripId)
        XCTAssertEqual(offOnly, true, "only the off sample is left: by the rule this is a gap")
    }

    /// What merges and `createSplitItem` do: samples moved from one item straight to another in one
    /// statement, so the trigger's joined and left halves both act, on two different items.
    func testSamplesMovedFromOneItemToAnotherSetBothItems() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let (gapId, tripId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db)
            let trip = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(7200), count: 3, at: Self.here, db: db)
            return (gap.id, trip.id)
        }
        let offSamples = try await Self.sampleIds(of: gapId)
        let recordingSamples = try await Self.sampleIds(of: tripId)

        try await Self.move(offSamples, to: tripId)
        let emptiedGap = try await Self.stored(gapId)
        let mixedTrip = try await Self.stored(tripId)
        XCTAssertEqual(emptiedGap, false, "the gap gave both samples away: empty, not a gap")
        XCTAssertEqual(mixedTrip, false, "the trip still holds recording samples")

        try await Self.move(recordingSamples, to: gapId)
        let nowTrip = try await Self.stored(gapId)
        let nowGap = try await Self.stored(tripId)
        XCTAssertEqual(nowTrip, false, "recording samples moved in: not a gap")
        XCTAssertEqual(nowGap, true, "the item they left holds only the two off samples: a gap by the rule")
    }

    /// A visit is never a gap, whatever its samples (real databases hold visits made of gap bookends).
    func testAVisitHoldingOnlyOffSamplesIsStoredFalse() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let visitId = try await Database.pool.write { db -> String in
            var samples: [LocomotionSample] = []
            for offset in [0.0, 600.0] {
                let sample = Self.makeSample(at: window.addingTimeInterval(offset), recordingState: .off)
                try sample.insert(db)
                samples.append(sample)
            }
            return try TimelineItem.createItem(from: samples, isVisit: true, db: db).id
        }
        let storedVisit = try await Self.stored(visitId)
        XCTAssertEqual(storedVisit, false)
        try await Self.insertSample(into: visitId, at: window.addingTimeInterval(300), recordingState: .off)
        let afterInsert = try await Self.stored(visitId)
        XCTAssertEqual(afterInsert, false, "an off sample inserted with its item set changes nothing for a visit")
    }

    /// Nothing in Swift rewrites a stored sample's recordingState; the trigger is the schema's own
    /// guarantee for SQL that does.
    func testRecordingStateChangedInPlaceFlipsTheGap() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let gapId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db).id
        }
        let first = try await Self.sampleIds(of: gapId)[0]

        try await Database.pool.write { db in
            _ = try LocomotionSample.filter(key: first)
                .updateAll(db, LocomotionSample.Columns.recordingState.set(to: RecordingState.recording.rawValue))
        }
        let afterRecording = try await Self.stored(gapId)
        XCTAssertEqual(afterRecording, false)

        try await Database.pool.write { db in
            _ = try LocomotionSample.filter(key: first)
                .updateAll(db, LocomotionSample.Columns.recordingState.set(to: RecordingState.off.rawValue))
        }
        let afterOff = try await Self.stored(gapId)
        XCTAssertEqual(afterOff, true)
    }

    /// The importers write item rows first and samples afterwards with their item already set. A row
    /// nothing has computed (NULL) is given its value by the first sample either way.
    func testARowWithNoValueIsGivenOneByItsFirstSample() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let becomesGap = try await Self.insertEmptyTrip(isDataGap: nil)
        let becomesTrip = try await Self.insertEmptyTrip(isDataGap: nil)
        let unknownGap = try await Self.stored(becomesGap)
        XCTAssertNil(unknownGap, "staging: the row starts with no value")

        try await Self.insertSample(into: becomesGap, at: window, recordingState: .off)
        try await Self.insertSample(into: becomesTrip, at: window.addingTimeInterval(3600), recordingState: .recording)
        let nowGap = try await Self.stored(becomesGap)
        let nowTrip = try await Self.stored(becomesTrip)
        XCTAssertEqual(nowGap, true, "an off sample inserted into an empty trip makes a gap")
        XCTAssertEqual(nowTrip, false, "a recording sample inserted into an empty trip makes a trip")
    }

    /// A row that claims to be a gap and has no samples (a backup's value carried into an item phase,
    /// if anything ever did that) is corrected by the first sample that is not off.
    func testAWrongTrueIsCorrectedByARecordingSample() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let tripId = try await Self.insertEmptyTrip(isDataGap: true)
        try await Self.insertSample(into: tripId, at: window, recordingState: .recording)
        let corrected = try await Self.stored(tripId)
        XCTAssertEqual(corrected, false)
    }

    // MARK: - The fill

    private static func rawLastSaved(_ ids: [String], in db: GRDB.Database) throws -> [String: DatabaseValue] {
        var saved: [String: DatabaseValue] = [:]
        for row in try Row.fetchAll(db, TimelineItemBase.filter(keys: ids).select(TimelineItemBase.Columns.id, TimelineItemBase.Columns.lastSaved)) {
            saved[row["id"]] = row["lastSaved"]
        }
        return saved
    }

    /// The fill on rows as an upgrade finds them, with no value: each gets the rule's answer, in more
    /// than one chunk, and no row's lastSaved moves (a stamp would re-export every item at the next
    /// backup and mark every exported day dirty). A row that already has a value is not the fill's to
    /// touch, right or wrong: values are the triggers' to keep.
    func testTheFillGivesRowsWithNoValueOneAndMovesNoLastSaved() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let (gapId, tripId, visitId, wrongId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db)
            let trip = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(7200), count: 3, at: Self.here, db: db)
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: window.addingTimeInterval(14400), count: 3, at: Self.here, db: db)
            let wrong = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(21600), count: 3, at: Self.here, db: db)
            return (gap.id, trip.id, visit.id, wrong.id)
        }
        let ids = [gapId, tripId, visitId, wrongId]
        try await Database.pool.write { db in
            _ = try TimelineItemBase.filter(keys: [gapId, tripId, visitId]).updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: nil))
            _ = try TimelineItemBase.filter(key: wrongId).updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: true))
        }
        let savedBefore = try await Database.pool.read { db in try Self.rawLastSaved(ids, in: db) }
        XCTAssertEqual(savedBefore.count, 4, "staging: four rows")
        // lastSaved is stamped to the second by CURRENT_TIMESTAMP; make a stamp left behind visible
        try await Task.sleep(for: .seconds(1.2))

        let result = await Database.highlander.fillMissingDataGapFlags(chunkSize: 2)

        XCTAssertNil(result.stopped)
        XCTAssertGreaterThanOrEqual(result.rows, 3, "the three rows with no value (other tests' rows may add to the count)")
        XCTAssertGreaterThanOrEqual(result.gaps, 1)
        XCTAssertGreaterThanOrEqual(result.chunks, 2, "three rows at two a chunk")
        let filledGap = try await Self.stored(gapId)
        let filledTrip = try await Self.stored(tripId)
        let filledVisit = try await Self.stored(visitId)
        let leftAlone = try await Self.stored(wrongId)
        XCTAssertEqual(filledGap, true)
        XCTAssertEqual(filledTrip, false)
        XCTAssertEqual(filledVisit, false)
        XCTAssertEqual(leftAlone, true, "a row with a value is not the fill's to write, even a wrong one")
        let savedAfter = try await Database.pool.read { db in try Self.rawLastSaved(ids, in: db) }
        XCTAssertEqual(savedAfter, savedBefore, "no lastSaved moved")

        let again = await Database.highlander.fillMissingDataGapFlags(chunkSize: 2)
        XCTAssertEqual(again, Database.DataGapFillResult(), "run again, the fill finds nothing to write")

        // leave the staged wrong row right
        try await Database.pool.write { db in
            _ = try TimelineItemBase.filter(key: wrongId).updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: false))
        }
    }

    /// A value written with no trigger to keep it would go stale and never be revisited (the fill only
    /// looks at rows with no value), so the fill does not run until all four triggers exist.
    func testTheFillRefusesWhileATriggerIsMissing() async throws {
        let dropped = try XCTUnwrap(Database.dataGapTriggers.first).name
        let tripId = try await Self.insertEmptyTrip(isDataGap: nil)
        try await Database.pool.write { db in try db.execute(sql: "DROP TRIGGER IF EXISTS \(dropped)") }

        let result = await Database.highlander.fillMissingDataGapFlags()

        // put the trigger back before any assertion can fail and leave the test database without it
        try await Database.pool.write { db in try Database.createMissingTriggers(in: db) }
        XCTAssertEqual(result.rows, 0)
        XCTAssertNotNil(result.stopped)
        XCTAssertTrue(result.stopped?.contains(dropped) == true, "the reason names the missing trigger")
        let stillNone = try await Self.stored(tripId)
        XCTAssertNil(stillNone, "the row keeps no value until the fill can run")
    }

    /// A chunk that throws must not hold back the rows after it. Staged with a TEMP trigger on the
    /// writer's connection that aborts the fill's update of one row; at one row a chunk, the row
    /// before it and the row after it are both given their values, the poisoned row keeps none, and
    /// a run after the trigger is gone fills it.
    func testAFailingChunkIsSteppedOverAndTriedAgainByTheNextRun() async throws {
        let before = try await Self.insertEmptyTrip(isDataGap: nil)
        let poisoned = try await Self.insertEmptyTrip(isDataGap: nil)
        let after = try await Self.insertEmptyTrip(isDataGap: nil)
        try await Database.pool.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER BIG1062_staged_failure BEFORE UPDATE OF isDataGap ON TimelineItemBase
                WHEN OLD.id = '\(poisoned)' BEGIN SELECT RAISE(ABORT, 'staged failure'); END
                """)
        }

        let first = await Database.highlander.fillMissingDataGapFlags(chunkSize: 1)

        try await Database.pool.write { db in try db.execute(sql: "DROP TRIGGER IF EXISTS temp.BIG1062_staged_failure") }
        XCTAssertEqual(first.failedChunks, 1, "the poisoned row's chunk")
        XCTAssertNil(first.stopped, "one failed chunk does not stop the run")
        let filledBefore = try await Self.stored(before)
        let leftOut = try await Self.stored(poisoned)
        let filledAfter = try await Self.stored(after)
        XCTAssertEqual(filledBefore, false)
        XCTAssertNil(leftOut, "the failed chunk's row keeps no value")
        XCTAssertEqual(filledAfter, false, "and the row after it was still reached")

        let second = await Database.highlander.fillMissingDataGapFlags(chunkSize: 1)
        XCTAssertEqual(second.failedChunks, 0)
        XCTAssertGreaterThanOrEqual(second.rows, 1)
        let nowFilled = try await Self.stored(poisoned)
        XCTAssertEqual(nowFilled, false, "the next run takes it up")
    }

    /// The migration and the fill whole, on a throwaway database taken back to before the column: the
    /// migration adds a column with no default (every existing row NULL, no row rewritten) and the four
    /// triggers; the fill then gives each row its value in chunks and moves no lastSaved; and an item
    /// made afterwards is kept by the triggers.
    func testTheMigrationThenTheFillOnADatabaseFromBeforeTheColumn() throws {
        let queue = try DatabaseQueue()
        let migrator = Database.highlander.migrator
        try migrator.migrate(queue)

        let window = Date(timeIntervalSince1970: 1_600_000_000)
        let (gapId, tripId, visitId) = try queue.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db)
            let trip = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(7200), count: 3, at: Self.here, db: db)
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: window.addingTimeInterval(14400), count: 3, at: Self.here, db: db)
            return (gap.id, trip.id, visit.id)
        }
        let ids = [gapId, tripId, visitId]
        // back to before the column: its triggers, the column, and the migration's record
        try queue.write { db in
            for trigger in Database.dataGapTriggers { try db.execute(sql: "DROP TRIGGER \(trigger.name)") }
            try db.execute(sql: "ALTER TABLE TimelineItemBase DROP COLUMN isDataGap")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'TimelineItemBase.isDataGap'")
        }
        let savedBefore = try queue.read { db in
            XCTAssertFalse(try db.columns(in: "TimelineItemBase").contains { $0.name == "isDataGap" }, "staging: no column")
            XCTAssertNotNil(try Database.dataGapFillPrerequisitesMissing(in: db), "the fill refuses a database without the column")
            return try Self.rawLastSaved(ids, in: db)
        }
        Thread.sleep(forTimeInterval: 1.2)  // so a lastSaved stamp would be visible (second precision)

        try migrator.migrate(queue)

        try queue.read { db in
            let column = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT dflt_value FROM pragma_table_info('TimelineItemBase') WHERE name = 'isDataGap'"), "the migration adds the column")
            XCTAssertTrue((column["dflt_value"] as DatabaseValue).isNull, "with no default")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM TimelineItemBase WHERE isDataGap IS NOT NULL"), 0, "so every existing row has no value")
            XCTAssertNil(try Database.dataGapFillPrerequisitesMissing(in: db), "and the four triggers, so the fill may run")
            XCTAssertEqual(try Self.rawLastSaved(ids, in: db), savedBefore, "the migration rewrote no row")
        }

        let first = try XCTUnwrap(try queue.write { db in try Database.fillDataGapFlagsChunk(in: db, afterRowID: 0, limit: 2) })
        let second = try XCTUnwrap(try queue.write { db in try Database.fillDataGapFlagsChunk(in: db, afterRowID: first.lastRowID, limit: 2) })
        let third = try queue.write { db in try Database.fillDataGapFlagsChunk(in: db, afterRowID: second.lastRowID, limit: 2) }
        XCTAssertEqual(first.rows, 2)
        XCTAssertEqual(second.rows, 1)
        XCTAssertNil(third, "nothing left")
        XCTAssertEqual(first.gaps + second.gaps, 1)

        try queue.write { db in
            XCTAssertEqual(try TimelineItemBase.fetchOne(db, key: gapId)?.isDataGap, true)
            XCTAssertEqual(try TimelineItemBase.fetchOne(db, key: tripId)?.isDataGap, false)
            XCTAssertEqual(try TimelineItemBase.fetchOne(db, key: visitId)?.isDataGap, false)
            XCTAssertEqual(try Self.rawLastSaved(ids, in: db), savedBefore, "the fill moved no lastSaved")

            let later = try TimelineTestFixtures.makeDataGap(start: window.addingTimeInterval(86400), duration: 3600, at: Self.here, db: db)
            XCTAssertEqual(try TimelineItemBase.fetchOne(db, key: later.id)?.isDataGap, true, "a gap made after the migration is kept by the triggers")
        }
    }

    // MARK: - The reader

    /// Fetched without samples, `TimelineItem.isDataGap` used to throw. With a stored value it answers.
    func testTheComputedPropertyAnswersFromTheColumnWithoutSamples() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let (gapId, tripId) = try await Database.pool.write { db in
            let gap = try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db)
            let trip = try TimelineTestFixtures.makeItem(isVisit: false, start: window.addingTimeInterval(7200), count: 3, at: Self.here, db: db)
            return (gap.id, trip.id)
        }
        let gap = try await XCTUnwrapAsync(try await TimelineItem.fetchItem(itemId: gapId, includeSamples: false))
        let trip = try await XCTUnwrapAsync(try await TimelineItem.fetchItem(itemId: tripId, includeSamples: false))
        XCTAssertNil(gap.samples, "staging: fetched without samples")
        XCTAssertTrue(try gap.isDataGap)
        XCTAssertFalse(try trip.isDataGap)
        XCTAssertEqual(gap.title, "Data Gap", "and the strict title no longer reads Error for it")
    }

    /// Where nothing has computed the value and no samples are loaded, it throws as it always has.
    func testWithNoStoredValueAndNoSamplesItStillThrows() async throws {
        let tripId = try await Self.insertEmptyTrip(isDataGap: nil)
        let trip = try await XCTUnwrapAsync(try await TimelineItem.fetchItem(itemId: tripId, includeSamples: false))
        XCTAssertThrowsError(try trip.isDataGap)
    }

    /// Loaded samples answer before the stored value: an item value in memory can be ahead of, or
    /// behind, the row its base was copied from.
    func testLoadedSamplesAnswerBeforeTheColumn() async throws {
        let window = TimelineTestFixtures.freshWindow()
        let gapId = try await Database.pool.write { db in
            try TimelineTestFixtures.makeDataGap(start: window, duration: 3600, at: Self.here, db: db).id
        }
        // make the stored value disagree with the samples, as a stale in-memory base would
        try await Database.pool.write { db in
            _ = try TimelineItemBase.filter(key: gapId).updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: false))
        }
        let withSamples = try await XCTUnwrapAsync(try await TimelineItem.fetchItem(itemId: gapId, includeSamples: true))
        XCTAssertEqual(withSamples.base.isDataGap, false, "staging: the stored value says not a gap")
        XCTAssertTrue(try withSamples.isDataGap, "the loaded samples say gap, and they answer")
        // leave the row right
        try await Database.pool.write { db in
            _ = try TimelineItemBase.filter(key: gapId).updateAll(db, TimelineItemBase.Columns.isDataGap.set(to: true))
        }
    }

    // MARK: - Backups and the registry

    /// Every backup written before the column has no `isDataGap` key in its item rows. They must still
    /// decode (a file that fails to decode is skipped by the restore), to a nil.
    func testABaseRowWithoutTheKeyStillDecodes() throws {
        var base = TimelineItemBase(isVisit: false)
        base.isDataGap = true
        let encoded = try JSONEncoder().encode(base)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(object["isDataGap"], "staging: a current row encodes the key")

        object.removeValue(forKey: "isDataGap")
        let older = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(TimelineItemBase.self, from: older)
        XCTAssertNil(decoded.isDataGap)
        XCTAssertEqual(decoded.id, base.id)
    }

    /// A database whose migration has not landed, at GRDB's own row coding: a read decodes to nil, and
    /// an insert fails, because the insert names every column of the record (the review's finding;
    /// true of any column a delayed migration adds).
    func testWithoutTheColumnAReadDecodesNilAndAnInsertFails() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE TimelineItemBase (
                    id TEXT PRIMARY KEY, lastSaved DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, isVisit BOOLEAN NOT NULL,
                    startDate DATETIME, endDate DATETIME, source TEXT NOT NULL, sourceVersion TEXT NOT NULL,
                    disabled BOOLEAN NOT NULL, deleted BOOLEAN NOT NULL, locked BOOLEAN NOT NULL, samplesChanged BOOLEAN NOT NULL,
                    previousItemId TEXT, nextItemId TEXT, stepCount INTEGER, floorsAscended INTEGER, floorsDescended INTEGER,
                    averageAltitude DOUBLE, activeEnergyBurned DOUBLE, averageHeartRate DOUBLE, maxHeartRate DOUBLE, healthUpdated DATETIME);
                INSERT INTO TimelineItemBase (id, isVisit, source, sourceVersion, disabled, deleted, locked, samplesChanged)
                    VALUES ('old-row', 0, 'LocoKit2', '1', 0, 0, 0, 0);
                """)
            let row = try XCTUnwrap(try TimelineItemBase.fetchOne(db, key: "old-row"))
            XCTAssertNil(row.isDataGap, "a row read from a table without the column decodes with no value")
            XCTAssertThrowsError(try TimelineItemBase(isVisit: false).insert(db), "an insert names the missing column")
        }
    }

    /// BIG-963's rule: a registry trigger that names a column a delayed migration adds waits for it.
    /// These sit on LocomotionSample and name a TimelineItemBase column, so the table is named too.
    func testTheTriggersWaitForTheirColumn() throws {
        XCTAssertEqual(Database.dataGapTriggers.count, 4)
        for trigger in Database.dataGapTriggers {
            XCTAssertEqual(trigger.requiredColumns, ["TimelineItemBase.isDataGap"], trigger.name)
            XCTAssertEqual(trigger.table, "LocomotionSample", trigger.name)
        }
    }

    func testTheTriggersAreInstalled() async throws {
        let installed = try await Database.pool.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE '%isDataGap' ORDER BY name")
        }
        XCTAssertEqual(installed, Database.dataGapTriggers.map(\.name).sorted())
    }

    /// The registry's check for a column on another table, on a throwaway database: not created while
    /// the column is missing, created once it exists.
    func testATriggerNamingAnotherTablesColumnIsHeldUntilItExists() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE TimelineItemBase (id TEXT PRIMARY KEY, isVisit BOOLEAN NOT NULL);
                CREATE TABLE LocomotionSample (id TEXT PRIMARY KEY, timelineItemId TEXT, recordingState INTEGER NOT NULL);
                """)
            let trigger = try XCTUnwrap(Database.dataGapTriggers.first)
            XCTAssertFalse(try Database.createIfColumnsPresent(trigger, in: db), "held while TimelineItemBase has no isDataGap")
            try db.execute(sql: "ALTER TABLE TimelineItemBase ADD COLUMN isDataGap BOOLEAN")
            XCTAssertTrue(try Database.createIfColumnsPresent(trigger, in: db), "created once the column exists")
        }
    }
}

/// `XCTUnwrap` over an async expression.
private func XCTUnwrapAsync<T>(_ expression: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let value = try await expression()
    return try XCTUnwrap(value, file: file, line: line)
}
