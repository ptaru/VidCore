import Foundation

/// Which files resume from last position (Settings → General); positions always saved, so changes apply retroactively.
enum ResumePlayback: String, CaseIterable, Identifiable {
    case never
    case always
    case videos
    case music

    static let key = "resumePlaybackFor"
    static let standard = ResumePlayback.videos
    /// Retired on/off setting this replaced.
    private static let retiredKey = "resumePlayback"

    var id: Self { self }

    var title: String {
        switch self {
        case .never: "Never"
        case .always: "Always"
        case .videos: "Only for videos"
        case .music: "Only for music"
        }
    }

    func includes(_ kind: PlayerKind) -> Bool {
        switch self {
        case .never: false
        case .always: true
        case .videos: kind == .video
        case .music: kind == .music
        }
    }

    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? standard
    }

    /// Whether `url` resumes; pass `kind` once loaded, else file type decides.
    static func applies(to url: URL, as kind: PlayerKind? = nil) -> Bool {
        current().includes(kind ?? PlayerKind(isAudioOnly: PlaylistLoader.kind(of: url) == .audio))
    }

    /// Migrates old switch: off stays off, on becomes default.
    static func migrate(in defaults: UserDefaults = .standard) {
        guard let resumes = defaults.object(forKey: retiredKey) as? Bool else { return }
        if !resumes, defaults.object(forKey: key) == nil {
            defaults.set(Self.never.rawValue, forKey: key)
        }
        defaults.removeObject(forKey: retiredKey)
    }
}
