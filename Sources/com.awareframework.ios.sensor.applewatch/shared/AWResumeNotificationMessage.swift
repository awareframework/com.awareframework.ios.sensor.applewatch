//
//  AWResumeNotificationMessage.swift
//  com.awareframework.ios.sensor.applewatch
//

/// Keys of the message the watch app sends to the iPhone app when its audio capture was interrupted
/// (AWResumeNotifier on the watch, AppleWatchSensor on the iPhone):
/// `["method": method, "action": schedule | cancel, "sent_at": seconds since 1970,
///   "delay": seconds after sent_at (schedule), "reason": text (schedule)]`
public enum AWResumeNotificationMessage {
    public static let method = "resume_notification"
    public static let schedule = "schedule"
    public static let cancel = "cancel"
}
