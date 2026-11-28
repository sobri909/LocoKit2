//
//  RawFixJumpCheck.swift
//  LocoKit2
//
//  Created by Claude on 2026-11-25
//

import Foundation
import CoreLocation

/// BIG-1032: an instrument, not a filter. Names a pair of consecutive accepted raw fixes that no
/// vehicle could have connected in the time between them while both claim good accuracy. The intake
/// logs one line per such pair and handles the fix exactly as before.
///
/// Why: BIG-1029's drive was stored with runs of positions tens of kilometres off the route, every
/// one with hAcc under 25 m, and the bundle could not say what the phone had delivered. A per-pair
/// check gives exactly one line at each switch (into a far run, and back out): consecutive fixes
/// inside a run are near each other, so no line per fix inside it.
///
/// The thresholds start from the ticket's candidates and are meant to fire almost never: an airliner's
/// ground speed in a jet stream can pass 1,000 km/h (the records are near 1,290 km/h), so the speed
/// bound sits at 1,500 km/h, which still catches BIG-1029's switches (thousands of m/s); the distance
/// floor keeps two fixes milliseconds apart from tripping on their own jitter; a negative accuracy is
/// Core Location's "invalid" and never trips. The intake caps the line to one a minute, carrying the
/// count of pairs it did not describe (an interleaved stream at 1 Hz fires on most fixes). Nothing
/// here reads or writes state, so it is safe from any actor.
enum RawFixJumpCheck {

    /// Implied speed above which a pair is implausible: 1,500 km/h.
    static let maxPlausibleSpeed: CLLocationSpeed = 1_500_000.0 / 3600.0

    /// The intake writes at most one line per this interval; pairs inside it are counted on the next line.
    static let minimumLogInterval: TimeInterval = 60

    /// Both fixes must claim horizontal accuracy under this to count as "good accuracy".
    static let goodAccuracy: CLLocationAccuracy = 100

    /// The pair must be at least this far apart to be considered at all.
    static let minimumDistance: CLLocationDistance = 500

    struct Report: Sendable {
        let distance: CLLocationDistance
        let interval: TimeInterval
        var impliedSpeed: CLLocationSpeed { distance / interval }
    }

    /// nil when the pair is plausible, out of order, too close together, or either fix's accuracy is
    /// not good.
    static func report(previous: CLLocation, current: CLLocation) -> Report? {
        guard previous.horizontalAccuracy >= 0, current.horizontalAccuracy >= 0 else { return nil }
        guard previous.horizontalAccuracy < goodAccuracy, current.horizontalAccuracy < goodAccuracy else { return nil }
        let interval = current.timestamp.timeIntervalSince(previous.timestamp)
        guard interval > 0 else { return nil }
        let distance = current.distance(from: previous)
        guard distance >= minimumDistance else { return nil }
        guard distance / interval > maxPlausibleSpeed else { return nil }
        return Report(distance: distance, interval: interval)
    }

    /// The log line for a report. Carries no coordinates: each fix's timestamp, claimed horizontal
    /// accuracy, reported speed and course, and its age at delivery (delivered − timestamp) where the
    /// delivery time is known; then the distance and the implied speed.
    ///
    /// BIG-1044: a fix whose longitude is exactly 0 ends its description with `ZERO-LONGITUDE`, and one
    /// whose latitude is exactly 0 with `ZERO-LATITUDE`. A word, not a value. BIG-1029's far points
    /// all step toward longitude zero, which fits a delivered fix with a right latitude and a zero
    /// longitude. The Kalman refuses only 0,0 and invalid coordinates, and the intake refuses neither
    /// before this check, so a 0,0 fix reaches here too and carries both markers.
    ///
    /// A pair with a marked fix prints its distance and implied speed to one significant figure. One
    /// end of such a pair sits on the equator or the prime meridian, so an exact distance would give
    /// the other fix's latitude (or its longitude along its own latitude) to about 100 m: a coordinate
    /// by another name. One figure still says how large the jump was. A pair with no marked fix prints
    /// exactly what it did before.
    static func logLine(_ report: Report, previous: CLLocation, current: CLLocation,
                               previousDeliveredAt: Date?, currentDeliveredAt: Date) -> String {
        let distance: String
        let speed: String
        if hasZeroCoordinate(previous) || hasZeroCoordinate(current) {
            distance = "about " + (report.distance >= 1000
                ? String(format: "%.0f km", oneSignificantFigure(report.distance / 1000))
                : String(format: "%.0f m", oneSignificantFigure(report.distance)))
            speed = String(format: "about %.0f m/s (about %.0f km/h)", oneSignificantFigure(report.impliedSpeed),
                           oneSignificantFigure(report.impliedSpeed * 3.6))
        } else {
            distance = report.distance >= 1000
                ? String(format: "%.1f km", report.distance / 1000)
                : String(format: "%.0f m", report.distance)
            speed = String(format: "%.0f m/s (%.0f km/h)", report.impliedSpeed, report.impliedSpeed * 3.6)
        }
        return "Implausible jump between accepted raws (BIG-1032): \(distance) in "
            + String(format: "%.1f s", report.interval) + ", implied \(speed); "
            + "prev " + describe(previous, deliveredAt: previousDeliveredAt) + "; "
            + "cur " + describe(current, deliveredAt: currentDeliveredAt)
    }

    /// BIG-1044: true when either part of the fix's coordinate is exactly zero (the markers in `logLine`).
    /// `== 0` is also true of −0.0.
    static func hasZeroCoordinate(_ location: CLLocation) -> Bool {
        location.coordinate.latitude == 0 || location.coordinate.longitude == 0
    }

    /// `value` rounded to one significant figure (10,758 → 10,000; 840 → 800; 96 → 100). Positive
    /// finite values only, which is all a fired report has; anything else is returned as it came.
    static func oneSignificantFigure(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return value }
        let magnitude = pow(10, floor(log10(value)))
        return (value / magnitude).rounded() * magnitude
    }

    /// What the intake appends to a line for the pairs it counted and did not describe since the
    /// previous line (the one-a-minute cap). Empty when there were none. BIG-1044: a counted pair in
    /// which either fix had a zero coordinate would lose its marker with its description, so those
    /// are counted beside the total. It counts pairs, not fixes: one zero fix is usually two pairs, the
    /// way in and the way out. With none of them the suffix is BIG-1032's, unchanged.
    static func suppressedSuffix(pairs: Int, withZeroCoordinate: Int) -> String {
        guard pairs > 0 else { return "" }
        var suffix = "; +\(pairs) more such pair(s) since the previous line"
        if withZeroCoordinate > 0 {
            suffix += ", \(withZeroCoordinate) with a ZERO-LATITUDE or ZERO-LONGITUDE fix"
        }
        return suffix
    }

    private static func describe(_ location: CLLocation, deliveredAt: Date?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = formatter.string(from: location.timestamp)
        let hAcc = String(format: "%.0fm", location.horizontalAccuracy)
        let speed = location.speed < 0 ? "n/a" : String(format: "%.1fm/s", location.speed)
        let course = location.course < 0 ? "n/a" : String(format: "%.0f°", location.course)
        let age = deliveredAt.map { String(format: "%.1fs", $0.timeIntervalSince(location.timestamp)) } ?? "n/a"
        var description = "\(stamp) hAcc \(hAcc) speed \(speed) course \(course) age \(age)"
        // BIG-1044: the marker says only that this fix's value was exactly zero (true of −0.0 as well).
        if location.coordinate.latitude == 0 { description += " ZERO-LATITUDE" }
        if location.coordinate.longitude == 0 { description += " ZERO-LONGITUDE" }
        return description
    }
}
