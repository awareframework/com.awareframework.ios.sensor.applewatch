//
//  AWAppState.swift
//  com.awareframework.ios.sensor.applewatch
//

import Foundation
#if os(watchOS)
import WatchKit
#endif

enum AWAppState {
    /// Whether the watch app is in the background (for example on the watch face). There, watchOS
    /// refuses to start a new audio input ("Session activation failed"): an interrupted capture must
    /// be resumed with the same session and engine instead of being recreated.
    static var isInBackground: Bool {
        #if os(watchOS)
        if #available(watchOS 9.0, *) {
            return WKApplication.shared().applicationState == .background
        }
        return WKExtension.shared().applicationState == .background
        #else
        return false
        #endif
    }
}

enum AWAudioError {
    /// Error text with its code, e.g. "Session activation failed (NSOSStatusErrorDomain '!pri' 561017449)":
    /// AVAudioSession errors are four-character codes
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        var code = "\(nsError.code)"
        let value = UInt32(truncatingIfNeeded: nsError.code)
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            code = "'\(String(decoding: bytes, as: UTF8.self))' \(nsError.code)"
        }
        return "\(nsError.localizedDescription) (\(nsError.domain) \(code))"
    }
}
