//
//  AudioManager.swift
//  MiQWatch Extension
//
//  Created by Yuuki Nishiyama on 2021/06/01.
//

import UIKit
import Foundation
import MediaPlayer
import AVFoundation
import WatchConnectivity
import UserNotifications
import SoundAnalysis

import com_awareframework_ios_sensor_applewatch_shared
import com_awareframework_ios_core



public struct AWDecibelLinePoint {
    public var date: Date
    public var value: Double
}

public struct AWAudioClassPoint{
    public var family: String
    public var date:Date
    public var confidence:Double
}

public enum AWAudioDutyCyclePhase {
    case active
    case rest
}

public struct AWAudioDutyCycleStatus {
    public let phase: AWAudioDutyCyclePhase
    public let phaseEndsAt: Date?
    public let activeDuration: TimeInterval
    public let restDuration: TimeInterval

    public var isActive: Bool {
        phase == .active
    }
}


extension AWAudioSensor: SNResultsObserving {
    
    
    public func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        DispatchQueue.main.async {
            let now = Date()
            self.audioClasses.removeAll()
            for c in result.classifications {
                self.audioClasses.append(AWAudioClassPoint(family: c.identifier, date: now, confidence: c.confidence))
            }
            let maxKnownClassies = self.knownClassifications?.count ?? 0
            let topK = min(result.classifications.count, self.CONFIG.storeOnlyTopK ?? maxKnownClassies)
            for audioClass in result.classifications.sorted(by: { a, b in
                return (a.confidence > b.confidence);
            })[..<topK] {
                /** ===== save audio label data ======  */
                let d = AWAudioLabelData(timestamp:Int64(now.timeIntervalSince1970 * 1000),
                                         audioLabel: audioClass.identifier,
                                            confidence: audioClass.confidence,
                                            label: self.CONFIG.label)
                
                if (self.CONFIG.debug) {
                    print(self.TAG, audioClass.identifier, audioClass.confidence)
                }
                
                if let sqliteEngine = self.audioLabelSensor?.dbEngine {
                    sqliteEngine.save([d])
                }
                /** ============================ */
            }
            if (self.CONFIG.debug) {
                print(self.TAG, "====================")
            }
        }
    }

    public func request(_ request: SNRequest, didFailWithError error: Error) {
        AWDiagnosticsLog.shared.log(.error, "audio", "Sound classification failed: \(error.localizedDescription)")
        if CONFIG.debug {
            print(TAG, "SoundAnalysis request failed:", error.localizedDescription)
        }
    }

    public func requestDidComplete(_ request: SNRequest) {
        if CONFIG.debug {
            print(TAG, "SoundAnalysis request completed")
        }
    }
    
}

final public class AWAudioSensor: AwareSensor, ObservableObject{

    private var audioEngine = AVAudioEngine()

    var endInterruptionHandler:(()->Void)?=nil
    var beginInterruptionHandler:(()->Void)?=nil

    var audioRecorder: AVAudioRecorder!
    var isReadySessionCategory = false
    
    // var lastBreakTimeAmbient = Date()
    var lastBreakTimeAudio = Date()
    var lastBreakTimeAudioClassifier = Date()
    var knownClassifications:[String]?

    @Published public var decibels = [AWDecibelLinePoint]()
    @Published public var audioClasses = [AWAudioClassPoint]()
    
    var streamAnalyzer : SNAudioStreamAnalyzer?
    var analysisQueue : DispatchQueue!
//    public var config = AWSensorConfig()
    var timer:Timer?
    private var isSuspended = false
    /// Set by start() and cleared by stop(): interruptions and restarts only act while it is set
    private var wantsRunning = false
    private var restartAttempt = 0
    private var restartWorkItem: DispatchWorkItem?
    /// The engine has its tap installed and was started once: it can be resumed in place
    private var isCaptureSetUp = false
    /// Restart delays after a failed start (seconds); then it waits for resumeIfNeeded()
    private let restartDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    private var observers: [NSObjectProtocol] = []
    private var dutyCycleActiveUntil: Date?
    private var dutyCycleRestUntil: Date?
    private let dutyCycleLock = NSLock()
    
