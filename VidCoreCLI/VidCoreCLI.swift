import Foundation
import VidCoreEngine

/// A failure to report as `error: …`, exit status 1.
enum CLIError: Error {
    case failed(String)
}

enum ExitCode {
    static let failure: Int32 = 1
    static let usage: Int32 = 2
    /// The export settings can't export the source; the problems were printed.
    static let invalidSettings: Int32 = 3
    static let cancelled: Int32 = 130
}

func printError(_ text: String, terminator: String = "\n") {
    FileHandle.standardError.write(Data((text + terminator).utf8))
}

func printJSON(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    FileHandle.standardOutput.write(try encoder.encode(value) + Data("\n".utf8))
}

/// `vidcore-cli`: engine probing/exporting without the app's windows; bundled assets in
/// VidCoreEngine.framework, user assets/Settings from the app's container.
@main
enum VidCoreCLI {
    static let usage = """
        usage: vidcore-cli <command> [options]

        Commands
          probe <file>                  Describe a file's streams, colour and HDR metadata.
          export <file> -o <output>     Export, as the app's Export sheet does.
          stems <file> -o <folder>      Separate the audio into stems with a separation model.
          processing-template           Print default processing settings as JSON, for --processing.
          help [command]                Show help.

        Options for every command
          --support-dir <path>          Read models, shaders and LUTs from here instead of the app's folder.

        Exit status: 0 success, 1 failure, 2 usage error, 3 settings that can't export the
        source, 130 interrupted.
        """

    static func main() async {
        var commandLine = Array(CommandLine.arguments.dropFirst())
        let command = commandLine.isEmpty ? "help" : commandLine.removeFirst()
        let status: Int32
        do {
            status = try await run(command, commandLine)
        } catch let error as UsageError {
            printError("error: \(error)")
            printError("Run `vidcore-cli help \(command)` for usage.")
            status = ExitCode.usage
        } catch CLIError.failed(let message) {
            printError("error: \(message)")
            status = ExitCode.failure
        } catch {
            printError("error: \(error.localizedDescription)")
            status = ExitCode.failure
        }
        exit(status)
    }

    private static func run(_ command: String, _ commandLine: [String]) async throws -> Int32 {
        switch command {
        case "probe":
            var arguments = Arguments(commandLine, flags: ProbeCommand.flags)
            try useSupportDirectory(&arguments, forExport: false)
            return try await ProbeCommand.run(&arguments)
        case "export":
            var arguments = Arguments(commandLine, flags: ExportCommand.flags)
            try useSupportDirectory(&arguments, forExport: true)
            return try await ExportCommand.run(&arguments)
        case "stems":
            var arguments = Arguments(commandLine, flags: StemsCommand.flags)
            try useSupportDirectory(&arguments, forExport: false)
            return try await StemsCommand.run(&arguments)
        case "processing-template":
            try printJSON(VideoProcessingSettings())
            return 0
        case "help", "-h", "--help":
            switch commandLine.first {
            case "probe": print(ProbeCommand.usage)
            case "export": print(ExportCommand.usage)
            case "stems": print(StemsCommand.usage)
            default: print(usage)
            }
            return 0
        default:
            throw UsageError("Unknown command \"\(command)\".")
        }
    }

    /// Points the engine at the user's models, shaders and LUTs before loading; only exports warn when missing.
    private static func useSupportDirectory(_ arguments: inout Arguments, forExport: Bool) throws {
        if let path = try arguments.value("support-dir") {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw CLIError.failed("No folder at \(path).")
            }
            SupportDirectory.setRoot(URL(fileURLWithPath: path, isDirectory: true))
        } else {
            let directory = AppEnvironment.supportDirectory
            SupportDirectory.setRoot(directory)
            if forExport, !AppEnvironment.canRead(directory) {
                printError("""
                    warning: Can't read VidCore's folder in its container, so your own models, shaders and LUTs \
                    are unavailable. Allow the terminal app to access data from other apps (System Settings › \
                    Privacy & Security), or pass --support-dir with a copy of the folder.
                    """)
            }
        }
    }
}
