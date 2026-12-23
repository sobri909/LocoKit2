//
//  ActivityTypesManager.swift
//  
//
//  Created by Matt Greenfield on 5/11/22.
//

import Foundation
import BackgroundTasks
import CoreLocation
import TabularData
import CoreML
import GRDB
#if !targetEnvironment(simulator)
import CreateML
#endif

@ActivityTypesActor
public enum ActivityTypesManager {
    
    // MARK: - Task Configuration

    nonisolated
    public static let taskIdentifier = "com.bigpaua.Arc.activityTypeModelUpdates"

    // MARK: - Queueing Model Updates

    public static func queueUpdatesForModelsContaining(_ samples: [LocomotionSample]) {
        var lastD2Model: ActivityTypesModel?
        var models: Set<ActivityTypesModel> = []

        for sample in samples where sample.confirmedActivityType != nil {
            guard sample.hasUsableCoordinate, let coordinate = sample.location?.coordinate else { continue }

            if let lastD2Model, lastD2Model.contains(coordinate: coordinate) {
                continue
            }

            let d2model = ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 2)
            models.insert(d2model)
            lastD2Model = d2model

            models.insert(ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 1))
            models.insert(ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 0))
        }

        do {
            try Database.pool.write { db in
                for var model in models {
                    try model.updateChanges(db) {
                        $0.needsUpdate = true
                    }
                }
            }

        } catch {
            Log.error(error, subsystem: .database)
        }
    }

    // MARK: - Background Task Management

    @MainActor
    public static func registerModelUpdatesTask() {
        let taskDefinition = BackgroundTaskDefinition(
            identifier: taskIdentifier,
            displayName: "activity model updates",
            minimumDelay: .hours(1),
            requiresNetwork: false,
            requiresPower: true,
            foregroundThreshold: .days(2),
            workHandler: processModelsForBackground
        )
        
        BackgroundTasksManager.add(task: taskDefinition)
    }
    
    private static func processModelsForBackground() async throws {
        // BIG-752: a model whose needsUpdate write fails, or whose update is refused as a duplicate, was
        // fetched again at once and forever. One attempt per model per run: the fetch excludes the keys
        // already tried, so a model re-flagged mid-run waits for the next run and the others still get theirs.
        var attempted: Set<String> = []
        while true {
            if Task.isCancelled { throw CancellationError() }
            
            // get prioritised model to update (one at a time)
            let model = await fetchNextModelToUpdate(excluding: attempted)
            
            // no more models to update? we're done
            guard let model else { return }

            guard attempted.insert(model.geoKey).inserted else {
                Log.error("ActivityTypesManager.processModelsForBackground: \(model.geoKey) came back despite the exclusion; stopping this run", subsystem: .activitytypes)
                return
            }
            
            await updateModel(geoKey: model.geoKey)
        }
    }
    
    private static func fetchNextModelToUpdate(excluding attempted: Set<String> = []) async -> ActivityTypesModel? {

        // CD0 update interval for already "complete" models
        let cd0UpdateInterval: TimeInterval = .days(7)

        // CD0 update interval for "incomplete" moels
        let cd0FrequentUpdateInterval: TimeInterval = .days(1)

        do {
            return try await Database.pool.read { db in
                try ActivityTypesModel
                    .filter(
                        sql: """
                        needsUpdate = 1 AND 
                        (depth > 0 OR 
                         (depth = 0 AND 
                          (lastUpdated IS NULL OR 
                           (totalSamples < ? AND lastUpdated < datetime('now', '-\(Int(cd0FrequentUpdateInterval)) seconds')) OR
                           (totalSamples >= ? AND lastUpdated < datetime('now', '-\(Int(cd0UpdateInterval)) seconds'))
                          )
                         )
                        )
                        """,
                        arguments: [ActivityTypesModel.modelMinTrainingSamples[0]!, ActivityTypesModel.modelMinTrainingSamples[0]!]
                    )
                    .filter { !attempted.contains($0.geoKey) }
                    .order { [$0.depth.desc, $0.totalSamples.asc] }
                    .fetchOne(db)
            }
            
        } catch {
            Log.error(error, subsystem: .database)
            return nil
        }
    }
    
    public static func fetchPendingModelGeoKeys() async throws -> [String] {
        return try await Database.pool.read { db in
            let request = ActivityTypesModel
                .select(\.geoKey)
                .filter { $0.needsUpdate == true }
                .order { [$0.depth.desc, $0.totalSamples.asc] }
            return try String.fetchAll(db, request)
        }
    }
    
    public static func deleteAllModels() async throws {
        // first clear from memory cache
        ActivityClassifier.clearModels()
        
        // then remove from database
        try await Database.pool.write { db in
            _ = try ActivityTypesModel.deleteAll(db)
        }
        
        // then delete model files
        let manager = FileManager.default
        if let files = try? manager.contentsOfDirectory(at: MLModelCache.modelsDir, includingPropertiesForKeys: nil) {
            for file in files {
                if file.lastPathComponent.hasPrefix("CD") {
                    try? manager.removeItem(at: file)
                }
            }
        }
        
        Log.info("Deleted all ActivityTypesModels", subsystem: .activitytypes)
    }

    public static func updateModel(geoKey: String) async {
        do {
            let model = try await Database.pool.read {
                try ActivityTypesModel.fetchOne($0, key: geoKey)
            }
            if let model {
                guard let handle = OperationRegistry.startOperation(
                    .activityTypes,
                    operation: updateOperationName,
                    objectKey: model.geoKey,
                    rejectDuplicates: true,
                    maxConcurrent: maxConcurrentModelUpdates
                ) else {
                    Log.debug("Skipping duplicate ActivityTypesManager.updateModel(geoKey:) for \(model.geoKey)", subsystem: .activitytypes)
                    return
                }
                defer { OperationRegistry.endOperation(handle) }

                // remove from queue immediately, before the detached training task begins,
                // to prevent the background loop from re-fetching this model while it's being updated
                try await Database.pool.write { db in
                    var mutableModel = model
                    try mutableModel.updateChanges(db) {
                        $0.needsUpdate = false
                    }
                }

                await update(model: model)
            }
            
        } catch {
            Log.error(error, subsystem: .database)
        }
    }
    
    static let maxConcurrentModelUpdates = 3
    static let updateOperationName = "ActivityTypesManager.updateModel(geoKey:)"
    static let immediateUpdateOperationName = "ActivityTypesManager.immediateUpdate"

    /// Immediate (foreground-triggered) updates: one at a time. A training run fetches up to
    /// 250k samples and builds a boosted-tree model; three of those while the user scrolls a
    /// new region is a memory question (BIG-794 review). The background loop keeps its cap.
    static let maxImmediateModelUpdates = 1

    public static func processModelUpdate(model: ActivityTypesModel, fileMissing: Bool = false) {
        guard model.needsUpdate else { return }

        let shouldUpdateImmediately = fileMissing || (model.depth == 2 && model.completenessScore < 0.1)

        if shouldUpdateImmediately {
            // BIG-794: the slot is claimed HERE, synchronously, under its own operation name.
            // The old gate counted the whole .activityTypes category (classification passes
            // register there too, so three of them blocked every immediate update), and a
            // count-then-spawn check let several models from one refreshModels pass each see
            // zero and all start training (review). updateModel's own maxConcurrent stays
            // as the cap for the background loop.
            guard let slot = OperationRegistry.startOperation(
                .activityTypes,
                operation: immediateUpdateOperationName,
                objectKey: model.geoKey,
                maxConcurrent: maxImmediateModelUpdates
            ) else { return }
            let geoKey = model.geoKey
            Task(priority: .utility) {
                defer { OperationRegistry.endOperation(slot) }

                // BIG-614: an immediate build is foreground work (up to 250k samples fetched and a
                // model trained). Nothing asked for one in the background while the classifier
                // refused to run there; the background pass now can, by meeting a region with no
                // model file. The check is here, and not in the pass, so that it holds for every
                // caller. The model keeps `needsUpdate`, and the next classify with the app open
                // starts the build (`startDeferredImmediateUpdates`).
                if await BackgroundClassifier.appIsInBackground() {
                    deferredImmediateUpdates.insert(geoKey)
                    Log.info("ActivityTypesManager: immediate update of [\(geoKey)] left for the foreground", subsystem: .activitytypes)
                    return
                }

                await updateModel(geoKey: geoKey)
            }
        }
    }

    /// Models whose immediate build was asked for with the app in the background (BIG-614).
    private(set) static var deferredImmediateUpdates: Set<String> = []

    /// Asks again for the builds left by `processModelUpdate` in the background. Called by the
    /// classifier at each foreground batch; with nothing deferred it is one check.
    ///
    /// Without this a deferred build would wait out the hour for which a model with no file is set
    /// aside (`MLModelCache.unavailableMarks`): the background pass has already spent that model's
    /// one ask of the hour. Highest depth first, as the classifier asks, since one immediate build
    /// runs at a time and the rest wait for the scheduled updates, as they do in the foreground.
    static func startDeferredImmediateUpdates() {
        if deferredImmediateUpdates.isEmpty { return }

        let geoKeys = deferredImmediateUpdates.sorted(by: >)
        deferredImmediateUpdates.removeAll()

        for geoKey in geoKeys {
            guard let model = try? Database.pool.read({ try ActivityTypesModel.fetchOne($0, key: geoKey) }) else { continue }
            processModelUpdate(model: model, fileMissing: true)
        }
    }

    // MARK: - Model building

