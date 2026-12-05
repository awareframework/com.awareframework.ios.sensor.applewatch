import HealthKit
import CoreML
import UserNotifications
import WatchConnectivity
import AVFoundation

import com_awareframework_ios_core
import com_awareframework_ios_sensor_applewatch_shared

public class AWSensorManager: NSObject {
    
    public static let shared = AWSensorManager()
    private override init() {
        super.init()
    }

    public var sensors:[AwareSensor] = []
    
    let healthStore:HKHealthStore = HKHealthStore()
    #if os(watchOS)
    var session : HKWorkoutSession?
    private var backgroundAudioEngine: AVAudioEngine?
    private var isBackgroundAudioTapInstalled = false
    /// Background session type of the running sensing (`.none` when stopped)
    private var activeBackgroundType: AWBackgroundSessionType = .none
    private var microphoneRestartAttempt = 0
    private var microphoneRestartWorkItem: DispatchWorkItem?
    private var microphoneObservers: [NSObjectProtocol] = []
    /// Restart delays after a failed microphone session start (seconds)
    private let microphoneRestartDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    #endif
    public var debug = false
    
    public func set(sensors:[AwareSensor], _ handler:(()->Void)?) {
        self.clear {
            self.sensors = sensors
            handler?()
        }
    }
    
    public func clear(_ handler:(()->Void)?) {
        stop {
            self.sensors.removeAll()
            handler?()
        }
    }
    
    public func start(backgroundSessionType: AWBackgroundSessionType = .none, _ handler:(()->Void)?){
        DispatchQueue.main.async {
            for s in self.sensors {
                s.start()
            }
            self.startBackgroundSession(backgroundSessionType)
            WCSession.default.sendMessage(["status":1], replyHandler: nil)
            handler?()
        }
    }

    public func start(useWorkoutSession: Bool = false, _ handler:(()->Void)?){
        start(backgroundSessionType: useWorkoutSession ? .workout : .none, handler)
    }
    
    public func stop(_ handler:(()->Void)?){
        DispatchQueue.main.async {
            for s in self.sensors {
                s.stop()
            }
            self.endBackgroundSession()
            WCSession.default.sendMessage(["status":0], replyHandler: nil)
            handler?()
        }
    }
    
    public func sync(force: Bool = false, dbHost:String? = nil){
        DispatchQueue.main.async {
            for s in self.sensors {
                if let url = dbHost {
                    s.dbEngine?.config.host = url
                }
                s.sync(force: true)
            }
        }
    }
}

/** workout sessions */
#if os(watchOS)
extension AWSensorManager: HKWorkoutSessionDelegate{

    func startBackgroundSession(_ type: AWBackgroundSessionType) {
        stopBackgroundSession()
        activeBackgroundType = type
        switch type {
        case .none:
            AWDiagnosticsLog.shared.log(.warning, "background", "No background session: watchOS suspends sensing when the app leaves the screen")
        case .workout:
            startWorkout()
        case .microphone:
            if hasActiveAudioCaptureSensor() {
                AWDiagnosticsLog.shared.log(.info, "background", "Microphone session: the audio sensor's own audio input keeps the app running")
                return
            }
            startMicrophoneSession()
        }
    }

    func stopBackgroundSession() {
        cancelMicrophoneRestart()
        stopWorkout()
        stopMicrophoneSession()
    }

    /// Stop the background session when sensing stops
    func endBackgroundSession() {
        stopBackgroundSession()
        activeBackgroundType = .none
        AWResumeNotifier.cancel()
    }

    /// Restart what stopped while sensing: audio sensors, the microphone background session, or a
    /// workout session ended by the system. Call it when the app comes to the foreground (watchOS
    /// does not allow starting audio input or a workout in the background).
    public func resumeIfNeeded() {
        DispatchQueue.main.async {
            guard self.activeBackgroundType != .none || !self.sensors.isEmpty else { return }
            for sensor in self.sensors {
                (sensor as? AWAudioSensor)?.resumeIfNeeded()
            }
            switch self.activeBackgroundType {
            case .microphone:
                if self.isMicrophoneSessionWanted, self.backgroundAudioEngine?.isRunning != true {
                    // Now, without waiting for a retry scheduled in the background
                    AWDiagnosticsLog.shared.log(.info, "background", "Microphone session not running: restarting")
                    self.cancelMicrophoneRestart()
                    self.stopMicrophoneSession()
                    self.microphoneRestartAttempt = 0
                    self.startMicrophoneSession()
                }
            case .workout:
                if let state = self.session?.state, state == .running || state == .prepared || state == .paused {
                    break
                }
                AWDiagnosticsLog.shared.log(.info, "background", "Workout session not running: restarting")
                self.session = nil
                self.startWorkout()
            case .none:
                break
            }
        }
    }

