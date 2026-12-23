//
//  MLModelCache.swift
//  LocoKit2
//
//  Created on 2025-02-27.
//

import Foundation
import CoreML

@ActivityTypesActor
public enum MLModelCache {
    private static var loadedModels: [String: ModelPredictor] = [:]

    // MARK: - Unavailable-model marks (BIG-791/794)

    /// Filenames whose model could not be used — file missing, load threw, or a prediction
    /// timed out — with when. `ActivityTypesModel` is a struct copied into
    /// `ActivityClassifier.models`, so a flag on the model never reaches the next call; this
    /// table is what makes "already tried" stick. A marked model is skipped without a file
    /// probe until the interval passes, so a device with an unusable model pays one probe, one
    /// log line and one `needsUpdate` write per model per interval instead of one per sample
    /// per pass. A rebuild clears the mark (`reloadModelFor`), so a freshly trained model is
    /// used at once; the interval only governs files that stay unusable.
    private static var unavailableMarks: [String: Date] = [:]
    static let unavailableRetryInterval: TimeInterval = .hours(1)

    static func isMarkedUnavailable(filename: String) -> Bool {
        guard let marked = unavailableMarks[filename] else { return false }
        return marked.age < unavailableRetryInterval
    }

    static func markUnavailable(filename: String) {
        unavailableMarks[filename] = .now
    }

    // MARK: - Background marks (BIG-614)

    /// Models that failed inside a background pass: a prediction that timed out or threw there, or a
    /// file that would not load. Kept apart from `unavailableMarks` because a failure in the
    /// background says little about the foreground (the process may have been suspended in the
    /// middle of a prediction, which reads as a timeout), and a shared mark would have the
    /// foreground skip a good model for an hour and cache lesser results. Only passes read these.
    private static var backgroundUnavailableMarks: [String: Date] = [:]

    static func isMarkedUnavailableInBackground(filename: String) -> Bool {
        guard let marked = backgroundUnavailableMarks[filename] else { return false }
        return marked.age < unavailableRetryInterval
    }

    static func markUnavailableInBackground(filename: String) {
        backgroundUnavailableMarks[filename] = .now
    }

    // MARK: - A background pass's own models (BIG-614)

    /// The models background passes have loaded, apart from `loadedModels`. A `ModelPredictor` is
    /// serial, so a caller handed the instance a hung prediction sits on queues behind it and never
    /// returns (`ActivityTypesModel.classify`'s limit decides the outcome and does not end the
    /// call, BIG-1148). With instances of their own, a pass's prediction cannot hold up a classify
    /// made with the app open, and a pass's failure lets go of a copy the foreground never had.
    /// The cost is a second loaded copy of the current region's models while a trip is being
    /// recorded in the background: a pass lets go of the ones for regions the phone has left, and
    /// all of them go at the move to sleep and when a pass finds the app open or the phone
    /// constrained.
    private static var loadedModelsForPasses: [String: ModelPredictor] = [:]

    /// Drops the passes' loaded models whose filenames are not in `filenames`
    /// (`ActivityClassifier.releasePassPredictorsNotInUse`, `releasePassPredictors`).
    static func keepOnlyPassModels(filenames: Set<String>) {
        loadedModelsForPasses = loadedModelsForPasses.filter { filenames.contains($0.key) }
    }

    static func invalidatePassModelFor(filename: String) {
        loadedModelsForPasses.removeValue(forKey: filename)
    }

    static var loadedPassModelFilenames: Set<String> { Set(loadedModelsForPasses.keys) }

    nonisolated
    public static let modelsDir: URL = {
        return try! FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("MLModels", isDirectory: true)
    }()

    @discardableResult
    public static func predictorFor(filename: String, forBackgroundPass: Bool = false) throws -> ModelPredictor? {
        if let cached = forBackgroundPass ? loadedModelsForPasses[filename] : loadedModels[filename] {
            return cached
        }

        do {
            let modelURL = getModelURLFor(filename: filename)
            // BIG-614: predictions now also run in the background, where the GPU is not available
            // to an app. These are boosted-tree models, which Core ML runs on the CPU in any case.
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let newModel = try MLModel(contentsOf: modelURL, configuration: configuration)
            let predictor = ModelPredictor(newModel)
            if forBackgroundPass {
                loadedModelsForPasses[filename] = predictor
            } else {
                loadedModels[filename] = predictor
                unavailableMarks.removeValue(forKey: filename)
            }
            return predictor

        } catch let error as MLModelError {
            let isMissingModelFile = (error as NSError).localizedDescription.contains(".mlmodelc") &&
                (error.code == .io || error.code == .generic)

            // "file not found" errors are just noise
            if isMissingModelFile {
                return nil
            }
            
            throw error
        }
    }
    
    nonisolated
    public static func getModelURLFor(filename: String) -> URL {
        if filename.hasPrefix("B") {
            return Bundle.main.url(forResource: filename, withExtension: nil)!
        }
        return modelsDir.appendingPathComponent(filename)
    }
    
    /// The file has changed or is bad: both copies go, the foreground's and the passes'.
    public static func invalidateModelFor(filename: String) {
        loadedModels.removeValue(forKey: filename)
        loadedModelsForPasses.removeValue(forKey: filename)
    }
    
    public static func reloadModelFor(filename: String) throws {
        invalidateModelFor(filename: filename)
        // a successful load clears the mark; a failed one keeps it. A rebuilt model is new to
        // passes too, so their mark goes with it (BIG-614).
        if try predictorFor(filename: filename) != nil {
            backgroundUnavailableMarks.removeValue(forKey: filename)
        }
    }
}
