//
//  AWDiagnosticsLog.swift
//  com.awareframework.ios.sensor.applewatch
//
//  A persistent event log on the watch for finding out why sensing stopped.
//
//  It records, in a file that survives the app being ended:
//  - each launch, and whether the previous sensing session ended without a stop
//    (crash with an uncaught exception, device restart, or the app ended by watchOS or by a crash)
//  - gaps in a 60 s heartbeat while sensing (the app was suspended in the background)
//  - start and stop of sensing, background session (workout / microphone) state and errors
//  - audio session interruptions, route changes, media services resets, audio engine
//    configuration changes
//  - memory pressure, thermal state, Low Power Mode, battery level and memory footprint
//  - errors reported by the sensors
//
//  Entries also go to the unified log (subsystem "com.awareframework.watch", category
//  "diagnostics"), so they can be followed live in Console.app.
//

#if os(watchOS)

import Foundation
import AVFoundation
import WatchKit
import WatchConnectivity
import os

public final class AWDiagnosticsLog: @unchecked Sendable {

    public enum Level: String, Sendable {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    public struct Entry: Identifiable, Sendable {
        public let id: Int
        public let date: Date
        public let level: Level
        public let category: String
        public let message: String
    }

    public static let shared = AWDiagnosticsLog()

    /// Metadata `type` of the log file sent to the iPhone with `sendToPhone()`
    public static let transferType = "AWDiagnosticsLog"

    /// Called on the main thread at every heartbeat while the app runs (e.g. to check for
    /// sensors that stopped delivering data)
    public var heartbeatHandler: (() -> Void)?

    public let heartbeatInterval: TimeInterval = 60

    private let queue = DispatchQueue(label: "com.awareframework.watch.diagnostics")
    private let logger = Logger(subsystem: "com.awareframework.watch", category: "diagnostics")
    /// The log rotates at this size and keeps `rotatedFileCount` older files: about 5 MB in all,
    /// months of normal use (a few dozen KB a day)
    private let maxFileSize = 1024 * 1024
    private let rotatedFileCount = 4
    private let logURL: URL
    /// Rotated files, newest first: watch_diagnostics.1.log ... watch_diagnostics.4.log
    private let rotatedLogURLs: [URL]
    /// All files, oldest first
    private var allLogURLs: [URL] { rotatedLogURLs.reversed() + [logURL] }
    private let crashMarkerURL: URL
    private let defaults = UserDefaults.standard

    private var started = false
    private var heartbeatTimer: Timer?
    private var heartbeatCount = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var observers: [NSObjectProtocol] = []

    private enum Key {
        static let sensing = "com.awareframework.watch.diagnostics.sensing"
        static let sensingSince = "com.awareframework.watch.diagnostics.sensing_since"
        static let sensingDetail = "com.awareframework.watch.diagnostics.sensing_detail"
        static let lastHeartbeat = "com.awareframework.watch.diagnostics.last_heartbeat"
        static let lastPhase = "com.awareframework.watch.diagnostics.last_phase"
        static let lastBattery = "com.awareframework.watch.diagnostics.last_battery"
        static let lastFootprint = "com.awareframework.watch.diagnostics.last_footprint"
    }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aware_diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        logURL = base.appendingPathComponent("watch_diagnostics.log")
        rotatedLogURLs = (1...4).map { base.appendingPathComponent("watch_diagnostics.\($0).log") }
        crashMarkerURL = base.appendingPathComponent("crash_marker")
    }

    // MARK: - Lifecycle

    /// Call once at app launch, on the main thread. Logs the launch, reports how the previous
    /// sensing session ended if it was not stopped, and starts the monitors and heartbeat.
    public func start() {
        guard !started else { return }
        started = true

        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        reportPreviousRun()
        installCrashHandlers()
        installObservers()
        startHeartbeat()
    }

