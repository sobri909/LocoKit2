//
//  LocomotionManager.swift
//  LocoKit2
//
//  Created by Matt Greenfield on 26/2/24.
//

import Foundation
import Observation
import CoreLocation
import CoreMotion

@Observable
public final class LocomotionManager: @unchecked Sendable {

    public static let highlander = LocomotionManager()

    // this is a dumb place to put this
    public static let locoKitVersion = "9.0.0"

    // MARK: - Public

    @MainActor
    public private(set) var sleepCycleDuration: TimeInterval = 30

    @MainActor
    public func setSleepCycleDuration(_ duration: TimeInterval) {
        sleepCycleDuration = duration
    }

    public var recordRawLocations: Bool = false

    // BIG-617 shield regime (two-manager compliance experiment): when true, the background
    // keep-alive is a .always CLServiceSession (no forced location indicator) and the sleep
    // manager becomes a permanent DTS-compliant "shield" session (999 + df=None, never stopped
    // while recording is on) — letting the recording manager keep its wanted df=3. When false:
    // the long-proven baseline — CLBackgroundActivitySession keep-alive (forces the indicator)
    // + coarse 3km sleep manager, stopped during recording. Set before recording starts;
    // next-launch semantics only (no live regime swapping).
    // Default is the SHIELD regime (2026-09-30): startRecording() can run before the app has read
    // the stored setting (a view auto-start racing runStartup(); observed on device losing by
    // 179 ms once BIG-792 put the schema repair ahead of runStartup), and the regime the first
    // startRecording() sees is the regime for the life of the process. A lost race must land in
    // shield, not baseline. Baseline is now only reachable by setting this false.
    public var useShieldRegime: Bool = true {
        didSet {
            Log.info("LocomotionManager.useShieldRegime = \(useShieldRegime)", subsystem: .locomotion)
            applySleepRegimeConfig()
        }
    }

    public var standbyCycleDuration: TimeInterval = 60 * 2
    public var fallbackUpdateDuration: TimeInterval = 6

    @ObservationIgnored
    public var appGroup: AppGroup?

    @MainActor
    public private(set) var recordingState: RecordingState = .off {
        didSet {
            RecordingStats.recordStateChange(to: recordingState)
            Task { await appGroup?.save() }
            for continuation in stateContinuations.values {
                continuation.yield(recordingState)
            }
        }
    }

    public internal(set) var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    public internal(set) var motionAuthorizationStatus: CMAuthorizationStatus = {
        CMMotionActivityManager.authorizationStatus()
    }()
    
    public var hasNecessaryPermissions: Bool {
        if locationAuthorizationStatus != .authorizedAlways && locationAuthorizationStatus != .authorizedWhenInUse {
            return false
        }
        
        if motionAuthorizationStatus != .authorized {
            return false
        }
        
        return true
    }

    public private(set) var lastUpdated: Date?
    public private(set) var lastRawLocation: CLLocation?
    public private(set) var lastFilteredLocation: CLLocation? {
        didSet {
            if let location = lastFilteredLocation {
                locationContinuation?.yield(location)
            }
        }
    }

    // Trust Factor Layer 2 — diagnostic state for DebugView.
    // Updated on every sample by applyDriftInflation(). Nil lastDriftContext means
    // no profile applied to the last raw (no place-based context, no extended trust).
    @MainActor
    public private(set) var lastDriftContext: TimelineRecorder.DriftContext?

    @MainActor
    public private(set) var lastDriftResult: DriftInflationResult?

    // BIG-150: UndergroundDetector diagnostic state for DebugView.
    // Nil means UndergroundDetector hasn't evaluated yet (pre-first-raw).
    // When .inRegime, Layer 2 (DriftProfile) inflation was skipped for that raw.
    @MainActor
    public private(set) var lastUndergroundResult: UndergroundDetector.EvaluationResult?

    /// BIG-607 diagnostic only — throttles the regime-non-engagement log line to
    /// streak changes. Strip with that logging when BIG-607 closes.
    private var lastLoggedUndergroundStreak: Int?

    /// BIG-1032 instrument state: when the last accepted raw was delivered to the delegate, when the
    /// last implausible-jump line was written, and how many firing pairs the one-a-minute cap has
    /// held back since then.
    private var lastRawDeliveredAt: Date?
    private var lastJumpLogAt: Date?
    private var suppressedJumpCount = 0
    private var suppressedZeroCoordinateJumpCount = 0

    // MARK: -

    public func locationUpdates() -> AsyncStream<CLLocation> {
        AsyncStream { continuation in
            self.locationContinuation = continuation
        }
    }

    private var locationContinuation: AsyncStream<CLLocation>.Continuation?

