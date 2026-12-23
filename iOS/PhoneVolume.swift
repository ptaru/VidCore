import AVFAudio
import Combine
import MediaPlayer
import SwiftUI
import VidCoreEngine

// Volume preferences shared with Mac keys; fall back to registered defaults.
extension Preferences {
    static let appVolumeKey = "useAppVolume"
    private static let rememberVolumeKey = "rememberVolume"
    private static let volumeKey = "playbackVolume"

    static var rememberVolume: Bool {
        UserDefaults.standard.object(forKey: rememberVolumeKey) as? Bool ?? true
    }

    /// Playback gain for a new session, or nil when volume is not remembered.
    static var initialVolume: Double? {
        guard rememberVolume else { return nil }
        guard UserDefaults.standard.object(forKey: volumeKey) != nil else { return 1.0 }
        let stored = UserDefaults.standard.double(forKey: volumeKey)
        guard stored.isFinite else { return 1.0 }
        return min(max(stored, 0), 1)
    }

    static func recordVolume(_ volume: Double) {
        guard rememberVolume else { return }
        UserDefaults.standard.set(min(max(volume, 0), 1), forKey: volumeKey)
    }
}

// Keep system level separate from player gain; only explicit user adjustments write to the route.
@MainActor @Observable
final class PhoneVolume {
    var appOnly = false
    var output = Double(AVAudioSession.sharedInstance().outputVolume)
    var beforeMute: Double?
    @ObservationIgnored weak var control: MPVolumeView?
    /// Our view hides the system HUD and its haptics, so we tick instead.
    @ObservationIgnored var suppressesHUD = false
    /// Our own writes echo back through the slider; they are not button presses.
    @ObservationIgnored private var writing = false
    @ObservationIgnored private var lastLevel: Double?
    @ObservationIgnored private var lastStep: CFTimeInterval = 0
    private static let holdInterval: CFTimeInterval = 0.085
    @ObservationIgnored private let tick = UISelectionFeedbackGenerator()
    @ObservationIgnored private let limit = UIImpactFeedbackGenerator(style: .rigid)

    func setOutput(_ level: Double) {
        // MPVolumeView owns the slider and handles the active output route.
        guard let slider = control?.subviews.compactMap({ $0 as? UISlider }).first,
              slider.isEnabled, !slider.isHidden else { return }
        writing = true
        defer { writing = false; lastLevel = Double(slider.value) }
        slider.setValue(Float(level), animated: false)
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
    }

    /// The system level as MPVolumeView shows it, which follows the route while our session is inactive.
    func refreshOutput() {
        guard let slider = control?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        let level = Double(slider.value)
        if abs(level - output) > 0.001 { output = level }
        guard !writing else { return }
        buttonHaptic(level: level)
    }

    /// Held volume buttons step faster (~0.045 s) than taps (≥0.101 s); limits bump instead of ticking.
    private func buttonHaptic(level: Double) {
        let now = CACurrentMediaTime()
        defer { lastLevel = level; lastStep = now }
        guard suppressesHUD, let lastLevel, abs(level - lastLevel) > 0.001,
              now - lastStep < Self.holdInterval else { return }
        if level <= 0.001 || level >= 0.999 { limit.impactOccurred(intensity: 0.7) } else { tick.selectionChanged() }
    }

}

extension PhoneSession {
    func selectVolumeMode(appOnly: Bool) {
        guard appOnly != volumeControl.appOnly else { return }
        volumeControl.appOnly = appOnly
        volumeControl.beforeMute = nil
        let gain = appOnly ? (Preferences.initialVolume ?? 1) : 1
        player.volume = gain
        airPlay.setVolume(gain)
    }

    var volumeSlider: Double {
        get { volumeControl.appOnly ? VolumeCurve.slider(fromGain: player.volume) : volumeControl.output }
        set {
            let level = min(1, max(0, newValue))
            if volumeControl.appOnly {
                let gain = VolumeCurve.gain(fromSlider: level)
                player.volume = gain
                airPlay.setVolume(gain)
                Preferences.recordVolume(gain)
            } else {
                volumeControl.setOutput(level)
            }
        }
    }

    func toggleMute() {
        let level = volumeSlider
        if level > 0 {
            volumeControl.beforeMute = level
            volumeSlider = 0
        } else {
            volumeSlider = volumeControl.beforeMute ?? (volumeControl.appOnly ? 1 : 0.125)
            volumeControl.beforeMute = nil
        }
    }
}

/// When another app's audio deactivates our session, outputVolume stops updating until playback resumes;
/// MPVolumeView's slider follows the route meanwhile.
private final class ObservedVolumeView: MPVolumeView {
    var changed: (() -> Void)?
    private weak var observed: UISlider?

    override func layoutSubviews() {
        super.layoutSubviews()
        // The slider is created lazily; attach once it exists.
        guard observed == nil, let slider = subviews.compactMap({ $0 as? UISlider }).first else { return }
        observed = slider
        slider.addTarget(self, action: #selector(valueChanged), for: .valueChanged)
    }

    @objc private func valueChanged() { changed?() }
}

private struct SystemVolumeView: UIViewRepresentable {
    let volume: PhoneVolume
    /// A visible MPVolumeView (even almost transparent) hides the system HUD; alpha 0 lets it show.
    let suppressesHUD: Bool

    func makeUIView(context: Context) -> MPVolumeView {
        let view = ObservedVolumeView()
        view.changed = { [weak volume] in volume?.refreshOutput() }
        volume.control = view
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        view.alpha = suppressesHUD ? 0.001 : 0
        volume.suppressesHUD = suppressesHUD
    }
}

struct PhoneVolumeSettings: ViewModifier {
    let session: PhoneSession
    /// Whether the player's controls show. Without them the system HUD shows for the hardware buttons.
    var controlsVisible = true
    @AppStorage(Preferences.appVolumeKey) private var appOnly = false

    func body(content: Content) -> some View {
        content
            .onChange(of: appOnly, initial: true) { _, enabled in
                session.selectVolumeMode(appOnly: enabled)
            }
            .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume)
                .receive(on: DispatchQueue.main)) { level in
                if !appOnly { session.volumeControl.output = Double(level) }
            }
            .background {
                // MPVolumeView hides the system HUD; keep it only while a file is loaded and controls show.
                if !appOnly && session.file != nil {
                    SystemVolumeView(volume: session.volumeControl, suppressesHUD: controlsVisible)
                        .frame(width: 120, height: 32)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
