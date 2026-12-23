//
//  TimelineRecorder.swift
//
//
//  Created by Matt Greenfield on 11/3/24.
//

import Foundation
import CoreLocation
import GRDB

@TimelineActor
public enum TimelineRecorder {

    public static func startup() {
        Database.pool.add(transactionObserver: TimelineObserver.highlander)
        Database.pool.add(transactionObserver: TimelineItemObserver.highlander)
    }

    public static func startRecording() async throws {
        if await ImportState.hasPartialImport {
            Log.info("TimelineRecorder.startRecording() blocked by partial import", subsystem: .timeline)
            throw ImportExportError.partialImportInProgress
        }
        startWatchingLoco()
        await loco.startRecording()
        await startFallbackSampleTimer()
    }

    public static func stopRecording() async {
        await loco.stopRecording()
        await stopFallbackSampleTimer()
    }

    public static var isRecording: Bool {
        get async {
            return await loco.recordingState != .off
        }
    }

    // MARK: - Drift Profile Context

    public struct DriftContext: Sendable {
        public let itemId: String
        public let placeId: String
        public let centroid: CLLocation
        public let profile: DriftProfile
    }

    private static var _cachedDriftContext: DriftContext?

    /// Returns the drift profile context applicable to the given location, if any.
    ///
    /// Primary path: current item is a Visit with a place → that place's profile.
    ///
    /// Extended trust window: if the current item has no place-based context (e.g. a Trip after
    /// drift escaped the Visit), falls back to the previously cached profile as long as the
    /// location is still within `maxObservedDrift` of the cached centroid. The profile's own
    /// learned scope defines its scope of concern — beyond that distance we have no basis for
    /// defending, and the cache expires.
    ///
    /// Caches the primary context by itemId; rebuild only happens on item transitions. The
    /// fallback path does a cheap distance check per call but no DB work.
    public static func currentDriftContext(for location: CLLocation) -> DriftContext? {
        guard let itemId = currentItemId else {
            _cachedDriftContext = nil
            return nil
        }

        // cache hit — same item AND same place context
        if let cached = _cachedDriftContext,
           cached.itemId == itemId,
           cached.placeId == currentPlaceId {
            return cached
        }

        // item changed — try to build fresh context from current item's place
        if let item = currentItem(includeSamples: false, includePlaces: true),
           let place = item.place,
           let placeId = item.visit?.placeId {

            let context: DriftContext? = try? Database.pool.read { db in
                guard let profile = try DriftProfile
                    .filter(DriftProfile.Columns.placeId == placeId)
                    .fetchOne(db) else { return nil }

                let centroid = CLLocation(latitude: place.latitude, longitude: place.longitude)
                return DriftContext(itemId: itemId, placeId: placeId, centroid: centroid, profile: profile)
            }

            if let context {
                _cachedDriftContext = context
                return context
            }
        }

        // current item has no place-based context — check extended trust window from previous cache
        if let cached = _cachedDriftContext {
            let distance = location.distance(from: cached.centroid)
            if distance < cached.profile.maxObservedDrift {
                return cached  // still within profile's scope of concern
            }
            // crossed profile's scope — expire
            _cachedDriftContext = nil
        }

        return nil
    }

    // MARK: -

    public static private(set) var currentItemId: String? {
        didSet {
            Task { await loco.appGroup?.save() }
        }
    }

    /// The placeId of the current item's visit. Refreshed lazily as a side effect of
    /// `currentItem(includePlaces: true)` calls — may be briefly stale between a place
    /// reassignment and the next refresh. Sufficient for drift-cache validation;
    /// not for real-time place state.
    public static private(set) var currentPlaceId: String?

    public static func currentItem(includeSamples: Bool = false, includePlaces: Bool = false) -> TimelineItem? {
        do {
            let item = try Database.pool.read { db in
                let request = TimelineItem
                    .itemBaseRequest(includeSamples: includeSamples, includePlaces: includePlaces)
                    .filter { $0.deleted == false && $0.disabled == false }
                    .order(\.endDate.desc)
                return try request.asRequest(of: TimelineItem.self).fetchOne(db)
            }

            // update currentItemId if changed
            if let item, item.id != currentItemId {
                self.currentItemId = item.id
            }

            // refresh currentPlaceId if visit data was loaded
            if includePlaces {
                self.currentPlaceId = item?.visit?.placeId
            }

            return item

        } catch {
            Log.error(error, subsystem: .database)
        }

        return nil
    }

    public static private(set) var latestSampleId: String?

    public static func latestSample() -> LocomotionSample? {
        guard let latestSampleId else { return nil }
        return try? Database.pool.read {
            try LocomotionSample.fetchOne($0, id: latestSampleId)
        }
    }

    // MARK: - Private

    private static let loco = LocomotionManager.highlander

    private static var watchingLoco = false

