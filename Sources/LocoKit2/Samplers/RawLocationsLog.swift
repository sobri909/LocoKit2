//
//  RawLocationsLog.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-09
//

import Foundation
import CoreLocation
import CryptoKit

/// BIG-434: the raw locations CSV as a replay input. While `LocomotionManager.recordRawLocations`
/// is on, each fix that reaches `add(location:deliveredAt:)` is handed here to be appended as one
/// line, ahead of that function's state gate. A row holds the fix as Core Location gave it, the
/// recording state the gate read for it (so a replay can refuse the fixes the recorder refused), and
/// the time the delegate received the fix's batch, which is `add`'s other input.
///
/// Rows are in the order the gate ran. That is not always delivery order: the delegate hands each
/// batch to a detached task of its own, which comes to the main actor once a fix, so two batches
/// alive at once can interleave. Nothing in a row marks that, and `add` sets `lastRawLocation` only
/// at its end, after it has awaited, so through such an overlap a replay that calls `add` once a
/// row, one after another, can compare a fix with a different last raw than the live run did.
///
/// Every number is written with `Double.description`, which reads back to the same `Double` for
/// every finite value and the infinities (a NaN reads back as a NaN, without its payload). Both
/// times are in seconds since the reference date (2001-01-01T00:00:00Z), which is what a `Date`
/// stores: adding the 1970 offset rounds the last bit away for about half of today's dates, and a
/// replay needs the same `Date` and not one beside it. The format before this one rounded the time
/// to a millisecond and accuracies to 0.1 m, so a replay saw other intervals and accuracies than
/// the recorder did, and two fixes inside one millisecond read back as a tie, which the
/// out-of-order guard drops.
///
/// The files: one a UTC day, in `Documents/RawLocations/`, named for the day
/// (`raw-locations-2026-12-09.csv`). The day is the clock's when the row is written, not the fix's
/// own, so a fix delivered late cannot write into an earlier day's file, and every file but the
/// current day's is closed: nothing appends to it again (a clock set back is the one exception).
/// UTC and not the phone's day, so that a name means the same on every phone and no change of time
/// zone can reopen a closed day. The folder is left out of device backups, so a phone set up from
/// another's backup does not arrive holding the other's files.
///
/// One format a file. A file that does not begin with this build's header (another build's
/// columns) is set aside whole under a dated name in the same folder and a new one is started;
/// nothing is deleted for that. A row cut short (a kill, a write that failed part way) is ended
/// with a line break at the next open, so it stays a short row and does not join the row after it.
/// A file removed while the log holds it open is started again at the next fix. A failed open or
/// write is logged once and tried again a minute later; the fixes in between are not in the file,
/// and nothing in the file marks the hole. Nothing here throws into the recording path.
///
/// A file is not opened while the phone has under 2 GB really free (purgeable space not counted):
/// that is a failed open like any other, tried again a minute later, so raws stop before a full
/// disk can reach the database and start again by themselves. It is read at an open, not at each
/// fix, so a day's file already open is written to its end.
///
/// The drift context (`drift-contexts-<day>.csv`, the same rules): what `applyDriftInflation`
/// reads for a fix that a row does not hold. It is handed a place's drift profile and centre, or
/// none, and both change as the place is learned, so they cannot be read back from a later
/// database. (The rest of `add` reads more that no file here holds: the wall clock, the current
/// item, the app group.) A line is written each time the context used for an accepted fix differs
/// from the last one written, the first one of each day's file and "none" included, keyed by that
/// fix's time as its row has it. A fix refused at the gate, dropped by the order guard or taken by
/// the underground regime consults no context and writes nothing here. Limits: through an overlap
/// of two batches the fix a line is keyed by may not be the first row it applied to; the standing
/// context is written again when the rows file is started again, not when only this file is; and
/// a line whose write fails is written at a later fix and keyed by that one, so a replay applies
/// the older context to the fixes between, with nothing marking it.
///
/// Removal: nothing here deletes a file except on a receipt. The pull tool on the laptop
/// (`tools/pull-raw-locations` in ArcFamily) copies the closed files off the phone, checks its
/// copies, and then puts `pulled.csv` in the folder: a name, a size and a SHA-256 for each file it
/// holds. When the rows file is opened (the first fix after a launch, and each day's first), every
/// file named there is deleted if it is not one of the current day's two, was last written more
/// than ten minutes ago, and its own bytes have that size and that hash. Anything else stays
/// where it is.
@MainActor
final class RawLocationsLog {

    static let shared = RawLocationsLog(folderURL: documentsFolderURL)

