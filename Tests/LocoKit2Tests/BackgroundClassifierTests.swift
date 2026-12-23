//
//  BackgroundClassifierTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-23
//
//  BIG-614, the background half: a pass that types trips while the app is in the background, let
//  through the classifier's "no Core ML in background" gate as its one caller.
//
//  What these can show: the pass's own decisions (which items, which samples, which results it
//  writes, when it runs, when it stops, that the sleep entry does not wait on a pass that hangs), with
//  a stand-in for the classifier since no model exists in a test; that the classifier's gate refuses
//  in the background and lets the pass through, read from whether the classifier went on to look for
//  models; and that an immediate model build asked for in the background is left for the foreground.
//  The app's state comes through `BackgroundClassifier.appState`.
//
//  What they cannot: Core ML itself, so none of the branches in `ActivityTypesModel.classify` that
//  mark a model for passes only on a timeout or a prediction that throws (the file that will not
//  load is reached, with a junk model directory), nor a model loaded as a pass's own copy,
//  nor a result that is bogus or unknown (the stand-in gives walking or stationary); the real Low
//  Power and thermal reads; a
//  locked phone; the recorder's calls into the pass (its sample loop is private and needs a location
//  stream); battery; and what typed trips do to edge decisions on real movement.

import XCTest
import CoreLocation
import GRDB
@testable import LocoKit2

final class BackgroundClassifierTests: XCTestCase {

    override func setUp() async throws {
        _ = TimelineTestFixtures.migrated
        await Self.useAppState(.background)
    }

    override func tearDown() async throws {
        await Self.restoreSeams()
        await Self.restoreAppState()
    }

    // MARK: - The pass: what it types

