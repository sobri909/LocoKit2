//
//  TimelineItemTrip.swift
//  
//
//  Created by Matt Greenfield on 16/3/24.
//

import Foundation
import CoreLocation
import GRDB

public struct TimelineItemTrip: FetchableRecord, PersistableRecord, Identifiable, Codable, Hashable, Sendable {

    public static let minimumValidDuration: TimeInterval = 10
    public static let minimumValidDistance: Double = 10
    public static let minimumValidSamples = 2

    public static let minimumKeeperDuration: TimeInterval = 30
    public static let minimumKeeperDistance: Double = 20
    
    public static let minimumValidDataGapDuration: TimeInterval = .minutes(1)
    public static let minimumKeeperDataGapDuration: TimeInterval = .hours(1)

    public let itemId: String
    public var lastSaved: Date = .now
    public var distance: CLLocationDistance
    public var speed: CLLocationSpeed
    public var classifiedActivityType: ActivityType?
    public var confirmedActivityType: ActivityType?
    public var uncertainActivityType = true
    public var id: String { itemId }

    public var activityType: ActivityType? { confirmedActivityType ?? classifiedActivityType }

    // MARK: - Init

    init(itemId: String, samples: [LocomotionSample]) {
        self.itemId = itemId
        let distance = Self.calculateDistance(from: samples)
        self.speed = Self.calculateSpeed(from: samples, distance: distance)
        self.distance = distance
        self.classifiedActivityType = Self.calculateModeActivityType(from: samples)
        self.confirmedActivityType = Self.calculateConfirmedActivityType(from: samples)
        
        // if we have a confirmed type, we can't be uncertain
        if confirmedActivityType != nil {
            uncertainActivityType = false
        }
    }

    // MARK: - Updating

    public mutating func update(from samples: [LocomotionSample]) async {
        self.distance = Self.calculateDistance(from: samples)
        self.speed = Self.calculateSpeed(from: samples, distance: distance)
        self.classifiedActivityType = Self.calculateModeActivityType(from: samples)
        self.confirmedActivityType = Self.calculateConfirmedActivityType(from: samples)

        // 1. uncertainActivityType must be false if we have confirmedActivityType
        // 2. uncertainActivityType must be true if we have no activity type
        if confirmedActivityType != nil {
            uncertainActivityType = false
        } else if classifiedActivityType == nil {
            uncertainActivityType = true
        }
    }

    /// The classified type alone, by the same rule as `update(from:)`, for a caller that has just
    /// written sample types and wants the row to agree in the same write (`classifySamples`, BIG-614).
    /// Distance, speed and the confirmed type stay `update(from:)`'s.
    mutating func updateClassifiedActivityType(from samples: [LocomotionSample]) {
        classifiedActivityType = Self.calculateModeActivityType(from: samples)
    }

    public mutating func updateUncertainty(from results: ClassifierResults) {
        // If we have a confirmed type, we can't be uncertain
        guard confirmedActivityType == nil else {
            uncertainActivityType = false
            return
        }
        
        // Only check classifier confidence for unconfirmed types
        uncertainActivityType = classifiedActivityType == nil || (results.bestMatch?.score ?? 0) < 0.75
    }

    private static func calculateDistance(from samples: [LocomotionSample]) -> CLLocationDistance {
        return samples.usableLocations().distance() ?? 0
    }

    private static func calculateSpeed(from samples: [LocomotionSample], distance: Double) -> CLLocationSpeed {
        if samples.count == 1, let first = samples.first {
            return first.location?.speed ?? 0

        }

        if samples.count >= 2, let first = samples.first, let last = samples.last {
            let duration = last.date - first.date
            return duration > 0 ? distance / duration : 0
        }

        return 0
    }

    private static func calculateModeActivityType(from samples: [LocomotionSample]) -> ActivityType? {
        let activityTypes = samples.compactMap { $0.activityType }
        let movingActivityTypes = activityTypes.filter(\.isMovingType)

        // prefer mode moving type
        if let movingMode = movingActivityTypes.mode() { return movingMode }

        // none moving: stationary takes a tie. `mode()` gives a tie to the lower raw value, which
        // among the non-moving types would be unknown or bogus (BIG-614 review, second look)
        guard let mode = activityTypes.mode() else { return nil }
        if mode != .stationary {
            let modeCount = activityTypes.count(where: { $0 == mode })
            if activityTypes.count(where: { $0 == .stationary }) == modeCount { return .stationary }
        }
        return mode
    }

    private static func calculateConfirmedActivityType(from samples: [LocomotionSample]) -> ActivityType? {
        let confirmedTypes = samples.compactMap { $0.confirmedActivityType }
        if confirmedTypes.isEmpty { return nil }

        let typeCount = confirmedTypes.reduce(into: [:]) { counts, type in
            counts[type, default: 0] += 1
        }

        if let (majorityType, count) = typeCount.max(by: { $0.value < $1.value }),
           Double(count) / Double(samples.count) > 0.5 {
            return majorityType
        }

        return nil
    }

    // MARK: - Columns

    public enum Columns {
        public static let itemId = Column(CodingKeys.itemId)
        public static let lastSaved = Column(CodingKeys.lastSaved)
        public static let distance = Column(CodingKeys.distance)
        public static let speed = Column(CodingKeys.speed)
        public static let classifiedActivityType = Column(CodingKeys.classifiedActivityType)
        public static let confirmedActivityType = Column(CodingKeys.confirmedActivityType)
        public static let uncertainActivityType = Column(CodingKeys.uncertainActivityType)
    }

}
