//
//  TimelineItem.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 18/3/24.
//

import Foundation
import CoreLocation
import GRDB

public struct TimelineItem: FetchableRecord, Codable, Identifiable, Hashable, Sendable {

    public var base: TimelineItemBase
    public var visit: TimelineItemVisit?
    public var trip: TimelineItemTrip?
    public var place: Place?

    public internal(set) var samples: [LocomotionSample]? {
        didSet {
            if let samples {
                self.segments = Self.collateSegments(from: samples, disabled: disabled)
            } else {
                self.segments = nil
            }
        }
    }

    public internal(set) var segments: [ItemSegment]?

    // MARK: -

    public var id: String { base.id }
    public var isVisit: Bool { base.isVisit }
    public var isTrip: Bool { !base.isVisit }
    public var dateRange: DateInterval? { base.dateRange }
    public var source: String { base.source }
    public var disabled: Bool { base.disabled }
    public var deleted: Bool { base.deleted }
    public var locked: Bool { base.locked }
    public var samplesChanged: Bool { base.samplesChanged }
    
    public var debugShortId: String { String(id.split(separator: "-")[0]) }

    public var coordinates: [CLLocationCoordinate2D]? {
        return samples?.usableLocations().compactMap { $0.coordinate }
    }

    public var startTimeZone: TimeZone? {
        return samples?.first?.localTimeZone
    }

    public var endTimeZone: TimeZone? {
        return samples?.last?.localTimeZone
    }

    // MARK: - Relationships

    @TimelineActor
    public func previousItem(in list: TimelineLinkedList) async -> TimelineItem? {
        return await list.previousItem(for: self)
    }

    @TimelineActor
    public func nextItem(in list: TimelineLinkedList) async -> TimelineItem? {
        return await list.nextItem(for: self)
    }

    // MARK: -

    public var isValid: Bool {
        get throws {
            guard let samples else {
                throw TimelineError.samplesNotLoaded
            }

            guard let dateRange else { return false }

            if try isDataGap {
                return dateRange.duration >= TimelineItemTrip.minimumValidDataGapDuration
            }

            if isVisit {
                // Visit specific validity logic
                if samples.isEmpty { return false }
                if try isNolo { return false }
                if let visit {
                    if visit.hasConfirmedPlace { return true }
                    if visit.customTitle != nil { return true }
                }
                if dateRange.duration < TimelineItemVisit.minimumValidDuration { return false }
                return true
                
            } else {
                // Trip specific validity logic
                if samples.count < TimelineItemTrip.minimumValidSamples { return false }
                if dateRange.duration < TimelineItemTrip.minimumValidDuration { return false }
                if let distance = trip?.distance, distance < TimelineItemTrip.minimumValidDistance { return false }
                return true
            }
        }
    }

    public var isInvalid: Bool {
        get throws { try !isValid }
    }

    public var isWorthKeeping: Bool {
        get throws {
            if try !isValid { return false }

            guard let dateRange else { return false }

            if try isDataGap {
                return dateRange.duration >= TimelineItemTrip.minimumKeeperDataGapDuration
            }

            if isVisit {
                if let visit {
                    if visit.hasConfirmedPlace { return true }
                    if visit.customTitle != nil { return true }
                }
                if dateRange.duration < TimelineItemVisit.minimumKeeperDuration { return false }
                return true

            } else { // Trips
                if dateRange.duration < TimelineItemTrip.minimumKeeperDuration { return false }
                if let distance = trip?.distance, distance < TimelineItemTrip.minimumKeeperDistance { return false }
                return true
            }
        }
    }

    /// A trip whose every sample is recording-off. Loaded samples answer first: a value built or
    /// changed in memory has its samples, and a base copy the triggers' write never reached. Fetched
    /// without samples, the stored `base.isDataGap` answers (BIG-1062; the sample triggers keep it by
    /// the same rule). It throws only where neither exists: no samples loaded, and a row nothing has
    /// computed yet (see `TimelineItemBase.isDataGap`).
    public var isDataGap: Bool {
        get throws {
            guard let samples else {
                if let stored = base.isDataGap { return stored }
                throw TimelineError.samplesNotLoaded
            }

            if isVisit { return false }
            if samples.isEmpty { return false }

            return samples.allSatisfy { $0.recordingState == .off }
        }
    }

