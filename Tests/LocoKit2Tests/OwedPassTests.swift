//
//  OwedPassTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-20
//
//  BIG-1137: a day's health, classify and process pass starts only from TimelineSegment.update(from:),
//  behind two guards: the page is shown (shouldReprocessOnUpdate) and the app is active. A fetch whose
//  update met either guard left nothing owed, and a past day's items don't change by themselves, so no
//  later update came: that day's trips stayed unclassified until something on the day was touched.
//
//  Each test stages its guard deterministically, since the race on a phone can't be counted on:
//  - the app's state through `TimelineSegment.isAppActive`, which the segment reads wherever it decides
//    whether the pass may run (the test runner's own state is whatever it is);
//  - the app becoming active by posting a notification name of the test's own, which the segment
//    observes in place of UIKit's (`TimelineSegment.becameActiveNotification`, read at init);
//  - the page being shown as TimelineDayViewModel.onPageAppear() shows it: shouldReprocessOnUpdate on,
//    then resumeProcessingIfNeeded(); let go as onPageDisappear() lets it go: off, then cancelProcessing().
//
//  What a test counts is passes started (`passesStarted`, `owedPassesStarted`), not what the pass
//  wrote: classification needs models this test database doesn't have.

import XCTest
import CoreLocation
import GRDB
import UIKit
@testable import LocoKit2

final class OwedPassTests: XCTestCase {

    private static let becameActive = Notification.Name("OwedPassTests.becameActive")

