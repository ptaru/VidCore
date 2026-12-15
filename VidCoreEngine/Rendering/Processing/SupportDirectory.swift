import Foundation
import os

/// The folder holding user neural models, shaders and LUTs: `Application Support/VidCore` in
/// the sandbox container (the CLI overrides it to the app's container before any stage reads).
/// Thread-safe: the root is locked; set it once at launch; folders already handed out stay fixed.
public enum SupportDirectory {
    private static let override = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// `…/Application Support/VidCore`, or the folder set with `setRoot`.
    public static var root: URL {
        override.withLock { $0 } ?? defaultRoot
    }

    /// This process's own `…/Application Support/VidCore`.
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VidCore", isDirectory: true)
    }

    public static func setRoot(_ root: URL?) {
        override.withLock { $0 = root }
    }
}