    nonisolated static let folderName = "RawLocations"
    nonisolated static let rowsStem = "raw-locations"
    nonisolated static let contextsStem = "drift-contexts"
    nonisolated static let receiptFileName = "pulled.csv"

    /// A file written this recently is not deleted, whatever the receipt says.
    nonisolated static let recentlyWrittenInterval: TimeInterval = 600

    /// With less than this really free on the phone, no file is opened.
    nonisolated static let minimumFreeCapacity: Int64 = 2_000_000_000

    nonisolated static let header = "timestampSince2001,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor,recordingState,deliveredAtSince2001"

    nonisolated static let contextsHeader = "fixTimestampSince2001,placeId,centroidLat,centroidLon,profileId,profileLastSavedSince2001,excursionSampleCount,maxObservedDrift,meanDriftDistance,directionCounts,directionMagnitudes,typicalSpeedMin,typicalSpeedMax,typicalHAccMin,typicalHAccMax,typicalVAccDuringDrift,courseAvailability"

    let folderURL: URL
    private let rows: DailyFile
    private let contexts: DailyFile

    /// The clock a line's file is chosen by.
    var now: @MainActor () -> Date = { Date() }

    /// What runs when the rows file is opened: the removal of pulled files, off the main actor,
    /// since it hashes whole files.
    var onRowsFileOpened: @MainActor (_ folderURL: URL) -> Void = { folderURL in
        Task.detached(priority: .background) {
            RawLocationsLog.removePulledFiles(in: folderURL)
        }
    }

    /// How long after a failed open or write before the next try.
    var retryInterval: TimeInterval = 60 {
        didSet {
            rows.retryInterval = retryInterval
            contexts.retryInterval = retryInterval
        }
    }

    /// The bytes really free on the volume that holds `folderURL`, or nil when that cannot be read.
    var freeCapacity: @MainActor (_ folderURL: URL) -> Int64? = DailyFile.volumeFreeCapacity {
        didSet {
            rows.freeCapacity = freeCapacity
            contexts.freeCapacity = freeCapacity
        }
    }

    /// The context last written to the contexts file and the day it was written in; nil when the
    /// next accepted fix must write its own, whatever it is.
    private var lastContextWritten: (day: Int, key: ContextKey?)?

    init(folderURL: URL) {
        self.folderURL = folderURL
        self.rows = DailyFile(folderURL: folderURL, stem: Self.rowsStem, header: Self.header)
        self.contexts = DailyFile(folderURL: folderURL, stem: Self.contextsStem, header: Self.contextsHeader)
    }