    private var isMicrophoneSessionWanted: Bool {
        activeBackgroundType == .microphone && !hasActiveAudioCaptureSensor()
    }

    private func installMicrophoneObservers() {
        guard microphoneObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()
        microphoneObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                                      object: audioSession, queue: .main) { [weak self] note in
            guard let self, self.isMicrophoneSessionWanted,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            guard type == .ended else {
                // Shown only if the session does not run again in time (cancelled on resume)
                AWResumeNotifier.schedule(reason: "The microphone was taken by Siri, a call or another app")
                return
            }
            // Restart even without shouldResume. The session and engine are kept: in the
            // background only resuming them in place is allowed
            self.resumeMicrophoneSession(reason: "interruption ended")
        })
        microphoneObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                                      object: audioSession, queue: .main) { [weak self] _ in
            guard let self, self.isMicrophoneSessionWanted else { return }
            self.restartMicrophoneSession(reason: "media services were reset")
        })
        microphoneObservers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                      object: nil, queue: .main) { [weak self] note in
            guard let self, self.isMicrophoneSessionWanted,
                  let engine = self.backgroundAudioEngine,
                  (note.object as? AVAudioEngine) === engine, !engine.isRunning else { return }
            self.resumeMicrophoneSession(reason: "audio engine configuration changed")
        })
    }

    /// Restart without closing the session first (see `attemptMicrophoneStart`)
    private func resumeMicrophoneSession(reason: String) {
        AWDiagnosticsLog.shared.log(.info, "background", "Microphone session restarting: \(reason)")
        microphoneRestartAttempt = 0
        scheduleMicrophoneStart(after: microphoneRestartDelays[0])
    }

    /// Restart attempt. In the background watchOS refuses a new audio input ("Session activation
    /// failed"), so the interrupted session and engine are resumed in place; in the foreground the
    /// session is recreated.
    private func attemptMicrophoneStart() {
        guard isMicrophoneSessionWanted else { return }
        if AWAppState.isInBackground, let engine = backgroundAudioEngine {
            // As the original AWAudioSensor restart: only engine.start(), which activates the session
            // itself. An explicit setActive(true) is refused in the background ("Session activation
            // failed"); it is only the fallback.
            do {
                if !engine.isRunning {
                    try engine.start()
                }
                AWDiagnosticsLog.shared.log(.info, "background", "Microphone session resumed in the background (engine.start)"
                    + (microphoneRestartAttempt > 0 ? " after \(microphoneRestartAttempt) retries" : ""))
                microphoneRestartAttempt = 0
                AWResumeNotifier.cancel()
            } catch {
                let startError = AWAudioError.describe(error)
                do {
                    try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
                    try engine.start()
                    AWDiagnosticsLog.shared.log(.info, "background", "Microphone session resumed in the background (setActive + engine.start)")
                    microphoneRestartAttempt = 0
                    AWResumeNotifier.cancel()
                } catch {
                    microphoneStartFailed("resume in background: engine.start \(startError); setActive \(AWAudioError.describe(error))")
                }
            }
        } else {
            stopMicrophoneSession()
            startMicrophoneSession()
        }
    }

    /// Close the session and start a new one (media services reset: the old ones are invalid)
    private func restartMicrophoneSession(reason: String) {
        AWDiagnosticsLog.shared.log(.info, "background", "Microphone session restarting: \(reason)")
        stopMicrophoneSession()
        microphoneRestartAttempt = 0
        scheduleMicrophoneStart(after: microphoneRestartDelays[0])
    }

    private func cancelMicrophoneRestart() {
        microphoneRestartWorkItem?.cancel()
        microphoneRestartWorkItem = nil
    }

    private func scheduleMicrophoneStart(after delay: TimeInterval) {
        cancelMicrophoneRestart()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.microphoneRestartWorkItem = nil
            self.attemptMicrophoneStart()
        }
        microphoneRestartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// A microphone session start failed: try again later, up to `microphoneRestartDelays.count` times
    private func microphoneStartFailed(_ reason: String) {
        guard isMicrophoneSessionWanted else { return }
        if microphoneRestartAttempt < microphoneRestartDelays.count {
            let delay = microphoneRestartDelays[microphoneRestartAttempt]
            microphoneRestartAttempt += 1
            AWDiagnosticsLog.shared.log(.warning, "background", "Microphone session start failed (\(reason)): retry \(microphoneRestartAttempt)/\(microphoneRestartDelays.count) in \(Int(delay))s")
            scheduleMicrophoneStart(after: delay)
        } else {
            AWDiagnosticsLog.shared.log(.error, "background", "Microphone session start failed (\(reason)) after \(microphoneRestartDelays.count) retries: waiting for the app to come to the foreground")
            AWResumeNotifier.schedule(after: 1, reason: "The microphone could not be restarted")
        }
    }

    func startWorkout() {
        if (session != nil) { return }
        
        // Configure the workout session.
        let workoutConfiguration = HKWorkoutConfiguration()
        workoutConfiguration.activityType = .other
        workoutConfiguration.locationType = .unknown
        
        do {
            session = try HKWorkoutSession(healthStore: healthStore,
                                           configuration: workoutConfiguration)
            if let uwSession = session {
                uwSession.delegate = self
                uwSession.startActivity(with: Date())
                AWDiagnosticsLog.shared.log(.info, "background", "Workout session requested")
            }
            
        } catch {
            AWDiagnosticsLog.shared.log(.error, "background", "Workout session could not be created: \(error.localizedDescription)")
            if debug {
                print("AWARE::AppleWatch workout session error:", error)
            }
        }
    }
    
    
    func stopWorkout(){
        if let workout = self.session {
            workout.end()
            AWDiagnosticsLog.shared.log(.info, "background", "Workout session ended by the app")
        }
        self.session = nil
    }

    func startMicrophoneSession() {
        if backgroundAudioEngine != nil { return }
        installMicrophoneObservers()

        let audioSession = AVAudioSession.sharedInstance()
        audioSession.requestRecordPermission { [weak self] granted in
            guard granted else {
                AWDiagnosticsLog.shared.log(.error, "background", "Microphone session not started: microphone permission denied")
                return
            }
            DispatchQueue.main.async {
                guard let self, self.backgroundAudioEngine == nil, self.isMicrophoneSessionWanted else { return }
                let audioEngine = AVAudioEngine()

                do {
                    try audioSession.setCategory(.record, mode: .default, options: [])
                    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

                    let inputNode = audioEngine.inputNode
                    let inputFormat = inputNode.inputFormat(forBus: 0)
                    guard inputFormat.channelCount > 0 else {
                        try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
                        self.microphoneStartFailed("no audio input channel")
                        return
                    }

                    inputNode.installTap(onBus: 0, bufferSize: 8192, format: inputFormat) { _, _ in }
                    self.isBackgroundAudioTapInstalled = true
                    audioEngine.prepare()
                    try audioEngine.start()
                    self.backgroundAudioEngine = audioEngine
                    AWDiagnosticsLog.shared.log(.info, "background", "Microphone session started"
                        + (self.microphoneRestartAttempt > 0 ? " after \(self.microphoneRestartAttempt) retries" : ""))
                    self.microphoneRestartAttempt = 0
                    AWResumeNotifier.cancel()
                } catch {
                    if self.debug {
                        print("AWARE::AppleWatch background microphone session error:", error)
                    }
                    if self.isBackgroundAudioTapInstalled {
                        audioEngine.inputNode.removeTap(onBus: 0)
                        self.isBackgroundAudioTapInstalled = false
                    }
                    audioEngine.stop()
                    audioEngine.reset()
                    try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
                    self.microphoneStartFailed(AWAudioError.describe(error))
                }
            }
        }
    }

    func stopMicrophoneSession() {
        guard let audioEngine = backgroundAudioEngine else { return }
        audioEngine.stop()
        if isBackgroundAudioTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isBackgroundAudioTapInstalled = false
        }
        audioEngine.reset()
        backgroundAudioEngine = nil
        AWDiagnosticsLog.shared.log(.info, "background", "Microphone session stopped")

        if !hasActiveAudioCaptureSensor() {
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
        }
    }

    /// Whether the microphone background session captures audio (nil: not started)
    public var isMicrophoneSessionRunning: Bool? {
        backgroundAudioEngine?.isRunning
    }

    /// State of the workout background session, or nil if none
    public var workoutSessionState: String? {
        session.map { Self.workoutStateText($0.state) }
    }

    /// True when the microphone background type is kept by an audio sensor instead of its own session
    public var isMicrophoneKeptByAudioSensor: Bool {
        hasActiveAudioCaptureSensor()
    }

    private func hasActiveAudioCaptureSensor() -> Bool {
        sensors.contains { sensor in
            guard let audioSensor = sensor as? AWAudioSensor else { return false }
            return audioSensor.CONFIG.activateAmbientNoiseSensor
                || audioSensor.CONFIG.activateAudioClassificationSensor
                || audioSensor.CONFIG.activateRawAudioSensor
                || audioSensor.CONFIG.audioBufferHandler != nil
        }
    }
    
    public func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState, from fromState: HKWorkoutSessionState, date: Date) {
        let ownSession = workoutSession === session
        AWDiagnosticsLog.shared.log(
            toState == .ended && ownSession ? .error : .info,
            "background",
            "Workout session \(Self.workoutStateText(fromState)) -> \(Self.workoutStateText(toState))"
                + (toState == .ended && ownSession ? ": ended by the system (e.g. another workout started), the app can be suspended" : "")
        )
        switch toState {
        case .running:
            workoutDidStart(date)
        case .ended:
            workoutDidEnd(date)
        default:
            print("Unexpected state \(toState)")
        }
    }

    public func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        AWDiagnosticsLog.shared.log(.error, "background", "Workout session failed: \(error.localizedDescription)")
        print("Workout error")
    }

    private static func workoutStateText(_ state: HKWorkoutSessionState) -> String {
        switch state {
        case .notStarted: return "notStarted"
        case .running: return "running"
        case .ended: return "ended"
        case .paused: return "paused"
        case .prepared: return "prepared"
        case .stopped: return "stopped"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    func workoutDidStart(_ date : Date) {
//        if let query = createHeartRateStreamingQuery(date) {
//            self.currenQuery = query
//            healthStore.execute(query)
//        } else {
//            // label.setText("cannot start")
//        }
    }

    func workoutDidEnd(_ date : Date) {
//        if let query = self.currenQuery{
//            healthStore.stop(query)
//            // label.setText("---")
//        }
//        session = nil
    }
}
#else
extension AWSensorManager {
    func startBackgroundSession(_ type: AWBackgroundSessionType) {}

    func stopBackgroundSession() {}

    func endBackgroundSession() {}

    public func resumeIfNeeded() {}

    func startWorkout() {}
    
    func stopWorkout() {}
}
#endif

extension AWSensorManager {
    public func requestPermissionNotification(completion: @escaping (Bool, Error?) -> Void){
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert,.sound,.badge]) { (success, error) in
            completion(success, error)
        }
    }

    public func requestPermissionHealthKit(completion: @escaping (Bool, Error?) -> Void){
        for s in self.sensors {
            #if os(iOS)

            #elseif os(watchOS)
            if let hrSensor = s as? AWHeartRateSensor {
                hrSensor.initHealthKit { success, error in
                    completion(success, error)
                }
            }
            #endif
        }
    }
}

