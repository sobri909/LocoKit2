//
//  TimelineItemVisit.swift
//  
//
//  Created by Matt Greenfield on 16/3/24.
//

import Foundation
import CoreLocation
import GRDB

public struct TimelineItemVisit: FetchableRecord, PersistableRecord, Identifiable, Codable, Hashable, Sendable {


    public static let minimumKeeperDuration: TimeInterval = .minutes(2)
    public static let minimumValidDuration: TimeInterval = 10

    public static let minRadius: CLLocationDistance = 10
    public static let maxRadius: CLLocationDistance = 150

    public let itemId: String
    public var lastSaved: Date = .now
    public var latitude: CLLocationDegrees?  // nullable
    public var longitude: CLLocationDegrees?  // nullable
    public var radiusMean: CLLocationDistance
    public var radiusSD: CLLocationDistance

    public var placeId: String?
    public var confirmedPlace = false
    public var uncertainPlace = true

    public var customTitle: String?
    public var streetAddress: String?
    public var locality: String?
    public var countryCode: String?

    public static let place = belongsTo(Place.self, using: ForeignKey(["placeId"]))

    public var id: String { itemId }

    public var center: CLLocationCoordinate2D? {  // optional
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public var radius: Radius {
        Radius(mean: radiusMean, sd: radiusSD)
    }

    // MARK: - Init

    /// BIG-828: never fails. This returned nil for samples with no usable coordinate (bogus ones, or
    /// ones with no fix), and every creator then inserted the base and skipped the visit row, leaving
    /// an item that says visit with no visit half: 1,138 live ones in one real database, and a
    /// fatalError when merge scoring met one. Such a visit now gets its row with no centre, the "not
    /// yet calculated" state the schema has allowed since BIG-218; `update(from:)` fills the centre
    /// in when its samples can give one.
    init(itemId: String, samples: [LocomotionSample]) {
        self.itemId = itemId

        guard let coordinate = samples.weightedCenter() else {
            self.latitude = nil
            self.longitude = nil
            self.radiusMean = Self.minRadius
            self.radiusSD = 0
            return
        }

        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude

        let center = CLLocation(coordinate: coordinate)
        let radius = Self.calculateBoundedRadius(of: samples, from: center)

        self.radiusMean = radius.mean
        self.radiusSD = radius.sd
    }
    
    // direct initialiser for imports and other special cases
    public init(
        itemId: String,
        latitude: CLLocationDegrees?,
        longitude: CLLocationDegrees?,
        radiusMean: CLLocationDistance,
        radiusSD: CLLocationDistance
    ) {
        self.itemId = itemId
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMean = radiusMean
        self.radiusSD = radiusSD
    }

    // MARK: - Comparisons etc

    public func overlaps(_ otherVisit: TimelineItemVisit) -> Bool {
        guard let dist = distance(from: otherVisit) else { return false }
        return dist < 0
    }

    public func distance(from otherVisit: TimelineItemVisit) -> CLLocationDistance? {
        guard let thisCenter = center, let otherCenter = otherVisit.center else { return nil }
        return thisCenter.location.distance(from: otherCenter.location) - radius.with1sd - otherVisit.radius.with1sd
    }

    public func distance(from otherItem: TimelineItem) throws -> CLLocationDistance? {
        if otherItem.isVisit, let otherVisit = otherItem.visit {
            return distance(from: otherVisit)
        }

        if otherItem.isTrip, let thisCenter = center, let otherEdge = try otherItem.edgeSample(withOtherItemId: self.id)?.location, otherEdge.coordinate.isUsable {
            return thisCenter.location.distance(from: otherEdge) - radius.with1sd
        }
        
        return nil
    }

    public func contains(_ location: CLLocation, sd: Double) -> Bool {
        guard let center else { return false }
        let testRadius = radius.withSD(sd).clamped(min: Self.minRadius, max: Self.maxRadius)
        return location.distance(from: center.location) <= testRadius
    }

    // MARK: - Place

    /// What `assignPlace(_:confirm:uncertain:)` did (BIG-1132).
    public enum PlaceAssignment: Sendable, Equatable {
        /// The row was written. `previousPlaceId` is the place the row held before the write.
        case written(previousPlaceId: String?)
        /// Unconfirmed only: the row already had this place with this uncertainty, so nothing was
        /// written, marked stale or processed.
        case unchanged
        /// Nothing was written, because the row is gone; or, unconfirmed only, because this copy is
        /// confirmed, or the row has since been confirmed, given a custom title or another place than
        /// this copy had.
        case refused
        /// The write threw; the error is logged.
        case failed
    }

    /// Assigns a place to this visit.
    ///
    /// Both branches decide on the row as stored, read again in the same transaction as the write, not
    /// on this copy (BIG-1132). A copy can be a second or more behind the database (a day list's: a
    /// one-second debounce, then a fetch).
    ///
    /// Confirming (`confirm: true`, the user's choice) writes the given place, confirmed and certain,
    /// over whatever the row holds, so a look that changed the row after the copy was taken neither
    /// leaves the row confirmed on a place the user never saw nor makes the write break the schema's
    /// uncertain-requires-unconfirmed check; the place the row held is the one marked stale as displaced.
    ///
    /// Unconfirmed (the auto-assigner's) writes nothing if the row has since been confirmed, given a
    /// custom title or another place than this copy had: a diff against a stale copy once wrote its pick
    /// over a place the user had just confirmed, or put a place beside a custom title they had just
    /// given. And when the row already has this place with this uncertainty, nothing is written, marked
    /// stale or processed, so a look that changes nothing costs nothing.
    ///
    /// A row that is gone is refused on either branch, with no write.
    @discardableResult
    public func assignPlace(_ place: Place, confirm: Bool = false, uncertain: Bool = false) async -> PlaceAssignment {
        // don't overwrite a confirmed assignment with an unconfirmed one
        if !confirm, confirmedPlace, placeId != nil { return .refused }

        let copyPlaceId = placeId

        do {
            let outcome = try await Database.pool.write { db -> PlaceAssignment in
                guard var row = try TimelineItemVisit.fetchOne(db, id: itemId) else { return .refused }
                let storedPlaceId = row.placeId

                if confirm {
                    try row.updateChanges(db) {
                        $0.placeId = place.id
                        $0.confirmedPlace = confirm
                        $0.setUncertainty(uncertain)
                        $0.customTitle = nil
                    }
                    return .written(previousPlaceId: storedPlaceId)
                }

                if row.confirmedPlace || row.customTitle != nil || storedPlaceId != copyPlaceId { return .refused }
                let changed = try row.updateChanges(db) {
                    $0.placeId = place.id
                    $0.confirmedPlace = confirm
                    $0.setUncertainty(uncertain)
                    $0.customTitle = nil
                }
                return changed ? .written(previousPlaceId: storedPlaceId) : .unchanged
            }

            guard case .written(let previousPlaceId) = outcome else { return outcome }

            Task {
                await place.markStale()

                // only update immediately if user-confirmed and visit count is low
                if confirm && place.visitCount < 30 {
                    // mirror markStale's db write into the local copy, so
                    // updateVisitStats' diff-based updateChanges sees the
                    // isStale clear as a real diff (BIG-669: a stale local
                    // snapshot omitted the clear, leaving the place flagged
                    // for a redundant background recompute)
                    var stalePlace = place
                    stalePlace.isStale = true
                    await stalePlace.updateVisitStats()
                }

                if let previousPlaceId {
                    do {
                        let previousPlace = try await Database.pool.read { try Place.fetchOne($0, id: previousPlaceId) }
                        if var previousPlace {
                            await previousPlace.markStale()

                            // same immediate update criteria for previous place
                            if confirm && previousPlace.visitCount < 30 {
                                // same BIG-669 mirror as above
                                previousPlace.isStale = true
                                await previousPlace.updateVisitStats()
                            }
                        }

                    } catch {
                        Log.error(error, subsystem: .database)
                    }
                }
            }

            // process timeline changes after place assignment
            await TimelineProcessor.processFrom(itemId: itemId)

            return outcome

        } catch {
            Log.error(error, subsystem: .database)
            return .failed
        }
    }

    public var hasConfirmedPlace: Bool { placeId != nil && confirmedPlace }

    public func hasSamePlaceAs(_ other: TimelineItemVisit) -> Bool {
        guard let placeId = self.placeId, let otherPlaceId = other.placeId else {
            return false
        }
        return placeId == otherPlaceId
    }
    
    // MARK: - Updating

    public mutating func update(from samples: [LocomotionSample]) async {
        guard let coordinate = samples.weightedCenter() else {
            return
        }

        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude

        let radius = Self.calculateBoundedRadius(of: samples, from: coordinate.location)

        self.radiusMean = radius.mean
        self.radiusSD = radius.sd
    }

    static func calculateBoundedRadius(of samples: [LocomotionSample], from center: CLLocation) -> Radius {
        let radius = samples.weightedRadius(from: center)
        let boundedMean = min(max(radius.mean, Self.minRadius), Self.maxRadius)
        let boundedSD = min(radius.sd, Self.maxRadius)
        return Radius(mean: boundedMean, sd: boundedSD)
    }

    public mutating func setUncertainty(_ uncertain: Bool) {
        if uncertain {
            // Can only be uncertain if not confirmed
            uncertainPlace = confirmedPlace ? false : uncertain
        } else {
            // Can only be certain if have a place
            uncertainPlace = placeId == nil ? true : uncertain
        }
    }

    /// Clear the place association, leaving the visit placeless and uncertain.
    /// Keeps the schema invariants consistent: a placeless visit can't be confirmed,
    /// and must be uncertain (TimelineItemVisit CHECK constraints).
    public mutating func clearPlace() {
        placeId = nil
        confirmedPlace = false
        uncertainPlace = true
    }
    
    public mutating func copyMetadata(from otherVisit: TimelineItemVisit) {
        placeId = otherVisit.placeId
        confirmedPlace = otherVisit.confirmedPlace
        setUncertainty(otherVisit.uncertainPlace)
        customTitle = otherVisit.customTitle
        streetAddress = otherVisit.streetAddress
        locality = otherVisit.locality
        countryCode = otherVisit.countryCode
    }

    // MARK: - Columns

    public enum Columns {
        public static let itemId = Column(CodingKeys.itemId)
        public static let lastSaved = Column(CodingKeys.lastSaved)
        public static let latitude = Column(CodingKeys.latitude)
        public static let longitude = Column(CodingKeys.longitude)
        public static let radiusMean = Column(CodingKeys.radiusMean)
        public static let radiusSD = Column(CodingKeys.radiusSD)
        public static let placeId = Column(CodingKeys.placeId)
        public static let confirmedPlace = Column(CodingKeys.confirmedPlace)
        public static let uncertainPlace = Column(CodingKeys.uncertainPlace)
        public static let customTitle = Column(CodingKeys.customTitle)
        public static let streetAddress = Column(CodingKeys.streetAddress)
        public static let locality = Column(CodingKeys.locality)
        public static let countryCode = Column(CodingKeys.countryCode)
    }

}
