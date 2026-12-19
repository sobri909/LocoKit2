//
//  TrainingCSVExportTests.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-19
//
//  BIG-627: the training CSVs are written a chunk at a time where they were written a line at a
//  time. The file must not change. The per-line exporters are kept here as they stood at LocoKit2
//  d7df3a9 (their bodies line for line; the names, and for BD0 the signature and the return, are
//  this file's), and the same samples go through both forms and the files are compared byte for
//  byte, at several chunk sizes. The writes are counted too, for the buffer alone and for both
//  exporters: fewer writes is what the change is for, and a file comparison cannot see them. What
//  iOS counts for a write is not measured here.

import XCTest
import CoreLocation
@testable import LocoKit2

@MainActor
final class TrainingCSVExportTests: XCTestCase {

    private var directory: URL!
    private var madeFiles: [URL] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TrainingCSVExportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        for url in madeFiles { try? FileManager.default.removeItem(at: url) }
        madeFiles = []
    }

    // MARK: - The per-line forms, as they stood at d7df3a9

    /// `ActivityTypesManager.exportCSV(samples:appendingTo:)` before BIG-627: one `appendLineTo` per line.
    private static func perLineExportCSV(samples: [LocomotionSample], appendingTo: URL? = nil) throws -> (URL, Int, Set<ActivityType>) {
        let modelFeatures = [
            "confirmedActivityType", "stepHz", "xyAcceleration", "zAcceleration", "movingState",
            "verticalAccuracy", "horizontalAccuracy", "speed", "course",
            "latitude", "longitude", "altitude", "heartRate",
            "timeOfDay", "sinceVisitStart"
        ]

        let csvFile = appendingTo ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        // header the csv file
        if appendingTo == nil {
            try modelFeatures.joined(separator: ",").appendLineTo(csvFile)
        }

        var samplesAdded = 0
        var includedTypes: Set<ActivityType> = []

        // write the samples to file
        for sample in samples {
            guard let confirmedActivityType = sample.confirmedActivityType else { continue }
            guard let location = sample.location, location.hasUsableCoordinate else { continue }
            guard location.speed >= 0, location.course >= 0 else { continue }
            guard let stepHz = sample.stepHz else { continue }
            guard let xyAcceleration = sample.xyAcceleration else { continue }
            guard let zAcceleration = sample.zAcceleration else { continue }
            guard location.speed >= 0 else { continue }
            guard location.course >= 0 else { continue }
            guard location.horizontalAccuracy > 0 else { continue }
            guard location.verticalAccuracy > 0 else { continue }

            includedTypes.insert(sample.confirmedActivityType!)

            var line = ""
            line += "\(confirmedActivityType.rawValue),\(stepHz),\(xyAcceleration),\(zAcceleration),\(sample.movingState.rawValue),"
            line += "\(location.verticalAccuracy),\(location.horizontalAccuracy),\(location.speed),\(location.course),"
            line += "\(location.coordinate.latitude),\(location.coordinate.longitude),\(location.altitude),\(sample.heartRate ?? -1),"
            line += "\(sample.timeOfDay),\(sample.sinceVisitStart)"

            try line.appendLineTo(csvFile)
            samplesAdded += 1
        }

        return (csvFile, samplesAdded, includedTypes)
    }

    /// The export loop of `ActivityTypesManager.trainBD0()` before BIG-627, from its header line to
    /// the end of the loop: one `appendLineTo` per line.
    private static func perLineExportBD0CSV(samples: [LocomotionSample], to csvFile: URL) throws -> (Int, Set<ActivityType>) {
        let header = "confirmedActivityType,stepHz,xyAcceleration,zAcceleration,movingState,verticalAccuracy,horizontalAccuracy,speed,course,latitude,longitude,altitude,heartRate,timeOfDay,sinceVisitStart"
        try header.appendLineTo(csvFile)

        var samplesCount = 0
        var includedTypes: Set<ActivityType> = []

        for sample in samples {
            guard let confirmedType = sample.confirmedActivityType else { continue }
            guard let bucket = confirmedType.bd0Bucket else { continue }
            guard let location = sample.location, location.hasUsableCoordinate else { continue }
            guard location.speed >= 0, location.course >= 0 else { continue }
            guard let stepHz = sample.stepHz else { continue }
            guard let xyAcceleration = sample.xyAcceleration else { continue }
            guard let zAcceleration = sample.zAcceleration else { continue }
            guard location.horizontalAccuracy > 0 else { continue }
            guard location.verticalAccuracy > 0 else { continue }

            includedTypes.insert(bucket)

            var line = ""
            line += "\(bucket.rawValue),\(stepHz),\(xyAcceleration),\(zAcceleration),\(sample.movingState.rawValue),"
            line += "\(location.verticalAccuracy),\(location.horizontalAccuracy),\(location.speed),\(location.course),"
            line += "\(location.coordinate.latitude),\(location.coordinate.longitude),\(location.altitude),\(sample.heartRate ?? -1),"
            line += "\(sample.timeOfDay),\(sample.sinceVisitStart)"

            try line.appendLineTo(csvFile)
            samplesCount += 1
        }

        return (samplesCount, includedTypes)
    }

    // MARK: - Samples

    // 2026-12-19T00:00:00Z in seconds since the reference date (1797638400 − 978307200)
    private static let t0: TimeInterval = 819_331_200

    /// A sample every guard passes unless an argument says otherwise. The coordinates are made up.
    private static func sample(
        _ index: Int,
        type: ActivityType? = .walking,
        located: Bool = true,
        latitude: Double = 12.345_678_9,
        longitude: Double = 98.765_432_1,
        altitude: Double = 41.375,
        horizontalAccuracy: Double = 8.5,
        verticalAccuracy: Double = 4.25,
        speed: Double = 1.37,
        course: Double = 211.5,
        stepHz: Double? = 1.83,
        xyAcceleration: Double? = 0.0471,
        zAcceleration: Double? = 0.0123,
        heartRate: Double? = nil,
        movingState: MovingState = .moving
    ) -> LocomotionSample {
        let date = Date(timeIntervalSinceReferenceDate: t0 + Double(index) * 6.125)
        let location = located ? CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: verticalAccuracy,
            course: course,
            speed: speed,
            timestamp: date
        ) : nil
        var sample = LocomotionSample(date: date, movingState: movingState, recordingState: .recording, location: location)
        sample.confirmedActivityType = type
        sample.stepHz = stepHz
        sample.xyAcceleration = xyAcceleration
        sample.zAcceleration = zAcceleration
        sample.heartRate = heartRate
        return sample
    }

    /// Samples that differ from a good one in one respect each, and that the training CSV leaves out.
    /// The name says which guard the sample is built for.
    private static let refused: [(name: String, sample: LocomotionSample)] = [
        ("no confirmed type", sample(100, type: nil)),
        ("no location", sample(101, located: false)),
        ("null island", sample(102, latitude: 0, longitude: 0)),
        ("latitude out of range", sample(103, latitude: 95)),
        ("horizontal accuracy below zero", sample(104, horizontalAccuracy: -1)),
        ("speed below zero", sample(105, speed: -1)),
        ("course below zero", sample(106, course: -1)),
        ("no stepHz", sample(107, stepHz: nil)),
        ("no xyAcceleration", sample(108, xyAcceleration: nil)),
        ("no zAcceleration", sample(109, zAcceleration: nil)),
        ("horizontal accuracy of zero", sample(110, horizontalAccuracy: 0)),
        ("vertical accuracy of zero", sample(111, verticalAccuracy: 0)),
        ("vertical accuracy below zero", sample(112, verticalAccuracy: -1)),
    ]

    /// Samples the training CSV takes: several types, awkward numbers, a heart rate and none.
    private static let taken: [LocomotionSample] = [
        sample(0),
        sample(1, type: .stationary, speed: 0, course: 0, stepHz: 0, xyAcceleration: 0, zAcceleration: 0, movingState: .stationary),
        sample(2, type: .car, altitude: -12.5, speed: 27.777_777_777_777_78, course: 359.999, heartRate: 71),
        sample(3, type: .cycling, latitude: -45.000_000_1, longitude: -179.999_999_9, speed: 6.02e-5, heartRate: 148.5),
        sample(4, type: .golf, altitude: 8848.86, horizontalAccuracy: 1_414.213_562_373_095, verticalAccuracy: 0.000_1),
        sample(5, type: .walking, stepHz: 1.0 / 3.0, xyAcceleration: 1e-7, zAcceleration: 123_456_789.125, movingState: .uncertain),
        sample(6, type: .stationary, speed: 0, course: 0, stepHz: 0, movingState: .stationary),
        sample(7, type: .walking),
    ]

    /// Types with no BD0 bucket: in the model CSV, left out of the BD0 one.
    private static let unbucketed: [LocomotionSample] = [
        sample(200, type: .bogus),
        sample(201, type: .unknown),
    ]

    /// Taken and refused samples in turn, then the taken ones again and the two with no bucket.
    private static var mixed: [LocomotionSample] {
        var samples: [LocomotionSample] = []
        for (index, refusedSample) in refused.enumerated() {
            samples.append(taken[index % taken.count])
            samples.append(refusedSample.sample)
        }
        samples.append(contentsOf: taken)
        samples.append(contentsOf: unbucketed)
        return samples
    }

    /// A line of these samples is around 100 bytes: a chunk size of 1 writes every line, 150 every
    /// second one, 1,000 and 4,096 every several, and the real one writes these small files once.
    private static let chunkSizes = [1, 150, 1_000, 4_096, ActivityTypesManager.CSVLineBuffer.defaultFlushThreshold]

    private func temporaryFile() -> URL {
        directory.appendingPathComponent(UUID().uuidString)
    }

    private func lineCount(_ url: URL) throws -> Int {
        try Data(contentsOf: url).filter { $0 == 0x0A }.count
    }

    /// How many writes a run of whole lines should take at a chunk size, worked out from the bytes
    /// alone: a write whenever the lines gathered since the last one reach the chunk size, and one
    /// more for any left at the end.
    private func expectedWrites(for lines: Data, chunkSize: Int) -> Int {
        var writes = 0
        var waiting = 0
        for byte in lines {
            waiting += 1
            if byte == 0x0A, waiting >= chunkSize {
                writes += 1
                waiting = 0
            }
        }
        return waiting > 0 ? writes + 1 : writes
    }

    // MARK: - The samples are what they claim to be

    /// By the per-line form itself: each refused sample is left out, each taken one goes in.
    func testTheSamplesDoWhatTheirNamesSay() throws {
        for (name, sample) in Self.refused {
            let (url, added, types) = try Self.perLineExportCSV(samples: [sample])
            madeFiles.append(url)
            XCTAssertEqual(added, 0, "\(name): the per-line model export took it")
            XCTAssertTrue(types.isEmpty, name)

            let bd0File = temporaryFile()
            let (bd0Added, _) = try Self.perLineExportBD0CSV(samples: [sample], to: bd0File)
            XCTAssertEqual(bd0Added, 0, "\(name): the per-line BD0 export took it")
        }

        let (url, added, _) = try Self.perLineExportCSV(samples: Self.taken)
        madeFiles.append(url)
        XCTAssertEqual(added, Self.taken.count)

        for sample in Self.unbucketed {
            let (modelFile, modelAdded, _) = try Self.perLineExportCSV(samples: [sample])
            madeFiles.append(modelFile)
            XCTAssertEqual(modelAdded, 1, "a type with no BD0 bucket still goes into a model's CSV")

            let (bd0Added, _) = try Self.perLineExportBD0CSV(samples: [sample], to: temporaryFile())
            XCTAssertEqual(bd0Added, 0, "a type with no BD0 bucket is left out of the BD0 CSV")
        }

        // the sample with a horizontal accuracy of zero is there for the `> 0` guard, so it must
        // get past the usable-coordinate guard before it, which a negative accuracy does not
        XCTAssertEqual(Self.refused[10].name, "horizontal accuracy of zero")
        XCTAssertTrue(Self.refused[10].sample.location!.hasUsableCoordinate)
        XCTAssertEqual(Self.refused[4].name, "horizontal accuracy below zero")
        XCTAssertFalse(Self.refused[4].sample.location!.hasUsableCoordinate)
    }

    // MARK: - The model CSV

    func testANewModelCSVIsTheSameFile() throws {
        let (oldFile, oldAdded, oldTypes) = try Self.perLineExportCSV(samples: Self.mixed)
        madeFiles.append(oldFile)
        let old = try Data(contentsOf: oldFile)

        // 13 refused among them; the 13 + 8 taken and the 2 with no bucket go in, under the header
        XCTAssertEqual(oldAdded, 23)
        XCTAssertEqual(try lineCount(oldFile), 24)

        // the per-line form made a write for each of the 24 lines
        XCTAssertEqual(expectedWrites(for: old, chunkSize: 1), 24)

        for chunkSize in Self.chunkSizes {
            let (newFile, newAdded, newTypes, newWrites) = try ActivityTypesManager.exportCSV(samples: Self.mixed, flushThreshold: chunkSize)
            madeFiles.append(newFile)
            XCTAssertEqual(try Data(contentsOf: newFile), old, "chunk size \(chunkSize)")
            XCTAssertEqual(newAdded, oldAdded, "chunk size \(chunkSize)")
            XCTAssertEqual(newTypes, oldTypes, "chunk size \(chunkSize)")
            XCTAssertEqual(newWrites, expectedWrites(for: old, chunkSize: chunkSize), "chunk size \(chunkSize)")
        }

        // and with no chunk size given, as `update(model:)` calls it: the whole of this small file in one write
        let (defaultFile, defaultAdded, defaultTypes, defaultWrites) = try ActivityTypesManager.exportCSV(samples: Self.mixed)
        madeFiles.append(defaultFile)
        XCTAssertEqual(try Data(contentsOf: defaultFile), old)
        XCTAssertEqual(defaultAdded, oldAdded)
        XCTAssertEqual(defaultTypes, oldTypes)
        XCTAssertEqual(defaultWrites, 1)
    }

    /// `update(model:)` exports a model's samples and then, when they are all of one moving type,
    /// one made-up stationary sample onto the end of the same file.
    func testLinesAddedToAModelCSVAreTheSameFile() throws {
        let first = Array(Self.mixed.prefix(11))
        let second = [Self.taken[1]]

        let (oldFile, oldFirstAdded, _) = try Self.perLineExportCSV(samples: first)
        madeFiles.append(oldFile)
        let beforeSecond = try Data(contentsOf: oldFile)
        let (_, oldSecondAdded, oldSecondTypes) = try Self.perLineExportCSV(samples: second, appendingTo: oldFile)
        let old = try Data(contentsOf: oldFile)
        XCTAssertEqual(try lineCount(oldFile), 1 + oldFirstAdded + 1)

        for chunkSize in Self.chunkSizes {
            let (newFile, newFirstAdded, _, newFirstWrites) = try ActivityTypesManager.exportCSV(samples: first, flushThreshold: chunkSize)
            madeFiles.append(newFile)
            let (newSecondFile, newSecondAdded, newSecondTypes, newSecondWrites) = try ActivityTypesManager.exportCSV(samples: second, appendingTo: newFile, flushThreshold: chunkSize)
            XCTAssertEqual(newSecondFile, newFile, "chunk size \(chunkSize)")
            XCTAssertEqual(try Data(contentsOf: newFile), old, "chunk size \(chunkSize)")
            XCTAssertEqual(newFirstAdded, oldFirstAdded, "chunk size \(chunkSize)")
            XCTAssertEqual(newSecondAdded, oldSecondAdded, "chunk size \(chunkSize)")
            XCTAssertEqual(newSecondTypes, oldSecondTypes, "chunk size \(chunkSize)")
            XCTAssertEqual(newFirstWrites, expectedWrites(for: beforeSecond, chunkSize: chunkSize), "chunk size \(chunkSize)")
            // the one added line is one write, whatever the chunk size
            XCTAssertEqual(newSecondWrites, 1, "chunk size \(chunkSize)")
        }
    }

    func testNothingToAddLeavesAModelCSVAsItWas() throws {
        let refusedOnly = Self.refused.map(\.sample)

        let (oldFile, _, _) = try Self.perLineExportCSV(samples: Self.taken)
        madeFiles.append(oldFile)
        let before = try Data(contentsOf: oldFile)
        let (_, oldAdded, _) = try Self.perLineExportCSV(samples: refusedOnly, appendingTo: oldFile)
        XCTAssertEqual(oldAdded, 0)
        XCTAssertEqual(try Data(contentsOf: oldFile), before)

        let (newFile, _, _, _) = try ActivityTypesManager.exportCSV(samples: Self.taken)
        madeFiles.append(newFile)
        XCTAssertEqual(try Data(contentsOf: newFile), before)
        let (_, newAdded, newTypes, newWrites) = try ActivityTypesManager.exportCSV(samples: refusedOnly, appendingTo: newFile)
        XCTAssertEqual(newAdded, 0)
        XCTAssertTrue(newTypes.isEmpty)
        XCTAssertEqual(newWrites, 0)
        XCTAssertEqual(try Data(contentsOf: newFile), before)
        let (_, emptyAdded, _, emptyWrites) = try ActivityTypesManager.exportCSV(samples: [], appendingTo: newFile)
        XCTAssertEqual(emptyAdded, 0)
        XCTAssertEqual(emptyWrites, 0)
        XCTAssertEqual(try Data(contentsOf: newFile), before)
    }

    func testAModelCSVOfNoSamplesIsItsHeaderLine() throws {
        for samples in [[], Self.refused.map(\.sample)] {
            let (oldFile, oldAdded, _) = try Self.perLineExportCSV(samples: samples)
            madeFiles.append(oldFile)
            let (newFile, newAdded, newTypes, newWrites) = try ActivityTypesManager.exportCSV(samples: samples)
            madeFiles.append(newFile)
            XCTAssertEqual(newWrites, 1)

            let new = try Data(contentsOf: newFile)
            XCTAssertEqual(new, try Data(contentsOf: oldFile))
            XCTAssertEqual(String(decoding: new, as: UTF8.self), "confirmedActivityType,stepHz,xyAcceleration,zAcceleration,movingState,verticalAccuracy,horizontalAccuracy,speed,course,latitude,longitude,altitude,heartRate,timeOfDay,sinceVisitStart\n")
            XCTAssertEqual(newAdded, oldAdded)
            XCTAssertEqual(newAdded, 0)
            XCTAssertTrue(newTypes.isEmpty)
        }
    }

    /// Enough lines to pass the real chunk size more than once: 30,000 samples, each of the eight
    /// taken ones in turn.
    func testALargeModelCSVIsTheSameFile() throws {
        let samples = (0..<30_000).map { Self.taken[$0 % Self.taken.count] }

        let (oldFile, oldAdded, oldTypes) = try Self.perLineExportCSV(samples: samples)
        madeFiles.append(oldFile)
        let old = try Data(contentsOf: oldFile)
        XCTAssertGreaterThan(old.count, 2 * ActivityTypesManager.CSVLineBuffer.defaultFlushThreshold, "the file must pass the chunk size twice for this test to mean anything")

        let (newFile, newAdded, newTypes, newWrites) = try ActivityTypesManager.exportCSV(samples: samples)
        madeFiles.append(newFile)
        XCTAssertEqual(try Data(contentsOf: newFile), old)
        XCTAssertEqual(newAdded, oldAdded)
        XCTAssertEqual(newAdded, 30_000)
        XCTAssertEqual(newTypes, oldTypes)

        // the per-line form made 30,001 writes of this file; at the real chunk size it is a write
        // for each MiB or so
        let chunkSize = ActivityTypesManager.CSVLineBuffer.defaultFlushThreshold
        XCTAssertEqual(newWrites, expectedWrites(for: old, chunkSize: chunkSize))
        XCTAssertGreaterThanOrEqual(newWrites, 2)
        XCTAssertLessThanOrEqual(newWrites, old.count / chunkSize + 1)
    }

    // MARK: - The BD0 CSV

    func testABD0CSVIsTheSameFile() throws {
        let oldFile = temporaryFile()
        let (oldAdded, oldTypes) = try Self.perLineExportBD0CSV(samples: Self.mixed, to: oldFile)
        let old = try Data(contentsOf: oldFile)

        // as the model CSV, less the two with no bucket
        XCTAssertEqual(oldAdded, 21)
        XCTAssertEqual(try lineCount(oldFile), 22)
        // golf is written as walking
        XCTAssertEqual(oldTypes, [.walking, .stationary, .car, .cycling])

        for chunkSize in Self.chunkSizes {
            let newFile = temporaryFile()
            let (newAdded, newTypes, newWrites) = try ActivityTypesManager.exportBD0CSV(samples: Self.mixed, to: newFile, flushThreshold: chunkSize)
            XCTAssertEqual(try Data(contentsOf: newFile), old, "chunk size \(chunkSize)")
            XCTAssertEqual(newAdded, oldAdded, "chunk size \(chunkSize)")
            XCTAssertEqual(newTypes, oldTypes, "chunk size \(chunkSize)")
            XCTAssertEqual(newWrites, expectedWrites(for: old, chunkSize: chunkSize), "chunk size \(chunkSize)")
        }

        let defaultFile = temporaryFile()
        let (defaultAdded, defaultTypes, defaultWrites) = try ActivityTypesManager.exportBD0CSV(samples: Self.mixed, to: defaultFile)
        XCTAssertEqual(try Data(contentsOf: defaultFile), old)
        XCTAssertEqual(defaultAdded, oldAdded)
        XCTAssertEqual(defaultTypes, oldTypes)
        XCTAssertEqual(defaultWrites, 1)
    }

    func testABD0CSVOfNoSamplesIsItsHeaderLine() throws {
        let oldFile = temporaryFile()
        let (oldAdded, _) = try Self.perLineExportBD0CSV(samples: [], to: oldFile)
        let newFile = temporaryFile()
        let (newAdded, newTypes, newWrites) = try ActivityTypesManager.exportBD0CSV(samples: [], to: newFile)

        XCTAssertEqual(newWrites, 1)
        XCTAssertEqual(try Data(contentsOf: newFile), try Data(contentsOf: oldFile))
        XCTAssertEqual(try lineCount(newFile), 1)
        XCTAssertEqual(newAdded, oldAdded)
        XCTAssertEqual(newAdded, 0)
        XCTAssertTrue(newTypes.isEmpty)
    }

    // MARK: - The writes

    /// 30,000 lines of 100 characters are 101 bytes each with their line feed, 3,030,000 in all.
    /// At the chunk size of 1,048,576 a write goes out when 10,382 lines have gathered
    /// (10,382 × 101 = 1,048,582), which happens twice, and the 9,236 left go at the end: three
    /// writes where the per-line form made 30,000.
    func testLinesReachTheFileInChunks() throws {
        let line = String(repeating: "x", count: 100)
        let file = temporaryFile()

        let writes = try ActivityTypesManager.CSVLineBuffer.write(to: file) { buffer in
            for _ in 0..<30_000 { try buffer.append(line) }
        }

        XCTAssertEqual(writes, 3)

        let data = try Data(contentsOf: file)
        XCTAssertEqual(data.count, 3_030_000)
        XCTAssertEqual(data, Data(String(repeating: line + "\n", count: 30_000).utf8))
    }

    func testAChunkSizeOfOneWritesEveryLine() throws {
        let file = temporaryFile()
        let writes = try ActivityTypesManager.CSVLineBuffer.write(to: file, flushThreshold: 1) { buffer in
            for index in 0..<25 { try buffer.append("line \(index)") }
        }
        XCTAssertEqual(writes, 25)
        XCTAssertEqual(try lineCount(file), 25)
    }

    func testNoLinesMakeNoWriteAndNoFile() throws {
        let file = temporaryFile()
        let writes = try ActivityTypesManager.CSVLineBuffer.write(to: file) { _ in }
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAnEmptyLineIsALineFeed() throws {
        let file = temporaryFile()
        let writes = try ActivityTypesManager.CSVLineBuffer.write(to: file) { buffer in
            try buffer.append("")
            try buffer.append("ü,é")
        }
        XCTAssertEqual(writes, 1)

        let perLineFile = temporaryFile()
        try "".appendLineTo(perLineFile)
        try "ü,é".appendLineTo(perLineFile)
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: perLineFile))
        XCTAssertEqual(try Data(contentsOf: file), Data("\nü,é\n".utf8))
    }

    /// A body that throws leaves the file with the chunks already written and nothing more.
    func testAThrowingBodyWritesNoMore() throws {
        struct Stop: Error {}
        let file = temporaryFile()

        XCTAssertThrowsError(try ActivityTypesManager.CSVLineBuffer.write(to: file, flushThreshold: 10) { buffer in
            try buffer.append("0123456789")     // 11 bytes with its line feed: written at once
            try buffer.append("abc")            // 4 bytes: waiting
            throw Stop()
        })

        XCTAssertEqual(try Data(contentsOf: file), Data("0123456789\n".utf8))
    }
}