    private static var documentsFolderURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent(folderName)
    }

    // MARK: - Rows

    func append(_ location: CLLocation, recordingState: RecordingState, deliveredAt: Date) {
        let line = Self.line(for: location, recordingState: recordingState, deliveredAt: deliveredAt)
        if rows.append(line, at: now()) == .writtenToOpenedFile {
            lastContextWritten = nil
            onRowsFileOpened(folderURL)
        }
    }

    /// One row, without its line ending. `floor` is empty when Core Location gave none;
    /// `recordingState` is the state's raw value, as the samples table stores it.
    nonisolated static func line(for location: CLLocation, recordingState: RecordingState, deliveredAt: Date) -> String {
        let fields: [String] = [
            location.timestamp.timeIntervalSinceReferenceDate.description,
            location.coordinate.latitude.description,
            location.coordinate.longitude.description,
            location.horizontalAccuracy.description,
            location.verticalAccuracy.description,
            location.altitude.description,
            location.speed.description,
            location.speedAccuracy.description,
            location.course.description,
            location.courseAccuracy.description,
            location.floor.map { String($0.level) } ?? "",
            String(recordingState.rawValue),
            deliveredAt.timeIntervalSinceReferenceDate.description
        ]
        return fields.joined(separator: ",")
    }

    // MARK: - Drift contexts

    /// What `DriftProfile.inflate` and the context's own expiry read; the item id is left out.
    private struct ContextKey: Equatable {
        let placeId: String
        let latitude: Double
        let longitude: Double
        let profile: DriftProfile
    }

    /// Called with the context `applyDriftInflation` is about to use for `location`, or nil for none.
    func noteDriftContext(_ context: TimelineRecorder.DriftContext?, usedFor location: CLLocation) {
        let now = now()
        let day = DailyFile.day(of: now)
        let key = context.map {
            ContextKey(placeId: $0.placeId, latitude: $0.centroid.coordinate.latitude,
                       longitude: $0.centroid.coordinate.longitude, profile: $0.profile)
        }
        if let lastContextWritten, lastContextWritten.day == day, lastContextWritten.key == key { return }

        let line = Self.contextLine(for: context, fixTimestamp: location.timestamp)
        if contexts.append(line, at: now) != .notWritten {
            lastContextWritten = (day, key)
        }
    }

    /// One line of the contexts file, without its line ending. With no context, the fix's time and
    /// sixteen empty fields. The two direction arrays are eight numbers each, separated by spaces.
    nonisolated static func contextLine(for context: TimelineRecorder.DriftContext?, fixTimestamp: Date) -> String {
        let key = fixTimestamp.timeIntervalSinceReferenceDate.description
        guard let context else { return key + String(repeating: ",", count: 16) }

        let profile = context.profile
        let fields: [String] = [
            key,
            context.placeId,
            context.centroid.coordinate.latitude.description,
            context.centroid.coordinate.longitude.description,
            profile.id,
            profile.lastSaved.timeIntervalSinceReferenceDate.description,
            String(profile.excursionSampleCount),
            profile.maxObservedDrift.description,
            profile.meanDriftDistance.description,
            profile.directionCounts.map { String($0) }.joined(separator: " "),
            profile.directionMagnitudes.map { $0.description }.joined(separator: " "),
            profile.typicalSpeedMin.description,
            profile.typicalSpeedMax.description,
            profile.typicalHAccMin.description,
            profile.typicalHAccMax.description,
            profile.typicalVAccDuringDrift?.description ?? "",
            profile.courseAvailability.description
        ]
        return fields.joined(separator: ",")
    }

    // MARK: - Removing pulled files

    /// Deletes the files the receipt proves the laptop holds: named in `pulled.csv`, not one of the
    /// current day's two, not written in the last ten minutes (a closed file is not; one being
    /// written through a clock set back would be), and with that size and SHA-256 on disk now.
    /// Reads and deletes nothing else.
    nonisolated static func removePulledFiles(in folderURL: URL, now: Date = Date()) {
        let fileManager = FileManager.default
        let receiptURL = folderURL.appendingPathComponent(receiptFileName)
        guard let receipt = try? String(contentsOf: receiptURL, encoding: .utf8) else { return }

        let day = DailyFile.day(of: now)
        let currentNames: Set<String> = [DailyFile.fileName(stem: rowsStem, day: day),
                                         DailyFile.fileName(stem: contextsStem, day: day)]

        for receiptLine in receipt.split(whereSeparator: \.isNewline) {
            let fields = receiptLine.split(separator: ",", omittingEmptySubsequences: false).map(String.init)

            // the receipt's own header line has no number in its second field
            guard fields.count == 3, let bytes = UInt64(fields[1]) else { continue }
            let name = fields[0]
            let hash = fields[2].lowercased()

            guard name.hasPrefix(rowsStem + "-") || name.hasPrefix(contextsStem + "-"),
                  name.hasSuffix(".csv"), !name.contains("/"), !currentNames.contains(name) else { continue }

            let fileURL = folderURL.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path) else { continue }

            guard let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > recentlyWrittenInterval else { continue }

            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.uint64Value == bytes,
                  sha256(of: fileURL) == hash else {
                Log.info("RawLocationsLog: \(name) is not the file the receipt names (its size or hash differs); kept (BIG-434)", subsystem: .locomotion)
                continue
            }

            do {
                try fileManager.removeItem(at: fileURL)
                Log.info("RawLocationsLog: removed \(name) (\(bytes) bytes), which the receipt says has been pulled (BIG-434)", subsystem: .locomotion)
            } catch {
                Log.error("RawLocationsLog: could not remove \(name): \(error.localizedDescription) (BIG-434)", subsystem: .locomotion)
            }
        }
    }

    /// The file's SHA-256 in lower-case hex; nil when it cannot be read.
    nonisolated static func sha256(of fileURL: URL) -> String? {
        guard let reader = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? reader.close() }

        var hasher = SHA256()
        do {
            while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - DailyFile

    /// One append-only CSV file a UTC day in a folder, named `<stem>-<yyyy-mm-dd>.csv`.
    @MainActor
    final class DailyFile {

        enum Outcome {
            case notWritten
            case written
            /// Written, and the file was opened for it: a launch's first line, a day's first, or a
            /// file started again after a removal or a failure.
            case writtenToOpenedFile
        }

        private let folderURL: URL
        private let stem: String
        private let header: String

        private var handle: FileHandle?
        private var openDay: Int?

        /// `ProcessInfo.systemUptime` at the last failed open or write; nil while writes are landing.
        private var lastFailureUptime: TimeInterval?

        var retryInterval: TimeInterval = 60

        var freeCapacity: @MainActor (_ folderURL: URL) -> Int64? = DailyFile.volumeFreeCapacity

        /// Free bytes not counting what iOS calls purgeable, which it does not reliably purge when
        /// a write needs the room. Read from the folder's parent, since the folder may not exist yet.
        static func volumeFreeCapacity(_ folderURL: URL) -> Int64? {
            let values = try? folderURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return values?.volumeAvailableCapacity.map { Int64($0) }
        }

        init(folderURL: URL, stem: String, header: String) {
            self.folderURL = folderURL
            self.stem = stem
            self.header = header
        }

        /// Whole days since 1970-01-01T00:00:00Z.
        nonisolated static func day(of date: Date) -> Int {
            Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
        }

        nonisolated static func dayString(_ day: Int) -> String {
            Date(timeIntervalSince1970: TimeInterval(day) * 86_400).formatted(.iso8601.year().month().day())
        }

        nonisolated static func fileName(stem: String, day: Int) -> String {
            "\(stem)-\(dayString(day)).csv"
        }

        func append(_ line: String, at now: Date) -> Outcome {
            if let lastFailureUptime, ProcessInfo.processInfo.systemUptime - lastFailureUptime < retryInterval { return .notWritten }
            do {
                let day = Self.day(of: now)
                if let open = handle {
                    if openDay != day {
                        try? open.close()
                        handle = nil

                    } else if Self.fileWasRemoved(open) {
                        try? open.close()
                        handle = nil
                        Log.info("RawLocationsLog: \(Self.fileName(stem: stem, day: day)) was removed; starting it again (BIG-434)", subsystem: .locomotion)
                    }
                }

                var opened = false
                if handle == nil {
                    handle = try openForAppending(day: day)
                    openDay = day
                    opened = true
                }
                try handle?.write(contentsOf: Data((line + "\n").utf8))

                if lastFailureUptime != nil {
                    lastFailureUptime = nil
                    Log.info("RawLocationsLog: writing \(stem) again (BIG-434)", subsystem: .locomotion)
                }
                return opened ? .writtenToOpenedFile : .written

            } catch {
                try? handle?.close()
                handle = nil
                openDay = nil
                if lastFailureUptime == nil {
                    Log.error("RawLocationsLog: \(error.localizedDescription). \(stem) is not being written; trying again every \(Int(retryInterval)) s (BIG-434)", subsystem: .locomotion)
                }
                lastFailureUptime = ProcessInfo.processInfo.systemUptime
                return .notWritten
            }
        }

        /// True when the open file has no name left in the file system: a write to it would succeed and be lost.
        private static func fileWasRemoved(_ handle: FileHandle) -> Bool {
            var info = stat()
            return fstat(handle.fileDescriptor, &info) == 0 && info.st_nlink == 0
        }

        private func openForAppending(day: Int) throws -> FileHandle {
            let fileManager = FileManager.default
            let fileURL = folderURL.appendingPathComponent(Self.fileName(stem: stem, day: day))
            let headerLine = Data((header + "\n").utf8)
            var needsHeader = true
            var needsLineEnding = false

            if let free = freeCapacity(folderURL), free < RawLocationsLog.minimumFreeCapacity {
                throw CocoaError(.fileWriteOutOfSpace)
            }

            if !fileManager.fileExists(atPath: folderURL.path) {
                try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
            }

            // at every open, not only when the folder is made here: the pull tool's receipt can make it first
            var folder = folderURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)

            if fileManager.fileExists(atPath: fileURL.path) {
                let reader = try FileHandle(forReadingFrom: fileURL)
                let size = try reader.seekToEnd()
                var beginsWithHeader = false
                if size > 0 {
                    try reader.seek(toOffset: 0)
                    beginsWithHeader = try reader.read(upToCount: headerLine.count) == headerLine
                    if beginsWithHeader {
                        try reader.seek(toOffset: size - 1)
                        needsLineEnding = try reader.read(upToCount: 1) != Data("\n".utf8)
                    }
                }
                try reader.close()

                if beginsWithHeader {
                    needsHeader = false

                } else if size > 0 {
                    let aside = folderURL.appendingPathComponent("\(stem)-\(Self.dayString(day))-before-\(Int(Date().timeIntervalSince1970)).csv")
                    try fileManager.moveItem(at: fileURL, to: aside)
                    Log.info("RawLocationsLog: \(fileURL.lastPathComponent) does not begin with this build's header; set aside as \(aside.lastPathComponent) (BIG-434)", subsystem: .locomotion)
                }
            }

            if !fileManager.fileExists(atPath: fileURL.path) {
                guard fileManager.createFile(atPath: fileURL.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }

            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            if needsHeader {
                try handle.write(contentsOf: headerLine)
            } else if needsLineEnding {
                try handle.write(contentsOf: Data("\n".utf8))
            }
            return handle
        }
    }
}