    /// Record that sensing started. Until `sensingStopped` is called, an end of the app is
    /// reported as unexpected at the next launch.
    public func sensingStarted(_ detail: String) {
        defaults.set(true, forKey: Key.sensing)
        defaults.set(Date().timeIntervalSince1970, forKey: Key.sensingSince)
        defaults.set(detail, forKey: Key.sensingDetail)
        defaults.set(Date().timeIntervalSince1970, forKey: Key.lastHeartbeat)
        log(.info, "sensing", "Started: \(detail)")
    }

    public func sensingStopped(_ reason: String) {
        let wasSensing = defaults.bool(forKey: Key.sensing)
        defaults.set(false, forKey: Key.sensing)
        if wasSensing {
            let since = defaults.double(forKey: Key.sensingSince)
            let duration = since > 0 ? " after \(Self.duration(Date().timeIntervalSince1970 - since))" : ""
            log(.info, "sensing", "Stopped (\(reason))\(duration)")
        } else {
            log(.info, "sensing", "Stop requested (\(reason)), sensing was not active")
        }
    }

    public var isSensing: Bool { defaults.bool(forKey: Key.sensing) }

    /// Record a scene phase change (`active`, `inactive`, `background`)
    public func scenePhaseChanged(_ phase: String) {
        let previous = defaults.string(forKey: Key.lastPhase)
        defaults.set(phase, forKey: Key.lastPhase)
        guard previous != phase else { return }
        log(.info, "app", "Scene phase: \(previous ?? "-") -> \(phase)")
    }

    // MARK: - Logging

    public func log(_ level: Level, _ category: String, _ message: String) {
        let date = Date()
        let text = message.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        switch level {
        case .info: logger.info("[\(category, privacy: .public)] \(text, privacy: .public)")
        case .warning: logger.warning("[\(category, privacy: .public)] \(text, privacy: .public)")
        case .error: logger.error("[\(category, privacy: .public)] \(text, privacy: .public)")
        }
        let line = "\(Self.timestamp(date))\t\(level.rawValue)\t\(category)\t\(text)\n"
        queue.async { self.append(line) }
    }

    /// Newest first, at most `limit` entries
    public func recentEntries(limit: Int = 300) -> [Entry] {
        queue.sync {
            // Read from the newest file back only as far as needed
            var lines: [String] = []
            for url in [logURL] + rotatedLogURLs where lines.count < limit {
                lines = readLines(url) + lines
            }
            lines = Array(lines.suffix(limit))
            return lines.enumerated().compactMap { index, line in
                Self.parse(line, id: index)
            }.reversed()
        }
    }

    public func clear() {
        queue.sync {
            for url in allLogURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }
        log(.info, "app", "Log cleared")
    }

    /// Copy of the whole log (older file first) in a temporary file
    public func exportFile() -> URL? {
        queue.sync {
            var data = Data()
            for url in allLogURLs {
                if let d = try? Data(contentsOf: url) { data.append(d) }
            }
            let name = "aware_watch_diagnostics_\(Int(Date().timeIntervalSince1970)).log"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }
    }

    /// Send the log to the paired iPhone. The iPhone keeps it in its Documents folder
    /// (visible in the Files app). Returns false if it could not be queued.
    @discardableResult
    public func sendToPhone() -> Bool {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let url = exportFile() else {
            log(.warning, "app", "Log not sent: iPhone session not activated")
            return false
        }
        WCSession.default.transferFile(url, metadata: [
            "type": Self.transferType,
            "fileName": url.lastPathComponent,
        ])
        log(.info, "app", "Log queued for transfer to iPhone")
        return true
    }

