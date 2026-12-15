// Opt-in refresh-rate matching for external displays and HDMI TVs; saves the original
// display mode and restores it on pause, window close or app exit.

import AppKit
import CoreGraphics
import Foundation
import os
import VidCoreEngine

@MainActor
final class DisplayRefreshRateMatcher {
    static let shared = DisplayRefreshRateMatcher()

    private static let logger = Logger(subsystem: "VidCore", category: "Display")
    private var savedModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    private var requests: [Request] = []

    private struct Request: Equatable {
        let owner: ObjectIdentifier
        let display: CGDirectDisplayID
        let frameRate: Double
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreAll() }
        }
    }

    /// Updates a player's request. The most recent request controls a shared display.
    func update(for owner: ObjectIdentifier, frameRate: Double?, on screen: NSScreen?) {
        let next: Request?
        if let frameRate, (15...120).contains(frameRate),
           let display = displayID(for: screen), CGDisplayIsBuiltin(display) == 0 {
            next = Request(owner: owner, display: display, frameRate: frameRate)
        } else {
            next = nil
        }
        let index = requests.firstIndex { $0.owner == owner }
        let previous = index.map { requests[$0] }
        guard next != previous else { return }
        if let index { requests.remove(at: index) }
        if let next { requests.append(next) }
        if let display = previous?.display, display != next?.display { reconcile(display) }
        if let display = next?.display { reconcile(display) }
    }

    private func reconcile(_ display: CGDirectDisplayID) {
        guard let request = requests.last(where: { $0.display == display }) else {
            restore(display)
            return
        }
        let frameRate = request.frameRate
        guard let currentMode = CGDisplayCopyDisplayMode(display) else { return }

        let referenceMode = savedModes[display] ?? currentMode
        if Self.isIntegerMultiple(currentMode.refreshRate, of: frameRate) {
            return
        }

        let options: [CFString: Any] = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any]
        guard let allModes = CGDisplayCopyAllDisplayModes(display, options as CFDictionary) as? [CGDisplayMode] else {
            return
        }

        let candidates = allModes.filter { mode in
            mode.width == referenceMode.width
                && mode.height == referenceMode.height
                && mode.pixelWidth == referenceMode.pixelWidth
                && mode.pixelHeight == referenceMode.pixelHeight
                && mode.isUsableForDesktopGUI()
                && Self.isIntegerMultiple(mode.refreshRate, of: frameRate)
        }

        // Prefer the smallest integer multiple >= 1x (e.g. 23.976 Hz or 47.952 Hz over 120 Hz).
        guard let best = candidates.min(by: { $0.refreshRate < $1.refreshRate }) else { return }

        let result = CGDisplaySetDisplayMode(display, best, nil)
        if result == .success {
            if savedModes[display] == nil { savedModes[display] = currentMode }
            Self.logger.info(
                "Switched external display \(display) to \(best.refreshRate, format: .fixed(precision: 3)) Hz for \(frameRate, format: .fixed(precision: 3)) fps"
            )
        } else {
                Self.logger.error("Failed to switch display \(display) mode: \(result.rawValue)")
        }
    }

    private func restore(_ display: CGDirectDisplayID) {
        guard let original = savedModes[display] else { return }
        let result = CGDisplaySetDisplayMode(display, original, nil)
        guard result == .success else {
            Self.logger.error("Failed to restore display \(display) mode: \(result.rawValue)")
            return
        }
        savedModes.removeValue(forKey: display)
        Self.logger.info(
            "Restored external display \(display) to \(original.refreshRate, format: .fixed(precision: 3)) Hz"
        )
    }

    private func restoreAll() {
        requests.removeAll()
        for display in Array(savedModes.keys) { restore(display) }
    }

    private func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }

    nonisolated static func isIntegerMultiple(_ refreshRate: Double, of frameRate: Double) -> Bool {
        guard refreshRate > 0, frameRate > 0 else { return false }
        let ratio = refreshRate / frameRate
        let nearest = ratio.rounded()
        guard nearest >= 1 else { return false }
        return abs(refreshRate - nearest * frameRate) <= 0.08
    }
}