#if targetEnvironment(simulator)
    static func update(model: ActivityTypesModel) async {
        print("SIMULATOR DOESN'T SUPPORT MODEL UPDATES")
    }
#else
    static func update(model: ActivityTypesModel) async {
        if model.geoKey.hasPrefix("B") { return }
        if Task.isCancelled { return }

        // run heavy training work off-actor to avoid blocking classification
        let trained = await Task.detached(priority: .utility) { [model] () -> Bool in
            Log.debug("UPDATING: \(model.geoKey)", subsystem: .activitytypes)

            let manager = FileManager.default
            let tempModelFile = manager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mlmodel")
            var csvFile: URL?

            // BIG-530: clean up training artefacts in tmp/ on all exit paths
            // (success, throw, early return). iOS doesn't actively purge tmp/,
            // so files left here accumulate indefinitely — single training cycle
            // can leave ~40-50MB CSV behind, hundreds of those become GBs.
            defer {
                try? manager.removeItem(at: tempModelFile)
                if let csvFile { try? manager.removeItem(at: csvFile) }
            }

            do {
                var samplesCount = 0
                var includedTypes: Set<ActivityType> = []

                let start = Date()
                let samples = try await fetchTrainingSamples(for: model)
                Log.debug("UPDATING: \(model.geoKey), SAMPLES BATCH: \(samples.count), duration: \(start.age)", subsystem: .activitytypes)

                let (url, samplesAdded, typesAdded, writes) = try exportCSV(samples: samples, appendingTo: csvFile)
                Log.debug("UPDATING: \(model.geoKey), CSV EXPORT: \(samplesAdded) samples in \(writes) writes, elapsed: \(start.age)", subsystem: .activitytypes)
                csvFile = url
                samplesCount += samplesAdded
                includedTypes.formUnion(typesAdded)

                // if includedTypes only has one type and it's not stationary, throw in a fake stationary sample
                if samplesCount > 0 && includedTypes.count == 1 && !includedTypes.contains(.stationary) {
                    Log.debug("UPDATING: \(model.geoKey), ADDING FAKE STATIONARY SAMPLE", subsystem: .activitytypes)

                    let fakeLocation = CLLocation(
                        coordinate: model.centerCoordinate,
                        altitude: 0,
                        horizontalAccuracy: 10,
                        verticalAccuracy: 10,
                        course: 0,
                        speed: 0,
                        timestamp: .now
                    )

                    var fakeSample = LocomotionSample(
                        date: .now,
                        movingState: .stationary,
                        recordingState: .recording,
                        location: fakeLocation
                    )
                    fakeSample.confirmedActivityType = .stationary
                    fakeSample.xyAcceleration = 0
                    fakeSample.zAcceleration = 0
                    fakeSample.stepHz = 0

                    let (url, samplesAdded, typesAdded, _) = try exportCSV(samples: [fakeSample], appendingTo: csvFile)
                    csvFile = url
                    samplesCount += samplesAdded
                    includedTypes.formUnion(typesAdded)
                }

                guard samplesCount > 0, includedTypes.count > 1 else {
                    Log.debug("SKIPPED: \(model.geoKey) (samples: \(samplesCount), includedTypes: \(includedTypes.count))", subsystem: .activitytypes)
                    try? await Database.pool.write { [samplesCount] db in
                        var mutableModel = model
                        try mutableModel.updateChanges(db) {
                            $0.totalSamples = samplesCount
                            $0.accuracyScore = nil
                            $0.lastUpdated = .now
                            $0.needsUpdate = false
                        }
                    }
                    return false
                }

                guard let csvFile else {
                    Log.error("Missing CSV file for model build", subsystem: .activitytypes)
                    return false
                }

                let dataFrame = try DataFrame(contentsOfCSVFile: csvFile)
                Log.debug("UPDATING: \(model.geoKey), TRAINING START: \(samplesCount) samples, \(includedTypes.count) types, elapsed: \(start.age)", subsystem: .activitytypes)
                let classifier = try MLBoostedTreeClassifier(trainingData: dataFrame, targetColumn: "confirmedActivityType")
                Log.debug("UPDATING: \(model.geoKey), TRAINING DONE, elapsed: \(start.age)", subsystem: .activitytypes)

                do {
                    try FileManager.default.createDirectory(at: MLModelCache.modelsDir, withIntermediateDirectories: true, attributes: nil)
                } catch {
                    Log.error("Couldn't create MLModels directory", subsystem: .activitytypes)
                }

                try classifier.write(to: tempModelFile)
                let compiledModelFile = try await MLModel.compileModel(at: tempModelFile)
                _ = try manager.replaceItemAt(MLModelCache.getModelURLFor(filename: model.filename), withItemAt: compiledModelFile)
                Log.debug("UPDATING: \(model.geoKey), COMPILE DONE, elapsed: \(start.age)", subsystem: .activitytypes)

                let accuracy = 1.0 - classifier.validationMetrics.classificationError
                try? await Database.pool.write { [samplesCount] db in
                    var mutableModel = model
                    try mutableModel.updateChanges(db) {
                        $0.totalSamples = samplesCount
                        $0.accuracyScore = accuracy
                        $0.lastUpdated = .now
                        $0.needsUpdate = false
                    }
                }

                let completeness = min(1.0, Double(samplesCount) / Double(ActivityTypesModel.modelMinTrainingSamples[model.depth]!))
                Log.info("UPDATED: \(model.geoKey) (samples: \(samplesCount), accuracy: \(String(format: "%.2f", accuracy)), completeness: \(String(format: "%.2f", completeness)), includedTypes: \(includedTypes.count))", subsystem: .activitytypes)

                return true

            } catch {
                Log.error(error, subsystem: .activitytypes)
                return false
            }
        }.value

        if Task.isCancelled { return }

        // only cache reload and classifier invalidation need the actor
        if trained {
            try? model.reloadModel()
            ActivityClassifier.invalidateModel(geoKey: model.geoKey)
        }
    }