    let TAG = "AWARE::AppleWatch:audio"

    
    public var audioLabelSensor:AWAudioLabelSensor?
    public var ambientNoiseSensor:AWAmbientNoiseSensor?
    
    public var CONFIG = AWAudioSensor.Config()
    
    /** configuration */
    public class Config:SensorConfig {
        public var onBus = 0;
        public var bufferSize:UInt32 = 8192;
        public var interval:Double?; // seconds
        
        public var audioRecordFormat = kAudioFormatMPEG4AAC; // kAudioFormatLinearPCM (非圧縮フォーマット)
        public var audioRecordSampleRate = 22050; // 44100,
        public var audioRecordQuality:AVAudioQuality = .medium;
        public var audioRecordNumberOfChannels = 1;
        
        public var audioBufferHandler:AVAudioNodeTapBlock?
        public var audioClassifierModel:MLModel?
        
        public var autoFileTransferInterval = 60 * 15 // 15 minutes
        
        public var activateAmbientNoiseSensor = false
        public var activateRawAudioSensor = false
        public var activateAudioClassificationSensor = false

        /// Controls audio processing duty cycle while keeping microphone capture active.
        public var dutyCycleEnabled = true
        public var activeDuration: TimeInterval = 60
        public var restDuration: TimeInterval = 180
        
        // public var storeOnlyFilterData = true
        public var storeOnlyTopK:Int?
        
        public override init(){
            super.init()
        }
        
        public override func set(config: Dictionary<String, Any>) {
            super.set(config: config)
        }
        
        public func apply(closure: (_ config: AWAudioSensor.Config ) -> Void) -> Self {
            closure(self)
            return self
        }
    }
    
