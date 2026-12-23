//
//  TimelineItem+ActivityType.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 23/12/2024.
//

import Foundation

extension TimelineItem {

    public mutating func classifySamples() async {
        guard let samples else { return }
        guard let results = await ActivityClassifier.results(for: samples, timeout: 30) else { return }
        await apply(combinedResults: results.combinedResults, perSampleResults: results.perSampleResults)
    }

    /// The write half of `classifySamples()`, apart from the classifier so that a test can hand it results.
    ///
    /// BIG-614: the trip row's classified type is set here, from the samples as this write leaves them,
    /// before its uncertainty is decided. For a stored trip it used to be left for `updateFrom(samples:)`
    /// (run when a later fetch or a processing pass finds `samplesChanged` set), and
    /// `updateUncertainty(from:)` reads a row with no classified type as uncertain. So a trip that had
    /// never been classified came out of its first pass with typed samples, no type on its row and still
    /// uncertain; `updateFrom` typed the row and left the flag alone; only a second pass cleared the
    /// flag. One pass now leaves the type and the flag as those two passes did. Distance, speed and the
    /// confirmed type are still `updateFrom`'s alone.
    ///
    /// The type is computed from the samples this item was loaded with. If they have gone stale (a
    /// sample attached or moved since the fetch), `updateFrom` recomputes the row when a sample's
    /// stored type changed in this write, since the sample trigger sets `samplesChanged` then; where
    /// none changed, the next classify pass over freshly fetched samples does. The row's type is a
    /// mode with a fixed tie-break (`Array.mode()`), so once the row holds it, recomputing it from the
    /// same samples gives the same type and writes nothing. (A tied trip typed before the tie-break was
    /// fixed may be retyped once, by the first pass that covers it.)
    ///
    /// - Parameter passAnsweredEverySample: nil from the app-open pass. From a background pass
    ///   (`BackgroundClassifier`), whether the classifier answered for every sample it was handed. A
    ///   pass writes only some of its results (the moving types) and can be refused an answer for
    ///   part of a trip, so there the row's type and the combined result can come from different
    ///   samples. The trip is then uncertain after the write, whatever it was before, unless every
    ///   sample was answered and the combined best match is the type the row ends up with.
    /// - Returns: false when the write failed (logged here) or the samples are not loaded; nothing
    ///   was written then.
    @discardableResult
    internal mutating func apply(
        combinedResults: ClassifierResults?, perSampleResults: [String: ClassifierResults],
        passAnsweredEverySample: Bool? = nil
    ) async -> Bool {
        guard let samples else { return false }
        let trip = self.trip

        do {
            let (writtenSamples, writtenTrip) = try await Database.pool.write { db in
                var updatedSamples: [LocomotionSample] = []
                for var mutableSample in samples {
                    defer { updatedSamples.append(mutableSample) }

                    guard let result = perSampleResults[mutableSample.id] else { continue }
                    guard let bestMatch = result.bestMatch else { continue }

                    if mutableSample.classifiedActivityType != bestMatch.activityType {
                        try mutableSample.updateChanges(db) {
                            $0.classifiedActivityType = bestMatch.activityType
                        }
                    }
                }

                // if this is a trip and we have combined results: the row's type from the samples as
                // just written, then its uncertainty, which reads that type (BIG-614, above)
                var updatedTrip = trip
                if let combinedResults {
                    if var mutableTrip = trip {
                        try mutableTrip.updateChanges(db) {
                            $0.updateClassifiedActivityType(from: updatedSamples)
                            $0.updateUncertainty(from: combinedResults)
                            if let passAnsweredEverySample, $0.confirmedActivityType == nil,
                               !passAnsweredEverySample || combinedResults.bestMatch?.activityType != $0.classifiedActivityType {
                                $0.uncertainActivityType = true
                            }
                        }
                        updatedTrip = mutableTrip
                    }
                }

                return (updatedSamples, updatedTrip)
            }

            self.samples = writtenSamples
            self.trip = writtenTrip
            return true

        } catch {
            Log.error(error, subsystem: .database)
            return false
        }
    }