#endif

    // MARK: - BD0 Training

#if targetEnvironment(simulator)
    public nonisolated static func trainBD0() async throws -> URL {
        fatalError("BD0 training requires a real device")
    }
#else
    public nonisolated static func trainBD0() async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            // BIG-530: clean up training artefacts in tmp/ on all exit paths.
            // iOS doesn't actively purge tmp/. compileModel writes the compiled
            // .mlmodelc there too — copyItem to Documents leaves the source.
            let csvFile = FileManager.default.temporaryDirectory.appendingPathComponent("BD0_training.csv")
            let tempModelFile = FileManager.default.temporaryDirectory.appendingPathComponent("BD0.mlmodel")
            var compiledModelFile: URL?
            defer {
                try? FileManager.default.removeItem(at: csvFile)
                try? FileManager.default.removeItem(at: tempModelFile)
                if let compiledModelFile { try? FileManager.default.removeItem(at: compiledModelFile) }
            }

            print("BD0: Fetching training samples...")

            let samples = try Database.pool.read { db in
                try LocomotionSample
                    .filter(sql: """
                        confirmedActivityType IS NOT NULL
                        AND likely(xyAcceleration IS NOT NULL)
                        AND likely(zAcceleration IS NOT NULL)
                        AND likely(stepHz IS NOT NULL)
                        """)
                    .order(\.date.desc)
                    .limit(ActivityTypesModel.modelMaxTrainingSamples[0]!)
                    .fetchAll(db)
            }

            print("BD0: Fetched \(samples.count) samples, exporting CSV...")

            // csvFile + tempModelFile declared at top of closure for defer cleanup
            try? FileManager.default.removeItem(at: csvFile)

            let (samplesCount, includedTypes, writes) = try exportBD0CSV(samples: samples, to: csvFile)

            print("BD0: Exported \(samplesCount) samples with \(includedTypes.count) types in \(writes) writes")

            guard samplesCount > 0, includedTypes.count > 1 else {
                throw NSError(domain: "ActivityTypes", code: 0, userInfo: [
                    NSLocalizedDescriptionKey: "Insufficient training data: \(samplesCount) samples, \(includedTypes.count) types"
                ])
            }

            print("BD0: Training classifier...")

            let dataFrame = try DataFrame(contentsOfCSVFile: csvFile)
            let classifier = try MLBoostedTreeClassifier(trainingData: dataFrame, targetColumn: "confirmedActivityType")

            let accuracy = 1.0 - classifier.validationMetrics.classificationError
            print("BD0: Trained — accuracy \(String(format: "%.1f%%", accuracy * 100))")

            // write and compile model — tempModelFile declared at top for defer cleanup
            try? FileManager.default.removeItem(at: tempModelFile)
            try classifier.write(to: tempModelFile)
            compiledModelFile = try MLModel.compileModel(at: tempModelFile)
            // shadow with non-Optional for the rest of the scope
            guard let compiledModelFile else { fatalError("unreachable: compiledModelFile assigned above") }

            // copy to Documents for retrieval via Xcode/Files
            let documentsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let outputURL = documentsDir.appendingPathComponent("BD0.mlmodelc")
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try FileManager.default.removeItem(at: outputURL)
            }
            try FileManager.default.copyItem(at: compiledModelFile, to: outputURL)

            print("BD0: Saved to \(outputURL.path)")
            return outputURL
        }.value
    }
