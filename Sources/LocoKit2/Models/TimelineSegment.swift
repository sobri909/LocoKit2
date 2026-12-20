//
//  TimelineSegment.swift
//
//
//  Created by Matt Greenfield on 23/5/24.
//

import Foundation
import Combine
import UIKit
import GRDB

/// Provides an observable window into a timeline date range, designed for UI presentation
/// and foreground processing.
///
/// TimelineSegment automatically observes timeline changes via TimelineObserver and manages
/// data loading/processing for its date range. Applications should manage TimelineSegment
/// lifecycle in accordance with UI state and foreground/background transitions.
@MainActor
@Observable
public final class TimelineSegment: Sendable {

    public let dateRange: DateInterval
    public var shouldReprocessOnUpdate: Bool

    public private(set) var timelineItems: [TimelineItem]?

    @ObservationIgnored
    nonisolated(unsafe)
    private var changesTask: Task<Void, Never>?

    @ObservationIgnored
    nonisolated(unsafe)
    private var processingTask: Task<Void, Never>?

    @ObservationIgnored
    nonisolated(unsafe)
    private var healthTask: Task<Void, Never>?

    @ObservationIgnored
    nonisolated(unsafe)
    private var processingInterrupted = false
    private var loggedInactiveSkip = false

    /// BIG-1137: why the newest fetch's classify and process pass did not start, while it hasn't. Set
    /// where `update(from:)` returns at either of its guards (the page not shown, the app not active),
    /// cleared whenever a pass starts. A fetch cancelled mid-flight returns before the guards and leaves
    /// the mark as it was. A past day's items don't change by themselves, so no later update comes to
    /// run it: the pass is run from the loaded items once the page is shown with the app active
    /// (`runOwedPassIfDue(trigger:)`). Not `processingInterrupted`, which says a pass that had started
    /// was cancelled, and is served by a refetch.
    @ObservationIgnored
    private var owedPass: OwedPass?

    @ObservationIgnored
    private var loggedOwedPass = false

    /// BIG-1137: an owed pass waits for a fetch in flight or asked for (whose update starts the pass
    /// or records it owed again) and for a pass already running (left to finish, as an update that
    /// skips leaves it); `deferredOwedTrigger` keeps the trigger that met one, and it is tried again
    /// when that ends, since a fetch can also end without deciding (cancelled by a newer change, or
    /// failed). `processingTask` can't say whether a pass is running: it is never set back to nil when
    /// one finishes; the generation tells the current pass from one a newer start has cancelled.
    @ObservationIgnored
    private var fetchInFlight = false

    @ObservationIgnored
    private var refetchPending = false

    @ObservationIgnored
    private var passRunning = false

    @ObservationIgnored
    private var passGeneration = 0

    @ObservationIgnored
    private var deferredOwedTrigger: String?

    @ObservationIgnored
    nonisolated(unsafe)
    private var activationObserver: (any NSObjectProtocol)?

    /// How many classify and process passes this segment has started, and how many of them were owed
    /// passes. Counters for the tests (BIG-1137); nothing reads them in the app.
    @ObservationIgnored
    private(set) var passesStarted = 0

    @ObservationIgnored
    private(set) var owedPassesStarted = 0

    private enum OwedPass: String {
        case appNotActive = "its update landed while the app was not active"
        case pageNotShown = "its update landed while the page was not shown"
    }

