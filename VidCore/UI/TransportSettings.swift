import SwiftUI

enum PlayerKind: String, CaseIterable, Identifiable {
    case video
    case music

    init(isAudioOnly: Bool) { self = isAudioOnly ? .music : .video }

    var id: Self { self }
    var title: String { self == .video ? "Video" : "Music" }
}

/// How far each skip control moves, in whole seconds, as chosen in Settings → General.
enum SkipInterval: String, CaseIterable {
    /// The transport buttons, the Playback menu and the system's media controls.
    case back = "skipBackSeconds"
    case forward = "skipForwardSeconds"
    /// Each press, and each repeat while held, so it is set apart from the buttons.
    case arrowKeys = "arrowKeySkipSeconds"
    /// A double-tap on either side of the picture (iOS, video only).
    case doubleTap = "doubleTapSkipSeconds"

    /// No dots in these keys: UserDefaults observation, which `AppStorage` uses, reads them as key paths.
    func key(for kind: PlayerKind) -> String { kind == .video ? rawValue : "music_" + rawValue }

    var defaultSeconds: Int { self == .doubleTap ? 10 : 5 }

    /// Buttons and the double-tap badge offer only lengths that SF Symbols has numbered arrows for.
    var choices: [Int] {
        self == .arrowKeys ? [1, 2, 3, 5, 10, 15, 30] : [5, 10, 15, 30, 45, 60, 75, 90]
    }

    func valid(_ stored: Int) -> Int {
        choices.contains(stored) ? stored : defaultSeconds
    }

    func seconds(for kind: PlayerKind) -> Int {
        valid(UserDefaults.standard.integer(forKey: key(for: kind)))
    }

    static func label(_ seconds: Int) -> String {
        seconds == 1 ? "1 second" : "\(seconds) seconds"
    }
}

/// How Previous and Next appear in playback controls; Previous also restarts the file.
enum PlaylistNavigationButtons: String, CaseIterable, Identifiable {
    case hidden
    case besideSkip
    case replaceSkip

    var id: Self { self }

    var title: String {
        switch self {
        case .hidden: "Don’t show"
        case .besideSkip: "Show beside skip buttons"
        case .replaceSkip: "Replace skip buttons"
        }
    }

    static func key(for kind: PlayerKind) -> String {
        kind == .video ? "playlistNavigationButtons" : "music_playlistNavigationButtons"
    }

    static func standard(for kind: PlayerKind) -> Self {
        #if os(macOS)
        kind == .video ? .hidden : .replaceSkip
        #else
        kind == .video ? .besideSkip : .replaceSkip
        #endif
    }

    static func current(for kind: PlayerKind) -> Self {
        UserDefaults.standard.string(forKey: key(for: kind)).flatMap(Self.init(rawValue:)) ?? standard(for: kind)
    }
}

/// A skip length that updates the view when Settings changes.
@propertyWrapper
struct SkipSeconds: DynamicProperty {
    @AppStorage private var stored: Int
    private let interval: SkipInterval

    init(_ interval: SkipInterval, for kind: PlayerKind) {
        self.interval = interval
        _stored = AppStorage(wrappedValue: interval.defaultSeconds, interval.key(for: kind))
    }

    var wrappedValue: Int { interval.valid(stored) }
    var projectedValue: Binding<Int> {
        Binding(get: { interval.valid(stored) }, set: { stored = $0 })
    }
}

/// The Previous and Next buttons choice, updating the view when Settings changes.
@propertyWrapper
struct NavigationButtons: DynamicProperty {
    @AppStorage private var stored: PlaylistNavigationButtons

    init(for kind: PlayerKind) {
        _stored = AppStorage(wrappedValue: .standard(for: kind), PlaylistNavigationButtons.key(for: kind))
    }

    var wrappedValue: PlaylistNavigationButtons { stored }
    var projectedValue: Binding<PlaylistNavigationButtons> { $stored }
}

enum TransportSettings {
    /// Every key the section writes, for Restore Defaults.
    static let keys = PlayerKind.allCases.flatMap { kind in
        SkipInterval.allCases.map { $0.key(for: kind) } + [PlaylistNavigationButtons.key(for: kind)]
    }

    static func reset() {
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }
}

struct TransportSettingsSection: View {
    @State private var kind = PlayerKind.video

    var body: some View {
        Section {
            // Separate branches, so each player's rows keep their own stored values.
            switch kind {
            case .video: TransportSettingsRows(kind: .video)
            case .music: TransportSettingsRows(kind: .music)
            }
        } header: {
            HStack {
                Text("Transport Controls")
                Spacer()
                Picker("Player", selection: $kind) {
                    ForEach(PlayerKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .textCase(nil)
            }
        } footer: {
            #if os(iOS)
            Text("Previous restarts the file, or goes back an item in its first three seconds.")
            #endif
        }
    }
}

private struct TransportSettingsRows: View {
    let kind: PlayerKind
    @NavigationButtons private var navigation: PlaylistNavigationButtons
    @SkipSeconds private var back: Int
    @SkipSeconds private var forward: Int
    @SkipSeconds private var arrowKeys: Int
    @SkipSeconds private var doubleTap: Int

    init(kind: PlayerKind) {
        self.kind = kind
        _navigation = NavigationButtons(for: kind)
        _back = SkipSeconds(.back, for: kind)
        _forward = SkipSeconds(.forward, for: kind)
        _arrowKeys = SkipSeconds(.arrowKeys, for: kind)
        _doubleTap = SkipSeconds(.doubleTap, for: kind)
    }

    var body: some View {
        Picker("Previous and Next buttons", selection: $navigation) {
            ForEach(PlaylistNavigationButtons.allCases) { Text($0.title).tag($0) }
        }
        .help("Previous restarts the file, or goes back an item in its first three seconds. The arrow keys still skip.")
        .onChange(of: navigation) { NowPlayingManager.shared.refresh() }
        .onChange(of: [back, forward]) { NowPlayingManager.shared.refresh() }
        picker("Skip back button", .back, $back)
        picker("Skip forward button", .forward, $forward)
        #if os(iOS)
        if kind == .video { picker("Double-tap", .doubleTap, $doubleTap) }
        picker("Keyboard arrow keys", .arrowKeys, $arrowKeys)
        #else
        picker("Left and right arrow keys", .arrowKeys, $arrowKeys)
            .help("Holding an arrow key repeats the skip.")
        #endif
    }

    private func picker(_ title: String, _ interval: SkipInterval, _ selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(interval.choices, id: \.self) { Text(SkipInterval.label($0)).tag($0) }
        }
    }
}