    /** init operation */
    public init(_ config:AWAudioSensor.Config) {
        super.init()
        self.CONFIG = config
        self.initializeDbEngine(config: config)
        ambientNoiseSensor = AWAmbientNoiseSensor(config)
        audioLabelSensor = AWAudioLabelSensor(config)
        
        analysisQueue = DispatchQueue(label: "com.awareframework.watch.audio.AnalysisQueue")
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleInterruption),
                                               name: AVAudioSession.interruptionNotification,
                                               object: AVAudioSession.sharedInstance())
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] _ in
            guard let self, self.wantsRunning else { return }
            // The engine and session are invalid after a reset: start again from scratch
            self.restart(reason: "media services were reset")
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: nil, queue: .main) { [weak self] note in
            guard let self, self.wantsRunning, !self.isSuspended,
                  (note.object as? AVAudioEngine) === self.audioEngine,
                  !self.audioEngine.isRunning else { return }
            // Keep the engine: in the background it can only be resumed in place
            AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor restarting: audio engine configuration changed")
            self.restartAttempt = 0
            self.scheduleStart(after: self.restartDelays[0])
        })
    }
    
    deinit {
        audioEngine.inputNode.removeTap(onBus: self.CONFIG.onBus)
        self.audioEngine.reset()
        NotificationCenter.default.removeObserver(self,
                                                  name: AVAudioSession.interruptionNotification,
                                                  object: AVAudioSession.sharedInstance())
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
    

    
    /// Whether the audio engine is capturing (false after an interruption until it restarts)
    public var isEngineRunning: Bool { audioEngine.isRunning }

    /// Whether the sensor was stopped by an audio session interruption and waits for its end
    public var isSuspendedByInterruption: Bool { isSuspended }

    /** =========== start operation ================= */
    
    public override func start() {
        DispatchQueue.main.async {
            self.wantsRunning = true
            self.isSuspended = false
            self.cancelRestart()
            self.restartAttempt = 0
            self.startSensor()
        }
    }
    
    public override func stop(){
        DispatchQueue.main.async {
            self.wantsRunning = false
            self.isSuspended = false
            self.cancelRestart()
            self.stopCapture()
            AWResumeNotifier.cancel()
        }
    }

    /// Restart the capture if the sensor is started but the audio engine is not running (for example
    /// after an interruption that never ended, or after the restarts gave up). Call it when the app
    /// comes back to the foreground, where watchOS allows starting audio input.
    public func resumeIfNeeded() {
        DispatchQueue.main.async {
            guard self.wantsRunning, self.capturesWithEngine, !self.audioEngine.isRunning else { return }
            // Now, without waiting for a retry scheduled in the background
            self.cancelRestart()
            self.isSuspended = false
            self.restartAttempt = 0
            AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor not running: restarting")
            self.startSensor()
        }
    }

    private var capturesWithEngine: Bool {
        CONFIG.activateAmbientNoiseSensor || CONFIG.activateAudioClassificationSensor
    }

    private func stopCapture() {
        stopAudioProcessing()
        stopAudioRecord()
    }

    /// Stop the capture and start it again with a new audio engine
    private func restart(reason: String) {
        AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor restarting: \(reason)")
        isSuspended = false
        cancelRestart()
        restartAttempt = 0
        stopCapture()
        scheduleStart(after: restartDelays[0])
    }

    private func cancelRestart() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
    }

    private func scheduleStart(after delay: TimeInterval) {
        cancelRestart()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restartWorkItem = nil
            guard self.wantsRunning, !self.isSuspended else { return }
            self.attemptStart()
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Restart attempt. In the background watchOS refuses a new audio input, so the interrupted
    /// session and engine are resumed in place; in the foreground the capture is recreated.
    private func attemptStart() {
        if AWAppState.isInBackground && isCaptureSetUp {
            resumeInPlace()
        } else {
            startSensor()
        }
    }

    /// As the original restart of this sensor: only engine.start(), which activates the session
    /// itself. An explicit setActive(true) is refused in the background; it is only the fallback.
    private func resumeInPlace() {
        do {
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor resumed in the background (engine.start)"
                + (restartAttempt > 0 ? " after \(restartAttempt) retries" : ""))
            restartAttempt = 0
            AWResumeNotifier.cancel()
        } catch {
            let startError = AWAudioError.describe(error)
            do {
                try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
                try audioEngine.start()
                AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor resumed in the background (setActive + engine.start)")
                restartAttempt = 0
                AWResumeNotifier.cancel()
            } catch {
                // Keep the engine for the next attempt
                startFailed("resume in background: engine.start \(startError); setActive \(AWAudioError.describe(error))", teardown: false)
            }
        }
    }

    /// A start failed: try again later, up to `restartDelays.count` times
    private func startFailed(_ reason: String, teardown: Bool = true) {
        if teardown {
            stopCapture()
        }
        guard wantsRunning else { return }
        if restartAttempt < restartDelays.count {
            let delay = restartDelays[restartAttempt]
            restartAttempt += 1
            AWDiagnosticsLog.shared.log(.warning, "audio", "Audio sensor start failed (\(reason)): retry \(restartAttempt)/\(restartDelays.count) in \(Int(delay))s")
            scheduleStart(after: delay)
        } else {
            AWDiagnosticsLog.shared.log(.error, "audio", "Audio sensor start failed (\(reason)) after \(restartDelays.count) retries: waiting for the app to come to the foreground")
            AWResumeNotifier.schedule(after: 1, reason: "Audio sensing could not be restarted")
        }
    }
    
    public override func sync(force: Bool = false) {
        self.ambientNoiseSensor?.sync(force: force)
        self.audioLabelSensor?.sync(force: force)
    }
    
    
    /** ==== start operations === */
    
    /// Main thread. Activates the audio session and starts the capture with a new audio engine: after
    /// an interruption the old engine's input reports no channel, and the session is deactivated.
    private func startSensor(){
        if (self.CONFIG.debug){
            showAvailableInputs()
        }

        let audioSession = AVAudioSession.sharedInstance()
        audioSession.requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard self.wantsRunning, !self.isSuspended else { return }
                guard granted else {
                    AWDiagnosticsLog.shared.log(.error, "audio", "Audio sensor not started: microphone permission denied")
                    return
                }

                self.stopCapture()
                self.audioEngine = AVAudioEngine()

                do {
                    try audioSession.setCategory(.record, mode: .default, options: [])
                    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
                    self.isReadySessionCategory = true
                } catch {
                    print(error)
                    self.startFailed("audio session: \(AWAudioError.describe(error))")
                    return
                }

                if self.capturesWithEngine {
                    guard self.audioEngine.inputNode.inputFormat(forBus: self.CONFIG.onBus).channelCount > 0 else {
                        self.startFailed("no audio input channel")
                        return
                    }
                    if let error = self.startAudioProcessing(inputNode: self.audioEngine.inputNode) {
                        self.startFailed("audio engine: \(AWAudioError.describe(error))")
                        return
                    }
                }

                if (self.CONFIG.activateRawAudioSensor){
                    let audioFile = self.createFileUrl(fileName: "audio_\(Int(Date().timeIntervalSince1970)).m4a")
                    self.startAudioRecord(audioFile: audioFile, inputNode: self.audioEngine.inputNode)
                }

                if self.restartAttempt > 0 {
                    AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor started after \(self.restartAttempt) retries")
                }
                self.restartAttempt = 0
                AWResumeNotifier.cancel()
            }
        }
    }
    
    /// Returns the error if the audio engine did not start
    private func startAudioProcessing(inputNode:AVAudioInputNode) -> Error? {
        resetDutyCycle()
        
        let inputFormat = inputNode.inputFormat(forBus: self.CONFIG.onBus)

        if self.CONFIG.activateAudioClassificationSensor {
            if self.CONFIG.debug {
                print(self.TAG, "setting up audio classification")
            }
            streamAnalyzer = SNAudioStreamAnalyzer(format: inputFormat)
            do {
                if let model = self.CONFIG.audioClassifierModel {
                    let request = try SNClassifySoundRequest(mlModel: model)
                    self.knownClassifications = request.knownClassifications
                    try streamAnalyzer?.add(request, withObserver: self)
                    if self.CONFIG.debug {
                        print(self.TAG, "custom audio classifier ready knownClassifications=\(request.knownClassifications.count)")
                    }
                }else{
                    let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                    try streamAnalyzer?.add(request, withObserver: self)
                    self.knownClassifications = request.knownClassifications
                    if self.CONFIG.debug {
                        print(self.TAG, "iOS built-in audio classifier ready knownClassifications=\(request.knownClassifications.count)")
                    }
                }
            }catch{
                if self.CONFIG.debug {
                    print(self.TAG, "SoundAnalysis setup error:", error)
                }
            }
        } else {
            if self.CONFIG.debug {
                print(self.TAG, "audio classification disabled")
            }
            streamAnalyzer = nil
            knownClassifications = nil
        }
        
        // <AVAudioFormat 0x15dc08c0:  1 ch,  48000 Hz, Float32>
        inputNode.installTap(onBus: self.CONFIG.onBus,
                             bufferSize: self.CONFIG.bufferSize,
                             format: inputFormat) { (buffer: AVAudioPCMBuffer, when: AVAudioTime) in
            
            if let tapBlock = self.CONFIG.audioBufferHandler {
                tapBlock(buffer, when)
            }

            let shouldProcessAudio = self.shouldProcessAudio(now: Date())
            
            if shouldProcessAudio, self.CONFIG.activateAudioClassificationSensor, let streamAnalyzer = self.streamAnalyzer {
                self.analysisQueue.async {
                    streamAnalyzer.analyze(buffer, atAudioFramePosition: when.sampleTime)
                }
            }
            
            if shouldProcessAudio, self.CONFIG.activateAmbientNoiseSensor {
                if let audioData = buffer.floatChannelData?[0] {
                    let rms = SignalProcessing.rms(data: audioData, frameLength: UInt(buffer.frameLength))
                    let db = SignalProcessing.db(from: rms)
                    
                    DispatchQueue.main.async {
                        if (db.isInfinite) {
                            if (self.CONFIG.debug == true) { print("AWARE::AppleWatch [AWAudioSensor] dB is infinite") }
                            return
                        }
             
                        /** ===  save ambient noise data ===  */
                        let now = Date()
                        let d = AWAmbientNoiseData(timestamp: Int64(now.timeIntervalSince1970 * 1000),
                                                   db: Double(db),
                                                   label: self.CONFIG.label)
                        
                        if let sqliteEngine = self.ambientNoiseSensor?.dbEngine {
                            sqliteEngine.save([d])
                        }
                        
                        if (self.CONFIG.debug) {
                            print(self.TAG, now, db)
                        }
                        
                        /** ==========================  */
                        
                        self.decibels.append(AWDecibelLinePoint(date: now , value: Double(db)))
                        if (self.decibels.count > 100) {
                            self.decibels.removeFirst()
                        }
                        
                    }
                }
            }
        }

//        audioEngine.connect(inputNode, to: delay, format:delay.inputFormat(forBus: 0))
//        audioEngine.connect(delay, to: outputNode, format:nil)
  
        audioEngine.prepare()

        do {
            try audioEngine.start()
            isCaptureSetUp = true
            if CONFIG.debug {
                showAudioRoute()
            }
            return nil
        }catch {
            AWDiagnosticsLog.shared.log(.error, "audio", "Audio engine failed to start: \(error.localizedDescription)")
            print(error)
            return error
        }
    }
    
    
    private func startAudioRecord(audioFile:URL, inputNode:AVAudioInputNode){
        let recordSetting: [String: Any] = [
            AVSampleRateKey: NSNumber(value: self.CONFIG.audioRecordSampleRate),
            AVFormatIDKey: NSNumber(value: self.CONFIG.audioRecordFormat),
            AVNumberOfChannelsKey: NSNumber(value: self.CONFIG.audioRecordNumberOfChannels),
            AVEncoderAudioQualityKey: NSNumber(value: self.CONFIG.audioRecordQuality.rawValue)
        ]

        do {
            self.audioRecorder = try AVAudioRecorder(url: audioFile, settings: recordSetting)
            self.audioRecorder.delegate = self
            self.audioRecorder.record()
            self.audioRecorder.isMeteringEnabled = true
        } catch  {
            print(error)
        }
        
        if (self.CONFIG.debug) {
            print("\(#function): \(Thread.isMainThread)")
        }
        
        self.timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(self.CONFIG.autoFileTransferInterval),
                             repeats: false) { timer in
            self.stopAudioRecord()
            
            if self.timer == nil {
                let audioFile = self.createFileUrl(fileName: "audio_\(Int(Date().timeIntervalSince1970)).m4a")
                self.startAudioRecord(audioFile: audioFile, inputNode: self.audioEngine.inputNode)
                
            }
        }
    }
    
    
    /**  =============== stop operations  =============== */

    
    private func stopAudioProcessing(){
        isCaptureSetUp = false
        // self.removeRemoteCommandEvents()
        self.audioEngine.stop()
        self.audioEngine.disconnectNodeOutput(self.audioEngine.inputNode)
        self.audioEngine.inputNode.removeTap(onBus: self.CONFIG.onBus)
        self.audioEngine.reset()
        self.streamAnalyzer?.removeAllRequests()
        self.streamAnalyzer = nil
        resetDutyCycle()
    }
    
    private func stopAudioRecord(){
        self.audioRecorder?.stop()
        self.timer?.invalidate()
        self.timer = nil
    }
    
    

    /** ===============  Utils ===============  */
    private func createFileUrl(fileName:String) -> URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let docsDirect = paths[0]
        let newFileUrl = docsDirect.appendingPathComponent(fileName)
        return newFileUrl
    }

    private func showAudioRoute(){
        let audioSession = AVAudioSession.sharedInstance()
        print("-----")
        print(audioSession.currentRoute)
        print(audioSession.routeSharingPolicy.rawValue)
        print("-----")
    }
    
    private func showAvailableInputs(){
        let audioSession = AVAudioSession.sharedInstance()
        if let inputs = audioSession.availableInputs {
            for input in inputs {
                // <AVAudioSessionPortDescription: 0x145d9500, type = MicrophoneBuiltIn;
                // name = Apple Watch Microphone; UID = Built-In Microphone; selectedDataSource = (null)>
                print(input)
            }
        }
    }
    
    public func currentDutyCycleStatus(now: Date = Date()) -> AWAudioDutyCycleStatus? {
        guard CONFIG.dutyCycleEnabled else { return nil }
        let isActive = shouldProcessAudio(now: now)

        dutyCycleLock.lock()
        defer { dutyCycleLock.unlock() }

        let activeDuration = max(0.1, CONFIG.activeDuration)
        let restDuration = max(0.1, CONFIG.restDuration)
        let activeUntil = dutyCycleActiveUntil
        let restUntil = dutyCycleRestUntil

        return AWAudioDutyCycleStatus(
            phase: isActive ? .active : .rest,
            phaseEndsAt: isActive ? activeUntil : restUntil,
            activeDuration: activeDuration,
            restDuration: restDuration
        )
    }

    private func resetDutyCycle() {
        dutyCycleLock.lock()
        dutyCycleActiveUntil = nil
        dutyCycleRestUntil = nil
        dutyCycleLock.unlock()
    }

    private func shouldProcessAudio(now: Date) -> Bool {
        guard CONFIG.dutyCycleEnabled else { return true }

        let activeDuration = max(0.1, CONFIG.activeDuration)
        let restDuration = max(0.1, CONFIG.restDuration)

        dutyCycleLock.lock()
        defer { dutyCycleLock.unlock() }

        if dutyCycleActiveUntil == nil && dutyCycleRestUntil == nil {
            dutyCycleActiveUntil = now.addingTimeInterval(activeDuration)
            return true
        }

        if let activeUntil = dutyCycleActiveUntil, now < activeUntil {
            return true
        }

        if dutyCycleRestUntil == nil {
            dutyCycleRestUntil = now.addingTimeInterval(restDuration)
            dutyCycleActiveUntil = nil
            return false
        }

        if let restUntil = dutyCycleRestUntil, now < restUntil {
            return false
        }

        dutyCycleRestUntil = nil
        dutyCycleActiveUntil = now.addingTimeInterval(activeDuration)
        return true
    }
    
    @objc func handleInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        DispatchQueue.main.async {
            // Only while started: a stopped (or never started) sensor must not start on an interruption end
            guard self.wantsRunning else { return }
            switch type {
            case .began:
                self.beginInterruptionHandler?()
                // Shown only if the capture does not run again in time (cancelled on resume)
                AWResumeNotifier.schedule(reason: "The microphone was taken by Siri, a call or another app")
                if !self.isSuspended {
                    // The system stops the audio input. Keep the session and engine: if the
                    // interruption ends in the background, only resuming them in place is allowed
                    self.isSuspended = true
                    self.cancelRestart()
                }
            case .ended:
                self.endInterruptionHandler?()
                guard self.isSuspended else { return }
                self.isSuspended = false
                // Restart even without shouldResume: sensing must go on after Siri, calls, etc.
                // (shouldResume is often missing for recording apps)
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
                AWDiagnosticsLog.shared.log(.info, "audio", "Audio sensor restarting after the interruption\(shouldResume ? "" : " (no shouldResume)")")
                self.restartAttempt = 0
                self.scheduleStart(after: self.restartDelays[0])
            @unknown default:
                break
            }
        }
    }
}


extension AWAudioSensor:AVAudioRecorderDelegate{
    public func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if (self.CONFIG.debug) {
            print("\(#function): \(recorder.url.lastPathComponent) \(flag) ")
        }
    }
}
