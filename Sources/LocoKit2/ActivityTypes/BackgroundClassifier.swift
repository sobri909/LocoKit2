//
//  BackgroundClassifier.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-23
//

import Foundation
import UIKit

/// BIG-614: activity types for trips while the app is in the background.
///
/// Until this, nothing was classified in the background: `ActivityClassifier` returns nil there
/// ("no Core ML in background plz"), and the only caller that classifies items, the day list's pass in
/// `TimelineSegment`, runs with the app active. So a trip recorded with the phone in a pocket had no
/// type until the app was opened: the widget showed none, and the processing pass at the move to sleep
/// scored it as untyped.
///
/// The classifier's gate stays. This lets one caller through it: a pass over the trips the recorder
/// has given samples to since their last pass, started by the recorder while recording and once more
/// at the move to sleep, where the processing pass waits a few seconds for it.
///
/// What it leaves alone, so that the background decisions around a visit stay as they were:
/// - **Visits.** Only trips are classified.
/// - **Samples recorded without CoreMotion** (`xyAcceleration == nil`: sleep and wakeup, or before the
///   accelerometer has data). They tend to classify as stationary whatever the phone was doing.
/// - **Results that are not a moving type.** A sample the classifier calls stationary, bogus or
///   unknown is left untyped. Edge stealing lets a visit keep or take a stationary sample at twice
///   the distance it allows any other, and a visit weighs a stationary sample ten times in its centre
///   and radius (BIG-408). A visit's own samples are untyped in the background, so a stationary-typed
///   sample pulled in from a trip's edge would outweigh them and drag the centre toward the trip.
///   With the app open the visit is typed too and the pull is damped. A bogus-typed sample has no
///   usable coordinate: at a trip's edge it stops edge stealing there, and it drops out of the
///   trip's distance, which the keeper tests read. The app-open pass types all of these, as before.
///
/// What bounds it, since it runs with nobody watching:
/// - **Only with the app in the background.** With the app active the day list's pass does the work,
///   and in between (`.inactive`) neither runs, as before.
/// - **Not in Low Power Mode, and not at thermal serious or critical.**
/// - **A budget** (`passBudget`) for the classifier's work in a pass, checked between samples and
///   between trips. A pass can run past it by one trip's fetch and write, and by one sample's
///   predictions.
/// - **How often.** A trip being recorded gets a pass a minute until its row has a type, which needs
///   `minimumSamplesWhileRecording` eligible samples, and one every five minutes after that; the pass
///   at the move to sleep does the rest. Each pass reads the whole trip, so the wait is also at least
///   a hundred times the last pass's length (`delay(afterPassOf:newestTripIsTyped:)`).
/// - **Memory.** The trips are a list of at most `maxPendingTrips` ids held in memory, and a pass
///   lets go of the models loaded for regions the phone has left.
/// - **No model build.** A pass that meets a region with no model file asks for a build, as any
///   classify does; `ActivityTypesManager.processModelUpdate` leaves an immediate build for the next
///   foreground classify when the app is in the background.
/// - **A model that fails in a pass** (a prediction that times out or throws, a file that is there
///   and will not load) is set aside for passes only (`MLModelCache`'s background marks). The
///   foreground is not told to skip it, and a pass gives no answer for a sample that needs it, since
///   a lesser answer would be cached and served to the foreground.
///
/// What it cannot bound: a prediction that never returns. `ActivityTypesModel.classify`'s 30 second
/// limit decides the outcome but does not end the call (a task group waits for every child). A pass
/// stuck that way stays stuck, no further pass starts in that process, and the processing pass at the
/// move to sleep stops waiting for it (`sleepWait`, `stuckPassAge`).
public enum BackgroundClassifier {

    // MARK: - The classifier's gate

    /// True inside a pass's own classify call, and nowhere else. `ActivityClassifier`'s background
    /// checks read it, so the pass is the one caller they let through. Merge scoring reads a sample's
    /// results through the same gate and is not let through; it does get what a pass has left in the
    /// classifier's cache, which is read ahead of the gate.
    @TaskLocal static var isPassRunning = false

    /// The app's state, behind a seam: `ActivityClassifier` read `UIApplication` directly, and a test
    /// has no way to put that in the background.
    @MainActor static var appState: () -> UIApplication.State = { UIApplication.shared.applicationState }

    @MainActor static func appIsInBackground() -> Bool { appState() == .background }

    // MARK: - Seams and settings

    typealias Classifier = @Sendable (_ samples: [LocomotionSample], _ budget: TimeInterval) async
        -> (combinedResults: ClassifierResults?, perSampleResults: [String: ClassifierResults])?

    /// The classifier a pass calls. A test substitutes one, since no model exists in a test.
    @TimelineActor static var classifier: Classifier = { samples, budget in
        await ActivityClassifier.results(for: samples, timeout: budget)
    }

