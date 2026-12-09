//
//  RawLocationsLogTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-09
//
//  BIG-434: the raw locations CSV as a replay input. A row has to read back to the same numbers
//  (the format before it rounded, and its own line is kept here as the control that ties), a file
//  holds one format, and with the flag off the recording path writes nothing.

import XCTest
import CoreLocation
@testable import LocoKit2

@MainActor
final class RawLocationsLogTests: XCTestCase {

    // 2026-12-09T00:00:00Z in seconds since the reference date (`date -u -j -f %s 1796774400`; 1796774400 − 978307200)
    private static let t0: TimeInterval = 818_467_200

    /// When the delegate received the fix: a little after the fix's own time, and as awkward a number.
    private static let deliveredAt = Date(timeIntervalSinceReferenceDate: t0 + 0.127_777_777_777)

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("RawLocationsLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var fileURL: URL { directory.appendingPathComponent(RawLocationsLog.fileName) }

    private func fileLines() throws -> [String] {
        try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// A fix whose every number needs all its digits.
    private static func awkwardFix(at time: TimeInterval = t0 + 0.123_456_789) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 51.507_351_234_567_89, longitude: -0.127_758_123_456_789),
                   altitude: 35.123_456_789_012_3, horizontalAccuracy: 4.756_123_456_789, verticalAccuracy: 3.000_000_000_000_1,
                   course: 187.654_321_098_765, courseAccuracy: 12.345_678_901_234_5,
                   speed: 1.234_567_890_123_45, speedAccuracy: 0.333_333_333_333_333_3,
                   timestamp: Date(timeIntervalSinceReferenceDate: time))
    }

    /// The line the format before BIG-434 wrote (copied from `Delegate.dumpRawLocation` at LocoKit2 `cd0d798`). The control.
    private static func oldLine(for location: CLLocation) -> String {
        String(format: "%.3f,%.8f,%.8f,%.1f,%.1f,%.1f,%.2f,%.2f,%.2f,%.2f,%@",
               location.timestamp.timeIntervalSince1970,
               location.coordinate.latitude, location.coordinate.longitude,
               location.horizontalAccuracy, location.verticalAccuracy, location.altitude,
               location.speed, location.speedAccuracy, location.course, location.courseAccuracy,
               location.floor.map { String($0.level) } ?? "")
    }

    // MARK: - A row reads back to the same numbers

    func testEveryNumberReadsBackBitForBit() throws {
        let fix = Self.awkwardFix()
        let fields = RawLocationsLog.line(for: fix, recordingState: .wakeup, deliveredAt: Self.deliveredAt).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(fields.count, RawLocationsLog.header.split(separator: ",").count)
        XCTAssertEqual(fields.count, 13)

        let written: [Double] = [
            fix.timestamp.timeIntervalSinceReferenceDate, fix.coordinate.latitude, fix.coordinate.longitude,
            fix.horizontalAccuracy, fix.verticalAccuracy, fix.altitude,
            fix.speed, fix.speedAccuracy, fix.course, fix.courseAccuracy
        ]
        for (index, value) in written.enumerated() {
            let read = try XCTUnwrap(Double(fields[index]), "column \(index) is not a number: \(fields[index])")
            XCTAssertEqual(read.bitPattern, value.bitPattern, "column \(index) read back as \(read), was \(value)")
        }
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: try XCTUnwrap(Double(fields[0]))), fix.timestamp)
        XCTAssertEqual(fields[10], "", "no floor from Core Location is an empty field")
        XCTAssertEqual(fields[11], String(RecordingState.wakeup.rawValue))
        XCTAssertEqual(try XCTUnwrap(Double(fields[12])).bitPattern, Self.deliveredAt.timeIntervalSinceReferenceDate.bitPattern)
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: try XCTUnwrap(Double(fields[12]))), Self.deliveredAt)
    }

    func testTheOldFormatDidNotReadBack() throws {
        // The control for the test above: the same fix through the old line loses digits in every column it rounds.
        let fix = Self.awkwardFix()
        let fields = Self.oldLine(for: fix).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        XCTAssertNotEqual(try XCTUnwrap(Double(fields[0])).bitPattern, fix.timestamp.timeIntervalSince1970.bitPattern)
        XCTAssertNotEqual(try XCTUnwrap(Double(fields[3])).bitPattern, fix.horizontalAccuracy.bitPattern)
        XCTAssertNotEqual(try XCTUnwrap(Double(fields[6])).bitPattern, fix.speed.bitPattern)
    }

    func testInvalidValuesAndWholeNumbersReadBack() throws {
        // Core Location's "invalid" is -1, and a simulator's fixes are whole numbers.
        let fix = CLLocation(coordinate: CLLocationCoordinate2D(latitude: -33, longitude: 151),
                             altitude: 0, horizontalAccuracy: 65, verticalAccuracy: -1,
                             course: -1, courseAccuracy: -1, speed: -1, speedAccuracy: -1,
                             timestamp: Date(timeIntervalSinceReferenceDate: Self.t0))
        let fields = RawLocationsLog.line(for: fix, recordingState: .recording, deliveredAt: Date(timeIntervalSinceReferenceDate: Self.t0 + 1))
            .split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(fields, ["818467200.0", "-33.0", "151.0", "65.0", "-1.0", "0.0", "-1.0", "-1.0", "-1.0", "-1.0", "", "1", "818467201.0"])
    }

    // MARK: - Two fixes inside one millisecond

    func testTwoFixesInsideOneMillisecondStayApartAndInOrder() throws {
        let first = Self.awkwardFix(at: Self.t0 + 0.500_1)
        let second = Self.awkwardFix(at: Self.t0 + 0.500_4)
        XCTAssertLessThan(first.timestamp, second.timestamp)

        func readTime(_ line: String) throws -> Double {
            try XCTUnwrap(Double(String(try XCTUnwrap(line.split(separator: ",").first))))
        }
        let firstRead = try readTime(RawLocationsLog.line(for: first, recordingState: .recording, deliveredAt: Self.deliveredAt))
        let secondRead = try readTime(RawLocationsLog.line(for: second, recordingState: .recording, deliveredAt: Self.deliveredAt))
        XCTAssertLessThan(firstRead, secondRead, "the out-of-order guard would drop the second fix on replay")

        // The control: the old line gave both the same time, which that guard reads as out of order.
        XCTAssertEqual(try readTime(Self.oldLine(for: first)), try readTime(Self.oldLine(for: second)))
    }

    func testNeighbouringDatesStayApart() throws {
        // Two Dates one step of a Double apart, the closest two fixes can be.
        let earlier = Self.t0 + 0.25
        let later = earlier.nextUp
        let earlierField = Date(timeIntervalSinceReferenceDate: earlier).timeIntervalSinceReferenceDate.description
        let laterField = Date(timeIntervalSinceReferenceDate: later).timeIntervalSinceReferenceDate.description
        XCTAssertNotEqual(earlierField, laterField)
        XCTAssertEqual(try XCTUnwrap(Double(laterField)).bitPattern, later.bitPattern)

        // Why the column is seconds since 2001 and not since 1970: through the 1970 offset the later Date does not come back.
        let throughUnix = Date(timeIntervalSince1970: Date(timeIntervalSinceReferenceDate: later).timeIntervalSince1970)
        XCTAssertNotEqual(throughUnix.timeIntervalSinceReferenceDate.bitPattern, later.bitPattern)
    }

    // MARK: - The file

    func testHeaderIsWrittenOnceAndRowsAppendAcrossInstances() throws {
        let first = RawLocationsLog(fileURL: fileURL)
        first.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        first.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .wakeup, deliveredAt: Self.deliveredAt)

        // a second instance is the next launch
        let second = RawLocationsLog(fileURL: fileURL)
        second.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .sleeping, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], RawLocationsLog.header)
        XCTAssertEqual(lines.filter { $0 == RawLocationsLog.header }.count, 1)
        XCTAssertEqual(lines[1], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt))
        XCTAssertEqual(lines[2], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .wakeup, deliveredAt: Self.deliveredAt))
        XCTAssertEqual(lines[3], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 3), recordingState: .sleeping, deliveredAt: Self.deliveredAt))
    }

    func testAFileWithOtherColumnsIsSetAsideWhole() throws {
        let old = "timestamp,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor\n" + Self.oldLine(for: Self.awkwardFix()) + "\n"
        try Data(old.utf8).write(to: fileURL)

        RawLocationsLog(fileURL: fileURL).append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], RawLocationsLog.header)

        let others = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != RawLocationsLog.fileName }
        XCTAssertEqual(others.count, 1)
        let aside = try XCTUnwrap(others.first)
        XCTAssertTrue(aside.hasPrefix("raw_locations-before-") && aside.hasSuffix(".csv"), aside)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(aside), encoding: .utf8), old)
    }

    func testAnEmptyFileGetsItsHeader() throws {
        try Data().write(to: fileURL)

        RawLocationsLog(fileURL: fileURL).append(Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], RawLocationsLog.header)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [RawLocationsLog.fileName])
    }

    func testAFailedOpenIsTriedAgainLater() throws {
        // a folder that does not exist: the file cannot be made
        let nowhere = directory.appendingPathComponent("missing").appendingPathComponent(RawLocationsLog.fileName)
        let log = RawLocationsLog(fileURL: nowhere)
        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        // the folder appears, but inside the retry interval nothing is tried
        try FileManager.default.createDirectory(at: nowhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))

        // past the interval the next fix opens the file and is written; the two before it are not in it
        log.retryInterval = 0
        log.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)
        let lines = try String(contentsOf: nowhere, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [RawLocationsLog.header,
                               RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    func testARowCutShortDoesNotJoinTheNextRow() throws {
        // what a kill in the middle of a write leaves: a last row with no line ending
        let cutShort = "818467201.0,64.1"
        try Data((RawLocationsLog.header + "\n" + cutShort).utf8).write(to: fileURL)

        RawLocationsLog(fileURL: fileURL).append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines(), [RawLocationsLog.header, cutShort,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    func testAFileThatBeginsWithABlankLineIsSetAsideAndNotDeleted() throws {
        let odd = "\n" + RawLocationsLog.header + "\n" + RawLocationsLog.line(for: Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt) + "\n"
        try Data(odd.utf8).write(to: fileURL)

        RawLocationsLog(fileURL: fileURL).append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines().count, 2)
        let others = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != RawLocationsLog.fileName }
        XCTAssertEqual(others.count, 1)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(try XCTUnwrap(others.first)), encoding: .utf8), odd)
    }

    func testAFileRemovedUnderTheOpenLogIsStartedAgain() throws {
        let log = RawLocationsLog(fileURL: fileURL)
        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        try FileManager.default.removeItem(at: fileURL)

        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines(), [RawLocationsLog.header,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    // MARK: - Through the recording path

    func testAddWritesNothingWithTheFlagOffAndAGatedRowWithItOn() async throws {
        let loco = LocomotionManager.highlander
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let realFile = documents.appendingPathComponent(RawLocationsLog.fileName)
        let flagBefore = loco.recordRawLocations
        try? FileManager.default.removeItem(at: realFile)
        defer {
            loco.recordRawLocations = flagBefore
            try? FileManager.default.removeItem(at: realFile)
        }

        // the test host records nothing, so the gate refuses the fix
        try XCTSkipUnless(loco.recordingState == .off, "the test host's recorder is not off")
        let lastRawBefore = loco.lastRawLocation
        let fix = Self.awkwardFix()

        loco.recordRawLocations = false
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realFile.path), "flag off: no file may appear")

        loco.recordRawLocations = true
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        let lines = try String(contentsOf: realFile, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [RawLocationsLog.header, RawLocationsLog.line(for: fix, recordingState: .off, deliveredAt: Self.deliveredAt)])
        XCTAssertEqual(loco.lastRawLocation, lastRawBefore, "the gate refused the fix: the row was written ahead of it")

        // the shared log outlives this test with the file open; with the file gone, the next fix starts it again
        try FileManager.default.removeItem(at: realFile)
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try String(contentsOf: realFile, encoding: .utf8).split(separator: "\n").map(String.init),
                       [RawLocationsLog.header, RawLocationsLog.line(for: fix, recordingState: .off, deliveredAt: Self.deliveredAt)])
    }
}
