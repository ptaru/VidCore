#if os(iOS)
import UIKit
import AVFoundation

typealias NSScreen = UIScreen
public typealias NSColor = UIColor
typealias NSFont = UIFont
typealias AudioObjectID = UInt32

extension UIScreen {
    var maximumExtendedDynamicRangeColorComponentValue: CGFloat { currentEDRHeadroom }
    var minimumRefreshInterval: Double { 1 / Double(maximumFramesPerSecond) }
    var maximumRefreshInterval: Double { 1 / 60 }
}

// iOS owns the output device; decline exclusive IEC 61937 sessions so the
// worker uses decoded PCM or system compressed audio.
final class BitstreamAudioOutput: Sendable {
    static let isEnabledByUser = false
    static let currentOutputDevice: AudioObjectID? = nil
    let isActive = false
    let needsReroute = false
    let bufferedDuration: Double = 0
    let activeFormatName: String? = nil
    init(synchronizer: AVSampleBufferRenderSynchronizer) {}
    func prepare(_ source: BitstreamSource) async -> Bool { false }
    func flush() {}
    func stop() {}
    func setVolume(_ value: Float) {}
    func setPlaybackState(isPlaying: Bool, rate: Double) {}
    func enqueue(_ packets: [FFmpegDemuxerPacket]) {}
}

struct SpatialOutputRoute: Sendable, Equatable {
    let uid: String
    let sampleRate: Double
    let device: AudioObjectID? = nil
    let layoutTag: AudioChannelLayoutTag? = nil

    static func current() -> Self? {
        let session = AVAudioSession.sharedInstance()
        guard let output = session.currentRoute.outputs.first else { return nil }
        return Self(uid: output.uid, sampleRate: session.sampleRate)
    }
}

final class SpatialRouteObservation {
    private var tokens = [NSObjectProtocol]()
    init(device: AudioObjectID?, notify: @escaping @Sendable (Bool) -> Void) {
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                notify(note.name == AVAudioSession.mediaServicesWereResetNotification)
            })
        }
    }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
#endif
