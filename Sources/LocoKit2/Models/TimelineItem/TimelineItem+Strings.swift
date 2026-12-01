//
//  TimelineItem+Strings.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 23/12/2024.
//

import Foundation

extension TimelineItem {

    public var typeString: String {
        get throws {
            if try isDataGap { return "datagap" }
            if try isNolo    { return "nolo" }
            if isVisit       { return "visit" }
            return "trip"
        }
    }

    /// A descriptive title for the timeline item.
    /// - Returns: The item's title string.
    /// - Note: Returns "Error" if samples are required but not loaded (trips only).
    ///   For lightweight contexts that deliberately don't load samples (e.g. widgets),
    ///   use `sampleFreeTitle`.
    public var title: String { resolveTitle(requireSamplesForTrips: true) }

    /// A display title that never requires samples. Unlike `title`, a sample-free trip
    /// degrades to its (denormalised) `activityType` / "Transport" rather than returning
    /// "Error". It cannot distinguish a data gap (that needs samples), so a sample-free
    /// data-gap item renders as "Transport" — safe for items known not to be data gaps,
    /// e.g. the live current item, which by construction never is one.
    public var sampleFreeTitle: String { resolveTitle(requireSamplesForTrips: false) }

    private func resolveTitle(requireSamplesForTrips: Bool) -> String {
        // visits with customTitle or place don't need samples
        if isVisit {
            if let visit, let customTitle = visit.customTitle {
                return customTitle
            }
            if let place {
                return place.name
            }
            // BIG-495: fall back to streetAddress (from reverse geocode) before generic
            // labels. Migrated visits from old app carry streetAddress; new-app visits
            // will once BIG-455 lands. Lets unconfirmed visits show meaningful text
            // instead of "Unknown Place" when location info is available.
            if let visit, let streetAddress = visit.streetAddress {
                return streetAddress
            }
            // no place - need samples for isWorthKeeping distinction
            // but if samples aren't loaded, return generic title instead of error
            guard let samples, !samples.isEmpty else {
                return String(localized: "Visit", bundle: .module)
            }
            do {
                if try isWorthKeeping {
                    return String(localized: "Unknown Place", bundle: .module)
                }
                return String(localized: "Brief Stop", bundle: .module)

            } catch {
                Log.error(error, subsystem: .timeline)
                return String(localized: "Visit", bundle: .module)
            }
        }

        // trips need isDataGap, which is answered from loaded samples or, without them,
        // from the stored column (BIG-1062). Strict `title` lets it throw (→ "Error")
        // where neither exists — error is information (BIG-228); before the column that
        // was every sample-free trip, now only a row whose value nothing has computed.
        // sampleFreeTitle still skips the gate, since its callers deliberately omit
        // samples (and the current item is never a data gap).
        do {
            if requireSamplesForTrips || samples != nil {
                if try isDataGap {
                    return String(localized: "Data Gap", bundle: .module)
                }
            }

            if let trip, let activityType = trip.activityType {
                return activityType.displayName.capitalized
            }

            return String(localized: "Transport", bundle: .module)

        } catch {
            Log.error(error, subsystem: .timeline)
            return String(localized: "Error", bundle: .module)
        }
    }

    public var description: String {
        get throws {
            String(format: "%@ %@", try keepnessString, try typeString)
        }
    }

    public func startString(
        dateStyle: DateFormatter.Style = .none,
        timeStyle: DateFormatter.Style = .short,
        relative: Bool = false,
        format: String? = nil) -> String?
    {
        guard let startDate = dateRange?.start else { return nil }
        return Self.dateString(
            for: startDate,
            timeZone: startTimeZone ?? TimeZone.current,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            relative: relative,
            format: format
        )
    }

    public func endString(
        dateStyle: DateFormatter.Style = .none,
        timeStyle: DateFormatter.Style = .short,
        relative: Bool = false,
        format: String? = nil) -> String?
    {
        guard let endDate = dateRange?.end else { return nil }
        return Self.dateString(
            for: endDate,
            timeZone: endTimeZone ?? TimeZone.current,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            relative: relative
        )
    }

    public static func dateString(
        for date: Date,
        timeZone: TimeZone? = nil,
        dateStyle: DateFormatter.Style = .none,
        timeStyle: DateFormatter.Style = .short,
        relative: Bool = false,
        format: String? = nil) -> String?
    {
        dateFormatter.timeZone = timeZone ?? .current
        dateFormatter.doesRelativeDateFormatting = relative
        dateFormatter.dateStyle = dateStyle
        dateFormatter.timeStyle = timeStyle
        
        if let format {
            let oldFormat = dateFormatter.dateFormat
            dateFormatter.dateFormat = format
            let result = dateFormatter.string(from: date)
            dateFormatter.dateFormat = oldFormat
            return result

        } else {
            return dateFormatter.string(from: date)
        }
    }

    static let dateFormatter = DateFormatter()

}