    private static func startWatchingLoco() {
        if watchingLoco { return }
        watchingLoco = true
        
        print("startWatchingLoco()")

        updateCurrentItemId()

        Task {
            for await _ in loco.locationUpdates() {
                await recordSample()
            }
        }

        Task {
            for await newState in loco.stateUpdates() {
                await recordingStateChanged(newState)
            }
        }
    }

    public static func updateCurrentItemId() {
        currentItemId = try? Database.pool.read {
            try TimelineItemBase
                .filter(TimelineItemBase.Columns.deleted == false && TimelineItemBase.Columns.disabled == false)
                .order(TimelineItemBase.Columns.endDate.desc)
                .selectPrimaryKey()
                .fetchOne($0)
        }
    }

    private static var previousRecordingState: RecordingState?
    private static var recordingEnded: Date?

    // MARK: -

    private static func recordingStateChanged(_ recordingState: RecordingState) async {
        // we're only here for changes
        if recordingState == previousRecordingState {
            return
        }

        // keep track of sleep start
        if recordingState == .recording {
            recordingEnded = nil
        } else if previousRecordingState == .recording {
            recordingEnded = .now
        }

        // fire up the processor on transition to sleep
        if previousRecordingState == .recording, recordingState == .sleeping {
            print("recordingStateChanged() .recording -> .sleeping")

            // no fallback samples while sleeping
            await stopFallbackSampleTimer()

            // force a sample at state transition, to ensure currentVisit is a keeper
            // (transition to sleep only requires up-to-now duration, and distance filtered
            // location updates mean actual dateRange may not reflect that, preventing
            // merges with previous items at same location)
            await recordSample()

            if let currentItemId {
                Task {
                    // BIG-614: the trips just recorded get their types first, so that this
                    // processing pass scores them as typed. Waits a few seconds at most, and does
                    // nothing with the app open.
                    await BackgroundClassifier.runPassBeforeSleepProcessing()
                    await TimelineProcessor.processFrom(itemId: currentItemId)
                }
            }
        }

        // restart fallback timer when returning to active recording
        if recordingState == .recording, previousRecordingState != .recording {
            await startFallbackSampleTimer()
        }

        previousRecordingState = recordingState

        switch recordingState {
        case .sleeping, .recording:
            await updateSleepCycleDuration(recordingState)
            break
        default:
            break
        }
    }

    private static func updateSleepCycleDuration(_ recordingState: RecordingState) async {
        // ensure sleep cycles are short for when sleeping next starts
        if recordingState == .recording {
            await loco.setSleepCycleDuration(6)
            return
        }

        guard let currentItem = currentItem(includePlaces: true),
              let place = currentItem.place,
              let dateRange = currentItem.dateRange else {
            await updateSleepCycleDurationFallback()
            return
        }

        // Calculate combined probability
        let visitDuration = -dateRange.start.timeIntervalSinceNow
        guard let probability = place.leavingProbabilityFor(duration: visitDuration) else {
            await updateSleepCycleDurationFallback()
            return
        }

        // Map probability to duration (6-60 seconds)
        let shortCycleThreshold = 0.1 // probability threshold for 6s sleep cycles

        switch probability {
        case shortCycleThreshold...1.0:  // high probability
            await loco.setSleepCycleDuration(6)

        case 0.01..<shortCycleThreshold: // common probability range
            let normalised = (probability - 0.01) / (shortCycleThreshold - 0.01)
            // Use cube root (0.33) for aggressive curve towards shorter cycles
            let curved = pow(normalised, 0.33)
            let duration = 60 - (curved * 54)
            await loco.setSleepCycleDuration(duration)

        default:         // Very low probability (<1%)
            await loco.setSleepCycleDuration(60)
        }
    }

    private static func updateSleepCycleDurationFallback() async {
        guard let recordingEnded else {
            await loco.setSleepCycleDuration(6)
            return
        }

        // scale sleep cycles based on time at unknown place:
        // - first 2 minutes: 6 seconds (quick wake detection)
        // - 2-60 minutes: scale from 6 to 30 seconds
        // - after 60 minutes: cap at 30 seconds (matches Arc Timeline)
        let sleepMinutes = recordingEnded.age / 60
        if sleepMinutes < 2 {
            await loco.setSleepCycleDuration(6)
        } else if sleepMinutes <= 60 {
            let duration = 6 + ((sleepMinutes - 2) / 58 * (30 - 6))
            await loco.setSleepCycleDuration(duration)
        } else {
            await loco.setSleepCycleDuration(30)
        }
    }

    static var canStartSleeping: Bool {
        get async {
            guard let currentItem = currentItem() else {
                return false
            }
            guard currentItem.isVisit else {
                return false
            }
            guard let dateRange = currentItem.dateRange else {
                return false
            }
            // use age instead of duration, because distanceFilter delays new samples when stationary
            return dateRange.start.age >= TimelineItemVisit.minimumKeeperDuration
        }
    }