    public var isNolo: Bool {
        get throws {
            guard let samples else {
                throw TimelineError.samplesNotLoaded
            }

            if try isDataGap { return false }
            return samples.allSatisfy { $0.location == nil }
        }
    }

    public var isBogus: Bool {
        get throws {
            guard let samples else {
                throw TimelineError.samplesNotLoaded
            }

            if samples.isEmpty { return false }
            
            return samples.allSatisfy { $0.activityType == .bogus }
        }
    }

    public var hasAssignment: Bool {
        if let visit {
            if visit.placeId != nil {
                return true
            }
            if let customTitle = visit.customTitle, !customTitle.isEmpty {
                return true
            }
            return false
        }
        if let trip {
            return trip.activityType != nil
        }
        return false
    }

    public var assignmentConfirmed: Bool {
        // data gaps have nothing to confirm - left as a gap is a finished state (BIG-701)
        if (try? isDataGap) == true { return true }

        if let visit {
            if visit.confirmedPlace {
                return true
            }
            if let customTitle = visit.customTitle, !customTitle.isEmpty {
                return true
            }
            return false
        }
        if let trip {
            return trip.confirmedActivityType != nil
        }
        return false
    }

    public var assignmentCertain: Bool {
        // data gaps are certain by definition - they have no activity to classify
        if (try? isDataGap) == true { return true }

        if let visit {
            if let customTitle = visit.customTitle, !customTitle.isEmpty {
                return true
            }
            return !visit.uncertainPlace
        }
        if let trip {
            return !trip.uncertainActivityType
        }
        return false
    }

    // MARK: - Item creation

    public static func createItem(from samples: [LocomotionSample], isVisit: Bool, disabled: Bool = false, source: String? = nil, locked: Bool = false, db: GRDB.Database) throws -> TimelineItem {
        var base = TimelineItemBase(isVisit: isVisit)
        base.disabled = disabled
        base.locked = locked
        if let source {
            base.source = source
        }

        let visit: TimelineItemVisit?
        let trip: TimelineItemTrip?

        if isVisit {
            visit = TimelineItemVisit(itemId: base.id, samples: samples)
            trip = nil
        } else {
            trip = TimelineItemTrip(itemId: base.id, samples: samples)
            visit = nil
        }

        try base.insert(db)
        try visit?.insert(db)
        try trip?.insert(db)
        for var sample in samples {
            try sample.updateChanges(db) {
                $0.timelineItemId = base.id
                $0.disabled = disabled
            }
        }

        let newItem = try TimelineItem
            .itemBaseRequest(includeSamples: false)
            .filter { $0.id == base.id }
            .asRequest(of: TimelineItem.self)
            .fetchOne(db)

        guard let newItem else {
            throw TimelineError.itemNotFound
        }
        
        return newItem
    }

    public mutating func copyMetadata(from otherItem: TimelineItem, db: GRDB.Database) throws {
        if var thisVisit = self.visit, let otherVisit = otherItem.visit {
            try thisVisit.updateChanges(db) { visit in
                visit.copyMetadata(from: otherVisit)
            }
        }
    }

    // MARK: - Item fetching

    public static func fetchItem(itemId: String, includeSamples: Bool, includePlace: Bool = false) async throws -> TimelineItem? {
        return try await Database.pool.uncancellableRead {
            return try itemRequest(includeSamples: includeSamples, includePlaces: includePlace)
                .filter(TimelineItemBase.Columns.id == itemId)
                .fetchOne($0)
        }
    }

    public static func itemBaseRequest(
        includeSamples: Bool,
        includePlaces: Bool = false,
        includeHistograms: Bool = true
    ) -> QueryInterfaceRequest<TimelineItemBase> {
        var request = TimelineItemBase
            .including(optional: TimelineItemBase.trip.aliased(TableAlias(name: "trip")))

        if includePlaces {
            var placeAssociation = TimelineItemVisit.place.aliased(TableAlias(name: "place"))

            // exclude histogram blobs for more efficient bulk loading
            if !includeHistograms {
                placeAssociation = placeAssociation.select(Place.Columns.columnsExcludingHistograms)
            }

            request = request.including(
                optional: TimelineItemBase.visit
                    .aliased(TableAlias(name: "visit"))
                    .including(optional: placeAssociation)
            )

        } else {
            request = request.including(optional: TimelineItemBase.visit.aliased(TableAlias(name: "visit")))
        }

        if includeSamples {
            request = request.including(all: TimelineItemBase.samples.order(\.date.asc))
        }

        return request
    }