    /// A trip with three samples recorded without CoreMotion and ten with: one pass types the ten,
    /// leaves the three, and leaves the trip row typed and certain.
    func testPassTypesOnlySamplesRecordedWithMotionData() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [0, 1, 2])
        let sampleIds = try await Self.storedSampleIds(tripId)

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(Array(types.prefix(3)), [nil, nil, nil], "samples with no accelerometer data must be left untyped")
        XCTAssertEqual(Array(types.suffix(10)), Array(repeating: ActivityType.walking, count: 10), "samples with accelerometer data must be typed")

        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking, "the trip row must be typed by the same pass")
        XCTAssertEqual(trip?.uncertainActivityType, false, "a confident result must leave the trip certain")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1, "one classify call for the one trip")
        XCTAssertEqual(calls.first.map(Set.init), Set(sampleIds.suffix(10)), "the classifier must be handed the eligible samples and no others")

        let budgets = await fake.budgets
        XCTAssertEqual(budgets.count, 1)
        XCTAssertGreaterThan(budgets.first ?? 0, 2, "the classifier must be handed what is left of the pass's budget")
        XCTAssertLessThanOrEqual(budgets.first ?? 99, 3)

        let allowance = await fake.allowanceSeen
        XCTAssertEqual(allowance, [true], "the classify call must run inside the pass's allowance")
        XCTAssertFalse(BackgroundClassifier.isPassRunning, "the allowance must not outlive the call")

        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [], "a finished trip leaves the pending list")
        let wait = await BackgroundClassifier.nextPassAllowed.timeIntervalSinceNow
        XCTAssertGreaterThan(wait, 290, "once the trip has a type the next pass waits about five minutes")
        let due = await BackgroundClassifier.passIsDue
        XCTAssertFalse(due)
    }

    /// A sample the classifier calls stationary is left untyped; the rest are typed and decide the trip.
    func testStationaryResultsAreNotWritten() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        let sampleIds = try await Self.storedSampleIds(tripId)
        await fake.set(stationaryIds: Set(sampleIds.prefix(4)))

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(Array(types.prefix(4)), [nil, nil, nil, nil], "a stationary result must not be written in the background")
        XCTAssertEqual(Array(types.suffix(9)), Array(repeating: ActivityType.walking, count: 9))
        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
    }

    /// A visit is never classified by the pass, whatever its samples carry.
    func testPassLeavesVisitsAlone() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let visitId = try await Self.stageVisit()

        await BackgroundClassifier.note(tripId: visitId)
        await BackgroundClassifier.runPass(reason: "test", isFinal: true)

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 0, "a visit must not reach the classifier")
        let types = try await Self.storedSampleTypes(visitId)
        XCTAssertEqual(types, Array(repeating: nil, count: types.count), "a visit's samples must stay untyped")
    }

    /// A trip whose eligible samples all have types already costs a fetch and no classify call.
    func testPassSkipsTripWithNothingUntyped() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [0, 1, 2])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")
        let callsAfterFirst = await fake.calls.count
        XCTAssertEqual(callsAfterFirst, 1, "staging: the first pass must classify")

        await BackgroundClassifier.resetForTesting()
        await BackgroundClassifier.note(tripId: tripId)
        let changesBefore = try await Database.pool.write { $0.totalChangesCount }
        await BackgroundClassifier.runPass(reason: "test")
        let changesAfter = try await Database.pool.write { $0.totalChangesCount }

        let callsAfterSecond = await fake.calls.count
        XCTAssertEqual(callsAfterSecond, 1, "a trip with no untyped eligible sample must not reach the classifier again")
        XCTAssertEqual(changesAfter - changesBefore, 0, "and nothing is written for it")
    }

    /// While a trip is being recorded and has no type, a pass waits for ten eligible samples; the
    /// pass at the move to sleep does not.
    func testRecordingPassWaitsForEnoughSamples() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [0, 1, 2, 3, 4, 5, 6, 7])  // five eligible
        await BackgroundClassifier.note(tripId: tripId)

        await BackgroundClassifier.runPass(reason: "test")

        var calls = await fake.calls
        XCTAssertEqual(calls.count, 0, "five eligible samples are too few for a recording pass")
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [tripId], "the trip stays pending")
        let wait = await BackgroundClassifier.nextPassAllowed.timeIntervalSinceNow
        XCTAssertLessThan(wait, 61, "an untyped trip is looked at again in a minute")

        await BackgroundClassifier.runPass(reason: "test", isFinal: true)

        calls = await fake.calls
        XCTAssertEqual(calls.count, 1, "the final pass takes it whatever its length")
        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
    }

    /// A sample the recorder gives a trip while a pass is classifying it keeps the trip pending.
    func testSampleNotedDuringPassKeepsTripPending() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await fake.set(duringClassify: { await BackgroundClassifier.note(tripId: tripId) })
        await BackgroundClassifier.note(tripId: tripId)

        await BackgroundClassifier.runPass(reason: "test")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1)
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [tripId], "a trip given a sample during its pass must still be pending after it")
    }

    // MARK: - The pass: when it runs

    /// With the app active or inactive the pass does nothing, and the trip stays pending for the
    /// next time the app is in the background.
    func testPassDoesNothingUnlessInBackground() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: tripId)

        for state in [UIApplication.State.active, .inactive] {
            await Self.useAppState(state)
            await BackgroundClassifier.runPass(reason: "test")

            let calls = await fake.calls
            XCTAssertEqual(calls.count, 0, "no classify with the app in state \(state.rawValue)")
            let pending = await BackgroundClassifier.pendingTripIds
            XCTAssertEqual(pending, [tripId], "the trip stays pending")
        }

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(types, Array(repeating: nil, count: types.count))
        let due = await BackgroundClassifier.passIsDue
        XCTAssertFalse(due, "and the next look waits its minute")
    }

    /// In Low Power Mode or when hot the pass does nothing.
    func testPassDoesNothingWhenDeviceIsConstrained() async throws {
        let fake = FakeClassifier()
        await Self.install(fake, constrained: true)
        let tripId = try await Self.stageTrip(withoutMotionData: [])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 0)
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [tripId])
    }

    /// The sleep entry runs a pass whatever the wait says, and the recording entry respects it.
    func testSleepEntryRunsOnePassAndRecordingEntryWaits() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let first = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: first)

        // the recording entry: a pass is due, starts without being awaited, and types the trip
        await BackgroundClassifier.startPassIfDue()
        let typed = await Self.eventually { try await Self.storedSampleTypes(first).allSatisfy { $0 == .walking } }
        XCTAssertTrue(typed, "the recording entry must start a pass when one is due")
        let settled = await Self.eventually { await !BackgroundClassifier.isPassInFlight }
        XCTAssertTrue(settled)

        // a second trip inside the wait: the recording entry does nothing
        let second = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: second)
        await BackgroundClassifier.startPassIfDue()
        try await Task.sleep(for: .milliseconds(300))
        let callsBeforeSleep = await fake.calls.count
        XCTAssertEqual(callsBeforeSleep, 1, "inside the wait the recording entry must not start a pass")

        // the sleep entry runs one anyway, and the trip is typed when it returns
        await BackgroundClassifier.runPassBeforeSleepProcessing()
        let types = try await Self.storedSampleTypes(second)
        XCTAssertEqual(types, Array(repeating: ActivityType.walking, count: types.count), "the sleep entry must have typed the trip before returning")
    }

    /// The sleep entry does not wait on a classifier that does not come back: it returns after its
    /// own wait with the pass still running, and once the pass is old enough to be called stuck it
    /// returns at once and starts nothing.
    func testSleepEntryDoesNotWaitOnAPassThatHangs() async throws {
        let fake = FakeClassifier()
        await fake.set(delay: 3)
        await Self.install(fake, sleepWait: 0.3, stuckPassAge: 1.2)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: tripId)

        var started = Date.now
        await BackgroundClassifier.runPassBeforeSleepProcessing()
        XCTAssertLessThan(started.age, 1.2, "the sleep entry must return after its wait, not when the classifier does")
        var inFlight = await BackgroundClassifier.isPassInFlight
        XCTAssertTrue(inFlight, "staging: the pass must still be running")

        // not yet called stuck: a second ask waits its 0.3 s for the same pass and starts no other
        started = Date.now
        await BackgroundClassifier.runPassBeforeSleepProcessing()
        XCTAssertLessThan(started.age, 1.0)

        // called stuck: no wait at all
        try await Task.sleep(for: .seconds(1.3) - .seconds(started.age))
        started = Date.now
        await BackgroundClassifier.runPassBeforeSleepProcessing()
        XCTAssertLessThan(started.age, 0.15, "a pass called stuck must not be waited for")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1, "no second pass may start while one is running")

        // and no recording pass starts beside it
        let due = await BackgroundClassifier.passIsDue
        XCTAssertFalse(due)

        // the classifier comes back: the pass finishes and clears itself
        let finished = await Self.eventually(timeout: 6) { await !BackgroundClassifier.isPassInFlight }
        XCTAssertTrue(finished)
        inFlight = await BackgroundClassifier.isPassInFlight
        XCTAssertFalse(inFlight)
    }

    // MARK: - The pass: when it stops

    /// The budget is checked between trips: with two pending and the first taking longer than the
    /// budget, the second is not started and stays pending. The wait after a slow pass is a hundred
    /// times its length.
    func testBudgetStopsThePassBetweenTrips() async throws {
        let fake = FakeClassifier()
        await fake.set(delay: 3.2)
        await Self.install(fake, budget: 0.2)
        let older = try await Self.stageTrip(withoutMotionData: [])
        let newer = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: older)
        await BackgroundClassifier.note(tripId: newer)

        await BackgroundClassifier.runPass(reason: "test")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1, "the second trip must not be started once the budget is spent")
        let newerTypes = try await Self.storedSampleTypes(newer)
        XCTAssertEqual(newerTypes, Array(repeating: ActivityType.walking, count: newerTypes.count), "the newest trip goes first")
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [older], "the trip not reached stays pending")

        let wait = await BackgroundClassifier.nextPassAllowed.timeIntervalSinceNow
        XCTAssertGreaterThan(wait, 315, "a pass of 3.2 s must be followed by a wait of about 320 s")

        // and the sleep entry serves that wait too, since the pass ran out of budget
        let callsBefore = await fake.calls.count
        await BackgroundClassifier.runPassBeforeSleepProcessing()
        let callsAfter = await fake.calls.count
        XCTAssertEqual(callsAfter, callsBefore, "after a pass that ran out of budget the sleep entry must not start another inside the wait")
    }

    /// A classifier that gives up at its budget: nothing is written and the trip stays pending.
    func testClassifierTimeoutKeepsTripPending() async throws {
        let fake = FakeClassifier()
        await fake.set(delay: 0.3)
        await fake.set(answers: false)
        await Self.install(fake, budget: 0.2)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: tripId)

        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(types, Array(repeating: nil, count: types.count))
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [tripId], "a trip cut off by the budget stays pending")
    }

    /// A classifier with no answer and budget left (no usable model): the trip leaves the list, to
    /// come back with its next sample.
    func testNoAnswerDropsTripFromPending() async throws {
        let fake = FakeClassifier()
        await fake.set(answers: false)
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: tripId)

        await BackgroundClassifier.runPass(reason: "test")

        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1)
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [], "no answer with budget left must not be retried every minute")
        let trip = try await Self.tripRow(tripId)
        XCTAssertNil(trip?.classifiedActivityType)
    }

    // MARK: - Bookkeeping

    func testPendingListKeepsNewestLastAndIsCapped() async {
        await BackgroundClassifier.resetForTesting()
        await BackgroundClassifier.note(tripId: "a")
        await BackgroundClassifier.note(tripId: "b")
        await BackgroundClassifier.note(tripId: "a")
        await BackgroundClassifier.note(tripId: "a")
        var pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, ["b", "a"])

        await BackgroundClassifier.resetForTesting()
        for index in 0..<25 { await BackgroundClassifier.note(tripId: "trip\(index)") }
        pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending.count, BackgroundClassifier.maxPendingTrips)
        XCTAssertEqual(pending.first, "trip5")
        XCTAssertEqual(pending.last, "trip24")
        await BackgroundClassifier.resetForTesting()
    }

    func testDelayAfterPass() {
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 0, newestTripIsTyped: false), 60)
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 0.5, newestTripIsTyped: false), 60)
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 0.7, newestTripIsTyped: false), 70, accuracy: 0.001)
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 0.7, newestTripIsTyped: true), 300)
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 4, newestTripIsTyped: true), 400)
        XCTAssertEqual(BackgroundClassifier.delay(afterPassOf: 3600, newestTripIsTyped: false), 1800, "a suspended process must not push the next pass out by days")
    }

    // MARK: - The classifier's gate

    /// In the background the real classifier refuses both of its entry points before looking for
    /// models; inside the pass's allowance it goes on to look for them. Read from
    /// `ActivityClassifier.models`, which only `refreshModels` fills, past the gate.
    func testClassifierGateRefusesInBackgroundAndLetsThePassThrough() async throws {
        let coordinate = Self.remoteCoordinate()
        let sample = Self.sample(at: coordinate)
        await ActivityClassifier.clearModels()

        // refused: the batch entry and the single-sample entry
        let refusedBatch = await ActivityClassifier.results(for: [sample], timeout: 3)
        XCTAssertNil(refusedBatch)
        let refusedSingle = await ActivityClassifier.results(for: sample)
        XCTAssertNil(refusedSingle)
        var looked = await ActivityClassifier.models.values.contains { $0.contains(coordinate: coordinate) }
        XCTAssertFalse(looked, "in the background the classifier must stop before looking for models")

        // the single-sample entry inside the allowance
        _ = await BackgroundClassifier.$isPassRunning.withValue(true) {
            await ActivityClassifier.results(for: sample)
        }
        looked = await ActivityClassifier.models.values.contains { $0.contains(coordinate: coordinate) }
        XCTAssertTrue(looked, "inside the allowance the single-sample entry must pass the gate")

        // the batch entry inside the allowance
        await ActivityClassifier.clearModels()
        _ = await BackgroundClassifier.$isPassRunning.withValue(true) {
            await ActivityClassifier.results(for: [sample], timeout: 3)
        }
        looked = await ActivityClassifier.models.values.contains { $0.contains(coordinate: coordinate) }
        XCTAssertTrue(looked, "inside the allowance the batch entry must pass the gate")

        try await Self.removeModels(containing: coordinate)
    }

    /// With the app active the gate is as it was: no allowance needed.
    func testClassifierGateIsOpenWithTheAppActive() async throws {
        let coordinate = Self.remoteCoordinate()
        let sample = Self.sample(at: coordinate)
        await ActivityClassifier.clearModels()
        await Self.useAppState(.active)

        _ = await ActivityClassifier.results(for: [sample], timeout: 3)
        let looked = await ActivityClassifier.models.values.contains { $0.contains(coordinate: coordinate) }
        XCTAssertTrue(looked)

        try await Self.removeModels(containing: coordinate)
    }

    // MARK: - Models

    /// An immediate build asked for in the background does not start: the model keeps `needsUpdate`
    /// and is remembered. The next foreground batch classify starts it.
    func testImmediateModelBuildIsLeftForTheForeground() async throws {
        let coordinate = Self.remoteCoordinate()
        let model = ActivityTypesModel(coordinate: coordinate, depth: 2)
        let geoKey = model.geoKey
        try await Database.pool.write { try model.insert($0) }
        XCTAssertTrue(model.needsUpdate, "staging: a new model needs its build")

        // in the background: asked, and left (the ask is repeated in case another test's build holds the one slot)
        let deferred = await Self.eventually {
            await ActivityTypesManager.processModelUpdate(model: model, fileMissing: true)
            try await Task.sleep(for: .milliseconds(50))
            return await ActivityTypesManager.deferredImmediateUpdates.contains(geoKey)
        }
        XCTAssertTrue(deferred, "a build asked for in the background must be left for the foreground")
        let stillNeeded = try await Database.pool.read { try ActivityTypesModel.fetchOne($0, key: geoKey)?.needsUpdate }
        XCTAssertEqual(stillNeeded, true, "and the model must keep needsUpdate")

        // with the app open: the classifier's next batch asks for the deferred build again and it runs
        // (on a simulator the build itself is a no-op, and `updateModel` clears the flag before it)
        await Self.useAppState(.active)
        let sample = Self.sample(at: coordinate)
        let started = await Self.eventually {
            _ = await ActivityClassifier.results(for: [sample], timeout: 1)
            try await Task.sleep(for: .milliseconds(50))
            return try await Database.pool.read { try ActivityTypesModel.fetchOne($0, key: geoKey)?.needsUpdate } == false
        }
        XCTAssertTrue(started, "the next foreground batch classify must start the deferred build")

        try await Self.removeModels(containing: coordinate)
    }

    /// A model marked in a background pass is set aside for passes and not for anyone else.
    func testBackgroundMarkIsSeparateFromTheSharedMark() async {
        let filename = "TEST-\(UUID().uuidString).mlmodelc"
        await MLModelCache.markUnavailableInBackground(filename: filename)

        let forPasses = await MLModelCache.isMarkedUnavailableInBackground(filename: filename)
        XCTAssertTrue(forPasses)
        let forEveryone = await MLModelCache.isMarkedUnavailable(filename: filename)
        XCTAssertFalse(forEveryone, "a background mark must not set the model aside for the foreground")
    }

    // MARK: - What a pass will not write, and the certainty it will not give (the third look's S2)

    /// Twelve of thirteen samples score stationary, so the trip as a whole is not a moving type: the one
    /// walking result is not written either, and the row stays untyped and uncertain.
    func testTripThatIsNotAMovingTypeAsAWholeGetsNothingWritten() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        let sampleIds = try await Self.storedSampleIds(tripId)
        await fake.set(stationaryIds: Set(sampleIds.prefix(12)))

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(types, Array(repeating: ActivityType?.none, count: 13), "nothing may be written for a trip that is stationary as a whole")
        let trip = try await Self.tripRow(tripId)
        XCTAssertNil(trip?.classifiedActivityType, "the row must not take its type from the one sample that disagrees")
        XCTAssertEqual(trip?.uncertainActivityType, true)
        let line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line?.hasPrefix("BackgroundClassifier: test pass: typed 0 samples in 0 trips; 1 not a moving type as a whole; "), true, line ?? "no line")
        let pending = await BackgroundClassifier.pendingTripIds
        XCTAssertEqual(pending, [], "an answered trip leaves the pending list until the recorder gives it another sample")
    }

    /// The classifier had no answer for one eligible sample (a model set aside for passes): the rest are
    /// written and type the row, and the trip stays uncertain, since the combined result is for part of it.
    func testTripStaysUncertainWhenASampleWasNotAnswered() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        let sampleIds = try await Self.storedSampleIds(tripId)
        await fake.set(unansweredIds: [sampleIds[5]])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertNil(types[5])
        XCTAssertEqual(types.compactMap { $0 }.count, 12, "the answered samples are written")
        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
        XCTAssertEqual(trip?.uncertainActivityType, true, "a combined result that does not cover every eligible sample must not make the trip certain")
    }

    /// Every sample answered and written as walking, and a combined result whose best match is another
    /// type: the row is walking and the trip stays uncertain.
    func testTripStaysUncertainWhenTheCombinedResultIsAnotherType() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await fake.set(combined: [.cycling: 0.9, .walking: 0.1])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
        XCTAssertEqual(trip?.uncertainActivityType, true, "certainty must not come from a best match that is not the row's type")
    }

    /// A trip a pass left typed and certain, whose combined result then turns stationary: nothing more is
    /// written for it, and it is made uncertain, since the type on its row is from before.
    func testCertainTripIsMadeUncertainWhenItStopsBeingAMovingType() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        let sampleIds = try await Self.storedSampleIds(tripId)
        await fake.set(stationaryIds: [sampleIds[0]])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")
        var trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
        XCTAssertEqual(trip?.uncertainActivityType, false, "staging: the first pass must leave the trip certain")

        await fake.set(stationaryIds: Set(sampleIds.prefix(12)))
        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")
        trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking, "the row keeps the type it had")
        XCTAssertEqual(trip?.uncertainActivityType, true, "a trip that has stopped being a moving type must not stay certain")
        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertNil(types[0], "and nothing more is written for it")
        let line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line?.hasPrefix("BackgroundClassifier: test pass: typed 0 samples in 0 trips; 1 not a moving type as a whole; "), true, line ?? "no line")
    }

    /// Stationary is the best single match and most of the score is in moving types, which split it
    /// between them: the trip is typed, and stays uncertain.
    func testTripWithMostOfItsScoreInMovingTypesIsTyped() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await fake.set(combined: [.stationary: 0.4, .car: 0.35, .bus: 0.25])

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(types.compactMap { $0 }.count, 13, "the moving results are written")
        let trip = try await Self.tripRow(tripId)
        XCTAssertEqual(trip?.classifiedActivityType, .walking)
        XCTAssertEqual(trip?.uncertainActivityType, true)
    }

    /// A skipped pass is logged once and not again while it would say the same, until its interval passes.
    func testRepeatedSkipIsLoggedOnceUntilItsIntervalPasses() async throws {
        let fake = FakeClassifier()
        await Self.install(fake, constrained: true)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: tripId)

        await BackgroundClassifier.runPass(reason: "test")
        await BackgroundClassifier.runPass(reason: "test")
        var logged = await BackgroundClassifier.loggedLineCount
        XCTAssertEqual(logged, 1, "the second identical skip must not be logged")

        await Self.setSkipRepeatInterval(0)
        await BackgroundClassifier.runPass(reason: "test")
        logged = await BackgroundClassifier.loggedLineCount
        XCTAssertEqual(logged, 2, "once the interval has passed the skip is logged again")
    }

    // MARK: - What a pass says, and a write that fails (the third look's S3)

    /// A write that fails leaves the trip pending and is counted as that, not as typed samples; after
    /// three failed passes in a row the trip is let go.
    func testFailedWriteKeepsTripPendingAndIsCounted() async throws {
        let fake = FakeClassifier()
        await Self.install(fake)
        let tripId = try await Self.stageTrip(withoutMotionData: [])
        try await Database.pool.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER big614_staged_failure BEFORE UPDATE OF classifiedActivityType ON LocomotionSample
                WHEN OLD.timelineItemId = '\(tripId)' BEGIN SELECT RAISE(ABORT, 'staged failure'); END
                """)
        }

        await BackgroundClassifier.note(tripId: tripId)
        await BackgroundClassifier.runPass(reason: "test")
        let pending = await BackgroundClassifier.pendingTripIds
        let line = await BackgroundClassifier.lastLine

        await BackgroundClassifier.runPass(reason: "test")
        let pendingAfterTwo = await BackgroundClassifier.pendingTripIds
        await BackgroundClassifier.runPass(reason: "test")
        let pendingAfterThree = await BackgroundClassifier.pendingTripIds

        try await Database.pool.write { db in try db.execute(sql: "DROP TRIGGER IF EXISTS big614_staged_failure") }

        let types = try await Self.storedSampleTypes(tripId)
        XCTAssertEqual(types.compactMap { $0 }.count, 0, "the staged failure must have stopped the write")
        XCTAssertEqual(pending, [tripId], "a trip whose write failed must stay pending")
        XCTAssertEqual(line?.hasPrefix("BackgroundClassifier: test pass: typed 0 samples in 0 trips; 1 write failed; "), true, line ?? "no line")
        XCTAssertEqual(pendingAfterTwo, [tripId])
        XCTAssertEqual(pendingAfterThree, [], "after three failed passes in a row the trip is let go")
    }

    /// Every pass leaves a line, also when it did nothing: too early, the phone constrained, the app not in
    /// the background, no answer from the classifier.
    func testEveryPassSaysWhatItDid() async throws {
        let fake = FakeClassifier()

        await Self.install(fake)
        let early = try await Self.stageTrip(withoutMotionData: [0, 1, 2, 3, 4, 5, 6])
        await BackgroundClassifier.note(tripId: early)
        await BackgroundClassifier.runPass(reason: "test")
        var line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line?.hasPrefix("BackgroundClassifier: test pass: typed 0 samples in 0 trips; 1 too early; "), true, line ?? "no line")

        await Self.install(fake, constrained: true)
        await BackgroundClassifier.note(tripId: early)
        await BackgroundClassifier.runPass(reason: "test")
        line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line, "BackgroundClassifier: test pass skipped: Low Power Mode is on or the phone is hot")

        await Self.install(fake)
        await Self.useAppState(.active)
        await BackgroundClassifier.note(tripId: early)
        await BackgroundClassifier.runPass(reason: "test")
        line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line, "BackgroundClassifier: test pass skipped: the app is not in the background")
        await Self.useAppState(.background)

        await Self.install(fake)
        await fake.set(answers: false)
        let unanswered = try await Self.stageTrip(withoutMotionData: [])
        await BackgroundClassifier.note(tripId: unanswered)
        await BackgroundClassifier.runPass(reason: "test")
        line = await BackgroundClassifier.lastLine
        XCTAssertEqual(line?.hasPrefix("BackgroundClassifier: test pass: typed 0 samples in 0 trips; 1 with no answer; "), true, line ?? "no line")
    }

    func testPassLineText() {
        var tally = BackgroundClassifier.PassTally()
        tally.typedSamples = 12
        tally.typedTrips = 1
        tally.tooEarly = 2
        tally.budgetReached = true
        XCTAssertEqual(
            BackgroundClassifier.line(reason: "recording", tally: tally, milliseconds: 340),
            "BackgroundClassifier: recording pass: typed 12 samples in 1 trips; 2 too early; budget reached; 340 ms"
        )
    }

    // MARK: - The real classifier inside a pass, with a model file that will not load

    /// A model file that is on disk and will not load, met inside the pass's allowance: the model is set
    /// aside for passes and not for the foreground, the sample gets no answer, and the models below it are
    /// not asked (so they carry no mark of either kind).
    func testModelThatWillNotLoadInAPassIsSetAsideForPassesAndEndsTheAnswer() async throws {
        // far from `remoteCoordinate()`: the other tests' classifies there leave the shared mark on the
        // wide model below theirs (its file is missing), and this test reads that mark on its own
        let coordinate = CLLocationCoordinate2D(latitude: 72 + Double.random(in: 0..<5), longitude: 150 + Double.random(in: 0..<10))
        let sample = Self.sample(at: coordinate)
        await ActivityClassifier.clearModels()

        let top = ActivityTypesModel(coordinate: coordinate, depth: 2)
        let below = ActivityTypesModel(coordinate: coordinate, depth: 1)
        let junk = MLModelCache.modelsDir.appendingPathComponent(top.filename)
        try FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)
        try Data("not a model".utf8).write(to: junk.appendingPathComponent("junk"))

        let results = await BackgroundClassifier.$isPassRunning.withValue(true) {
            await ActivityClassifier.results(for: sample)
        }
        try? FileManager.default.removeItem(at: junk)

        XCTAssertNil(results, "a pass gets no answer for a sample whose first model is set aside")
        let topForPasses = await MLModelCache.isMarkedUnavailableInBackground(filename: top.filename)
        XCTAssertTrue(topForPasses, "a file that is there and will not load must be set aside for passes")
        let topForEveryone = await MLModelCache.isMarkedUnavailable(filename: top.filename)
        XCTAssertFalse(topForEveryone, "and not for the foreground")
        let belowForEveryone = await MLModelCache.isMarkedUnavailable(filename: below.filename)
        XCTAssertFalse(belowForEveryone, "the models below must not have been asked: a missing one that was asked gets the shared mark")
        let belowForPasses = await MLModelCache.isMarkedUnavailableInBackground(filename: below.filename)
        XCTAssertFalse(belowForPasses)
        let passCopies = await MLModelCache.loadedPassModelFilenames
        XCTAssertFalse(passCopies.contains(top.filename), "nothing that would not load may be kept as a pass's copy")

        try await Self.removeModels(containing: coordinate)
    }

    // MARK: - Stand-ins and staging

    private actor FakeClassifier {
        private(set) var calls: [[String]] = []
        private(set) var budgets: [TimeInterval] = []
        private(set) var allowanceSeen: [Bool] = []
        private var delay: TimeInterval = 0
        private var answers = true
        private var stationaryIds: Set<String> = []
        private var duringClassify: (@Sendable () async -> Void)?
        private var unansweredIds: Set<String> = []
        private var combinedOverride: ClassifierResults?

        func set(delay: TimeInterval) { self.delay = delay }
        func set(answers: Bool) { self.answers = answers }
        func set(stationaryIds: Set<String>) { self.stationaryIds = stationaryIds }
        func set(unansweredIds: Set<String>) { self.unansweredIds = unansweredIds }
        func set(combined scores: [ActivityType: Double]) { self.combinedOverride = Self.results(scores) }
        func set(duringClassify: @escaping @Sendable () async -> Void) { self.duringClassify = duringClassify }

        func classify(_ samples: [LocomotionSample], budget: TimeInterval) async -> (combinedResults: ClassifierResults?, perSampleResults: [String: ClassifierResults])? {
            calls.append(samples.map(\.id))
            budgets.append(budget)
            allowanceSeen.append(BackgroundClassifier.isPassRunning)
            await duringClassify?()
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard answers else { return nil }

            let walking = Self.results([.walking: 0.9, .stationary: 0.1])
            let stationary = Self.results([.stationary: 0.9, .walking: 0.1])
            var perSample: [String: ClassifierResults] = [:]
            for sample in samples where !unansweredIds.contains(sample.id) {
                perSample[sample.id] = stationaryIds.contains(sample.id) ? stationary : walking
            }

            // the combined result as the classifier computes it: the mean score per type
            let stationaryShare = Double(samples.filter { stationaryIds.contains($0.id) }.count) / Double(max(samples.count, 1))
            let combined = Self.results([
                .walking: 0.9 * (1 - stationaryShare) + 0.1 * stationaryShare,
                .stationary: 0.1 * (1 - stationaryShare) + 0.9 * stationaryShare
            ])
            return (combinedOverride ?? combined, perSample)
        }

        private static func results(_ scores: [ActivityType: Double]) -> ClassifierResults {
            ClassifierResults(resultItems: scores.map { ClassifierResultItem(name: $0.key, score: $0.value) })
        }
    }

    @TimelineActor private static var realClassifier: BackgroundClassifier.Classifier?
    @TimelineActor private static var realConstraint: (() -> Bool)?
    @TimelineActor private static var realBudget: TimeInterval?
    @TimelineActor private static var realSleepWait: TimeInterval?
    @TimelineActor private static var realStuckPassAge: TimeInterval?
    @MainActor private static var realAppState: (() -> UIApplication.State)?

    @TimelineActor
    private static func install(
        _ fake: FakeClassifier, budget: TimeInterval = 3, constrained: Bool = false,
        sleepWait: TimeInterval = 5, stuckPassAge: TimeInterval = 120
    ) {
        if realClassifier == nil {
            realClassifier = BackgroundClassifier.classifier
            realConstraint = BackgroundClassifier.isDeviceConstrained
            realBudget = BackgroundClassifier.passBudget
            realSleepWait = BackgroundClassifier.sleepWait
            realStuckPassAge = BackgroundClassifier.stuckPassAge
        }
        BackgroundClassifier.resetForTesting()
        BackgroundClassifier.classifier = { samples, budget in await fake.classify(samples, budget: budget) }
        BackgroundClassifier.isDeviceConstrained = { constrained }
        BackgroundClassifier.passBudget = budget
        BackgroundClassifier.sleepWait = sleepWait
        BackgroundClassifier.stuckPassAge = stuckPassAge
    }

    @TimelineActor
    private static func restoreSeams() {
        BackgroundClassifier.resetForTesting()
        if let realClassifier { BackgroundClassifier.classifier = realClassifier }
        if let realConstraint { BackgroundClassifier.isDeviceConstrained = realConstraint }
        if let realBudget { BackgroundClassifier.passBudget = realBudget }
        if let realSleepWait { BackgroundClassifier.sleepWait = realSleepWait }
        if let realStuckPassAge { BackgroundClassifier.stuckPassAge = realStuckPassAge }
        BackgroundClassifier.skipRepeatInterval = 3600
    }

    @TimelineActor
    private static func setSkipRepeatInterval(_ seconds: TimeInterval) {
        BackgroundClassifier.skipRepeatInterval = seconds
    }

    @MainActor
    private static func useAppState(_ state: UIApplication.State) {
        if realAppState == nil { realAppState = BackgroundClassifier.appState }
        BackgroundClassifier.appState = { state }
    }

    @MainActor
    private static func restoreAppState() {
        if let realAppState { BackgroundClassifier.appState = realAppState }
    }

    /// A trip of thirteen samples 20 s apart, untyped. The samples at `withoutMotionData` have no
    /// accelerometer data, as a sample recorded in wakeup has none; the rest carry some.
    private static func stageTrip(withoutMotionData: Set<Int>) async throws -> String {
        let start = TimelineTestFixtures.freshWindow()
        let points: [CLLocationCoordinate2D] = (0..<13).map { index in
            CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55 + Double(index) * 0.0005)
        }
        return try await Database.pool.write { db in
            let item = try TimelineTestFixtures.makeTrip(start: start, interval: 20, points: points, type: nil, db: db)
            try giveMotionData(itemId: item.id, except: withoutMotionData, db: db)
            return item.id
        }
    }

    /// A visit of thirteen samples, every one with accelerometer data.
    private static func stageVisit() async throws -> String {
        let start = TimelineTestFixtures.freshWindow()
        return try await Database.pool.write { db in
            let item = try TimelineTestFixtures.makeItem(
                isVisit: true, start: start, count: 13,
                at: CLLocationCoordinate2D(latitude: 13.75, longitude: 100.55), db: db
            )
            try giveMotionData(itemId: item.id, except: [], db: db)
            return item.id
        }
    }

    private static func giveMotionData(itemId: String, except: Set<Int>, db: GRDB.Database) throws {
        let samples = try LocomotionSample
            .filter(LocomotionSample.Columns.timelineItemId == itemId)
            .order(LocomotionSample.Columns.date.asc)
            .fetchAll(db)
        for (index, sample) in samples.enumerated() where !except.contains(index) {
            var mutableSample = sample
            try mutableSample.updateChanges(db) {
                $0.xyAcceleration = 0.1
                $0.zAcceleration = 0.1
            }
        }
    }

    /// A point in the South Pacific, different each run, so that no earlier run's model row covers it.
    private static func remoteCoordinate() -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: -45 + Double.random(in: 0..<5), longitude: -130 + Double.random(in: 0..<10))
    }

    private static func sample(at coordinate: CLLocationCoordinate2D) -> LocomotionSample {
        let location = CLLocation(
            coordinate: coordinate, altitude: 10, horizontalAccuracy: 10, verticalAccuracy: 10,
            course: 0, speed: 5, timestamp: .now
        )
        return LocomotionSample(date: location.timestamp, movingState: .moving, recordingState: .recording, location: location)
    }

    /// The model rows a test's classify made for its coordinate (depth 0 is the whole world, and stays).
    private static func removeModels(containing coordinate: CLLocationCoordinate2D) async throws {
        await ActivityClassifier.clearModels()
        try await Database.pool.write { db in
            _ = try ActivityTypesModel
                .filter(Column("depth") > 0)
                .filter(Column("latitudeMin") <= coordinate.latitude && Column("latitudeMax") >= coordinate.latitude)
                .filter(Column("longitudeMin") <= coordinate.longitude && Column("longitudeMax") >= coordinate.longitude)
                .deleteAll(db)
        }
    }

    private static func eventually(timeout: TimeInterval = 5, _ condition: @Sendable () async throws -> Bool) async -> Bool {
        let start = Date.now
        while start.age < timeout {
            if (try? await condition()) == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private static func tripRow(_ itemId: String) async throws -> TimelineItemTrip? {
        try await Database.pool.read { db in
            try TimelineItemTrip.filter(TimelineItemTrip.Columns.itemId == itemId).fetchOne(db)
        }
    }

    private static func storedSampleIds(_ itemId: String) async throws -> [String] {
        try await Database.pool.read { db in
            try LocomotionSample
                .filter(LocomotionSample.Columns.timelineItemId == itemId)
                .order(LocomotionSample.Columns.date.asc)
                .fetchAll(db)
                .map(\.id)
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