    // MARK: - Sample recording

    private static var lastRecordSampleCall: Date?

    private static func recordSample() async {
        guard await isRecording else { return }

        // minimum 1 second between samples plz
        if let lastRecordSampleCall, lastRecordSampleCall.age < 1 { return }
        lastRecordSampleCall = .now

        let sample = await loco.createASample()

        do {
            try await Database.pool.write { [sample] in
                try sample.insert($0)
            }

            RecordingStats.incrementSamples()

            await processSample(sample)

            // BIG-614: activity types for trips while in the background, a pass a minute at
            // most and never during sleep (`BackgroundClassifier`)
            if BackgroundClassifier.passIsDue, await loco.recordingState == .recording {
                BackgroundClassifier.startPassIfDue()
            }

            // reset the fallback
            await startFallbackSampleTimer()

        } catch {
            Log.error(error, subsystem: .database)
        }

        latestSampleId = sample.id
    }

    private static func processSample(_ sample: LocomotionSample) async {

        /** first timeline item **/
        guard let workingItem = currentItem() else {
            let newItemBase = await createTimelineItem(from: sample)
            currentItemId = newItemBase.id
            return
        }

        /** stale current item — recording went dark (app termination etc). don't link the
            new item to it, regardless of state match; leave the edges broken so that edge
            healing can insert a Data Gap item between them (BIG-444). threshold shared with
            edge healing's own gap-vs-connect line, so sub-threshold holes get direct
            connected there, same as linking here would have **/
        if let lastKnown = workingItem.dateRange?.end,
           sample.date.timeIntervalSince(lastKnown) >= TimelineProcessor.edgeHealingThreshold {
            let newItemBase = await createTimelineItem(from: sample)
            currentItemId = newItemBase.id
            return
        }

        let previouslyMoving = !workingItem.isVisit
        let currentlyMoving = sample.movingState != .stationary

        // only create new items during full recording. during .wakeup we're still in the
        // sleep mode paradigm — samples attach to the current visit, no item boundaries.
        let isFullRecording = await loco.recordingState == .recording

        /** stationary -> moving || moving -> stationary (only during recording) **/
        if isFullRecording, currentlyMoving != previouslyMoving {
            let newItemBase = await createTimelineItem(from: sample, previousItemId: workingItem.id)
            currentItemId = newItemBase.id
            return
        }

        /** same state, or wakeup — attach sample to current item **/
        do {
            try await Database.pool.write { [sample] in
                var mutableSample = sample
                try mutableSample.updateChanges($0) {
                    $0.timelineItemId = workingItem.id
                }
            }
            if previouslyMoving { BackgroundClassifier.note(tripId: workingItem.id) }
        } catch {
            Log.error(error, subsystem: .database)
        }
    }

    private static func createTimelineItem(from sample: LocomotionSample, previousItemId: String? = nil) async -> TimelineItemBase {
        var newItem = TimelineItemBase(from: sample)

        // keep the list linked
        newItem.previousItemId = previousItemId

        let newVisit: TimelineItemVisit?
        let newTrip: TimelineItemTrip?
        
        if newItem.isVisit {
            newVisit = TimelineItemVisit(itemId: newItem.id, samples: [sample])
            newTrip = nil
        } else {
            newTrip = TimelineItemTrip(itemId: newItem.id, samples: [sample])
            newVisit = nil
        }

        do {
            try await Database.pool.write { [newItem, sample] in
                try newItem.insert($0)
                try newVisit?.insert($0)
                try newTrip?.insert($0)
                var mutableSample = sample
                try mutableSample.updateChanges($0) {
                    $0.timelineItemId = newItem.id
                }
            }
            if !newItem.isVisit { BackgroundClassifier.note(tripId: newItem.id) }

        } catch {
            Log.error(error, subsystem: .database)
        }

        return newItem
    }

    // MARK: - Fallback sample recording

    @MainActor
    private static let fallbackSampleDuration: TimeInterval = 10

    @MainActor
    private static var fallbackSampleTimer: Timer?

    @MainActor
    private static func startFallbackSampleTimer() {
        fallbackSampleTimer?.invalidate()
        fallbackSampleTimer = Timer.scheduledTimer(withTimeInterval: fallbackSampleDuration, repeats: false) { _ in
            Task {
                // don't do anything if we're not actively recording
                guard await Self.loco.recordingState == .recording else { return }

                // only record if we haven't had a sample in a while
                if let latestSample = await Self.latestSample(),
                   await latestSample.date.age > Self.loco.fallbackUpdateDuration {
                    await Self.recordSample()
                }
                await Self.startFallbackSampleTimer()
            }
        }
    }

    @MainActor
    private static func stopFallbackSampleTimer() {
        fallbackSampleTimer?.invalidate()
        fallbackSampleTimer = nil
    }

}