    public mutating func changeActivityType(to confirmedType: ActivityType) async throws {
        guard let samples else {
            throw TimelineError.samplesNotLoaded
        }

        var samplesToConfirm: [LocomotionSample] = []

        for sample in samples {
            // let confident stationary samples survive, when changing to a non-stationary type
            if confirmedType != .stationary, sample.hasUsableCoordinate, sample.activityType == .stationary {
                if let typeScore = await sample.classifierResults?[.stationary]?.score, typeScore > 0.5 {
                    continue
                }
            }

            // let manual bogus samples survive
            if sample.confirmedActivityType == .bogus { continue }

            samplesToConfirm.append(sample)
        }

        if !samplesToConfirm.isEmpty {
            do {
                let changedSamples = try await Database.pool.write { [samplesToConfirm, trip] db in
                    // update the samples
                    var changed: [LocomotionSample] = []
                    for var sample in samplesToConfirm where sample.confirmedActivityType != confirmedType {
                        try sample.updateChanges(db) {
                            $0.confirmedActivityType = confirmedType
                        }
                        changed.append(sample)
                    }

                    // update the Trip's activity type and uncertainty state
                    if var mutableTrip = trip {
                        try mutableTrip.updateChanges(db) {
                            $0.confirmedActivityType = confirmedType
                            $0.uncertainActivityType = false
                        }
                    }

                    return changed
                }

                // queue updates for the ML models
                await ActivityTypesManager.queueUpdatesForModelsContaining(changedSamples)

            } catch {
                Log.error(error, subsystem: .database)
                return
            }

            // need to refresh samples to ensure extraction uses updated segments
            await fetchSamples(forceFetch: true)
        }

        // if we're forcing it to stationary, extract all the stationary segments
        if confirmedType == .stationary, let segments {
            var itemsToProcess: [TimelineItem] = [self]
            for segment in segments where segment.activityType == .stationary {
                if let newItem = try await TimelineProcessor.extractItem(for: segment, isVisit: true) {
                    itemsToProcess.append(newItem)
                }
            }

            // cleanup after all that damage
            await TimelineProcessor.process(items: itemsToProcess)

        } else {
            // need to reprocess from self after the changes
            await TimelineProcessor.processFrom(itemId: self.id)
        }
    }

    public func cleanupSamples() async {
        if isVisit {
            await cleanupVisitSamples()
        } else {
            await cleanupTripSamples()
        }
        await TimelineProcessor.processFrom(itemId: self.id)
    }

    private func cleanupTripSamples() async {
        guard isTrip, let tripActivityType = trip?.activityType else { return }

        do {
            let samplesForCleanup = try await tripSamplesForCleanup

            let updatedSamples = try await Database.pool.write { db in
                var updated: [LocomotionSample] = []
                for var sample in samplesForCleanup {
                    try sample.updateChanges(db) {
                        $0.confirmedActivityType = tripActivityType
                    }
                    updated.append(sample)
                }
                return updated
            }

            if !updatedSamples.isEmpty {
                await ActivityTypesManager.queueUpdatesForModelsContaining(updatedSamples)
            }

        } catch {
            Log.error(error, subsystem: .activitytypes)
        }
    }

    private func cleanupVisitSamples() async {
        guard isVisit, let visit else { return }

        do {
            let samplesForCleanup = try visitSamplesForCleanup

            let updatedSamples = try await Database.pool.write { db in
                var updated: [LocomotionSample] = []
                for var sample in samplesForCleanup {
                    try sample.updateChanges(db) { sample in
                        if let location = sample.location {
                            let isInside = if let place = self.place {
                                place.contains(location, sd: 3)
                            } else {
                                visit.contains(location, sd: 3)
                            }

                            if isInside { // inside radius = stationary
                                sample.confirmedActivityType = .stationary
                            } else { // outside radius = bogus
                                sample.confirmedActivityType = .bogus
                            }
                        } else { // treat nolos as inside the radius
                            sample.confirmedActivityType = .stationary
                        }
                    }
                    updated.append(sample)
                }
                return updated
            }

            if !updatedSamples.isEmpty {
                await ActivityTypesManager.queueUpdatesForModelsContaining(updatedSamples)
            }

        } catch {
            Log.error(error, subsystem: .timeline)
        }
    }

    public var haveSamplesForCleanup: Bool {
        get async {
            do {
                if isVisit {
                    return try !visitSamplesForCleanup.isEmpty
                } else {
                    return try await !tripSamplesForCleanup.isEmpty
                }
            } catch {
                Log.error(error, subsystem: .timeline)
                return false
            }
        }
    }

    private var visitSamplesForCleanup: [LocomotionSample] {
        get throws {
            guard let samples else {
                throw TimelineError.samplesNotLoaded
            }

            return samples.filter {
                if $0.confirmedActivityType != nil { return false } // don't mess with already confirmed
                if $0.activityType == .stationary { return false } // don't mess with already stationary
                return true
            }
        }
    }

    private var tripSamplesForCleanup: [LocomotionSample] {
        get async throws {
            guard let samples else {
                throw TimelineError.samplesNotLoaded
            }

            guard isTrip, let tripActivityType = trip?.activityType else { return [] }

            var filteredSamples: [LocomotionSample] = []
            for sample in samples {
                if sample.confirmedActivityType != nil { continue } // don't mess with already confirmed
                if sample.activityType == tripActivityType { continue } // don't mess with already matching

                // let confident stationary samples survive
                if sample.hasUsableCoordinate, sample.activityType == .stationary {
                    if let typeScore = await sample.classifierResults?[.stationary]?.score, typeScore > 0.5 {
                        continue
                    }
                }

                filteredSamples.append(sample)
            }

            return filteredSamples
        }
    }
    
}