    @TimelineActor static var isDeviceConstrained: () -> Bool = {
        ProcessInfo.processInfo.isLowPowerModeEnabled
            || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Seconds of classifier work a pass may start.
    @TimelineActor static var passBudget: TimeInterval = 3

    /// How long the processing pass at the move to sleep waits for a pass before going ahead.
    @TimelineActor static var sleepWait: TimeInterval = 5

    /// A pass still running after this long is taken to be stuck: nothing waits for it.
    @TimelineActor static var stuckPassAge: TimeInterval = 120

    static let intervalUntilTyped: TimeInterval = 60
    static let intervalOnceTyped: TimeInterval = 300
    static let maximumDelay: TimeInterval = 1800
    static let minimumSamplesWhileRecording = 10
    static let maxPendingTrips = 20

    /// The wait after a pass that took `duration`: a minute while the trip being recorded has no type
    /// and five once it has, and at least a hundred times the pass's length, so that passes use about
    /// 1% of the time however long the trip and however slow the phone. Never more than half an hour:
    /// the length is by the wall clock, and a process suspended in the middle of a pass would
    /// otherwise wait for days.
    static func delay(afterPassOf duration: TimeInterval, newestTripIsTyped: Bool) -> TimeInterval {
        let interval = newestTripIsTyped ? intervalOnceTyped : intervalUntilTyped
        return min(max(interval, duration * 100), maximumDelay)
    }

    // MARK: - Which trips

    /// Trips the recorder has given a sample to since their last pass, oldest first. Held in memory:
    /// nothing is read from the database to find work, and a relaunch starts empty (what an earlier
    /// process left untyped is the app-open pass's, as before).
    @TimelineActor private(set) static var pendingTripIds: [String] = []

    @TimelineActor private(set) static var nextPassAllowed: Date = .distantPast
    @TimelineActor private static var lastPassReachedBudget = false
    @TimelineActor private static var passStarted: Date?
    @TimelineActor private static var currentPass: Task<Void, Never>?
    @TimelineActor private static var generation = 0

    @TimelineActor static var isPassInFlight: Bool { passStarted != nil }

    /// The recorder calls this for each sample it has given to a trip.
    @TimelineActor
    static func note(tripId: String) {
        if pendingTripIds.last == tripId { return }
        pendingTripIds.removeAll { $0 == tripId }
        pendingTripIds.append(tripId)
        if pendingTripIds.count > maxPendingTrips {
            pendingTripIds.removeFirst(pendingTripIds.count - maxPendingTrips)
        }
    }

    // MARK: - Starting a pass

    /// Cheap and synchronous, since the recorder asks at every sample.
    @TimelineActor
    static var passIsDue: Bool {
        !pendingTripIds.isEmpty && passStarted == nil && Date.now >= nextPassAllowed
    }

    /// While recording: starts a pass if one is due, without holding the recorder for it.
    @TimelineActor
    static func startPassIfDue() {
        guard passIsDue else { return }
        startPass(reason: "recording", isFinal: false)
    }

    /// At the move to sleep: one more pass, so that the processing pass that follows reads the trips
    /// as typed. Returns when that pass is done or after `sleepWait`, whichever is first: processing
    /// at the move to sleep is where the day's items are merged, and must never depend on Core ML
    /// answering.
    @TimelineActor
    static func runPassBeforeSleepProcessing() async {
        let deadline = Date.now + sleepWait

        if let passStarted {
            guard passStarted.age < stuckPassAge, let currentPass else { return }
            await wait(for: currentPass, atMost: sleepWait)
            if self.passStarted != nil { return }
        }

        guard !pendingTripIds.isEmpty else { return }

        // a pass that ran out of budget has its wait to serve, whichever entry asks next
        if lastPassReachedBudget, Date.now < nextPassAllowed { return }

        let pass = startPass(reason: "sleep", isFinal: true)
        await wait(for: pass, atMost: max(0, deadline.timeIntervalSinceNow))
    }

    @TimelineActor @discardableResult
    private static func startPass(reason: String, isFinal: Bool) -> Task<Void, Never> {
        passStarted = .now
        let passGeneration = generation
        let pass = Task(priority: .utility) {
            await runPass(reason: reason, isFinal: isFinal)
            if generation == passGeneration { passStarted = nil }
        }
        currentPass = pass
        return pass
    }

    /// Returns when `task` finishes or after `seconds`, whichever is first. Not a task group: a group
    /// does not return until every child has, so it cannot bound a wait on work that may never end.
    private static func wait(for task: Task<Void, Never>, atMost seconds: TimeInterval) async {
        let once = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.set(continuation)
            Task {
                await task.value
                once.resume()
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume()
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?

        func set(_ continuation: CheckedContinuation<Void, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func resume() {
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                let waiting = continuation
                continuation = nil
                return waiting
            }
            waiting?.resume()
        }
    }

    // MARK: - The pass

    enum TripOutcome: Equatable {
        case typed(samples: Int, tripIsTyped: Bool)
        case nothingToDo(tripIsTyped: Bool)  // not a live trip, or no eligible sample is untyped
        case tooEarly                        // being recorded, no type yet, too few eligible samples
        case noAnswer                        // the classifier gave nothing, with budget left
        case budgetReached
    }

    /// - Parameter isFinal: the pass at the move to sleep, which does not wait for a trip to have
    ///   `minimumSamplesWhileRecording` eligible samples.
    @TimelineActor
    static func runPass(reason: String, isFinal: Bool = false) async {
        let passGeneration = generation

        guard await appIsInBackground() else {
            // the pending trips are kept: a trip recorded with another day on screen is still
            // untyped when the app next goes to the background
            if generation == passGeneration { nextPassAllowed = .now + intervalUntilTyped }
            return
        }
        guard !isDeviceConstrained() else {
            nextPassAllowed = .now + intervalUntilTyped
            return
        }

        let start = Date.now
        let budget = passBudget
        var typedSamples = 0
        var typedTrips = 0
        var attemptedTrips = 0
        var budgetReached = false
        var newestTripIsTyped = false
        var isNewest = true

        // newest first, so that the trip being recorded is done inside the budget
        for tripId in pendingTripIds.reversed() {
            let remaining = budget - start.age
            if remaining <= 0 {
                budgetReached = true
                break
            }

            // off the list before the classify, not after it: a sample the recorder gives this trip
            // while the pass is at work puts the trip back, so that sample is not lost to the pass
            // having finished
            pendingTripIds.removeAll { $0 == tripId }

            let outcome = await classify(tripId: tripId, budget: remaining, isFinal: isFinal)

            // a reset since this pass began (a test's) owns the state now
            guard generation == passGeneration else { return }

            switch outcome {
            case .typed(let samples, let tripIsTyped):
                attemptedTrips += 1
                typedSamples += samples
                if samples > 0 { typedTrips += 1 }
                if isNewest { newestTripIsTyped = tripIsTyped }

            case .nothingToDo(let tripIsTyped):
                if isNewest { newestTripIsTyped = tripIsTyped }

            case .noAnswer:
                attemptedTrips += 1

            case .tooEarly:
                if !pendingTripIds.contains(tripId) { pendingTripIds.append(tripId) }

            case .budgetReached:
                attemptedTrips += 1
                if !pendingTripIds.contains(tripId) { pendingTripIds.append(tripId) }
                budgetReached = true
            }

            if budgetReached { break }
            isNewest = false
        }

        let duration = start.age
        nextPassAllowed = .now + delay(afterPassOf: duration, newestTripIsTyped: newestTripIsTyped)
        lastPassReachedBudget = budgetReached

        // one line a pass that did something: what the device check and the first weeks in the field
        // are read from (how often, how much, how long)
        if typedSamples > 0 || budgetReached {
            let milliseconds = Int((duration * 1000).rounded())
            Log.info(
                "BackgroundClassifier: \(reason) pass typed \(typedSamples) samples in \(typedTrips) of \(attemptedTrips) trips, "
                + "\(milliseconds) ms\(budgetReached ? ", budget reached" : "")",
                subsystem: .activitytypes
            )
        }

        // a long drive crosses many model regions, and this process may live for days
        if attemptedTrips > 0 { await ActivityClassifier.releasePredictorsNotInUse() }
    }

    @TimelineActor
    static func classify(tripId: String, budget: TimeInterval, isFinal: Bool) async -> TripOutcome {
        guard var item = try? await TimelineItem.fetchItem(itemId: tripId, includeSamples: true),
              item.isTrip, !item.deleted, !item.disabled,
              let samples = item.samples else { return .nothingToDo(tripIsTyped: false) }

        let rowIsTyped = item.trip?.classifiedActivityType != nil

        // only samples recorded with CoreMotion (see the type's comment); and only when one of them
        // has no type yet, so that a trip the app-open pass has already typed costs a fetch and no more
        let eligible = samples.filter { $0.xyAcceleration != nil }
        let untyped = eligible.filter { $0.classifiedActivityType == nil }
        if untyped.isEmpty { return .nothingToDo(tripIsTyped: rowIsTyped) }

        // a type from a trip's first few samples is a guess that the widget would show for a minute
        if !isFinal, !rowIsTyped, eligible.count < minimumSamplesWhileRecording { return .tooEarly }

        // every eligible sample goes to the classifier, typed or not: the combined result decides the
        // trip's uncertainty, and must not be for the new samples alone (the BIG-791 comment in
        // `ActivityClassifier`). The classifier keeps a cache of results per sample, so the ones it
        // still holds cost a lookup.
        let classify = classifier
        let started = Date.now
        let results = await $isPassRunning.withValue(true) {
            await classify(eligible, budget)
        }

        guard let results else {
            return started.age >= budget ? .budgetReached : .noAnswer
        }

        // only moving types are written in the background (see the type's comment)
        let writable = results.perSampleResults.filter { $0.value.bestMatch?.activityType.isMovingType == true }

        await item.apply(combinedResults: results.combinedResults, perSampleResults: writable)

        let typed = untyped.filter { writable[$0.id]?.bestMatch != nil }.count
        return .typed(samples: typed, tripIsTyped: item.trip?.classifiedActivityType != nil)
    }

    // MARK: - Tests

    @TimelineActor
    static func resetForTesting() {
        generation += 1
        pendingTripIds = []
        nextPassAllowed = .distantPast
        lastPassReachedBudget = false
        passStarted = nil
        currentPass = nil
    }

}
