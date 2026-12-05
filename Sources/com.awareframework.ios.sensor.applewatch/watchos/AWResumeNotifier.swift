//
//  AWResumeNotifier.swift
//  com.awareframework.ios.sensor.applewatch
//
//  A local notification asking the user to open the app when audio capture was interrupted (Siri,
//  calls, other recording apps). watchOS does not allow resuming a recording while the app is in the
//  background, and the app is then suspended: opening the app resumes it
//  (AWSensorManager.resumeIfNeeded). The notification is scheduled when the interruption begins and
//  cancelled as soon as the capture runs again, so it only shows when the app could not resume itself.
//

import Foundation
import UserNotifications
import WatchConnectivity
import com_awareframework_ios_sensor_applewatch_shared

enum AWResumeNotifier {
    private static let identifier = "com.awareframework.watch.resume_sensing"
    /// Time for the app to resume by itself (in the foreground it takes up to ~15 s after Siri)
    static let defaultDelay: TimeInterval = 30

    static func schedule(after delay: TimeInterval = defaultDelay, reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "AWARE sensing paused"
        content.body = "\(reason). Open AWARE to resume sensing."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
        // Same identifier: a new schedule replaces the pending one
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                AWDiagnosticsLog.shared.log(.error, "notify", "Resume notification not scheduled: \(error.localizedDescription)")
            }
        }
        AWDiagnosticsLog.shared.log(.info, "notify", "Resume notification scheduled in \(Int(delay))s (\(reason))")
        sendToPhone(["action": AWResumeNotificationMessage.schedule, "delay": delay, "reason": reason])
        lock.lock(); isScheduledOnPhone = true; lock.unlock()
    }

    static func cancel() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        // cancel() runs at every start: tell the iPhone only when it has something to cancel
        lock.lock()
        let wasScheduled = isScheduledOnPhone
        isScheduledOnPhone = false
        lock.unlock()
        if wasScheduled {
            sendToPhone(["action": AWResumeNotificationMessage.cancel])
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var isScheduledOnPhone = false

    /// The iPhone app shows the same notification (AppleWatchSensor.handleResumeNotificationMessage).
    /// Sent twice: a message arrives at once when the iPhone is reachable, the user info transfer is
    /// queued and arrives later otherwise. The iPhone ignores duplicates and older events by `sent_at`.
    private static func sendToPhone(_ fields: [String: Any]) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            AWDiagnosticsLog.shared.log(.warning, "notify", "iPhone not told (\(fields["action"] ?? "")): session not activated")
            return
        }
        var payload = fields
        payload["method"] = AWResumeNotificationMessage.method
        payload["sent_at"] = Date().timeIntervalSince1970
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
        session.transferUserInfo(payload)
    }
}