    /// While true, a pass held by `TimelineSegment.passWillRun` waits at its start.
    @MainActor
    private static var passHeld = false

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
    }

    // MARK: - The pass skipped because the app was not active

    /// The brief's reproduction: the page is shown before its fetch lands (the app's order: the view
    /// model's segment, then onAppear, then the fetch), the fetch lands while the app is not active,
    /// then the app becomes active. Without the fix the pass never runs; with it, once.
    @MainActor
    func testAPassSkippedWhileTheAppWasNotActiveRunsOnceWhenTheAppBecomesActive() async throws {
        let restore = Self.stageAppState(active: false)
        defer { restore() }

        let segment = try await Self.shownDay()
        XCTAssertEqual(segment.passesStarted, 0, "staging: the update landed while the app was not active, so no pass started")

        TimelineSegment.isAppActive = { true }
        Self.postBecameActive()
        try await Self.waitUntil("the owed pass after the app became active") { segment.owedPassesStarted == 1 }

        // the mark is spent: a second activation, and the page shown again, start nothing more
        Self.postBecameActive()
        segment.resumeProcessingIfNeeded()
        try await Self.settle()
        XCTAssertEqual(segment.owedPassesStarted, 1, "an owed pass runs once: its own start spends the mark")
        XCTAssertGreaterThanOrEqual(segment.passesStarted, 1)
        print("BIG-1137 reading: passes started \(segment.passesStarted), owed passes started \(segment.owedPassesStarted)")
    }

    /// The owed pass never runs while the app is not active: not when the page is shown again, and not
    /// when the activation notification arrives while the state still reads not active.
    @MainActor
    func testAnOwedPassNeverRunsWhileTheAppIsNotActive() async throws {
        let restore = Self.stageAppState(active: false)
        defer { restore() }

        let segment = try await Self.shownDay()
        segment.resumeProcessingIfNeeded()
        Self.postBecameActive()
        try await Self.settle()

        XCTAssertEqual(segment.passesStarted, 0, "no pass may start while the app is not active")
        XCTAssertEqual(segment.owedPassesStarted, 0)
    }

    /// A page let go (swiped away) owes its pass to nobody until it is shown again: the app becoming
    /// active starts nothing for it. Shown again with the app active, the pass is still owed and runs.
    @MainActor
    func testAnOwedPassIsNotRunForAPageLetGoUntilItIsShownAgain() async throws {
        let restore = Self.stageAppState(active: false)
        defer { restore() }

        let segment = try await Self.shownDay()

        // let go, as onPageDisappear() does
        segment.shouldReprocessOnUpdate = false
        segment.cancelProcessing()

        TimelineSegment.isAppActive = { true }
        Self.postBecameActive()
        try await Self.settle()
        XCTAssertEqual(segment.passesStarted, 0, "a page let go must not run its owed pass")

        // shown again, as onPageAppear() does
        segment.shouldReprocessOnUpdate = true
        segment.resumeProcessingIfNeeded()
        try await Self.waitUntil("the owed pass when the page is shown again") { segment.owedPassesStarted == 1 }
    }

    /// A pass started by a later update (an observed change refetching the day) spends the mark, so
    /// neither trigger starts another.
    @MainActor
    func testAPassStartedByALaterUpdateSpendsTheOwedMark() async throws {
        let restore = Self.stageAppState(active: false)
        defer { restore() }

        let segment = try await Self.shownDay()
        XCTAssertEqual(segment.passesStarted, 0, "staging: the first update landed while the app was not active")

        // the app is active, and a change on the day refetches it before either trigger has fired. If
        // another test class has attached the timeline observer, its own refetch of this day may hold the
        // fetch and refuse this one as a duplicate; either refetch's update starts the pass.
        TimelineSegment.isAppActive = { true }
        await segment.fetchItems()
        try await Self.waitUntil("the refetch's pass") { segment.passesStarted >= 1 }

        Self.postBecameActive()
        segment.resumeProcessingIfNeeded()
        try await Self.settle()
        XCTAssertEqual(segment.owedPassesStarted, 0, "a pass already started is not started again by the owed mark")
    }

    /// A pass already running when the mark is set is left to finish: the owed pass waits for it, then
    /// runs (review 1b). The running pass is held at its start by `TimelineSegment.passWillRun`.
    @MainActor
    func testAnOwedPassWaitsForAPassAlreadyRunningAndRunsWhenItEnds() async throws {
        let restore = Self.stageAppState(active: true)
        defer { restore() }
        Self.passHeld = true
        TimelineSegment.passWillRun = {
            while OwedPassTests.passHeld && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        }
        defer {
            TimelineSegment.passWillRun = nil
            Self.passHeld = false
        }

        let segment = try await Self.shownDay()
        XCTAssertGreaterThanOrEqual(segment.passesStarted, 1, "staging: the first fetch's pass started, and is held")
        let started = segment.passesStarted

        // the app leaves the foreground for a moment, and a refetch of the day lands then
        TimelineSegment.isAppActive = { false }
        await segment.fetchItems()
        XCTAssertEqual(segment.passesStarted, started, "staging: the refetch landed while the app was not active")

        TimelineSegment.isAppActive = { true }
        Self.postBecameActive()
        segment.resumeProcessingIfNeeded()
        try await Self.settle()
        XCTAssertEqual(segment.owedPassesStarted, 0, "an owed pass must not start while a pass is running")

        Self.passHeld = false
        try await Self.waitUntil("the owed pass after the running pass ended") { segment.owedPassesStarted == 1 }
    }

    /// A page interrupted mid-pass and shown again asks for a refetch; a second trigger before that
    /// refetch begins leaves the owed pass to it rather than starting one ahead of it (review 1a).
    @MainActor
    func testAnOwedPassWaitsForTheRefetchAShownInterruptedPageAskedFor() async throws {
        let restore = Self.stageAppState(active: true)
        defer { restore() }

        let segment = try await Self.shownDay()
        XCTAssertGreaterThanOrEqual(segment.passesStarted, 1, "staging: the first fetch's pass started")
        let started = segment.passesStarted

        // let go, as onPageDisappear() does: the page had a pass, so it is marked interrupted
        segment.shouldReprocessOnUpdate = false
        segment.cancelProcessing()

        // a change on the day lands while it is let go: the pass is owed, the page not shown
        await segment.fetchItems()
        XCTAssertEqual(segment.passesStarted, started, "staging: an update while let go starts no pass")

        // shown: the interrupted page asks for a refetch, and two more triggers arrive before it begins
        segment.shouldReprocessOnUpdate = true
        segment.resumeProcessingIfNeeded()
        segment.resumeProcessingIfNeeded()
        Self.postBecameActive()
        try await Self.waitUntil("the refetch's pass") { segment.passesStarted > started }
        try await Self.settle()
        XCTAssertEqual(segment.owedPassesStarted, 0, "the refetch already asked for serves the owed pass; none starts ahead of it")
    }

    // MARK: - The pass skipped because the page was not shown

    /// The ticket's 18 December case, as seen on a simulator (cold launch, then the previous-day
    /// button): a preloaded neighbour's segment is made with shouldReprocessOnUpdate off, its view model
    /// built by the pager with no onAppear, and its fetch lands before the page is shown, so its update
    /// returns at the first guard; showing it refetched nothing. With the fix, showing it runs the
    /// pass, once.
    @MainActor
    func testAPageFetchedBeforeItWasShownRunsItsPassOnceWhenShown() async throws {
        let restore = Self.stageAppState(active: true)
        defer { restore() }

        let segment = try await Self.preloadedDay()
        XCTAssertEqual(segment.passesStarted, 0, "staging: a page not yet shown starts no pass")

        // shown, as onPageAppear() shows it
        segment.shouldReprocessOnUpdate = true
        segment.resumeProcessingIfNeeded()
        try await Self.waitUntil("the owed pass when the page is shown") { segment.owedPassesStarted == 1 }

        segment.resumeProcessingIfNeeded()
        Self.postBecameActive()
        try await Self.settle()
        XCTAssertEqual(segment.owedPassesStarted, 1, "an owed pass runs once: its own start spends the mark")
    }

    /// A page preloaded and shown before the app counts as active (a return to the foreground): the
    /// pass waits for the app to be active, then runs once.
    @MainActor
    func testAPagePreloadedAndShownBeforeTheAppWasActiveRunsItsPassWhenActive() async throws {
        let restore = Self.stageAppState(active: false)
        defer { restore() }

        let segment = try await Self.preloadedDay()
        segment.shouldReprocessOnUpdate = true
        segment.resumeProcessingIfNeeded()
        try await Self.settle()
        XCTAssertEqual(segment.passesStarted, 0, "no pass may start while the app is not active")

        TimelineSegment.isAppActive = { true }
        Self.postBecameActive()
        try await Self.waitUntil("the owed pass after the app became active") { segment.owedPassesStarted == 1 }
    }

    /// A segment never shown (a week page, a neighbour swiped past) starts no pass, whatever the app does.
    @MainActor
    func testAPageNeverShownStartsNoPass() async throws {
        let restore = Self.stageAppState(active: true)
        defer { restore() }

        let segment = try await Self.preloadedDay()
        Self.postBecameActive()
        try await Self.settle()
        XCTAssertEqual(segment.passesStarted, 0, "a page that is not shown must not run a pass")
    }

    // MARK: - Helpers

    /// Sets the app's state and the activation notification for one test; returns the restore.
    @MainActor
    private static func stageAppState(active: Bool) -> @MainActor () -> Void {
        let originalActive = TimelineSegment.isAppActive
        let originalNotification = TimelineSegment.becameActiveNotification
        TimelineSegment.isAppActive = { active }
        TimelineSegment.becameActiveNotification = becameActive
        return {
            TimelineSegment.isAppActive = originalActive
            TimelineSegment.becameActiveNotification = originalNotification
        }
    }

    @MainActor
    private static func postBecameActive() {
        NotificationCenter.default.post(name: becameActive, object: nil)
    }

    /// A day of its own holding one short visit, and a segment for it shown before its first fetch
    /// lands, as the app shows a page; returned once that fetch has landed and settled.
    @MainActor
    private static func shownDay() async throws -> TimelineSegment {
        let range = try await makeDay()
        let segment = TimelineSegment(dateRange: range)
        segment.shouldReprocessOnUpdate = true
        segment.resumeProcessingIfNeeded()
        try await waitUntil("the segment's first load") { segment.timelineItems?.count == 1 }
        try await settle()
        return segment
    }

    /// A day of its own holding one short visit, and a segment for it that is not shown, as the pager
    /// preloads a neighbour; returned once its first fetch has landed and settled.
    @MainActor
    private static func preloadedDay() async throws -> TimelineSegment {
        let range = try await makeDay()
        let segment = TimelineSegment(dateRange: range)
        try await waitUntil("the segment's first load") { segment.timelineItems?.count == 1 }
        try await settle()
        return segment
    }

    /// One visit of five samples a minute apart, two hours into a fresh test window, its samplesChanged
    /// flag cleared as processing leaves an item it has finished with.
    private static func makeDay() async throws -> DateInterval {
        let start = TimelineTestFixtures.freshWindow()
        let here = CLLocationCoordinate2D(latitude: 13.7400, longitude: 100.5600)
        try await Database.pool.write { db in
            let visit = try TimelineTestFixtures.makeItem(isVisit: true, start: start.addingTimeInterval(2 * 3600), count: 5, at: here, db: db)
            guard var base = try TimelineItemBase.fetchOne(db, key: visit.id) else { throw TimelineError.itemNotFound }
            try base.updateChanges(db) { $0.samplesChanged = false }
        }
        return DateInterval(start: start, duration: 86_400)
    }

    /// Long enough for a notification on the main queue and any task it starts to have run.
    private static func settle() async throws {
        try await Task.sleep(for: .milliseconds(750))
    }

    @MainActor
    private static func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(timeout)
        while !condition() {
            if Date.now > deadline {
                XCTFail("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