    public func stateUpdates() -> AsyncStream<RecordingState> {
        AsyncStream { continuation in
            let id = UUID()
            stateContinuations[id] = continuation
            continuation.onTermination = { @Sendable _ in
                self.stateContinuations.removeValue(forKey: id)
            }
        }
    }

    private var stateContinuations: [UUID: AsyncStream<RecordingState>.Continuation] = [:]

    // MARK: - Recording states

    @MainActor
    public func startRecording() {
        if recordingState == .recording { return }

        Log.info("LocomotionManager.startRecording() (was: \(recordingState), regime: \(useShieldRegime ? "shield" : "baseline"))", subsystem: .locomotion)

        recordingState = .recording

        if useShieldRegime {
            // BIG-617: CLServiceSession keep-alive (no forced indicator) instead of CLBackgroundActivitySession.
            if serviceSession == nil {
                serviceSession = CLServiceSession(authorization: .always)
            }
            locationManager.showsBackgroundLocationIndicator = false
        } else if backgroundSession == nil {
            backgroundSession = CLBackgroundActivitySession()
        }

        locationManager.startUpdatingLocation()
        locationManager.startMonitoringSignificantLocationChanges()
        if useShieldRegime {
            // BIG-617 shield: the sleep manager is a permanent DTS-compliant keep-alive
            // (999 + df=None) that is NEVER stopped while recording is on — the compliance
            // hypothesis says the sole-df=3-session state is what cued the suspensions, so keep
            // the compliant session alive through recording mode too. (start is idempotent;
            // also covers cold-launch-straight-into-recording, where no sleep ever started it.)
            sleepLocationManager.startUpdatingLocation()
        } else {
            sleepLocationManager.stopUpdatingLocation()
        }
        lastLocationManagerRestart = .now

        startCoreMotion()

        restartTheFallbackTimer()
        restartTheChainWatchdog()
    }

    @MainActor
    public func stopRecording() {
        print("LocomotionManager.stopRecording()")

        locationManager.stopUpdatingLocation()
        locationManager.stopMonitoringSignificantLocationChanges()
        sleepLocationManager.stopUpdatingLocation()

        stopCoreMotion()

        stopTheFallbackTimer()
        stopTheWakeupTimer()
        stopTheChainWatchdog()

        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()  // BIG-617 shield regime
        serviceSession = nil

        recordingState = .off
    }

    @MainActor
    public func startStandby() {
        sleepLocationManager.startUpdatingLocation()
        sleepLocationManager.startMonitoringSignificantLocationChanges()
        locationManager.stopUpdatingLocation()

        stopCoreMotion()

        // no fallback updates while in standby
        stopTheFallbackTimer()

        // reset the standby timer
        restartTheStandbyTimer()

        recordingState = .standby
    }

    // MARK: - Authorisation