    // MARK: - File

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > maxFileSize {
            // Drop the oldest, shift the others: .3 -> .4, ..., current -> .1
            try? fm.removeItem(at: rotatedLogURLs[rotatedFileCount - 1])
            for index in stride(from: rotatedFileCount - 2, through: 0, by: -1) {
                try? fm.moveItem(at: rotatedLogURLs[index], to: rotatedLogURLs[index + 1])
            }
            try? fm.moveItem(at: logURL, to: rotatedLogURLs[0])
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL)
        }
    }

    private func readLines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    private static func timestamp(_ date: Date) -> String {
        formatter.string(from: date)
    }

    private static func parse(_ line: String, id: Int) -> Entry? {
        let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, let date = formatter.date(from: String(parts[0])) else { return nil }
        return Entry(id: id, date: date, level: Level(rawValue: String(parts[1])) ?? .info,
                     category: String(parts[2]), message: String(parts[3]))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    // MARK: - Previous run

    private func reportPreviousRun() {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        log(.info, "app", "Launched v\(version), \(WKInterfaceDevice.current().systemName) \(WKInterfaceDevice.current().systemVersion), \(systemStatus())")

        let crash = (try? String(contentsOf: crashMarkerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try? FileManager.default.removeItem(at: crashMarkerURL)

        let lastHeartbeat = defaults.double(forKey: Key.lastHeartbeat)
        let now = Date().timeIntervalSince1970
        let bootTime = now - ProcessInfo.processInfo.systemUptime
        var lastAlive = "unknown"
        if lastHeartbeat > 0 {
            lastAlive = "\(Self.timestamp(Date(timeIntervalSince1970: lastHeartbeat))) (\(Self.duration(now - lastHeartbeat)) ago)"
        }
        let phase = defaults.string(forKey: Key.lastPhase) ?? "unknown"
        let battery = defaults.object(forKey: Key.lastBattery) as? Double
        let footprint = defaults.object(forKey: Key.lastFootprint) as? Double
        let lastState = "last alive \(lastAlive), phase \(phase)"
            + (battery.map { String(format: ", battery %.0f%%", $0 * 100) } ?? "")
            + (footprint.map { String(format: ", memory %.1f MB", $0) } ?? "")

        if let crash, !crash.isEmpty {
            log(.error, "termination", "Previous run crashed: \(crash); \(lastState)")
        }

        guard defaults.bool(forKey: Key.sensing) else { return }
        let detail = defaults.string(forKey: Key.sensingDetail) ?? ""
        let cause: String
        if crash != nil {
            cause = "crash (see above)"
        } else if lastHeartbeat > 0 && bootTime > lastHeartbeat {
            cause = "the watch restarted or was turned off (booted \(Self.timestamp(Date(timeIntervalSince1970: bootTime))))"
        } else if let battery, battery >= 0, battery < 0.05 {
            cause = "battery nearly empty"
        } else {
            cause = "the app was ended by watchOS (memory/CPU limit, background time expired, app update), crashed, or was force quit (check the crash reports)"
        }
        log(.error, "termination", "Sensing session [\(detail)] ended without stop: \(cause); \(lastState)")
        // The session is over: a new start() sets it again
        defaults.set(false, forKey: Key.sensing)
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        let timer = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            self?.heartbeat()
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
        heartbeat()
    }

    private func heartbeat() {
        let now = Date().timeIntervalSince1970
        let last = defaults.double(forKey: Key.lastHeartbeat)
        if isSensing, last > 0, now - last > heartbeatInterval * 3 {
            log(.warning, "suspend", "No heartbeat for \(Self.duration(now - last)) while sensing: the app was suspended (background session not keeping it running); \(systemStatus())")
        }
        defaults.set(now, forKey: Key.lastHeartbeat)
        let level = WKInterfaceDevice.current().batteryLevel
        if level >= 0 { defaults.set(Double(level), forKey: Key.lastBattery) }
        if let mb = Self.memoryFootprintMB() { defaults.set(mb, forKey: Key.lastFootprint) }

        // A status line every 10 minutes while sensing, so the timeline shows the app was alive
        if isSensing && heartbeatCount % 10 == 0 {
            log(.info, "heartbeat", systemStatus())
        }
        heartbeatCount += 1
        heartbeatHandler?()
    }

    private func systemStatus() -> String {
        let device = WKInterfaceDevice.current()
        var parts: [String] = []
        if device.batteryLevel >= 0 {
            let state: String
            switch device.batteryState {
            case .charging: state = "charging"
            case .full: state = "full"
            case .unplugged: state = "unplugged"
            default: state = "unknown"
            }
            parts.append(String(format: "battery %.0f%% %@", device.batteryLevel * 100, state))
        }
        parts.append("thermal \(Self.thermalText(ProcessInfo.processInfo.thermalState))")
        if #available(watchOS 9.0, *) {
            parts.append("low power \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
        }
        if let mb = Self.memoryFootprintMB() {
            parts.append(String(format: "memory %.1f MB", mb))
        }
        return parts.joined(separator: ", ")
    }

    private static func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Physical memory footprint of the app, the value watchOS compares with its memory limit
    static func memoryFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576
    }

    // MARK: - System observers

    private func installObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                var reason = ""
                if #available(watchOS 8.0, *),
                   let r = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt {
                    reason = " (reason \(Self.interruptionReasonText(r)))"
                }
                self.log(.warning, "audio", "Audio session interruption began\(reason): audio input stops")
            case .ended:
                let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                if options.contains(.shouldResume) {
                    self.log(.info, "audio", "Audio session interruption ended (should resume)")
                } else {
                    self.log(.warning, "audio", "Audio session interruption ended without shouldResume")
                }
            @unknown default:
                break
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let inputs = session.currentRoute.inputs.map(\.portName).joined(separator: ", ")
            self.log(.info, "audio", "Audio route changed (reason \(raw)), inputs: [\(inputs)]")
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: session, queue: nil) { [weak self] _ in
            self?.log(.error, "audio", "Media services were lost")
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { [weak self] _ in
            self?.log(.error, "audio", "Media services were reset: audio engines stop and must be restarted")
        })

        // Any AVAudioEngine of the app (audio sensor, background microphone session)
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            let running = (note.object as? AVAudioEngine)?.isRunning
            self?.log(.warning, "audio", "Audio engine configuration changed, engine running: \(running.map { String($0) } ?? "?")")
        })

        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            let state = ProcessInfo.processInfo.thermalState
            self?.log(state.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .warning : .info,
                      "system", "Thermal state: \(Self.thermalText(state))")
        })

        if #available(watchOS 9.0, *) {
            observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
                self?.log(.warning, "system", "Low Power Mode \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
            })
        }

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let critical = source.data.contains(.critical)
            let mb = Self.memoryFootprintMB().map { String(format: "%.1f MB", $0) } ?? "?"
            self.log(critical ? .error : .warning, "memory", "Memory pressure \(critical ? "critical" : "warning"), footprint \(mb)")
        }
        source.resume()
        memoryPressureSource = source
    }

    private static func interruptionReasonText(_ raw: UInt) -> String {
        switch raw {
        case 0: return "default"
        case 1: return "app suspended"
        case 2: return "built-in mic muted"
        default: return "\(raw)"
        }
    }

    // MARK: - Crash markers

    private func installCrashHandlers() {
        crashMarkerPath = strdup(crashMarkerURL.path)

        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let text = "uncaught exception \(exception.name.rawValue): \(exception.reason ?? "")"
            try? text.write(toFile: String(cString: crashMarkerPath!), atomically: false, encoding: .utf8)
            previousExceptionHandler?(exception)
        }

        // No handlers for fatal signals (SIGTRAP, SIGSEGV, ...): watchOS ends the app at launch when
        // one is installed ("sigaction on fatal signals is not supported"). Those crashes are
        // reported as an unexpected end at the next launch; the system crash report has the details
        // (scripts/watch-device-test.sh crashes).
    }
}

nonisolated(unsafe) private var crashMarkerPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

#else

import os

/// On iOS (where this target is also built) entries only go to the unified log
public final class AWDiagnosticsLog: @unchecked Sendable {
    public enum Level: String, Sendable {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    public static let shared = AWDiagnosticsLog()
    private let logger = Logger(subsystem: "com.awareframework.watch", category: "diagnostics")

    public func log(_ level: Level, _ category: String, _ message: String) {
        logger.log("[\(category, privacy: .public)] \(message, privacy: .public)")
    }
}

#endif
