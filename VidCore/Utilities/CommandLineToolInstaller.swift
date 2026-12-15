import AppKit

/// Links the embedded `vidcore-cli` into a folder on the user's PATH as `vidcore`.
///
/// The app is sandboxed, so the link is made through a save panel: the user's choice grants write
/// access to that location. Where the folder is not writable (for example a root-owned
/// `/usr/local/bin`), the equivalent `sudo ln` command is offered for Terminal instead.
@MainActor
enum CommandLineToolInstaller {
    static let linkName = "vidcore"

    static var toolURL: URL? {
        Bundle.main.url(forAuxiliaryExecutable: "vidcore-cli")
    }

    static func install() {
        guard let toolURL else {
            showAlert(title: "Command-Line Tool Not Found",
                      message: "This copy of VidCore does not include vidcore-cli.")
            return
        }

        let panel = NSSavePanel()
        panel.title = "Install Command-Line Tool"
        panel.message = "Choose a folder on your PATH for the “\(linkName)” command."
        panel.prompt = "Install"
        panel.nameFieldStringValue = linkName
        panel.canCreateDirectories = true
        panel.directoryURL = defaultDirectory
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            try link(destination, to: toolURL)
            showAlert(title: "Command-Line Tool Installed",
                      message: "“\(destination.lastPathComponent)” now runs vidcore-cli from \(destination.deletingLastPathComponent().path).",
                      style: .informational)
        } catch {
            offerTerminalCommand(destination: destination, toolURL: toolURL, error: error)
        }
    }

    private static var defaultDirectory: URL {
        let candidates = ["/opt/homebrew/bin", "/usr/local/bin"]
        let path = candidates.first { FileManager.default.isWritableFile(atPath: $0) }
            ?? candidates.first { FileManager.default.fileExists(atPath: $0) }
            ?? "/usr/local/bin"
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func link(_ destination: URL, to toolURL: URL) throws {
        let fileManager = FileManager.default
        // The save panel has already confirmed replacing an existing item.
        if (try? fileManager.destinationOfSymbolicLink(atPath: destination.path)) != nil
            || fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.createSymbolicLink(at: destination, withDestinationURL: toolURL)
    }

    private static func offerTerminalCommand(destination: URL, toolURL: URL, error: Error) {
        let command = "sudo mkdir -p \(shellQuoted(destination.deletingLastPathComponent().path)) && "
            + "sudo ln -sf \(shellQuoted(toolURL.path)) \(shellQuoted(destination.path))"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "VidCore Couldn’t Install the Command-Line Tool"
        alert.informativeText = "\(error.localizedDescription)\n\nRun this command in Terminal instead:\n\n\(command)"
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func showAlert(title: String, message: String, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
