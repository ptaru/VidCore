import Foundation
import VidCoreEngine

/// Where the app's shared user models, shaders, LUTs and Settings live: the app is
/// sandboxed, so the unsandboxed tool reads them from its container rather than its own Library.
enum AppEnvironment {
    /// The app's bundle identifier; when started through a symlink on `PATH`, resolves
    /// the symlink back to the `.app` bundle.
    static var appIdentifier: String {
        if let identifier = Bundle.main.bundleIdentifier { return identifier }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let macOS = executable.deletingLastPathComponent()
            if macOS.path.hasSuffix(".app/Contents/MacOS") {
                let appBundle = macOS.deletingLastPathComponent().deletingLastPathComponent()
                if let identifier = Bundle(url: appBundle)?.bundleIdentifier {
                    return identifier
                }
            }
        }
        return "uk.tarun.vidcore"
    }

    static var containerLibrary: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(appIdentifier)/Data/Library", isDirectory: true)
    }

    static var supportDirectory: URL {
        containerLibrary.appendingPathComponent("Application Support/VidCore", isDirectory: true)
    }

    /// The app's Settings, read-only; nil when the app has never saved any.
    static func settings() -> UserDefaults? {
        let file = containerLibrary.appendingPathComponent("Preferences/\(appIdentifier).plist")
        guard let data = try? Data(contentsOf: file),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let defaults = UserDefaults(suiteName: "\(appIdentifier).cli.\(UUID().uuidString)")
        else { return nil }
        // Registered values live in memory only: nothing is written back.
        defaults.register(defaults: values)
        return defaults
    }

    /// Whether `directory` can be listed; a missing folder counts as readable. macOS
    /// refuses other apps' containers unless the terminal running the tool is allowed.
    static func canRead(_ directory: URL) -> Bool {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }

}
