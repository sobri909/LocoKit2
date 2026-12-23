//
//  ActivityClassifier.swift
//  
//
//  Created by Matt Greenfield on 2/9/22.
//

import Foundation
import CoreLocation
import CoreML
import UIKit
import Surge
import GRDB

@ActivityTypesActor
public enum ActivityClassifier {
    
    // MARK: - Classifying

    public static func canClassify(_ coordinate: CLLocationCoordinate2D? = nil) -> Bool {
        if let coordinate {
            refreshModels(for: coordinate)
        }
        return !models.isEmpty
    }

    public static func results(for sample: LocomotionSample) async -> ClassifierResults? {
        if let cached = cache.object(forKey: sample.id as NSString) {
            return cached
        }

        // no Core ML in background plz, except for the background pass (BIG-614, `BackgroundClassifier`)
        let isBackgroundPass = BackgroundClassifier.isPassRunning
        if !isBackgroundPass, await BackgroundClassifier.appIsInBackground() { return nil }

        // make sure have suitable classifiers
        if let coordinate = sample.location?.coordinate {
            refreshModels(for: coordinate)
        }

        // highest priorty first (ie CD2 first)
        let classifiers = models.sorted { $0.key > $1.key }.map { $0.value } 

        var combinedResults: ClassifierResults?
        var remainingWeight = 1.0

        for classifier in classifiers {
            // nil = no answer from this model (file missing, load failed, timed out, cancelled);
            // skip it rather than merge an empty result in (BIG-791)
            guard let results = await classifier.classify(sample) else {
                // BIG-614: a model that has failed in a background pass (a prediction that timed
                // out or threw, a file that would not load) gives the pass no answer for this sample at all.
                // A lesser answer from the models below it would be cached, and the foreground,
                // where that model may be fine, would be served it.
                if isBackgroundPass, MLModelCache.isMarkedUnavailableInBackground(filename: classifier.filename) { return nil }
                continue
            }

            if combinedResults == nil {
                combinedResults = results
                remainingWeight -= classifier.completenessScore
                if remainingWeight <= 0 { break } else { continue }
            }

            var completeness = classifier.completenessScore
            if classifier.id == classifiers.last?.id {
                // if last is a BD0, give it half as much weight
                if classifier.geoKey.hasPrefix("B") {
                    completeness = 0.5
                } else { // otherwise let the last one take up all remaining weight
                    completeness = 1.0
                }
            }

            // merge in the results
            let weight = remainingWeight * completeness
            combinedResults = combinedResults?.merging(results, withWeight: weight)

            remainingWeight -= weight

            if remainingWeight <= 0 { break }
        }

        // BIG-791: a cancelled pass returns nothing, and only a result with an actual best
        // match is worth remembering. Caching an empty result made the sample unclassifiable
        // for the rest of the process (every later call returned the empty result instantly),
        // and MergeScores reads this same cache, so a poisoned day under-merged.
        if Task.isCancelled { return nil }
        if let combinedResults, combinedResults.bestMatch != nil {
            cache.setObject(combinedResults, forKey: sample.id as NSString)
        }

        return combinedResults
    }