    public static func itemRequest(
        includeSamples: Bool,
        includePlaces: Bool = false,
        includeHistograms: Bool = true
    ) -> QueryInterfaceRequest<TimelineItem> {
        return itemBaseRequest(
            includeSamples: includeSamples,
            includePlaces: includePlaces,
            includeHistograms: includeHistograms
        ).asRequest(of: TimelineItem.self)
    }

    // MARK: - Sample fetching

    public mutating func fetchSamples(forceFetch: Bool = false) async {
        guard forceFetch || samplesChanged || samples == nil else {
            return
        }

        do {
            // use uncancellableRead because leaving an item without samples loaded can be bad
            let fetchedSamples = try await Database.pool.uncancellableRead { [base] in
                try base.samples
                    .order(\.date.asc)
                    .fetchAll($0)
            }

            self.samples = fetchedSamples

            if samplesChanged {
                await updateFrom(samples: fetchedSamples)
            }

        } catch {
            Log.error(error, subsystem: .database)
        }
    }

    public static func collateSegments(from samples: [LocomotionSample], disabled: Bool) -> [ItemSegment] {
        var segments: [ItemSegment] = []
        var currentSamples: [LocomotionSample] = []

        for sample in samples where sample.disabled == disabled {
            if currentSamples.isEmpty || sample.activityType == currentSamples.first?.activityType {
                currentSamples.append(sample)
            } else {
                if let segment = ItemSegment(samples: currentSamples) {
                    segments.append(segment)
                }
                currentSamples = [sample]
            }
        }

        // add the last segment if there are any remaining samples
        if !currentSamples.isEmpty, let segment = ItemSegment(samples: currentSamples) {
            segments.append(segment)
        }

        return segments
    }

    // MARK: - Updating Visit and Trip

    /// BIG-828: a base that says visit with no visit row. Item creation used to leave these behind for
    /// samples with no usable coordinate, and real databases hold them; `updateFrom` writes the row.
    internal var isMissingVisitHalf: Bool { isVisit && visit == nil }

    internal mutating func updateFrom(samples updatedSamples: [LocomotionSample]) async {
        guard samplesChanged || isMissingVisitHalf else { return }

        let oldBase = base
        let oldTrip = trip
        let oldVisit = visit

        if isMissingVisitHalf {
            // the repair: the visit half this item should have been created with, from its samples as
            // they are now (no centre if they still can't give one). Inserted in the write below
            let newVisit = TimelineItemVisit(itemId: id, samples: updatedSamples)
            visit = newVisit
            Log.info("TimelineItem \(debugShortId) says visit and has no visit row; writing one from its \(updatedSamples.count) samples (centre: \(newVisit.center == nil ? "none" : "found")) (BIG-828)", subsystem: .timeline)
        } else {
            await visit?.update(from: updatedSamples)
        }
        await trip?.update(from: updatedSamples)

        // No HealthKit here (BIG-963): this runs in the background too, where HealthKit isn't read,
        // and clearing the flag after a skipped fetch left the item's health never fetched. Health
        // is filled by `HealthManager.updateHealthIfNeeded(for:)` from the visible day, for items
        // whose `healthUpdated` a date move has cleared.

        // TODO: this triggers db observers. would be nice if it didn't
        base.samplesChanged = false

        do {
            // uncancellableWrite, because cancellation here would be bad
            try await Database.pool.uncancellableWrite { [base, visit, trip] db in
                try base.updateChanges(db, from: oldBase)
                if let oldVisit {
                    try visit?.updateChanges(db, from: oldVisit)
                } else if let visit, try !TimelineItemVisit.exists(db, key: visit.itemId) {
                    // the BIG-828 repair's row. Two passes can both find the item without one, so
                    // the row is looked for first (writes are serialised); a plain insert, so a row
                    // the schema refuses throws and is logged, where an ignored insert would say
                    // nothing and the repair would come round again on every load
                    try visit.insert(db)
                }
                if let oldTrip {
                    try trip?.updateChanges(db, from: oldTrip)
                }
            }

        } catch {
            Log.error(error, subsystem: .database)
        }
    }

    // MARK: - Predictions

    public struct LeavingTime {
        public let date: Date
        public let probability: Double
    }

