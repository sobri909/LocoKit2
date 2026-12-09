//
//  RawLocationsLog.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-09
//

import Foundation
import CoreLocation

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
/// The file: one format a file. A file that does not begin with `header` (another build's columns)
/// is set aside whole under a dated name and a new one is started; nothing is deleted, and nothing
/// removes the files set aside. A row cut short (a kill, a write that failed part way) is ended with
/// a line break at the next open, so it stays a short row and does not join the row after it. A
/// file removed while the log holds it open is started again at the next fix. A failed open or
/// write is logged once and tried again a minute later; the fixes in between are not in the file,
/// and nothing in the file marks the hole. Nothing here throws into the recording path.
@MainActor
final class RawLocationsLog {

    static let shared = RawLocationsLog(fileURL: documentsFileURL)

    nonisolated static let fileName = "raw_locations.csv"

    nonisolated static let header = "timestampSince2001,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor,recordingState,deliveredAtSince2001"

    private let fileURL: URL
    private var handle: FileHandle?

    /// `ProcessInfo.systemUptime` at the last failed open or write; nil while writes are landing.
    private var lastFailureUptime: TimeInterval?

    /// How long after a failed open or write before the next try.
    var retryInterval: TimeInterval = 60

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    // MARK: - Writing

    func append(_ location: CLLocation, recordingState: RecordingState, deliveredAt: Date) {
        if let lastFailureUptime, ProcessInfo.processInfo.systemUptime - lastFailureUptime < retryInterval { return }
        do {
            if let open = handle, Self.fileWasRemoved(open) {
                try? open.close()
                handle = nil
                Log.info("RawLocationsLog: \(fileURL.lastPathComponent) was removed; starting it again (BIG-434)", subsystem: .locomotion)
            }
            if handle == nil {
                handle = try openForAppending()
            }
            let line = Self.line(for: location, recordingState: recordingState, deliveredAt: deliveredAt) + "\n"
            try handle?.write(contentsOf: Data(line.utf8))

            if lastFailureUptime != nil {
                lastFailureUptime = nil
                Log.info("RawLocationsLog: writing again (BIG-434)", subsystem: .locomotion)
            }

        } catch {
            try? handle?.close()
            handle = nil
            if lastFailureUptime == nil {
                Log.error("RawLocationsLog: \(error.localizedDescription). Raw locations are not being written; trying again every \(Int(retryInterval)) s (BIG-434)", subsystem: .locomotion)
            }
            lastFailureUptime = ProcessInfo.processInfo.systemUptime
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

    // MARK: - The file

    private static var documentsFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent(fileName)
    }

    /// True when the open file has no name left in the file system: a write to it would succeed and be lost.
    private static func fileWasRemoved(_ handle: FileHandle) -> Bool {
        var info = stat()
        return fstat(handle.fileDescriptor, &info) == 0 && info.st_nlink == 0
    }

    private func openForAppending() throws -> FileHandle {
        let fileManager = FileManager.default
        let headerLine = Data((Self.header + "\n").utf8)
        var needsHeader = true
        var needsLineEnding = false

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
                let stem = fileURL.deletingPathExtension().lastPathComponent
                let aside = fileURL.deletingLastPathComponent()
                    .appendingPathComponent("\(stem)-before-\(Int(Date().timeIntervalSince1970)).csv")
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
