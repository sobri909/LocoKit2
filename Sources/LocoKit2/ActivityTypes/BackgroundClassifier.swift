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
/// - **A trip that is not, as a whole, a moving type.** When the combined result of a trip's eligible
///   samples has more of its score in stationary, bogus and unknown than in the moving types,
///   no sample type is written for it, and a row whose type the best match no longer agrees with
///   is made uncertain. If no earlier pass typed it, such a trip reaches the processing pass at
///   the move to sleep untyped, as every trip did before there were passes, and while it is being
///   recorded each pass reads it again.
/// - **Certainty it has not earned.** After a pass that got an answer and wrote it, a trip is
///   certain only when every eligible sample was answered and the combined best match is the type
///   the row ends up with
///   (`TimelineItem.apply`); otherwise it is uncertain, also where the app-open pass had left it
///   certain. The type would otherwise come from the samples written and the certainty from
///   samples that were not.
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
///   lets go of its own copies of the models for regions the phone has left, and of all of them
///   at the move to sleep (but for a recording pass that outlasts the sleep entry's wait).
/// - **No model build.** A pass that meets a region with no model file asks for a build, as any
///   classify does; `ActivityTypesManager.processModelUpdate` leaves an immediate build for the next
///   foreground classify when the app is in the background.
/// - **Models of its own.** A pass loads its own copies of the models (`MLModelCache`), so that a
///   prediction of its that never returns cannot hold up a classify made with the app open.
/// - **A model that fails in a pass** (a prediction that times out or throws, a file that is there
///   and will not load) is set aside for passes only (`MLModelCache`'s background marks). The
///   foreground is not told to skip it, and a pass gives no answer for a sample that needs it, since
///   a lesser answer would be cached and served to the foreground.
///
/// What it cannot bound: a prediction that never returns. `ActivityTypesModel.classify`'s 30 second
/// limit decides the outcome but does not end the call (a task group waits for every child). A pass
/// stuck that way stays stuck, no further pass starts in that process, and the processing pass at the
/// move to sleep stops waiting for it (`sleepWait`, `stuckPassAge`).
///
/// What it says (`say`): a log line for every pass that ran, whatever it did. A skipped pass (the app
/// not in the background, the phone constrained) says so once, and again only after an hour while it
/// would say the same. The entry at the move to sleep says when it goes on without a pass, except
/// when no trip is pending, which says nothing. A pass whose prediction never
/// returns says nothing itself; the next sleep entry reports it.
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
        await sleepEntry()
        // The passes' copies of the models are let go, whichever way the entry went. Not awaited:
        // the release runs on the classifier's actor, where a model load that hangs would hold it,
        // and this function must return. A prediction still running holds its own reference. A
        // recording pass that outlasts the wait and then goes on can load the current region's
        // copies again, and those stay until the next pass or sleep entry.
        Task { await ActivityClassifier.releasePassPredictors() }
    }

    @TimelineActor
    private static func sleepEntry() async {
        let deadline = Date.now + sleepWait

        if let passStarted {
            guard passStarted.age < stuckPassAge, let currentPass else {
                say("BackgroundClassifier: sleep entry found a pass that began \(Int(passStarted.age)) s ago and has not returned; not waiting for it")
                return
            }
            await wait(for: currentPass, atMost: sleepWait)
            if self.passStarted != nil {
                say("BackgroundClassifier: sleep entry waited \(Int(sleepWait)) s for a pass that is still running; going on without it")
                return
            }
        }

        guard !pendingTripIds.isEmpty else { return }

        // a pass that ran out of budget has its wait to serve, whichever entry asks next
        if lastPassReachedBudget, Date.now < nextPassAllowed {
            say("BackgroundClassifier: sleep pass skipped: the last pass reached its budget and its wait has not passed", isSkip: true)
            return
        }

        let pass = startPass(reason: "sleep", isFinal: true)
        await wait(for: pass, atMost: max(0, deadline.timeIntervalSinceNow))
        if self.passStarted != nil {
            say("BackgroundClassifier: sleep entry went on with its own pass still running")
        }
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
        case notMoving(tripIsTyped: Bool)    // answered, and not a moving type as a whole: nothing written
        case nothingToDo(tripIsTyped: Bool)  // not a live trip, or no eligible sample is untyped
        case tooEarly                        // being recorded, no type yet, too few eligible samples
        case noAnswer                        // the classifier gave nothing, with budget left
        case budgetReached
        case fetchFailed                     // the trip could not be read; it stays pending
        case writeFailed                     // the results could not be written; it stays pending
    }

    /// What one pass did, for its log line.
    struct PassTally: Equatable {
        var typedSamples = 0
        var typedTrips = 0
        var answeredWithNothingNew = 0
        var notMovingAsAWhole = 0
        var nothingUntyped = 0
        var tooEarly = 0
        var noAnswer = 0
        var fetchFailed = 0
        var writeFailed = 0
        var budgetReached = false
    }

    static func line(reason: String, tally: PassTally, milliseconds: Int) -> String {
        var parts = ["typed \(tally.typedSamples) samples in \(tally.typedTrips) trips"]
        if tally.notMovingAsAWhole > 0 { parts.append("\(tally.notMovingAsAWhole) not a moving type as a whole") }
        if tally.answeredWithNothingNew > 0 { parts.append("\(tally.answeredWithNothingNew) answered with nothing new to type") }
        if tally.tooEarly > 0 { parts.append("\(tally.tooEarly) too early") }
        if tally.noAnswer > 0 { parts.append("\(tally.noAnswer) with no answer") }
        if tally.nothingUntyped > 0 { parts.append("\(tally.nothingUntyped) with nothing untyped") }
        if tally.fetchFailed > 0 { parts.append("\(tally.fetchFailed) fetch failed") }
        if tally.writeFailed > 0 { parts.append("\(tally.writeFailed) write failed") }
        if tally.budgetReached { parts.append("budget reached") }
        return "BackgroundClassifier: \(reason) pass: " + parts.joined(separator: "; ") + "; \(milliseconds) ms"
    }

    /// The last line a pass or the sleep entry had to say, logged or not (a test reads it).
    @TimelineActor private(set) static var lastLine: String?
    @TimelineActor private static var lastSkipLine: String?
    @TimelineActor private static var lastSkipLogged: Date = .distantPast
    @TimelineActor static var skipRepeatInterval: TimeInterval = 3600

    /// How many lines have gone to the log (a test reads it).
    @TimelineActor private(set) static var loggedLineCount = 0

    /// Every pass says what it did. A skip (the app not in the background, the phone constrained)
    /// is logged once and not again for `skipRepeatInterval` while the next lines would say the
    /// same: with the app open and a trip being recorded there is a skipped pass a minute.
    @TimelineActor
    private static func say(_ line: String, isSkip: Bool = false) {
        lastLine = line
        if isSkip {
            if line == lastSkipLine, lastSkipLogged.age < skipRepeatInterval { return }
            lastSkipLine = line
            lastSkipLogged = .now
        } else {
            lastSkipLine = nil
        }
        loggedLineCount += 1
        Log.info(line, subsystem: .activitytypes)
    }

    /// More of the combined score in the moving types than in stationary, bogus and unknown. The
    /// scores are summed by kind: the combined result is a mean per type, so the moving types split
    /// their share between them, and stationary can be the best single match of a trip that is
    /// mostly moving (city driving, a bus with long stops).
    static func isMovingAsAWhole(_ combined: ClassifierResults?) -> Bool {
        guard let combined else { return false }
        var moving = 0.0
        var notMoving = 0.0
        for type in ActivityType.allCases {
            let score = combined[type]?.score ?? 0
            if type.isMovingType { moving += score } else { notMoving += score }
        }
        return moving > notMoving
    }

    static let maximumFailuresPerTrip = 3
    @TimelineActor private static var failures: [String: Int] = [:]

    /// A trip that could not be read or written stays pending for `maximumFailuresPerTrip` passes in
    /// a row, and is then let go until the recorder gives it another sample.
    @TimelineActor
    private static func keepPendingAfterFailure(_ tripId: String) {
        failures[tripId, default: 0] += 1
        if failures[tripId, default: 0] >= maximumFailuresPerTrip {
            failures[tripId] = nil
            return
        }
        if !pendingTripIds.contains(tripId) { pendingTripIds.append(tripId) }
    }

    /// - Parameter isFinal: the pass at the move to sleep, which does not wait for a trip to have
    ///   `minimumSamplesWhileRecording` eligible samples.
    @TimelineActor
    static func runPass(reason: String, isFinal: Bool = false) async {
        let passGeneration = generation

        guard await appIsInBackground() else {
            // the pending trips are kept: a trip recorded with another day on screen is still
            // untyped when the app next goes to the background
            if generation == passGeneration {
                nextPassAllowed = .now + intervalUntilTyped
                say("BackgroundClassifier: \(reason) pass skipped: the app is not in the background", isSkip: true)
            }
            await ActivityClassifier.releasePassPredictors()
            return
        }
        guard !isDeviceConstrained() else {
            nextPassAllowed = .now + intervalUntilTyped
            say("BackgroundClassifier: \(reason) pass skipped: Low Power Mode is on or the phone is hot", isSkip: true)
            await ActivityClassifier.releasePassPredictors()
            return
        }

        let start = Date.now
        let budget = passBudget
        var tally = PassTally()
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

            if outcome != .fetchFailed, outcome != .writeFailed { failures[tripId] = nil }

            switch outcome {
            case .typed(let samples, let tripIsTyped):
                attemptedTrips += 1
                tally.typedSamples += samples
                if samples > 0 { tally.typedTrips += 1 } else { tally.answeredWithNothingNew += 1 }
                if isNewest { newestTripIsTyped = tripIsTyped }

            case .notMoving(let tripIsTyped):
                attemptedTrips += 1
                tally.notMovingAsAWhole += 1
                if isNewest { newestTripIsTyped = tripIsTyped }

            case .nothingToDo(let tripIsTyped):
                tally.nothingUntyped += 1
                if isNewest { newestTripIsTyped = tripIsTyped }

            case .noAnswer:
                attemptedTrips += 1
                tally.noAnswer += 1

            case .tooEarly:
                tally.tooEarly += 1
                if !pendingTripIds.contains(tripId) { pendingTripIds.append(tripId) }

            case .fetchFailed:
                tally.fetchFailed += 1
                keepPendingAfterFailure(tripId)

            case .writeFailed:
                attemptedTrips += 1
                tally.writeFailed += 1
                keepPendingAfterFailure(tripId)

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

        // one line a pass, whatever it did: what the device check and the first weeks in the field
        // are read from (how often, how much, how long, and why nothing when nothing)
        tally.budgetReached = budgetReached
        say(line(reason: reason, tally: tally, milliseconds: Int((duration * 1000).rounded())))

        // a long drive crosses many model regions, and this process may live for days; and a
        // sleeping app keeps no second copy of any model
        if isFinal {
            await ActivityClassifier.releasePassPredictors()
        } else if attemptedTrips > 0 {
            await ActivityClassifier.releasePassPredictorsNotInUse()
        }
    }

    @TimelineActor
    static func classify(tripId: String, budget: TimeInterval, isFinal: Bool) async -> TripOutcome {
        let fetched: TimelineItem?
        do {
            fetched = try await TimelineItem.fetchItem(itemId: tripId, includeSamples: true)
        } catch {
            Log.error(error, subsystem: .database)
            return .fetchFailed
        }
        guard var item = fetched,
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

        // the classifier gives no entry for a sample it had no answer for (a model set aside for passes)
        let answeredEverySample = eligible.allSatisfy { results.perSampleResults[$0.id]?.bestMatch != nil }

        // no sample type is written for a trip that is not a moving type as a whole (see the type's
        // comment). `apply` with no sample results still decides the row: a car row whose best match
        // is now stationary becomes uncertain, and a row the app-open pass typed stationary keeps
        // its certainty. (It also recomputes the row's type from the stored sample types, which
        // changes it only where the row was out of step with them.)
        guard isMovingAsAWhole(results.combinedResults) else {
            let wrote = await item.apply(
                combinedResults: results.combinedResults, perSampleResults: [:],
                passAnsweredEverySample: answeredEverySample
            )
            return wrote ? .notMoving(tripIsTyped: item.trip?.classifiedActivityType != nil) : .writeFailed
        }

        // only moving types are written in the background (see the type's comment)
        let writable = results.perSampleResults.filter { $0.value.bestMatch?.activityType.isMovingType == true }

        let wrote = await item.apply(
            combinedResults: results.combinedResults, perSampleResults: writable,
            passAnsweredEverySample: answeredEverySample
        )
        guard wrote else { return .writeFailed }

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
        lastLine = nil
        lastSkipLine = nil
        lastSkipLogged = .distantPast
        loggedLineCount = 0
        failures = [:]
    }

}