    /// BIG-1137: whether the app counts as active, read at every point this segment decides whether
    /// classify and process may run. A seam for the tests, which cannot set the app's state; the app
    /// never replaces it.
    static var isAppActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }

    /// BIG-1137: the notification that says the app has become active. A seam for the tests, which
    /// post their own name rather than UIKit's; the app never replaces it.
    static var becameActiveNotification = UIApplication.didBecomeActiveNotification

    /// BIG-1137: awaited at the start of every pass, before classify. A seam for the tests, which hold
    /// a pass running with it; the app never sets it.
    static var passWillRun: (@MainActor () async -> Void)?

    private let updateDebouncer = Debouncer()

    public init(dateRange: DateInterval, shouldReprocessOnUpdate: Bool = false) {
        self.shouldReprocessOnUpdate = shouldReprocessOnUpdate
        self.dateRange = dateRange
        setupObserver()
        setupActivationObserver()
        Task { await fetchItems() }
    }

    deinit {
        changesTask?.cancel()
        processingTask?.cancel()
        healthTask?.cancel()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    // MARK: - Processing lifecycle

    public func cancelProcessing() {
        guard processingTask != nil else { return }
        processingTask?.cancel()
        processingTask = nil
        processingInterrupted = true
    }

    public func resumeProcessingIfNeeded() {
        // BIG-963: a preloaded page fetched its items while hidden, when the health pass is skipped, and
        // showing it doesn't refetch unless processing was interrupted. So the pass runs here from the
        // loaded items; a page whose fetch hasn't landed yet gets it from that fetch's update instead.
        if shouldReprocessOnUpdate, let timelineItems, Self.isAppActive() {
            updateHealthIfNeeded(for: timelineItems)
        }
        if processingInterrupted, shouldReprocessOnUpdate {
            processingInterrupted = false
            // the refetch's update starts the pass, which serves an owed one too; until it begins, an
            // owed pass waits for it, and the trigger is kept for a refetch that ends without
            // deciding (refused as a duplicate, or cancelled) (BIG-1137)
            refetchPending = true
            deferredOwedTrigger = "the page was shown"
            Task { await fetchItems() }
            return
        }
        runOwedPassIfDue(trigger: "the page was shown")
    }

    // MARK: -

    public func pruneSamples(excluding prunedItemIds: inout Set<String>) async {
        guard let timelineItems else { return }
        for item in timelineItems {
            guard !prunedItemIds.contains(item.id) else { continue }
            prunedItemIds.insert(item.id)
            do {
                // BIG-790: keep the loaded arrays honest the moment the deletes commit; the
                // trigger marks the item for the next refetch, this covers the window before it.
                // Looked up by id at write time: a fetch may have replaced the array meanwhile.
                if let survivors = try await item.pruneSamples(),
                   let index = self.timelineItems?.firstIndex(where: { $0.id == item.id }) {
                    self.timelineItems?[index].samples = survivors
                }
            } catch {
                Log.error(error, subsystem: .timeline)
            }
        }
    }

    // MARK: - Private

    /// BIG-1137: an owed pass on a page already shown runs when the app becomes active. Block form on
    /// the main queue: UIKit posts the notification on the main thread, and the main queue makes that
    /// the main actor the block assumes.
    private func setupActivationObserver() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: Self.becameActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.runOwedPassIfDue(trigger: "the app became active")
            }
        }
    }

    private func setupObserver() {
        changesTask = Task { [weak self] in
            for await changedRange in TimelineObserver.highlander.changesStream() {
                guard let self else { return }
                if self.dateRange.intersects(changedRange) {
                    self.updateDebouncer.debounce(duration: 1) { [weak self] in
                        await self?.fetchItems()
                    }
                }
            }
        }
    }

    /// Internal rather than private so that the tests can refetch as an observed change would (BIG-1137).
    func fetchItems() async {
        refetchPending = false
        guard let handle = OperationRegistry.startOperation(
            .timeline,
            operation: "TimelineSegment.fetchItems()",
            objectKey: dateRange.description,
            rejectDuplicates: true
        ) else {
            // info, not debug: a bundle has to show a segment starved by its own in-flight fetch
            // (BIG-789) — but on exactly such a device this fires every second, so once a minute
            if logDuplicateSkip(.fetch) {
                Log.info("Skipping duplicate TimelineSegment.fetchItems() (\(dateRange.start.formatted(date: .abbreviated, time: .omitted)))", subsystem: .timeline)
            }
            // BIG-1137: this segment's own fetch in flight tries a waiting owed pass when it ends;
            // a fetch of the same range held by another segment won't
            if !fetchInFlight { runDeferredOwedTrigger() }
            return
        }
        defer { OperationRegistry.endOperation(handle) }
        fetchInFlight = true
        defer {
            fetchInFlight = false
            runDeferredOwedTrigger()
        }

        let start = Date()
        do {
            let items = try await Database.pool.read { [dateRange] db in
                let request = TimelineItem
                    .itemBaseRequest(includeSamples: false, includePlaces: true)
                    .filter(TimelineItemBase.Columns.deleted == false && TimelineItemBase.Columns.disabled == false)
                    .filter(TimelineItemBase.Columns.endDate > dateRange.start && TimelineItemBase.Columns.startDate < dateRange.end)
                    .order(TimelineItemBase.Columns.endDate.desc)
                return try request.asRequest(of: TimelineItem.self).fetchAll(db)
            }
            await update(from: items)

            // BIG-789: a day view that takes minutes to load was invisible in every bundle
            let elapsed = -start.timeIntervalSinceNow
            if elapsed > 2 {
                let sampleCount = timelineItems?.reduce(0) { $0 + ($1.samples?.count ?? 0) } ?? 0
                Log.info("TimelineSegment.fetchItems() took \(String(format: "%.1f", elapsed))s: \(items.count) items, \(sampleCount) samples, \(dateRange.start.formatted(date: .abbreviated, time: .omitted))", subsystem: .timeline)
            }

        } catch is CancellationError {
            // CancellationError is fine here; can ignore

        } catch {
            Log.error(error, subsystem: .database)
        }
    }

    @ObservationIgnored
    nonisolated(unsafe)
    private var lastCurrentItemId: String?

    private enum DuplicateSkip { case fetch, classify }

    @ObservationIgnored
    nonisolated(unsafe)
    private var lastDuplicateSkipLog: [DuplicateSkip: Date] = [:]

    /// One duplicate-skip line per minute per segment and kind: enough to show a starved
    /// segment in a bundle, not enough to fill the log file on the device it is meant to diagnose.
    private func logDuplicateSkip(_ kind: DuplicateSkip) -> Bool {
        if let last = lastDuplicateSkipLog[kind], last.age < 60 { return false }
        lastDuplicateSkipLog[kind] = .now
        return true
    }

    private func update(from updatedItems: [TimelineItem]) async {
        guard let handle = OperationRegistry.startOperation(.timeline, operation: "TimelineSegment.update(from:)", objectKey: dateRange.description) else { return }
        defer { OperationRegistry.endOperation(handle) }
        
        let oldItems = timelineItems ?? []
        var newItems = updatedItems

        // load/copy samples
        for index in newItems.indices {
            let newItem = newItems[index]
            if newItem.samplesChanged {
                await newItems[index].fetchSamples()

            } else {
                let oldItem = oldItems.first { $0.id == newItem.id }

                // keep the existing item if it hasn't changed. Stored parts only: newItem was
                // fetched without samples, and a samples change is the samplesChanged branch
                // above (BIG-790)
                //
                // Kept whole (BIG-995), not rebuilt around its samples: its stored parts equal
                // newItem's, so it is the same value, and assigning samples collates the
                // segments again into new arrays. Building those copies and sorts every sample,
                // on the main actor, and each comparison of the old item with the new one then
                // walks every sample before it can answer "equal": SwiftUI's, for a view input
                // holding the item, and processItems' below. Array's == answers at once for one
                // buffer (the standard library's behaviour, not a documented promise).
                if let oldItem, oldItem.samples != nil, !newItem.hasChanged(from: oldItem, comparingSamples: false) {
                    newItems[index] = oldItem

                } else { // need to fetch samples
                    await newItems[index].fetchSamples()
                }
            }
        }

        self.timelineItems = newItems

        if Task.isCancelled { return }
        
        // early return if we're not supposed to modify the items at all. BIG-1137: a preloaded page's
        // fetch lands here before the page is shown (its view model starts every segment with this off,
        // and the page's onAppear turns it on), and showing it refetches nothing; so the pass is owed,
        // and runs when the page is shown with the app active. Not logged here: every preloaded page
        // and every week page lands here, and only a page that is then shown owes anything.
        guard shouldReprocessOnUpdate else {
            owedPass = .pageNotShown
            return
        }
        guard Self.isAppActive() else {
            // BIG-789: on a slow day view the load outlives the foreground session that started
            // it, and nothing was classified or processed for days with no line saying why.
            // Once per inactive stretch: a background relaunch updates the day segment on every
            // sample write (Matt's 13 Pro, 2026-10-18: 65 of these in 52 minutes), and the line's
            // whole value is the first one.
            if !loggedInactiveSkip {
                loggedInactiveSkip = true
                Log.info("TimelineSegment.update(from:) skipped classify/process: app not active (\(newItems.count) items); logged once until the app is active again", subsystem: .timeline)
            }
            owedPass = .appNotActive
            logOwedPassOnce(items: newItems.count)
            return
        }
        loggedInactiveSkip = false

        // BIG-1137: an owed line already in the log, then a pass this update starts: without this line
        // the log would read as an owed pass that never ran
        if let owedPass, loggedOwedPass {
            Log.info("TimelineSegment: owed classify/process pass for \(dateRange.start.formatted(date: .abbreviated, time: .omitted)) runs in a new fetch's pass, \(newItems.count) items: \(owedPass.rawValue) (BIG-1137)", subsystem: .timeline)
        }
        startPass(newItems: newItems, oldItems: oldItems)
    }

    /// The day's health, classify and process pass, as `update(from:)` has always started it. Every
    /// start clears an owed pass: the pass it would have run is this one or an older one.
    private func startPass(newItems: [TimelineItem], oldItems: [TimelineItem]) {
        owedPass = nil
        loggedOwedPass = false
        passesStarted += 1

        updateHealthIfNeeded(for: newItems)

        passGeneration += 1
        let generation = passGeneration
        passRunning = true
        processingTask?.cancel()
        processingTask = Task {
            if let hold = Self.passWillRun { await hold() }
            await classify(items: newItems)
            await processItems(newItems, oldItems: oldItems)
            passEnded(generation)
        }
    }

    /// BIG-1137: the current pass has ended, finished or cancelled by `cancelProcessing()`; an owed pass
    /// that waited for it is tried again. A pass a newer start cancelled is not the current one.
    private func passEnded(_ generation: Int) {
        guard generation == passGeneration else { return }
        passRunning = false
        runDeferredOwedTrigger()
    }

    /// BIG-1137: run the pass the newest fetch skipped, from its loaded items, once the page is shown
    /// with the app active. Called when the page is shown, when the app becomes active, and when a fetch
    /// or a pass it waited for ends; never starts a pass while the app is not active, for a page not
    /// shown, while a fetch is in flight or asked for (that fetch's update decides), or while a pass is
    /// running (left to finish). `oldItems` empty, as for a page's first fetch: the skipped update may
    /// have had older items, but processing then compares against nothing and processes.
    private func runOwedPassIfDue(trigger: String) {
        guard let owedPass, shouldReprocessOnUpdate, let timelineItems else { return }
        guard !fetchInFlight, !refetchPending, !passRunning else {
            deferredOwedTrigger = trigger
            return
        }
        guard Self.isAppActive() else {
            logOwedPassOnce(items: timelineItems.count)
            return
        }
        // the samples count: classify's own done line gives a time and an item count only (BIG-1137)
        let sampleCount = timelineItems.reduce(0) { $0 + ($1.samples?.count ?? 0) }
        Log.info("TimelineSegment: owed classify/process pass running for \(dateRange.start.formatted(date: .abbreviated, time: .omitted)), \(timelineItems.count) items, \(sampleCount) samples: \(owedPass.rawValue); \(trigger) (BIG-1137)", subsystem: .timeline)
        owedPassesStarted += 1
        startPass(newItems: timelineItems, oldItems: [])
    }

    /// BIG-1137: a trigger that met a fetch or a running pass, tried again now that it has ended.
    private func runDeferredOwedTrigger() {
        guard let trigger = deferredOwedTrigger else { return }
        deferredOwedTrigger = nil
        let waited = ", then waited for a fetch or a running pass"
        runOwedPassIfDue(trigger: trigger.hasSuffix(waited) ? trigger : trigger + waited)
    }

    /// One line per owed pass, when it is recorded on a page that is shown: the line a device log needs
    /// to tell a lost race whose pass never ran from one whose pass did (the running line above).
    private func logOwedPassOnce(items: Int) {
        guard let owedPass, shouldReprocessOnUpdate, !loggedOwedPass else { return }
        loggedOwedPass = true
        Log.info("TimelineSegment: classify/process owed for \(dateRange.start.formatted(date: .abbreviated, time: .omitted)), \(items) items: \(owedPass.rawValue); runs when the page is shown with the app active (BIG-1137)", subsystem: .timeline)
    }

    /// BIG-963: HealthKit data for the visible day, filled here rather than in `updateFrom`, behind the
    /// same foreground and visibility gates as classify and process. Its own task, not the processing
    /// task, which every update cancels: a recording day updates every few seconds and the pass would
    /// rarely finish. One pass at a time; items that need health while one runs are picked up by the
    /// next update, which the pass's own write triggers.
    private func updateHealthIfNeeded(for items: [TimelineItem]) {
        guard healthTask == nil else { return }
        guard items.contains(where: { $0.base.healthUpdated == nil }) else { return }
        healthTask = Task { [weak self] in
            await HealthManager.updateHealthIfNeeded(for: items)
            self?.healthTask = nil
        }
    }

    private func classify(items: [TimelineItem]) async {
        guard let handle = OperationRegistry.startOperation(
            .timeline,
            operation: "TimelineSegment.classify(items:)",
            objectKey: dateRange.description,
            rejectDuplicates: true
        ) else {
            if logDuplicateSkip(.classify) {
                Log.info("Skipping duplicate TimelineSegment.classify(items:) (\(dateRange.start.formatted(date: .abbreviated, time: .omitted)))", subsystem: .timeline)
            }
            return
        }

        defer { OperationRegistry.endOperation(handle) }

        let start = Date()
        var mutableItems = items
        for index in mutableItems.indices {
            if Task.isCancelled {
                // routine on a recording day (every refetch cancels the running pass); only a
                // pass that had already run long is worth a line
                let elapsed = -start.timeIntervalSinceNow
                if elapsed > 2 {
                    Log.info("TimelineSegment.classify(items:) cancelled after \(index)/\(items.count) items, \(String(format: "%.1f", elapsed))s", subsystem: .timeline)
                }
                return
            }
            await mutableItems[index].classifySamples()
        }
        let elapsed = -start.timeIntervalSinceNow
        if elapsed > 2 {
            Log.info("TimelineSegment.classify(items:) done: \(items.count) items, \(String(format: "%.1f", elapsed))s", subsystem: .timeline)
        }
    }

    private func processItems(_ newItems: [TimelineItem], oldItems: [TimelineItem]) async {
        if Task.isCancelled { return }
        
        let currentItemId = await TimelineRecorder.currentItemId

        // don't reprocess if currentItem is in segment and isn't a keeper
        if let currentItemId, let currentItem = newItems.first(where: { $0.id == currentItemId }) {
            do {
                if try !currentItem.isWorthKeeping { return }
            } catch {
                Log.error(error, subsystem: .timeline)
                return
            }
        }

        // if there's no currentItem, always process
        guard let currentItemId else {
            lastCurrentItemId = nil
            await TimelineProcessor.process(items: newItems)
            return
        }

        // check if anything besides currentItem changed
        let oldWithoutCurrent = oldItems.filter { $0.id != currentItemId }
        let newWithoutCurrent = newItems.filter { $0.id != currentItemId }

        // if only currentItem changed, skip processing
        if oldWithoutCurrent == newWithoutCurrent { return }

        // something else changed - do the processing
        lastCurrentItemId = currentItemId
        await TimelineProcessor.process(items: newItems)
    }

}