    public func requestLocationAuthorization() {
        locationManager.requestAlwaysAuthorization()
        #if targetEnvironment(simulator)
        // BIG-764: the stored status is delegate-fed, and the iOS 27 simulator never delivers
        // locationManagerDidChangeAuthorization — not even the initial callback — so the app's
        // view stayed .notDetermined while locationd held a decision, and onboarding's Continue
        // was dead with no way out. Poll the manager directly until a decision lands.
        // SIMULATOR ONLY: a synchronous authorizationStatus read on main blocks while locationd
        // is cold — on a real phone launched straight after a reboot that was a white screen and
        // a launch-watchdog kill, twice in a row (2026-09-23). On device the delegate works.
        Task { @MainActor in
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(500))
                let status = self.locationManager.authorizationStatus
                if status != self.locationAuthorizationStatus {
                    self.locationAuthorizationStatus = status
                }
                if status != .notDetermined { return }
            }
        }
        #endif
    }

    public func requestMotionAuthorization() async {
        await withCheckedContinuation { continuation in
            motionAuthPedometer.queryPedometerData(from: .now - .hours(1), to: .now) { data, error in
                if let error { Log.error(error, subsystem: .locomotion) }
                self.motionAuthorizationStatus = CMMotionActivityManager.authorizationStatus()
                self.motionAuthPedometer.stopUpdates()
                continuation.resume()
            }
        }
    }

    private let motionAuthPedometer = CMPedometer()

    // MARK: - Recorded data

    public func createASample() async -> LocomotionSample {
        let location = await kalmanFilter.currentEstimatedLocation()
        let movingState = await stationaryDetector.currentState()
        let stepHz = stepsSampler.currentStepHz()

        // BIG-150 Issue C v0.0.2: when UndergroundDetector is in regime,
        // the SSD verdict can't be trusted (raws are reshaped so SSD's
        // inputs are fudged). Override to .uncertain — which TimelineRecorder
        // treats as moving, allowing Trip items to be created during
        // underground travel. Honest semantic: in-regime by definition
        // implies signal confidence too low for a confident verdict.
        let undergroundInRegime = await lastUndergroundResult?.inRegime == true
        let effectiveMovingState: MovingState =
            undergroundInRegime ? .uncertain : movingState.movingState

        var sample = LocomotionSample(
            date: .now,
            movingState: effectiveMovingState,
            recordingState: await recordingState,
            location: location
        )

        // store nil as zero, because CMPedometer returns nil while stationary
        sample.stepHz = stepHz ?? 0

        if let wiggles = accelerometerSampler.currentAccelerationData() {
            sample.xyAcceleration = wiggles.xyMean + (wiggles.xySD * 3)
            sample.zAcceleration = wiggles.zMean + (wiggles.zSD * 3)
        }

        return sample
    }

    public func sleepDetectorState() async ->  SleepDetectorState? {
        return await sleepModeDetector.state
    }

    public func movingStateDetails() async -> MovingStateDetails {
        return await stationaryDetector.currentState()
    }

    // MARK: - Private

    private let kalmanFilter = KalmanFilter()
    private let stationaryDetector = StationaryStateDetector()
    private let sleepModeDetector = SleepModeDetector()
    private let undergroundDetector = UndergroundDetector()  // BIG-150
    private let accelerometerSampler = AccelerometerSampler()
    private let stepsSampler = StepsMonitor()

    @ObservationIgnored
    private var backgroundSession: CLBackgroundActivitySession?

    @ObservationIgnored
    private var serviceSession: CLServiceSession?  // BIG-617 shield regime

    // MARK: -

    private init() {
        // BIG-764: the CLLocationManagers below deliver delegate callbacks only on the run loop
        // of the thread that creates them. Off-main creation is SILENT breakage — no
        // authorization callback, no location updates, no recording — so say so loudly.
        // Not a trap: taking the app down at launch is worse than a logged fault. The app
        // pins creation to main in ArcTimelineEditorApp.init(); this catches the next caller
        // that forgets.
        if !Thread.isMainThread {
            Log.error("LocomotionManager created OFF the main thread — CLLocationManager callbacks will not be delivered. \(Thread.current)", subsystem: .locomotion)
        }
        locationDelegate = Delegate(parent: self)
        locationManager.delegate = locationDelegate
        sleepLocationManager.delegate = locationDelegate
        #if targetEnvironment(simulator)
        // BIG-764: seed from the manager rather than wait for a delegate callback the
        // simulator never sends. SIMULATOR ONLY — see requestLocationAuthorization(): this
        // read blocks main on a cold locationd, and here it runs before the first frame.
        locationAuthorizationStatus = locationManager.authorizationStatus
        #endif
    }

    // MARK: - State changes
    @MainActor
    private func startSleeping() {
        // genuine sleep-mode boundary (recording→sleep); wakeup→sleep suppressed to avoid sleep-cycle churn
        if recordingState != .wakeup {
            Log.info("LocomotionManager.startSleeping()", subsystem: .locomotion)
        }

        stopCoreMotion()

        sleepLocationManager.startUpdatingLocation()
        sleepLocationManager.startMonitoringSignificantLocationChanges()
        locationManager.stopUpdatingLocation()

        recordingState = .sleeping

        lastChainActivity = .now
        restartTheWakeupTimer()
    }

    @MainActor
    private func startWakeup() async {
        if recordingState == .wakeup { return }
        if recordingState == .recording { return }

        RecordingStats.increment(.wakeup)

        locationManager.startUpdatingLocation()

        // if in standby, do standby specific checks then exit early
        if recordingState == .standby {
            if let appGroup, appGroup.shouldBeTheRecorder {
                await becomeTheActiveRecorder()
            } else {
                startStandby()
            }
            return
        }

        recordingState = .wakeup

        lastChainActivity = .now
        // give the location manager time to deliver data before going back to sleep
        restartTheWakeupTimeoutTimer()
    }

    public func becomeTheActiveRecorder() async {
        guard let appGroup else { return }
        if await appGroup.isAnActiveRecorder { return }
        await startRecording()
        Log.info("tookOverRecording", subsystem: .timeline)
        await appGroup.becameCurrentRecorder()
    }

    // MARK: -

    private func startCoreMotion() {
        accelerometerSampler.startMonitoring()
        stepsSampler.startMonitoring()
    }

    private func stopCoreMotion() {
        accelerometerSampler.stopMonitoring()
        stepsSampler.stopMonitoring()
    }

    // MARK: - Incoming locations handling
    
    @MainActor
    internal func add(location: CLLocation, deliveredAt: Date) async {
        // only accept locations when recording is supposed to be happening
        guard recordingState == .recording || recordingState == .wakeup else { return }

        // BIG-607: intake ordering guard — discard raws that claim to predate the
        // last accepted raw. iOS re-delivers cached fixes (documented in the May
        // Bangkok data; likely amplified by requestLocationIfStale() restarts on
        // sparse underground lines), and the Kalman is undefined for negative dt:
        // an out-of-order raw steps the state backward along its velocity and
        // regresses lastTimestamp. Also discards the classic stale cached first
        // fix after wakeup. Logged for visibility of discard frequency in the
        // field (metro logs especially).
        if let lastRaw = lastRawLocation, location.timestamp <= lastRaw.timestamp {
            let staleness = lastRaw.timestamp.timeIntervalSince(location.timestamp)
            Log.info("Discarding out-of-order raw (\(String(format: "%.1f", staleness))s older than last accepted)", subsystem: .locomotion)
            return
        }

        // BIG-1032: an instrument, no behaviour change. A pair of consecutive accepted raws that no
        // vehicle could connect in the time between them, both claiming good accuracy, gets a log
        // line with no coordinates (BIG-1029's drive stored such runs and its bundle could not say
        // what the phone had delivered). The fix is handled exactly as before. At most one line a
        // minute: two streams interleaved fix by fix (BIG-1029's shape at 1 Hz) would otherwise
        // write a line on most fixes, each a synchronous file write, so the pairs inside the minute
        // are counted on the next line instead. Only the recording manager's fixes reach here (the
        // delegate drops the sleep manager's stream), so no manager is named; batches can overlap
        // on the main actor, so "previous" is the last raw ACCEPTED, not strictly the last delivered.
        if let lastRaw = lastRawLocation, let jump = RawFixJumpCheck.report(previous: lastRaw, current: location) {
            if let lastLog = lastJumpLogAt, deliveredAt.timeIntervalSince(lastLog) < RawFixJumpCheck.minimumLogInterval {
                suppressedJumpCount += 1
                // BIG-1044: a counted pair is not described, so its zero-coordinate marker would be
                // lost; count those too, for the next line.
                if RawFixJumpCheck.hasZeroCoordinate(lastRaw) || RawFixJumpCheck.hasZeroCoordinate(location) {
                    suppressedZeroCoordinateJumpCount += 1
                }
            } else {
                let line = RawFixJumpCheck.logLine(jump, previous: lastRaw, current: location,
                                                   previousDeliveredAt: lastRawDeliveredAt, currentDeliveredAt: deliveredAt)
                    + RawFixJumpCheck.suppressedSuffix(pairs: suppressedJumpCount,
                                                       withZeroCoordinate: suppressedZeroCoordinateJumpCount)
                Log.info(line, subsystem: .locomotion)
                lastJumpLogAt = deliveredAt
                suppressedJumpCount = 0
                suppressedZeroCoordinateJumpCount = 0
            }
        }

        // BIG-150: UndergroundDetector evaluates the raw stream for GPS-fallback
        // regime (sustained invalidVelocity + sustained high hAcc). When in
        // regime, takes precedence over Layer 2 — its reshape goes to the Kalman
        // instead of the drift-inflated location, and Layer 2 state is cleared.
        // When not in regime, Layer 2 (applyDriftInflation) runs as before.
        let undergroundResult = await undergroundDetector.evaluate(rawLocation: location)
        lastUndergroundResult = undergroundResult

        let kalmanInput: CLLocation
        if undergroundResult.inRegime {
            // BIG-150: underground regime takes precedence — use reshaped raw,
            // skip Layer 2 entirely (clear stale drift state for DebugView)
            kalmanInput = undergroundResult.reshapedLocation
            lastDriftContext = nil
            lastDriftResult = nil
            // BIG-607: temporary diagnostic — log the in-regime raw hAcc vs the
            // reshape clamp, to gauge from real metro trips how much the loosened
            // clamp helps (and confirm whether snap-back raws are high-hAcc).
            Log.info("BIG-607 underground raw hAcc \(Int(location.horizontalAccuracy))m → clamped \(Int(undergroundResult.reshapedLocation.horizontalAccuracy))m (rollingAvg \(undergroundResult.rollingHAccAvg.map { "\(Int($0))" } ?? "nil")m)", subsystem: .locomotion)
        } else {
            // normal path: apply drift inflation before Kalman as before
            kalmanInput = await applyDriftInflation(to: location) ?? location

            // BIG-607: temporary diagnostic companion to the in-regime line above.
            // Non-engagement was previously INVISIBLE — the regime only logs raws
            // it reshaped, so a metro ride that never engaged left no trace of WHY
            // (dyang886's Shanghai bundles, 2026-08-05: nine consecutive wakeup
            // timeouts across a ride, zero regime lines, no way to tell which
            // predicate leg was missing). Only high-hAcc raws, and only when the
            // streak changes, so a stationary hour can't flood the file. Strip
            // alongside the in-regime line when BIG-607 closes.
            if location.horizontalAccuracy > 100,
               undergroundResult.consecutiveInvalidVelocityCount != lastLoggedUndergroundStreak {
                lastLoggedUndergroundStreak = undergroundResult.consecutiveInvalidVelocityCount
                let avg = undergroundResult.rollingHAccAvg.map { "\(Int($0))" } ?? "nil"
                let sustained = undergroundResult.sustainedDuration.map { "\(Int($0))s" } ?? "0s"
                let predicate = undergroundResult.predicateMatched
                    ? "matched \(sustained)" : "unmatched"
                Log.info("BIG-607 regime NOT engaged — raw hAcc \(Int(location.horizontalAccuracy))m, rollingAvg \(avg)m, invalidVelocity streak \(undergroundResult.consecutiveInvalidVelocityCount), predicate \(predicate), state \(recordingState)", subsystem: .locomotion)
            }
        }

        await kalmanFilter.add(location: kalmanInput)
        let kalmanLocation = await kalmanFilter.currentEstimatedLocation()

        // stationary detector gets the original raw for invalidVelocity checks
        await stationaryDetector.add(location: kalmanLocation)
        await stationaryDetector.addRaw(location: location)

        await sleepModeDetector.add(filteredLocation: kalmanLocation, rawLocation: location)

        await updateTheRecordingState()

        lastFilteredLocation = kalmanLocation
        lastRawLocation = location
        lastRawDeliveredAt = deliveredAt
        lastUpdated = .now
    }

    // MARK: - Drift Inflation (Trust Factor Layer 2)

    @MainActor
    private func applyDriftInflation(to location: CLLocation) async -> CLLocation? {
        guard let context = await TimelineRecorder.currentDriftContext(for: location) else {
            lastDriftContext = nil
            lastDriftResult = nil
            return nil
        }

        let result = context.profile.inflate(location, relativeTo: context.centroid)
        lastDriftContext = context
        lastDriftResult = result

        guard result.didInflate else { return nil }

        return result.inflatedLocation
    }

    @MainActor
    private func updateTheRecordingState() async {
        let sleepState = await sleepModeDetector.state

        switch recordingState {
        case .recording:
            if let appGroup, !appGroup.shouldBeTheRecorder {
                startStandby()

            } else if sleepState.shouldBeSleeping {
                if await TimelineRecorder.canStartSleeping {
                    startSleeping()

                } else {
                    // staying in recording, waiting to sleep
                    requestLocationIfStale()
                    restartTheFallbackTimer()
                }

            } else {
                // staying in recording
                requestLocationIfStale()
                restartTheFallbackTimer()
            }

        case .wakeup:
            // BIG-567: nudge iOS if last raw is stale (>60s old). Addresses
            // the iOS stale-fix-serving pattern observed during BIG-150
            // Trip 3 — iOS keeps delivering the same cached CLLocation on
            // every location-update callback without running fresh GPS/cell.
            // Already called in the .recording case; extending here so
            // sleep-cycle wakeups can also detect + try to recover.
            // BIG-624: 70s staleness (not 60) so the 60s max sleep cycle doesn't
            // guarantee a restart-per-wakeup, + fruitless-streak backoff for
            // bad-signal marathons. See requestLocationIfStale's doc comment.
            requestLocationIfStale(stalenessThreshold: 70, backoffOnFruitless: true)

            if !sleepState.shouldBeSleeping {
                // Kalman says outside — genuine movement detected
                stopTheWakeupTimeoutTimer()
                startRecording()

            } else if sleepState.isRawLocationOutsideGeofence {
                // raw disagrees with Kalman — keep gathering data until timer
                // BIG-150 Issue B: if UndergroundDetector is warming (predicate
                // matched but not yet sustained-enough for regime entry), give
                // the wakeup window more time to accumulate evidence.
                extendWakeupTimeoutIfWarming()

            } else {
                // both raw and Kalman inside geofence — back to sleep
                stopTheWakeupTimeoutTimer()
                startSleeping()
            }

        case .sleeping, .deepSleeping:
            if let appGroup, await appGroup.isAnActiveRecorder, !appGroup.shouldBeTheRecorder {
                startStandby()
            } else if !(await TimelineRecorder.canStartSleeping) {
                Log.info("canStartSleeping=false while sleeping — forcing recording", subsystem: .locomotion)
                startRecording()
            }

        case .standby, .off:
            break
        }
    }

    @MainActor
    private func endExtendedWakeup() {
        guard recordingState == .wakeup, let start = wakeupTimeoutStart else { return }

        let cycleDuration = start.age
        let receivedLocation = lastRawLocation.map { $0.timestamp > start } ?? false
        if receivedLocation {
            Log.info("Wakeup timed out (raw/Kalman disagreement) — back to sleep (cycle: \(String(format: "%.1f", cycleDuration))s)", subsystem: .locomotion)
        } else {
            Log.info("Wakeup timed out (no location data received) — back to sleep (cycle: \(String(format: "%.1f", cycleDuration))s)", subsystem: .locomotion)
        }

        RecordingStats.increment(.wakeupTimeout)
        stopTheWakeupTimeoutTimer()
        startSleeping()
    }

    // MARK: - Location staleness handling

    private var lastLocationManagerRestart: Date?
    private var fruitlessRestartStreak: Int = 0

    /// BIG-624: staleness threshold and throttle are context-dependent.
    /// - .recording keeps the original flat 60s/60s (the BIG-567 stale-fix-serving
    ///   recovery matters most there — underground trips etc; untouched).
    /// - .wakeup passes 70s staleness: at the 60s max sleep cycle, lastRaw is ~60s
    ///   old at every wakeup BY CONSTRUCTION (sleeping rejects raws), so a 60s
    ///   threshold forced a stop/start of a manager that startWakeup() had started
    ///   milliseconds earlier — ~1,000 redundant full-accuracy spin-ups/day.
    /// - .wakeup also enables backoff: when restarts produce nothing (bad-signal
    ///   bedroom marathons — restarts with last-raw ages >300s in field logs), the
    ///   throttle grows 60s → 2m → 5m → 10m, reset by any fresh raw. Keyed on
    ///   "is the insisting working?", so it stays eager wherever restarts succeed.
    private func requestLocationIfStale(stalenessThreshold: TimeInterval = 60, backoffOnFruitless: Bool = false) {
        guard let lastRaw = lastRawLocation else {
            // no location yet but we started recently - wait for natural delivery
            return
        }

        guard lastRaw.timestamp.age > stalenessThreshold else { return }

        // any fresh raw since the last restart resets the fruitless streak
        if let lastRestart = lastLocationManagerRestart, lastRaw.timestamp > lastRestart {
            fruitlessRestartStreak = 0
        }

        let throttle: TimeInterval
        if backoffOnFruitless {
            switch fruitlessRestartStreak {
            case 0: throttle = 60
            case 1: throttle = 120
            case 2: throttle = 300
            default: throttle = 600
            }
        } else {
            throttle = 60
        }
        if let lastRestart = lastLocationManagerRestart, lastRestart.age < throttle {
            return
        }

        Log.info("Restarting location manager (last raw: \(Int(lastRaw.timestamp.age))s ago, streak: \(fruitlessRestartStreak))", subsystem: .locomotion)
        RecordingStats.increment(.restart)
        locationManager.stopUpdatingLocation()
        locationManager.startUpdatingLocation()
        lastLocationManagerRestart = .now
        fruitlessRestartStreak += 1  // provisional — reset by the next fresh raw
    }

    // MARK: - Timer handling

    private var wakeupTimer: Timer?
    private var standbyTimer: Timer?
    private var fallbackUpdateTimer: Timer?
    private var wakeupTimeoutStart: Date?
    private var wakeupTimeoutTimer: Timer?
    private let wakeupTimeout: TimeInterval = 30
    // BIG-150 Issue B: extended wakeup timeout when UndergroundDetector is
    // warming (predicate matched, sustained-duration not yet reached). Total
    // budget from wakeupTimeoutStart, single-shot per wakeup.
    private let wakeupTimeoutExtendedForWarming: TimeInterval = 60
    private var hasExtendedWakeupForUndergroundWarmup: Bool = false

    // BIG-596: chain-liveness watchdog. The sleep/wakeup cycle is driven by
    // one-shot timers whose handlers run via `Task { await … }`. In rare,
    // field-observed cases (mechanism unproven — looks like a MainActor task
    // not getting scheduled) that hop doesn't run, the successor timer never
    // gets armed, and recording silently dies until relaunch. This is a
    // backstop: a repeating run-loop timer that re-arms the chain if it stalls.
    // It runs its check SYNCHRONOUSLY via MainActor.assumeIsolated (not a Task),
    // so it survives the same stall that kills the chain — same footing as the
    // DebugLogger task-pool probe.
    private var chainWatchdogTimer: Timer?
    private var lastChainActivity: Date?
    private let chainStallThreshold: TimeInterval = 180

    @MainActor
    private func restartTheFallbackTimer() {
        let duration = fallbackUpdateDuration
        fallbackUpdateTimer?.invalidate()
        fallbackUpdateTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            if let self {
                Task { await self.updateTheRecordingState() }
            }
        }
    }

    @MainActor
    private func restartTheWakeupTimer() {
        let duration = sleepCycleDuration
        wakeupTimer?.invalidate()
        wakeupTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            if let self {
                Task { await self.startWakeup() }
            }
        }
    }

    @MainActor
    private func restartTheStandbyTimer() {
        let duration = standbyCycleDuration
        standbyTimer?.invalidate()
        standbyTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            if let self {
                Task { await self.startWakeup() }
            }
        }
    }

    @MainActor
    private func stopTheFallbackTimer() {
        fallbackUpdateTimer?.invalidate()
        fallbackUpdateTimer = nil
    }

    @MainActor
    private func stopTheWakeupTimer() {
        wakeupTimer?.invalidate()
        wakeupTimer = nil
    }

    @MainActor
    private func stopTheStandbyTimer() {
        standbyTimer?.invalidate()
        standbyTimer = nil
    }

    @MainActor
    private func restartTheWakeupTimeoutTimer() {
        wakeupTimeoutStart = .now
        hasExtendedWakeupForUndergroundWarmup = false
        wakeupTimeoutTimer?.invalidate()
        wakeupTimeoutTimer = Timer.scheduledTimer(withTimeInterval: wakeupTimeout, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { await self.endExtendedWakeup() }
        }
    }

    @MainActor
    private func stopTheWakeupTimeoutTimer() {
        wakeupTimeoutStart = nil
        hasExtendedWakeupForUndergroundWarmup = false
        wakeupTimeoutTimer?.invalidate()
        wakeupTimeoutTimer = nil
    }

    // MARK: - Chain-liveness watchdog (BIG-596)

    @MainActor
    private func restartTheChainWatchdog() {
        Log.info("Chain-liveness watchdog armed", subsystem: .locomotion)
        chainWatchdogTimer?.invalidate()
        chainWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.checkChainLiveness() }
        }
    }

    @MainActor
    private func stopTheChainWatchdog() {
        chainWatchdogTimer?.invalidate()
        chainWatchdogTimer = nil
    }

    @MainActor
    private func checkChainLiveness() {
        // only sleep/wakeup cycle on the one-shot chain; recording is driven by the fallback timer
        guard recordingState == .sleeping || recordingState == .wakeup else { return }
        guard let last = lastChainActivity, last.age > chainStallThreshold else { return }
        Log.error("Sleep/wakeup chain stalled \(Int(last.age))s in \(recordingState) — re-arming", subsystem: .locomotion)
        RecordingStats.increment(.chainStall)
        startSleeping()
    }

    /// BIG-150 Issue B: extend the active wakeup timeout when
    /// UndergroundDetector reports `predicateMatched && !inRegime` — gives
    /// the warmup period more time to complete within a single wakeup.
    /// Single-shot per wakeup (re-armed in `restartTheWakeupTimeoutTimer`).
    /// Budget is measured from `wakeupTimeoutStart`, not from now — repeated
    /// calls within the same wakeup are no-ops after first extension.
    @MainActor
    private func extendWakeupTimeoutIfWarming() {
        guard recordingState == .wakeup,
              let start = wakeupTimeoutStart,
              let underground = lastUndergroundResult,
              underground.predicateMatched && !underground.inRegime,
              !hasExtendedWakeupForUndergroundWarmup else { return }

        let extendedEnd = start.addingTimeInterval(wakeupTimeoutExtendedForWarming)
        let remainingTime = extendedEnd.timeIntervalSinceNow
        guard remainingTime > 0 else { return }

        hasExtendedWakeupForUndergroundWarmup = true

        wakeupTimeoutTimer?.invalidate()
        wakeupTimeoutTimer = Timer.scheduledTimer(withTimeInterval: remainingTime, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { await self.endExtendedWakeup() }
        }
    }

    // MARK: - Location Managers

    @ObservationIgnored
    private let locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.distanceFilter = 3
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        manager.allowsBackgroundLocationUpdates = LocomotionManager.hostAllowsBackgroundLocation
        return manager
    }()

    /// On device, always true. On the simulator, only when the host bundle declares the location
    /// background mode: a host without it (the package's xctest runner, BIG-752's tests) throws
    /// NSInternalInconsistencyException on `allowsBackgroundLocationUpdates = true`. The app declares
    /// the mode, so nothing changes for it.
    private static let hostAllowsBackgroundLocation: Bool = {
        #if targetEnvironment(simulator)
        let backgroundModes = Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String] ?? []
        return backgroundModes.contains("location")
        #else
        return true
        #endif
    }()

    // Created in the shield config, matching useShieldRegime's default: this closure runs at
    // init, before the app can set the flag, and recording can start before it does (2026-09-30).
    // useShieldRegime's didSet reconfigures it via applySleepRegimeConfig() if the app asks
    // for baseline.
    @ObservationIgnored
    private let sleepLocationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.distanceFilter = kCLDistanceFilterNone
        manager.desiredAccuracy = 999
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = false
        manager.allowsBackgroundLocationUpdates = LocomotionManager.hostAllowsBackgroundLocation
        return manager
    }()

    // BIG-617: sleep-manager config per regime. Shield = the DTS-prescribed compliant session
    // (desiredAccuracy 999 — just under the magic 1000 — distanceFilter None, no indicator),
    // which shields the app so the recording manager can keep its wanted df=3. Baseline = the
    // coarse config that shipped for months. Called via useShieldRegime's didSet
    // (next-launch semantics).
    private func applySleepRegimeConfig() {
        if useShieldRegime {
            sleepLocationManager.desiredAccuracy = 999
            sleepLocationManager.distanceFilter = kCLDistanceFilterNone
            sleepLocationManager.showsBackgroundLocationIndicator = false
        } else {
            sleepLocationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            sleepLocationManager.distanceFilter = kCLLocationAccuracyThreeKilometers
            sleepLocationManager.showsBackgroundLocationIndicator = true
        }
    }

    @ObservationIgnored
    private var locationDelegate: Delegate?

    // MARK: - CLLocationManagerDelegate

    private final class Delegate: NSObject, CLLocationManagerDelegate, Sendable {
        let parent: LocomotionManager

        init(parent: LocomotionManager) {
            self.parent = parent
            super.init()
        }

        func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            // BIG-617: the sleep manager is keep-alive only — its coarse stream must never
            // enter the pipeline (the Day-76 wakeup-bleed lesson). Regime-agnostic: in the
            // shield regime it also runs through recording mode, so this filter is
            // permanently load-bearing.
            guard manager !== parent.sleepLocationManager else { return }

            if parent.recordRawLocations {
                for location in locations {
                    Self.dumpRawLocation(location)
                }
            }

            let deliveredAt = Date()  // BIG-1032: the batch's delivery time, before the hop to the main actor
            Task.detached {
                for location in locations {
                    await self.parent.add(location: location, deliveredAt: deliveredAt)
                }
            }
        }

        nonisolated(unsafe) private static var rawDumpFileHandle: FileHandle?
        nonisolated(unsafe) private static var rawDumpInitialised = false

        private static func dumpRawLocation(_ location: CLLocation) {
            if !rawDumpInitialised {
                rawDumpInitialised = true
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                let file = docs.appendingPathComponent("raw_locations.csv")
                if !FileManager.default.fileExists(atPath: file.path) {
                    let header = "timestamp,lat,lon,hAcc,vAcc,altitude,speed,speedAcc,course,courseAcc,floor\n"
                    FileManager.default.createFile(atPath: file.path, contents: header.data(using: .utf8))
                }
                rawDumpFileHandle = FileHandle(forWritingAtPath: file.path)
                rawDumpFileHandle?.seekToEndOfFile()
            }

            let line = String(format: "%.3f,%.8f,%.8f,%.1f,%.1f,%.1f,%.2f,%.2f,%.2f,%.2f,%@\n",
                              location.timestamp.timeIntervalSince1970,
                              location.coordinate.latitude,
                              location.coordinate.longitude,
                              location.horizontalAccuracy,
                              location.verticalAccuracy,
                              location.altitude,
                              location.speed,
                              location.speedAccuracy,
                              location.course,
                              location.courseAccuracy,
                              location.floor.map { String($0.level) } ?? "")

            if let data = line.data(using: .utf8) {
                rawDumpFileHandle?.write(data)
            }
        }

        func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
            Log.error("locationManagerDidPauseLocationUpdates() — iOS paused despite pausesLocationUpdatesAutomatically=false", subsystem: .locomotion)

            Task.detached { @MainActor in
                self.parent.startSleeping()
            }
        }

        func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
            Log.info("locationManagerDidResumeLocationUpdates()", subsystem: .locomotion)
        }

        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            parent.locationAuthorizationStatus = manager.authorizationStatus
        }

        func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            if let clError = error as? CLError, clError.code == .locationUnknown {
                return
            }
            Log.error(error, subsystem: .locomotion)
        }
    }

}
