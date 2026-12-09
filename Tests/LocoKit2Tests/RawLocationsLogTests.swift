//
//  RawLocationsLogTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-09
//
//  BIG-434: the raw locations CSV as a replay input. A row has to read back to the same numbers
//  (the format before it rounded, and its own line is kept here as the control that ties), a file
//  holds one format and one UTC day, the drift context a fix was inflated with reads back whole, a
//  file leaves the phone only on the laptop's receipt, and with the flag off the recording path
//  writes nothing.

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

    /// The folder the log is given: inside the test's directory, and not made until the log makes it.
    private var folder: URL { directory.appendingPathComponent(RawLocationsLog.folderName) }

    /// 2026-12-09T12:00:00Z, the clock a test's log reads unless the test moves it.
    private static let noon = Date(timeIntervalSinceReferenceDate: t0 + 43_200)

    private static let rowsName = "raw-locations-2026-12-09.csv"
    private static let contextsName = "drift-contexts-2026-12-09.csv"

    private var fileURL: URL { folder.appendingPathComponent(Self.rowsName) }

    @MainActor
    private final class Clock {
        var date: Date
        init(_ date: Date) { self.date = date }
    }

    @MainActor
    private final class Runs {
        var folders: [URL] = []
    }

    /// A log on the test's folder, its clock at noon on the 9th, that removes nothing when it opens a file.
    private func makeLog(clock: Clock? = nil) -> RawLocationsLog {
        let clock = clock ?? Clock(Self.noon)
        let log = RawLocationsLog(folderURL: folder)
        log.now = { clock.date }
        log.onRowsFileOpened = { _ in }
        return log
    }

    /// Writes a file into the folder as if it had been written the day before `t0`: a file written
    /// in the last ten minutes is never removed, and a staged closed file must not look like one.
    private func write(_ text: String, as name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        try setModified(Date(timeIntervalSinceReferenceDate: Self.t0 - 86_400), of: name)
    }

    private func setModified(_ date: Date, of name: String) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: folder.appendingPathComponent(name).path)
    }

    private func lines(of name: String) throws -> [String] {
        try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func fileLines() throws -> [String] { try lines(of: Self.rowsName) }

    private func folderNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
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

    // MARK: - The files

    func testHeaderIsWrittenOnceAndRowsAppendAcrossInstances() throws {
        let first = makeLog()
        first.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        first.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .wakeup, deliveredAt: Self.deliveredAt)

        // a second instance is the next launch
        let second = makeLog()
        second.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .sleeping, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], RawLocationsLog.header)
        XCTAssertEqual(lines.filter { $0 == RawLocationsLog.header }.count, 1)
        XCTAssertEqual(lines[1], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt))
        XCTAssertEqual(lines[2], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .wakeup, deliveredAt: Self.deliveredAt))
        XCTAssertEqual(lines[3], RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 3), recordingState: .sleeping, deliveredAt: Self.deliveredAt))
        XCTAssertEqual(try folderNames(), [Self.rowsName], "rows alone make no contexts file")
    }

    func testAFileWithOtherColumnsIsSetAsideWhole() throws {
        let old = "timestamp,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor\n" + Self.oldLine(for: Self.awkwardFix()) + "\n"
        try write(old, as: Self.rowsName)

        makeLog().append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], RawLocationsLog.header)

        let others = try folderNames().filter { $0 != Self.rowsName }
        XCTAssertEqual(others.count, 1)
        let aside = try XCTUnwrap(others.first)
        XCTAssertTrue(aside.hasPrefix("raw-locations-2026-12-09-before-") && aside.hasSuffix(".csv"), aside)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(aside), encoding: .utf8), old)
    }

    func testAnEmptyFileGetsItsHeader() throws {
        try write("", as: Self.rowsName)

        makeLog().append(Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt)

        let lines = try fileLines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], RawLocationsLog.header)
        XCTAssertEqual(try folderNames(), [Self.rowsName])
    }

    func testAFailedOpenIsTriedAgainLater() throws {
        // a plain file where the folder should be: nothing can be made inside it
        try Data("in the way".utf8).write(to: folder)
        let log = makeLog()
        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        // the way is cleared, but inside the retry interval nothing is tried
        try FileManager.default.removeItem(at: folder)
        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        // past the interval the next fix makes the folder and the file and is written; the two before it are not in it
        log.retryInterval = 0
        log.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try fileLines(), [RawLocationsLog.header,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    func testARowCutShortDoesNotJoinTheNextRow() throws {
        // what a kill in the middle of a write leaves: a last row with no line ending
        let cutShort = "818467201.0,64.1"
        try write(RawLocationsLog.header + "\n" + cutShort, as: Self.rowsName)

        makeLog().append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines(), [RawLocationsLog.header, cutShort,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    func testAFileThatBeginsWithABlankLineIsSetAsideAndNotDeleted() throws {
        let odd = "\n" + RawLocationsLog.header + "\n" + RawLocationsLog.line(for: Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt) + "\n"
        try write(odd, as: Self.rowsName)

        makeLog().append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines().count, 2)
        let others = try folderNames().filter { $0 != Self.rowsName }
        XCTAssertEqual(others.count, 1)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(try XCTUnwrap(others.first)), encoding: .utf8), odd)
    }

    func testAFileRemovedUnderTheOpenLogIsStartedAgain() throws {
        let log = makeLog()
        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        try FileManager.default.removeItem(at: fileURL)

        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try fileLines(), [RawLocationsLog.header,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)])
    }

    // MARK: - A file a UTC day

    func testAFileIsNamedForItsUTCDay() {
        // t0 is 2026-12-09T00:00:00Z, day 20,796 since 1970 (1796774400 / 86400)
        let midnight = Date(timeIntervalSinceReferenceDate: Self.t0)
        XCTAssertEqual(RawLocationsLog.DailyFile.day(of: midnight), 20_796)
        XCTAssertEqual(RawLocationsLog.DailyFile.day(of: Date(timeIntervalSinceReferenceDate: Self.t0 + 86_399.999)), 20_796)
        XCTAssertEqual(RawLocationsLog.DailyFile.day(of: Date(timeIntervalSinceReferenceDate: Self.t0 - 0.001)), 20_795)

        XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.rowsStem, day: 20_796), Self.rowsName)
        XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.contextsStem, day: 20_796), Self.contextsName)
        XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.rowsStem, day: 20_795), "raw-locations-2026-12-08.csv")

        // a leap day and the day after it (2028-02-29 is 447 days after 2026-12-09)
        XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.rowsStem, day: 21_243), "raw-locations-2028-02-29.csv")
        XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.rowsStem, day: 21_244), "raw-locations-2028-03-01.csv")
    }

    func testTheDayIsUTCWhateverThePhonesTimeZone() {
        // a day number is midnight UTC; west of Greenwich that is still the day before, east of the date line the day after
        let zoneBefore = NSTimeZone.default
        defer { NSTimeZone.default = zoneBefore }
        for identifier in ["America/Los_Angeles", "Pacific/Kiritimati", "Asia/Tokyo", "UTC"] {
            NSTimeZone.default = TimeZone(identifier: identifier)!
            XCTAssertEqual(RawLocationsLog.DailyFile.fileName(stem: RawLocationsLog.rowsStem, day: 20_796), Self.rowsName, identifier)
            XCTAssertEqual(RawLocationsLog.DailyFile.day(of: Date(timeIntervalSinceReferenceDate: Self.t0 + 86_399)), 20_796, identifier)
        }
    }

    func testARowGoesToTheDayOfTheClockAndAClosedFileIsNotWrittenAgain() throws {
        let clock = Clock(Date(timeIntervalSinceReferenceDate: Self.t0 + 86_399))     // 23:59:59 on the 9th
        let log = makeLog(clock: clock)

        // the fix's own time says the 10th; the clock says the 9th
        let early = Self.awkwardFix(at: Self.t0 + 86_400 + 5)
        log.append(early, recordingState: .recording, deliveredAt: Self.deliveredAt)
        let ninth = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(try fileLines(), [RawLocationsLog.header, RawLocationsLog.line(for: early, recordingState: .recording, deliveredAt: Self.deliveredAt)])

        // one second into the 10th a fix stamped back on the 9th arrives: it goes to the 10th's file
        clock.date = Date(timeIntervalSinceReferenceDate: Self.t0 + 86_401)
        let late = Self.awkwardFix(at: Self.t0 + 86_000)
        log.append(late, recordingState: .recording, deliveredAt: Self.deliveredAt)

        XCTAssertEqual(try folderNames(), ["raw-locations-2026-12-09.csv", "raw-locations-2026-12-10.csv"])
        XCTAssertEqual(try lines(of: "raw-locations-2026-12-10.csv"),
                       [RawLocationsLog.header, RawLocationsLog.line(for: late, recordingState: .recording, deliveredAt: Self.deliveredAt)])
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), ninth, "the 9th's file is closed: not a byte more")
    }

    func testTheFolderIsLeftOutOfBackups() throws {
        makeLog().append(Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testAFolderMadeByAnotherHandIsLeftOutOfBackupsToo() throws {
        // the pull tool's receipt can make the folder before the log ever opens a file in it
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNotEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        makeLog().append(Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testNoFileIsOpenedWhileThePhoneIsNearlyFull() throws {
        let log = makeLog()
        log.retryInterval = 0
        let free = Runs()
        log.freeCapacity = { free.folders.append($0); return RawLocationsLog.minimumFreeCapacity - 1 }

        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        log.noteDriftContext(nil, usedFor: Self.awkwardFix(at: Self.t0 + 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "one byte under the floor: nothing is made")
        XCTAssertEqual(free.folders.map(\.path), [folder.path, folder.path], "asked once an open, for each of the two files")

        // room again: the next fix is written, and the ones before it are not in the file
        log.freeCapacity = { _ in RawLocationsLog.minimumFreeCapacity }
        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)
        log.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try fileLines(), [RawLocationsLog.header,
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt),
                                         RawLocationsLog.line(for: Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)])

        // a file already open is written to its end, whatever the disk then reads
        log.freeCapacity = { _ in 0 }
        log.append(Self.awkwardFix(at: Self.t0 + 4), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try fileLines().count, 4)
    }

    // MARK: - The drift context

    /// A context whose every number needs all its digits.
    private static func awkwardContext(placeId: String = "8F0C3A52-0000-4000-8000-00000000A001", magnitude: Double = 41.234_567_890_123_4,
                                       latitude: Double = -36.848_461_234_567_89) -> TimelineRecorder.DriftContext {
        var profile = DriftProfile()
        profile.id = "8F0C3A52-0000-4000-8000-00000000B002"
        profile.lastSaved = Date(timeIntervalSinceReferenceDate: t0 - 86_400.123_456_789)
        profile.placeId = placeId
        profile.excursionSampleCount = 137
        profile.maxObservedDrift = 212.345_678_901_234
        profile.meanDriftDistance = 58.765_432_109_876_5
        profile.directionCounts = [0, 3, 41, 0, 7, 0, 86, 0]
        profile.directionMagnitudes = [0, 33.333_333_333_333_3, magnitude, 0, 17.000_000_000_000_4, 0, 96.5, 0]
        profile.typicalSpeedMin = 0.123_456_789_012_345
        profile.typicalSpeedMax = 4.987_654_321_098_76
        profile.typicalHAccMin = 9.000_000_000_000_2
        profile.typicalHAccMax = 164.999_999_999_999
        profile.typicalVAccDuringDrift = 23.456_789_012_345_6
        profile.courseAvailability = 0.666_666_666_666_666_6
        let centroid = CLLocation(latitude: latitude, longitude: 174.763_331_234_567_8)
        return TimelineRecorder.DriftContext(itemId: "8F0C3A52-0000-4000-8000-00000000C003", placeId: placeId, centroid: centroid, profile: profile)
    }

    /// What a replay does with a line of the contexts file: the place id, the centre and the profile, or nil for "none".
    private static func readContext(_ line: String) throws -> (fixTime: Double, placeId: String, latitude: Double, longitude: Double, profile: DriftProfile)? {
        let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(fields.count, RawLocationsLog.contextsHeader.split(separator: ",").count)
        let fixTime = try XCTUnwrap(Double(fields[0]))
        if fields.dropFirst().allSatisfy(\.isEmpty) { return nil }

        var profile = DriftProfile()
        profile.id = fields[4]
        profile.lastSaved = Date(timeIntervalSinceReferenceDate: try XCTUnwrap(Double(fields[5])))
        profile.placeId = fields[1]
        profile.excursionSampleCount = try XCTUnwrap(Int(fields[6]))
        profile.maxObservedDrift = try XCTUnwrap(Double(fields[7]))
        profile.meanDriftDistance = try XCTUnwrap(Double(fields[8]))
        profile.directionCounts = try fields[9].split(separator: " ").map { try XCTUnwrap(Int($0)) }
        profile.directionMagnitudes = try fields[10].split(separator: " ").map { try XCTUnwrap(Double($0)) }
        profile.typicalSpeedMin = try XCTUnwrap(Double(fields[11]))
        profile.typicalSpeedMax = try XCTUnwrap(Double(fields[12]))
        profile.typicalHAccMin = try XCTUnwrap(Double(fields[13]))
        profile.typicalHAccMax = try XCTUnwrap(Double(fields[14]))
        profile.typicalVAccDuringDrift = fields[15].isEmpty ? nil : try XCTUnwrap(Double(fields[15]))
        profile.courseAvailability = try XCTUnwrap(Double(fields[16]))
        return (fixTime, fields[1], try XCTUnwrap(Double(fields[2])), try XCTUnwrap(Double(fields[3])), profile)
    }

    func testAContextLineReadsBackToTheSameProfileAndCentre() throws {
        let context = Self.awkwardContext()
        let fix = Self.awkwardFix()
        let read = try XCTUnwrap(try Self.readContext(RawLocationsLog.contextLine(for: context, fixTimestamp: fix.timestamp)))

        XCTAssertEqual(read.fixTime.bitPattern, fix.timestamp.timeIntervalSinceReferenceDate.bitPattern)
        XCTAssertEqual(String(read.fixTime), String(RawLocationsLog.line(for: fix, recordingState: .recording, deliveredAt: Self.deliveredAt).split(separator: ",")[0]),
                       "the key is the fix's time as its row has it")
        XCTAssertEqual(read.placeId, context.placeId)
        XCTAssertEqual(read.latitude.bitPattern, context.centroid.coordinate.latitude.bitPattern)
        XCTAssertEqual(read.longitude.bitPattern, context.centroid.coordinate.longitude.bitPattern)
        XCTAssertEqual(read.profile, context.profile, "every stored field of the profile, the two direction arrays included")

        // and so the inflation a replay computes from the line is the one the recorder computed
        let far = CLLocation(coordinate: CLLocationCoordinate2D(latitude: -36.848_0, longitude: 174.764_9), altitude: 12, horizontalAccuracy: 14,
                             verticalAccuracy: 9, course: 80, courseAccuracy: 20, speed: 1.4, speedAccuracy: 0.9, timestamp: fix.timestamp)
        let live = context.profile.inflate(far, relativeTo: context.centroid)
        let replayed = read.profile.inflate(far, relativeTo: CLLocation(latitude: read.latitude, longitude: read.longitude))
        XCTAssertTrue(live.didInflate, "the fixture must reach a sector with history, or this compares nothing")
        XCTAssertEqual(replayed.inflatedHAcc.bitPattern, live.inflatedHAcc.bitPattern)
        XCTAssertEqual(replayed.inflatedSpdAcc.bitPattern, live.inflatedSpdAcc.bitPattern)
        XCTAssertEqual(replayed.sector, live.sector)
    }

    func testNoContextIsALineOfItsOwn() throws {
        let fix = Self.awkwardFix()
        let line = RawLocationsLog.contextLine(for: nil, fixTimestamp: fix.timestamp)
        XCTAssertEqual(line, fix.timestamp.timeIntervalSinceReferenceDate.description + ",,,,,,,,,,,,,,,,")
        XCTAssertNil(try Self.readContext(line))
    }

    func testAContextIsWrittenWhenItChangesAndFirstInEachDaysFile() throws {
        let clock = Clock(Self.noon)
        let log = makeLog(clock: clock)

        let home = Self.awkwardContext()
        // the same place after its profile was learned again: one number of it, one step of a Double
        let homeRelearned = Self.awkwardContext(magnitude: (41.234_567_890_123_4).nextUp)
        // and after its centre moved, by as little
        let homeRecentred = Self.awkwardContext(magnitude: (41.234_567_890_123_4).nextUp, latitude: (-36.848_461_234_567_89).nextUp)
        let office = Self.awkwardContext(placeId: "8F0C3A52-0000-4000-8000-00000000A009")
        func fix(_ n: Double) -> CLLocation { Self.awkwardFix(at: Self.t0 + 43_200 + n) }

        log.noteDriftContext(home, usedFor: fix(1))
        log.noteDriftContext(home, usedFor: fix(2))              // unchanged: nothing
        log.noteDriftContext(homeRelearned, usedFor: fix(3))
        log.noteDriftContext(homeRecentred, usedFor: fix(4))
        log.noteDriftContext(nil, usedFor: fix(5))               // left the place: "none"
        log.noteDriftContext(nil, usedFor: fix(6))               // unchanged: nothing
        log.noteDriftContext(office, usedFor: fix(7))
        log.noteDriftContext(office, usedFor: fix(8))            // unchanged: nothing

        XCTAssertEqual(try lines(of: Self.contextsName), [
            RawLocationsLog.contextsHeader,
            RawLocationsLog.contextLine(for: home, fixTimestamp: fix(1).timestamp),
            RawLocationsLog.contextLine(for: homeRelearned, fixTimestamp: fix(3).timestamp),
            RawLocationsLog.contextLine(for: homeRecentred, fixTimestamp: fix(4).timestamp),
            RawLocationsLog.contextLine(for: nil, fixTimestamp: fix(5).timestamp),
            RawLocationsLog.contextLine(for: office, fixTimestamp: fix(7).timestamp)
        ])
        XCTAssertNotEqual(RawLocationsLog.contextLine(for: home, fixTimestamp: fix(1).timestamp),
                          RawLocationsLog.contextLine(for: homeRelearned, fixTimestamp: fix(1).timestamp))
        XCTAssertNotEqual(RawLocationsLog.contextLine(for: homeRelearned, fixTimestamp: fix(1).timestamp),
                          RawLocationsLog.contextLine(for: homeRecentred, fixTimestamp: fix(1).timestamp))

        // the next day's file begins with the context standing then, though it has not changed
        clock.date = Self.noon.addingTimeInterval(86_400)
        log.noteDriftContext(office, usedFor: fix(86_400))
        log.noteDriftContext(office, usedFor: fix(86_401))
        XCTAssertEqual(try lines(of: "drift-contexts-2026-12-10.csv"), [
            RawLocationsLog.contextsHeader,
            RawLocationsLog.contextLine(for: office, fixTimestamp: fix(86_400).timestamp)
        ])
        XCTAssertEqual(try lines(of: Self.contextsName).count, 6, "the 9th's file is closed")
    }

    func testNoContextIsWrittenFirstToo() throws {
        let log = makeLog()
        let fix = Self.awkwardFix()
        log.noteDriftContext(nil, usedFor: fix)
        log.noteDriftContext(nil, usedFor: Self.awkwardFix(at: Self.t0 + 9))
        XCTAssertEqual(try lines(of: Self.contextsName), [RawLocationsLog.contextsHeader, RawLocationsLog.contextLine(for: nil, fixTimestamp: fix.timestamp)])
    }

    func testTheStandingContextIsWrittenAgainWhenTheRowsFileIsStartedAgain() throws {
        let log = makeLog()
        let home = Self.awkwardContext()
        let first = Self.awkwardFix(at: Self.t0 + 1), second = Self.awkwardFix(at: Self.t0 + 2)

        log.append(first, recordingState: .recording, deliveredAt: Self.deliveredAt)
        log.noteDriftContext(home, usedFor: first)

        // the whole folder goes (by hand, or by another tool), with both files open
        try FileManager.default.removeItem(at: folder)
        log.append(second, recordingState: .recording, deliveredAt: Self.deliveredAt)
        log.noteDriftContext(home, usedFor: second)

        XCTAssertEqual(try fileLines(), [RawLocationsLog.header, RawLocationsLog.line(for: second, recordingState: .recording, deliveredAt: Self.deliveredAt)])
        XCTAssertEqual(try lines(of: Self.contextsName), [RawLocationsLog.contextsHeader, RawLocationsLog.contextLine(for: home, fixTimestamp: second.timestamp)])
    }

    // MARK: - Removal, on the laptop's receipt

    private func receiptLine(for name: String) throws -> String {
        let url = folder.appendingPathComponent(name)
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).uint64Value
        return "\(name),\(size),\(try XCTUnwrap(RawLocationsLog.sha256(of: url)))"
    }

    func testTheHashIsSHA256() throws {
        // `printf abc | shasum -a 256`
        try write("abc", as: "raw-locations-2026-12-01.csv")
        XCTAssertEqual(RawLocationsLog.sha256(of: folder.appendingPathComponent("raw-locations-2026-12-01.csv")),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertNil(RawLocationsLog.sha256(of: folder.appendingPathComponent("no-such-file.csv")))
    }

    func testAFileIsRemovedOnlyWhenTheReceiptNamesItsSizeAndHashAndItIsClosed() throws {
        let row = RawLocationsLog.line(for: Self.awkwardFix(), recordingState: .recording, deliveredAt: Self.deliveredAt) + "\n"
        let pulled = "raw-locations-2026-12-08.csv", pulledContexts = "drift-contexts-2026-12-08.csv"
        let pulledAside = "raw-locations-2026-12-07-before-1796700000.csv"
        let grown = "raw-locations-2026-12-07.csv", altered = "raw-locations-2026-12-06.csv", unlisted = "raw-locations-2026-12-05.csv"
        for name in [pulled, pulledContexts, pulledAside, grown, altered, unlisted, Self.rowsName, Self.contextsName] {
            try write(RawLocationsLog.header + "\n" + row + name + "\n", as: name)
        }
        try write("someone's notes", as: "notes.txt")
        // a folder inside, so that a receipt name with a path in it would resolve to a file outside
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("raw-locations-x"), withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: directory.appendingPathComponent("outside.csv"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("raw-locations-x/../../outside.csv").path))
        let everything = try folderNames()

        // with no receipt nothing is touched
        RawLocationsLog.removePulledFiles(in: folder, now: Self.noon)
        XCTAssertEqual(try folderNames(), everything)

        // the receipt: three files as they are; one that has since grown; one whose bytes changed at the same size;
        // both of the current day's; and names that are not this folder's files
        var receipt = ["name,bytes,sha256"]
        receipt += try [pulled, pulledContexts, pulledAside, grown, altered, Self.rowsName, Self.contextsName].map(receiptLine(for:))
        receipt.append("notes.txt,15,\(try XCTUnwrap(RawLocationsLog.sha256(of: folder.appendingPathComponent("notes.txt"))))")
        receipt.append("raw-locations-x/../../outside.csv,7,\(try XCTUnwrap(RawLocationsLog.sha256(of: directory.appendingPathComponent("outside.csv"))))")
        receipt.append("raw-locations-2026-12-04.csv,10,0000")          // named, and not on the phone
        receipt.append("a line that is not a receipt line")
        try write(row + "one more row\n", as: grown)
        try write(RawLocationsLog.header + "\n" + row + String(altered.reversed()) + "\n", as: altered)
        try write(receipt.joined(separator: "\n") + "\n", as: RawLocationsLog.receiptFileName)

        RawLocationsLog.removePulledFiles(in: folder, now: Self.noon)

        XCTAssertEqual(try folderNames(),
                       [Self.contextsName, "notes.txt", RawLocationsLog.receiptFileName, "raw-locations-x", unlisted, altered, grown, Self.rowsName].sorted())
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("outside.csv").path))

        // a day later the 9th's two files are closed, and the same receipt now removes them
        RawLocationsLog.removePulledFiles(in: folder, now: Self.noon.addingTimeInterval(86_400))
        XCTAssertEqual(try folderNames(), ["notes.txt", RawLocationsLog.receiptFileName, "raw-locations-x", unlisted, altered, grown].sorted())
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("outside.csv").path))
    }

    func testAReceiptedFileWrittenInTheLastTenMinutesIsKept() throws {
        // a closed day's file that something is still writing (a clock set back): the receipt matches it now, and it stays
        let name = "raw-locations-2026-12-08.csv"
        try write(RawLocationsLog.header + "\n", as: name)
        try write("name,bytes,sha256\n" + (try receiptLine(for: name)) + "\n", as: RawLocationsLog.receiptFileName)

        try setModified(Self.noon.addingTimeInterval(-RawLocationsLog.recentlyWrittenInterval), of: name)
        RawLocationsLog.removePulledFiles(in: folder, now: Self.noon)
        XCTAssertEqual(try folderNames(), [RawLocationsLog.receiptFileName, name], "written exactly ten minutes ago: kept")

        try setModified(Self.noon.addingTimeInterval(-RawLocationsLog.recentlyWrittenInterval - 1), of: name)
        RawLocationsLog.removePulledFiles(in: folder, now: Self.noon)
        XCTAssertEqual(try folderNames(), [RawLocationsLog.receiptFileName], "a second older: removed")
    }

    func testTheRemovalRunsWhenTheRowsFileIsOpened() throws {
        let clock = Clock(Self.noon)
        let runs = Runs()
        let log = makeLog(clock: clock)
        log.onRowsFileOpened = { runs.folders.append($0) }

        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(runs.folders.map(\.path), [folder.path], "the first fix after a launch")
        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)
        log.noteDriftContext(nil, usedFor: Self.awkwardFix(at: Self.t0 + 2))
        XCTAssertEqual(runs.folders.count, 1, "not at every fix, and not for the contexts file")

        clock.date = Self.noon.addingTimeInterval(86_400)
        log.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(runs.folders.count, 2, "each day's first fix")
    }

    func testARolloverRemovesYesterdaysFileOnceItIsOnTheReceipt() throws {
        let clock = Clock(Self.noon)
        let log = makeLog(clock: clock)
        log.onRowsFileOpened = { RawLocationsLog.removePulledFiles(in: $0, now: clock.date) }

        log.append(Self.awkwardFix(at: Self.t0 + 1), recordingState: .recording, deliveredAt: Self.deliveredAt)
        // the laptop is given the 9th's file while it is still the open one, and says so
        try write("name,bytes,sha256\n" + (try receiptLine(for: Self.rowsName)) + "\n", as: RawLocationsLog.receiptFileName)
        log.append(Self.awkwardFix(at: Self.t0 + 2), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try fileLines().count, 3, "still open: kept and written to, whatever the receipt says")

        // the next day's first fix: the 9th's file has grown since the receipt, so it is kept
        // (its last write is put at the test's clock, since the log wrote it by the real one)
        try setModified(Self.noon, of: Self.rowsName)
        clock.date = Self.noon.addingTimeInterval(86_400)
        log.append(Self.awkwardFix(at: Self.t0 + 3), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try folderNames(), [RawLocationsLog.receiptFileName, "raw-locations-2026-12-09.csv", "raw-locations-2026-12-10.csv"])

        // a receipt for the file as it now is, and the day after that it goes
        try write("name,bytes,sha256\n" + (try receiptLine(for: Self.rowsName)) + "\n", as: RawLocationsLog.receiptFileName)
        clock.date = Self.noon.addingTimeInterval(2 * 86_400)
        log.append(Self.awkwardFix(at: Self.t0 + 4), recordingState: .recording, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try folderNames(), [RawLocationsLog.receiptFileName, "raw-locations-2026-12-10.csv", "raw-locations-2026-12-11.csv"])
    }

    // MARK: - Through the recording path

    func testAddWritesNothingWithTheFlagOffAndAGatedRowWithItOn() async throws {
        let loco = LocomotionManager.highlander
        let shared = RawLocationsLog.shared
        let realFolder = shared.folderURL
        let realFile = realFolder.appendingPathComponent(Self.rowsName)
        let flagBefore = loco.recordRawLocations
        let clockBefore = shared.now
        let removalBefore = shared.onRowsFileOpened
        try? FileManager.default.removeItem(at: realFolder)
        shared.now = { Self.noon }
        shared.onRowsFileOpened = { _ in }
        defer {
            loco.recordRawLocations = flagBefore
            shared.now = clockBefore
            shared.onRowsFileOpened = removalBefore
            try? FileManager.default.removeItem(at: realFolder)
        }

        // the test host records nothing, so the gate refuses the fix
        try XCTSkipUnless(loco.recordingState == .off, "the test host's recorder is not off")
        let lastRawBefore = loco.lastRawLocation
        let fix = Self.awkwardFix()

        loco.recordRawLocations = false
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realFolder.path), "flag off: no folder and no file may appear")

        loco.recordRawLocations = true
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        let lines = try String(contentsOf: realFile, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [RawLocationsLog.header, RawLocationsLog.line(for: fix, recordingState: .off, deliveredAt: Self.deliveredAt)])
        XCTAssertEqual(loco.lastRawLocation, lastRawBefore, "the gate refused the fix: the row was written ahead of it")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: realFolder.path), [Self.rowsName],
                       "a refused fix consults no drift context, so no contexts file")

        // the shared log outlives this test with the file open; with the file gone, the next fix starts it again
        try FileManager.default.removeItem(at: realFile)
        await loco.add(location: fix, deliveredAt: Self.deliveredAt)
        XCTAssertEqual(try String(contentsOf: realFile, encoding: .utf8).split(separator: "\n").map(String.init),
                       [RawLocationsLog.header, RawLocationsLog.line(for: fix, recordingState: .off, deliveredAt: Self.deliveredAt)])
    }
}
