import Foundation

/// Receiver refusal messages. HLS needs no fallback: its multivariant playlist already
/// offers source and re-encoded variants, so the receiver picks what it can play.
enum AirPlayReceiverError {
    /// The receiver's OSStatus, found through AVFoundation's underlying error chain.
    static func receiverStatus(of error: Error?) -> OSStatus? {
        var current = error.map { $0 as NSError }
        while let nsError = current {
            if nsError.domain == NSOSStatusErrorDomain { return OSStatus(nsError.code) }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    static func message(forReceiverStatus status: OSStatus?, error: Error?) -> String {
        switch status {
        case -60034:
            "The AirPlay receiver can’t play this video at any bit rate, size or frame rate VidCore offers."
        case -60077, -12927:
            "The AirPlay receiver can’t play this video in any format VidCore offers."
        case -12645, -60039:
            "The AirPlay receiver couldn’t decode the video stream."
        case -12862:
            "The AirPlay receiver ran out of memory for the video."
        case -60014, -16041:
            "The AirPlay receiver found the video stream’s timing inconsistent."
        case -60011, -60073:
            #if os(iOS)
            "The AirPlay receiver couldn’t reach this device. Check that both are on the same network and that local network access is allowed for VidCore."
            #else
            "The AirPlay receiver couldn’t reach this Mac. Check that both are on the same network and that the firewall allows VidCore."
            #endif
        default:
            error?.localizedDescription ?? "The AirPlay receiver stopped playback."
        }
    }
}
