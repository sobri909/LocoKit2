//
//  RawLocationsLog.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-09
//

import Foundation
import CoreLocation

/// BIG-434: the raw locations CSV as a replay input. While `LocomotionManager.recordRawLocations`
/// is on, every fix that reaches `add(location:deliveredAt:)` is appended here as one line, ahead of
/// that function's state gate. A row holds the fix as Core Location gave it, the recording state
/// the gate read for it, so a replay can refuse the fixes the recorder refused, and the time the
/// delegate received the fix's batch, which is `add`'s other input and the only wall-clock time a
/// replay can take from the file. Rows are in the order the gate ran, which is delivery order
/// except where two batches overlap on the main actor.
///
/// Every number is written in the shortest form that reads back to the same `Double`
/// (`Double.description`). Both times are in seconds since the reference date
/// (2001-01-01T00:00:00Z), which is what a `Date` stores: adding the 1970 offset can round its last
/// bit away, and a replay needs the same `Date` and not one beside it. The format before this one
/// rounded the time to a millisecond and accuracies to 0.1 m, so two fixes inside one millisecond
/// read back as a tie, which the out-of-order guard drops.
///
/// A file whose first line is not `header` (another build's columns) is set aside whole under a
/// dated name and a new one is started, so no file holds two formats. A failed write is logged once
/// and ends the log for the process; nothing here throws into the recording path.
@MainActor
final class RawLocationsLog {

    static let shared = RawLocationsLog(fileURL: documentsFileURL)

    nonisolated static let fileName = "raw_locations.csv"

    nonisolated static let header = "timestampSince2001,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor,recordingState,deliveredAtSince2001"

    private let fileURL: URL
    private var handle: FileHandle?
    private var hasFailed = false

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    // MARK: - Writing

    func append(_ location: CLLocation, recordingState: RecordingState, deliveredAt: Date) {
        guard !hasFailed else { return }
        do {
            if handle == nil {
                handle = try openForAppending()
            }
            let line = Self.line(for: location, recordingState: recordingState, deliveredAt: deliveredAt) + "\n"
            try handle?.write(contentsOf: Data(line.utf8))

        } catch {
            hasFailed = true
            try? handle?.close()
            handle = nil
            Log.error("RawLocationsLog: \(error.localizedDescription). No more raw locations will be written until the next launch (BIG-434)", subsystem: .locomotion)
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

    private func openForAppending() throws -> FileHandle {
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: fileURL.path) {
            let firstLine = try existingFirstLine()
            if firstLine.isEmpty {
                try fileManager.removeItem(at: fileURL)

            } else if firstLine != Self.header {
                let stem = fileURL.deletingPathExtension().lastPathComponent
                let aside = fileURL.deletingLastPathComponent()
                    .appendingPathComponent("\(stem)-before-\(Int(Date().timeIntervalSince1970)).csv")
                try fileManager.moveItem(at: fileURL, to: aside)
                Log.info("RawLocationsLog: \(fileURL.lastPathComponent) has other columns; set aside as \(aside.lastPathComponent) (BIG-434)", subsystem: .locomotion)
            }
        }

        if !fileManager.fileExists(atPath: fileURL.path) {
            try Data((Self.header + "\n").utf8).write(to: fileURL)
        }

        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        return handle
    }

    private func existingFirstLine() throws -> String {
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        let head = try reader.read(upToCount: 1024) ?? Data()
        let text = String(decoding: head, as: UTF8.self)
        return text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }
}