    public func predictedLeavingTimes() -> [LeavingTime]? {
        guard let place, let duration = dateRange?.duration else { return nil }

        // detect 24-hour-ish places (≥75% day coverage)
        let is24HourPlace: Bool = {
            guard let occupancyTimes = place.occupancyTimes,
                  let allDaysHistogram = occupancyTimes.first,
                  let firstBin = allDaysHistogram.bins.first,
                  let lastBin = allDaysHistogram.bins.last else {
                return false
            }
            let coveredRange = lastBin.end - firstBin.start
            return coveredRange >= (.days(1) * 0.75)
        }()

        let leavingTimesRange = place.leavingTimes?.valueRange
        let maxSearchDuration: TimeInterval = .days(1)

        let startDate: Date = .now
        let timeStep: TimeInterval = 60
        var timeForward: TimeInterval = 0
        var times: [LeavingTime] = []
        var currentPeak: (time: Date, prob: Double)?
        var previousProb: Double = 0
        var isIncreasing = true

        while timeForward < maxSearchDuration {
            let testDate = startDate + timeForward
            let testDuration = duration + timeForward

            // get probability for this timepoint
            let currentProb = place.leavingProbabilityFor(duration: testDuration, date: testDate)

            if currentProb == nil {
                // for 24-hour places, check if we can jump the overnight gap
                if is24HourPlace, let range = leavingTimesRange {
                    var calendar = Calendar.current
                    calendar.timeZone = place.localTimeZone ?? .current
                    let currentTimeOfDay = testDate.sinceStartOfDay(in: calendar)

                    // if we're past the end of the range, jump to the start (next day)
                    if currentTimeOfDay > range.upperBound {
                        let gapSize = .days(1) - currentTimeOfDay + range.lowerBound
                        timeForward += gapSize
                        previousProb = 0
                        continue
                    }
                }
                break
            }

            guard let currentProb else { break }


            if isIncreasing {
                if let peak = currentPeak, currentProb < peak.prob {
                    // found a peak - record it and switch to decreasing
                    times.append(LeavingTime(date: peak.time, probability: peak.prob))
                    isIncreasing = false
                } else {
                    currentPeak = (testDate, currentProb)
                }
            } else if currentProb > previousProb {
                // switched back to increasing
                isIncreasing = true
                currentPeak = (testDate, currentProb)
            }

            previousProb = currentProb
            timeForward += timeStep
        }

        // Add final peak if we were still increasing
        if isIncreasing, let peak = currentPeak {
            times.append(LeavingTime(date: peak.time, probability: peak.prob))
        }

        // filter out very low probability predictions (< 0.5%)
        let filteredTimes = times.filter { $0.probability >= 0.005 }

        return filteredTimes.isEmpty ? nil : filteredTimes
    }
    
    // MARK: - Change detection

    /// `comparingSamples: false` compares the stored parts only. BIG-790: an item fetched with
    /// `includeSamples: false` has nil samples, so comparing them against a loaded item is always
    /// "changed" — which made TimelineSegment's sample-reuse path unreachable. A change to the
    /// samples themselves is signalled by `samplesChanged` (set by the sample triggers on insert,
    /// update and delete), which the caller checks first.
    ///
    /// BIG-995: when this returns false for the stored parts, TimelineSegment keeps `other` in
    /// place of the refetched item. A stored part not compared here would go stale there, so
    /// visit and trip are both compared whatever kind the item is.
    public func hasChanged(from other: TimelineItem?, comparingSamples: Bool = true) -> Bool {
        guard let other else { return true }
        if base != other.base { return true }
        if visit != other.visit { return true }
        if trip != other.trip { return true }
        if place != other.place { return true }
        if comparingSamples, samples != other.samples { return true }
        return false
    }

    // MARK: - Codable

    enum CodingKeys: CodingKey {
        case base, visit, trip, place, samples
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        base = try container.decode(TimelineItemBase.self, forKey: .base)
        visit = try container.decodeIfPresent(TimelineItemVisit.self, forKey: .visit)
        trip = try container.decodeIfPresent(TimelineItemTrip.self, forKey: .trip)
        place = try container.decodeIfPresent(Place.self, forKey: .place)
        samples = try container.decodeIfPresent([LocomotionSample].self, forKey: .samples)
        if let samples {
            segments = Self.collateSegments(from: samples, disabled: base.disabled)
        }
    }

}