#endif

    nonisolated
    private static func fetchTrainingSamples(for model: ActivityTypesModel) async throws -> [LocomotionSample] {
        return try await Database.pool.read { db in
            if model.depth != 0 {
                // Use spatial query with rtree subquery and forced index usage
                // This ensures the rtreeId index is used instead of the date index
                let sql = """
                    SELECT s.* FROM LocomotionSample s INDEXED BY LocomotionSample_on_rtreeId
                    WHERE s.rtreeId IN (
                        SELECT rowid FROM SampleRTree 
                        WHERE latMin >= ? AND latMax <= ? 
                        AND lonMin >= ? AND lonMax <= ?
                    )
                    AND s.confirmedActivityType IS NOT NULL
                    AND likely(s.xyAcceleration IS NOT NULL)
                    AND likely(s.zAcceleration IS NOT NULL)
                    AND likely(s.stepHz IS NOT NULL)
                    ORDER BY s.date DESC
                    LIMIT ?
                    """
                
                return try LocomotionSample.fetchAll(db, sql: sql, arguments: [
                    model.latitudeRange.lowerBound, model.latitudeRange.upperBound,
                    model.longitudeRange.lowerBound, model.longitudeRange.upperBound,
                    ActivityTypesModel.modelMaxTrainingSamples[model.depth]!
                ])

            } else {
                // For depth 0 (global), use the original approach
                let query = LocomotionSample
                    .filter(sql: """
                        confirmedActivityType IS NOT NULL
                        AND likely(xyAcceleration IS NOT NULL)
                        AND likely(zAcceleration IS NOT NULL)
                        AND likely(stepHz IS NOT NULL)
                        """)
                    .order(\.date.desc)
                    .limit(ActivityTypesModel.modelMaxTrainingSamples[model.depth]!)
                
                return try query.fetchAll(db)
            }
        }
    }

    // MARK: - Training CSVs

    /// Lines bound for a CSV file, written to it a chunk at a time.
    ///
    /// A write to the file is an open, a seek to the end, a write and a close (`Data.append(to:)`).
    /// Done for each line, that was one such cycle per sample of a model's CSV (BIG-627). Lines
    /// wait here and go to the file when `flushThreshold` bytes of them have gathered, and once
    /// more at the end if any are still waiting. When nothing throws, the bytes that reach the
    /// file, and their order, are the per-line form's.
    struct CSVLineBuffer {
        static let defaultFlushThreshold = 1 << 20

        private let url: URL
        private let flushThreshold: Int
        private var pending = Data()
        private var writes = 0

        /// Runs `body` with a buffer for `url`, then writes whatever is still waiting, so a caller
        /// cannot leave lines behind. Returns the number of writes made to the file.
        /// If `body` or a write throws, the lines still waiting are not written.
        @discardableResult
        static func write(
            to url: URL,
            flushThreshold: Int = defaultFlushThreshold,
            _ body: (inout CSVLineBuffer) throws -> Void
        ) throws -> Int {
            var buffer = CSVLineBuffer(url: url, flushThreshold: flushThreshold)
            try body(&buffer)
            try buffer.flush()
            return buffer.writes
        }

        private init(url: URL, flushThreshold: Int) {
            self.url = url
            self.flushThreshold = flushThreshold
        }

        /// Adds `line` and a line feed.
        mutating func append(_ line: String) throws {
            pending.append(contentsOf: line.utf8)
            pending.append(0x0A)
            if pending.count >= flushThreshold { try flush() }
        }

        private mutating func flush() throws {
            guard !pending.isEmpty else { return }
            try pending.append(to: url)
            writes += 1
            pending.removeAll(keepingCapacity: true)
        }
    }

    /// Writes the training CSV for `samples`: a new file that starts with the header line, or more
    /// lines on the end of `appendingTo`. Returns the file, how many samples went in, their types,
    /// and how many writes to the file it took.
    nonisolated
    static func exportCSV(
        samples: [LocomotionSample],
        appendingTo: URL? = nil,
        flushThreshold: Int = CSVLineBuffer.defaultFlushThreshold
    ) throws -> (URL, Int, Set<ActivityType>, writes: Int) {
        let modelFeatures = [
            "confirmedActivityType", "stepHz", "xyAcceleration", "zAcceleration", "movingState",
            "verticalAccuracy", "horizontalAccuracy", "speed", "course",
            "latitude", "longitude", "altitude", "heartRate",
            "timeOfDay", "sinceVisitStart"
        ]

        let csvFile = appendingTo ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        var samplesAdded = 0
        var includedTypes: Set<ActivityType> = []

        let writes = try CSVLineBuffer.write(to: csvFile, flushThreshold: flushThreshold) { buffer in
            // header the csv file
            if appendingTo == nil {
                try buffer.append(modelFeatures.joined(separator: ","))
            }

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

                try buffer.append(line)
                samplesAdded += 1
            }
        }

        return (csvFile, samplesAdded, includedTypes, writes)
    }

    /// Writes the BD0 training CSV for `samples` to `csvFile`, header line first. Returns how many
    /// samples went in, which BD0 buckets they fell in, and how many writes to the file it took.
    nonisolated
    static func exportBD0CSV(
        samples: [LocomotionSample],
        to csvFile: URL,
        flushThreshold: Int = CSVLineBuffer.defaultFlushThreshold
    ) throws -> (Int, Set<ActivityType>, writes: Int) {
        let header = "confirmedActivityType,stepHz,xyAcceleration,zAcceleration,movingState,verticalAccuracy,horizontalAccuracy,speed,course,latitude,longitude,altitude,heartRate,timeOfDay,sinceVisitStart"

        var samplesCount = 0
        var includedTypes: Set<ActivityType> = []

        let writes = try CSVLineBuffer.write(to: csvFile, flushThreshold: flushThreshold) { buffer in
            try buffer.append(header)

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

                try buffer.append(line)
                samplesCount += 1
            }
        }

        return (samplesCount, includedTypes, writes)
    }

}