    public static func results(for samples: [LocomotionSample], timeout: TimeInterval? = nil) async -> (combinedResults: ClassifierResults?, perSampleResults: [String: ClassifierResults])? {
        if samples.isEmpty { return nil }

        // no Core ML in background plz, except for the background pass (BIG-614, `BackgroundClassifier`)
        let isBackgroundPass = BackgroundClassifier.isPassRunning
        if !isBackgroundPass, await BackgroundClassifier.appIsInBackground() { return nil }

        // builds that a background pass asked for and could not have: the first classify with the
        // app open starts them, which is when they would have started before there was such a pass
        if !isBackgroundPass { ActivityTypesManager.startDeferredImmediateUpdates() }

        guard let handle = OperationRegistry.startOperation(
            .activityTypes,
            operation: "ActivityClassifier.results(for:timeout:)",
            objectKey: samples.hashValue.description
        ) else { return nil }

        defer { OperationRegistry.endOperation(handle) }

        let start = Date()

        var allScores: [ActivityType: [Double]] = [:]
        for typeName in ActivityType.allCases {
            allScores[typeName] = []
        }

        var perSampleResults: [String: ClassifierResults] = [:]

        for sample in samples {
            if let timeout, start.age >= timeout {
                Log.info("ActivityClassifier reached timeout limit (\(timeout) seconds)", subsystem: .activitytypes)
                return nil  // abort with nil on timeout - no partial results
            }

            guard let results = await results(for: sample) else {
                // BIG-791: a nil mid-loop can mean "no model for this sample" (fine, skip) or
                // that the pass was cancelled / the app went to the background (the outer
                // guard runs once, at entry). The latter must not become a partial combined
                // result written onto the trip's uncertainty.
                if Task.isCancelled { return nil }
                if !isBackgroundPass, await BackgroundClassifier.appIsInBackground() { return nil }
                continue
            }

            perSampleResults[sample.id] = results

            for typeName in ActivityType.allCases {
                if let resultRow = results[typeName] {
                    allScores[resultRow.activityType]!.append(resultRow.score)
                } else {
                    allScores[typeName]!.append(0)
                }
            }
        }

        // no sample answered (every model marked unavailable, say): that is no answer, not an
        // all-zero one that would be written onto the trip as "uncertain" (BIG-791 review)
        if perSampleResults.isEmpty { return nil }

        var finalResults: [ClassifierResultItem] = []

        for typeName in ActivityType.allCases {
            var finalScore = 0.0
            if let scores = allScores[typeName], !scores.isEmpty {
                finalScore = mean(scores)
            }

            finalResults.append(ClassifierResultItem(name: typeName, score: finalScore))
        }

        return (ClassifierResults(resultItems: finalResults), perSampleResults)
    }

    // MARK: - Results caching

    private static let cache = NSCache<NSString, ClassifierResults>()

    private static func set(results: ClassifierResults, sampleId: String) {
        cache.setObject(results, forKey: sampleId as NSString)
    }

    // MARK: - Fetching models

    public private(set) static var models: [Int: ActivityTypesModel] = [:] // index = priority

    private static func refreshModels(for coordinate: CLLocationCoordinate2D) {
        var updated = models.filter { (key, classifier) in
            return classifier.contains(coordinate: coordinate)
        }

        let bundledModelURL = Bundle.main.url(forResource: "BD0", withExtension: "mlmodelc")
        let targetModelsCount = bundledModelURL != nil ? 4 : 3

        // all existing classifiers are good?
        if updated.count == targetModelsCount { return }

        // get a CD2
        if updated.first(where: { $0.value.geoKey.hasPrefix("CD2") == true }) == nil {
            updated[2] = ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 2) // priority 2 (top)
        }

        // get a CD1
        if updated.first(where: { $0.value.geoKey.hasPrefix("CD1") == true }) == nil {
            updated[1] = ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 1)
        }
        
        // get a CD0
        if updated.first(where: { $0.value.geoKey.hasPrefix("CD0") == true }) == nil {
            updated[0] = ActivityTypesModel.fetchModelFor(coordinate: coordinate, depth: 0)
        }

        // get bundled CD0 (BD0)
        if let bundledModelURL, updated.first(where: { $0.value.geoKey.hasPrefix("BD0") == true }) == nil {
            updated[-1] = ActivityTypesModel(bundledURL: bundledModelURL)
        }

        models = updated
    }

    public static func invalidateModel(geoKey: String) {
        if let model = models.first(where: { $0.value.geoKey == geoKey })?.value {
            MLModelCache.invalidateModelFor(filename: model.filename)
        }
        models = models.filter { $0.value.geoKey != geoKey }
    }
    
    public static func clearModels() {
        models = [:]
        cache.removeAllObjects()
    }

    /// BIG-614: lets go of the models passes have loaded, other than the current region's. A pass calls
    /// this after any trip it attempted: a long drive crosses many model regions, the process may
    /// live for days, and `MLModelCache` otherwise keeps every model it has loaded. A model let go
    /// is loaded again when a sample needs it.
    static func releasePassPredictorsNotInUse() {
        MLModelCache.keepOnlyPassModels(filenames: Set(models.values.map(\.filename)))
    }

    /// Every model passes have loaded. The entry at the move to sleep calls this whichever way it
    /// went, and so does a pass that finds the app open or the phone constrained.
    static func releasePassPredictors() {
        MLModelCache.keepOnlyPassModels(filenames: [])
    }

}