extension AWSensorManager {

    /// Transfer all locally stored sensor data to the paired iPhone.
    ///
    /// Every record in each sensor's database is included regardless of whether
    /// it has been transferred before.
    ///
    /// - Parameters:
    ///   - deleteAfterTransfer: When `true`, records are deleted from the watch-side
    ///     database after all file transfers complete successfully. Defaults to `false`.
    ///   - completion: Called on the main thread when all file transfers complete or
    ///     an error occurs.
    public func transferAllData(deleteAfterTransfer: Bool = false,
                                completion: ((Error?) -> Void)? = nil) {
        AWDataTransferManager.shared.transferMode = .all
        AWDataTransferManager.shared.deleteAfterTransfer = deleteAfterTransfer
        AWDataTransferManager.shared.transferData(sensors: sensors, completion: completion)
    }

    /// Transfer only sensor records that have not been transferred in a previous session.
    ///
    /// The highest record ID successfully transferred is stored in UserDefaults on the
    /// watch. Subsequent calls skip all records up to and including that ID, sending
    /// only new data. On the very first call (no stored bookmark), all records are sent.
    ///
    /// - Parameters:
    ///   - deleteAfterTransfer: When `true`, the transferred records are deleted from
    ///     the watch-side database after the transfers complete. Defaults to `false`.
    ///   - completion: Called on the main thread when all file transfers complete or
    ///     an error occurs.
    public func transferIncrementalData(deleteAfterTransfer: Bool = false,
                                        completion: ((Error?) -> Void)? = nil) {
        AWDataTransferManager.shared.transferMode = .incremental
        AWDataTransferManager.shared.deleteAfterTransfer = deleteAfterTransfer
        AWDataTransferManager.shared.transferData(sensors: sensors, completion: completion)
    }
}
