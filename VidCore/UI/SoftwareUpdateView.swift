import Combine
import SwiftUI

struct SoftwareUpdateSection: View {
    @ObservedObject private var updates = UpdateController.shared

    var body: some View {
        Section("Software Updates") {
            Toggle("Automatically check for updates", isOn: $updates.enabled)
            HStack {
                VStack(alignment: .leading) {
                    Text(updates.status)
                    if let date = updates.lastCheck {
                        Text("Last checked \(date.formatted())").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                Spacer()
                Button(updates.checking ? "Checking…" : "Check Now") { updates.check() }
                    .disabled(updates.checking)
            }
        }
    }
}

@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()
    private let defaults = UserDefaults.standard
    private let schedule = UpdateSchedule(defaults: .standard)
    private let session = URLSession(configuration: .ephemeral)
    private let installed = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var manual = false
    private var ask = false
    private var pending: SoftwareUpdate? {
        didSet { defaults.set(pending != nil, forKey: "updates.pending") }
    }
    private var cache: SoftwareUpdate.Cache? {
        defaults.data(forKey: "updates.cache").flatMap {
            try? JSONDecoder().decode(SoftwareUpdate.Cache.self, from: $0)
        }
    }
    private var presenting = false

    @Published private(set) var checking = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var status = ""
    @Published var enabled: Bool {
        didSet {
            ask = false
            defaults.set(enabled, forKey: "updates.enabled")
            if enabled {
                tick()
            } else {
                pending = nil
                if !manual { task?.cancel() }
            }
        }
    }

    private init() {
        enabled = defaults.bool(forKey: "updates.enabled")
        lastCheck = schedule.lastCheck
        status = "VidCore \(version) (\(installed))"
    }

    func start() {
        if enabled, defaults.bool(forKey: "updates.pending"), let cache {
            pending = try? SoftwareUpdate(data: cache.data)
        }
        ask = defaults.object(forKey: "updates.enabled") == nil && defaults.bool(forKey: "updates.launched")
        defaults.set(true, forKey: "updates.launched")
        let timer = Timer(timeInterval: 30, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.fireDate = Date().addingTimeInterval(3)
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        task?.cancel()
    }

    private var canPrompt: Bool {
        NSApp.isActive && NSApp.modalWindow == nil && !PlayerWindows.shared.blocksUpdatePrompt
            && !NSApp.windows.contains { $0.isVisible && ($0.styleMask.contains(.fullScreen) || $0.attachedSheet != nil) }
    }

    @objc private func tick() {
        guard !presenting, !checking else { return }
        if ask && canPrompt {
            let alert = NSAlert()
            alert.messageText = "Automatically check for updates?"
            alert.informativeText = "VidCore can contact GitHub once a day to check for new releases. You can change this in General settings."
            alert.addButton(withTitle: "Check Automatically")
            alert.addButton(withTitle: "Don’t Check")
            enabled = show(alert) == .alertFirstButtonReturn
            return
        }
        guard enabled else { return }
        if schedule.due(at: .now) {
            check(manual: false)
        } else if let pending, canPrompt {
            offer(pending, manual: false)
        }
    }

    func check(manual requested: Bool = true) {
        guard !presenting else { return }
        if checking {
            if requested { manual = true }
            return
        }
        manual = requested
        checking = true
        defaults.set(Date(), forKey: "updates.attempt")
        task = Task {
            defer {
                checking = false
                manual = false
                task = nil
            }
            do {
                guard installed > 0 else { throw SoftwareUpdate.Failure.invalidBuild }
                let (update, fresh) = try await SoftwareUpdate.latest(cache: cache, session: session)
                try Task.checkCancellation()
                defaults.set(try JSONEncoder().encode(fresh), forKey: "updates.cache")
                lastCheck = .now
                defaults.set(lastCheck, forKey: "updates.lastCheck")
                pending = nil
                if update.build > installed {
                    status = "VidCore \(update.version) (\(update.build)) is available."
                    if manual || canPrompt { offer(update, manual: manual) }
                    else { pending = update }
                } else {
                    status = "VidCore \(version) (\(installed)) is up to date."
                    if manual { message(status) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = "Couldn’t check for updates."
                if manual { message(status, detail: error.localizedDescription) }
            }
        }
    }

    private func offer(_ update: SoftwareUpdate, manual: Bool) {
        guard schedule.shouldShow(update.build, installed: installed, manual: manual, now: .now) else {
            if update.build <= installed || defaults.integer(forKey: "updates.skipped") == update.build { pending = nil }
            return
        }
        pending = nil
        let alert = NSAlert()
        alert.messageText = "A new version of VidCore is available"
        alert.informativeText = "VidCore \(update.version) (\(update.build)) is available. You have \(version) (\(installed))."
        if !update.notes.isEmpty {
            alert.informativeText += "\n\nWhat’s New"
            let notes = NSTextView.scrollableTextView()
            notes.frame.size = NSSize(width: 390, height: 170)
            if let text = notes.documentView as? NSTextView {
                text.isEditable = false
                text.textContainerInset = NSSize(width: 6, height: 8)
                text.font = .systemFont(ofSize: NSFont.systemFontSize)
                text.string = update.notes
            }
            alert.accessoryView = notes
        }
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Remind Me Later").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Skip This Version")
        switch show(alert) {
        case .alertFirstButtonReturn:
            if !NSWorkspace.shared.open(update.download) { message("Couldn’t open the download in your browser.") }
        case .alertThirdButtonReturn:
            defaults.set(update.build, forKey: "updates.skipped")
        default:
            defaults.removeObject(forKey: "updates.skipped")
            defaults.set(Date().addingTimeInterval(UpdateSchedule.day), forKey: "updates.reminder")
            if enabled { pending = update }
        }
    }

    private func message(_ title: String, detail: String = "") {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        _ = show(alert)
    }

    private func show(_ alert: NSAlert) -> NSApplication.ModalResponse {
        presenting = true
        defer { presenting = false }
        return alert.runModal()
    }
}
