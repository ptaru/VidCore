import Foundation
import os

/// Folder for user models, shaders and LUTs (`Application Support/VidCore` in the sandbox;
/// CLI overrides before reads). Thread-safe: root locked; set once at launch; handed-out URLs stay fixed.
public enum SupportDirectory {
    private static let override = OSAllocatedUnfairLock<URL?>(initialState: nil)

    public static var root: URL {
        override.withLock { $0 } ?? defaultRoot
    }

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VidCore", isDirectory: true)
    }

    public static func setRoot(_ root: URL?) {
        override.withLock { $0 = root }
    }
}
