import Foundation

/// Launches the user's text editor for SyncTeX inverse search.
enum EditorLauncher {
    static let commandKey = "editorCommand"

    struct Preset: Identifiable, Hashable {
        let name: String
        let command: String
        var id: String { name }
    }

    static let presets: [Preset] = [
        Preset(name: "Visual Studio Code", command: "code --goto %file:%line"),
        Preset(name: "Cursor", command: "cursor --goto %file:%line"),
        Preset(name: "Zed", command: "zed %file:%line"),
        Preset(name: "Sublime Text", command: "subl %file:%line"),
        Preset(name: "BBEdit", command: "bbedit +%line %file"),
        Preset(name: "TextMate", command: "mate -l %line %file"),
        Preset(name: "MacVim", command: "mvim --remote-silent +%line %file"),
        Preset(name: "Neovim (nvr)", command: "nvr --remote-silent +%line %file"),
        Preset(name: "Emacs", command: "emacsclient --no-wait +%line %file"),
    ]

    static var defaultCommand: String { presets[0].command }

    static var command: String {
        let value = UserDefaults.standard.string(forKey: commandKey) ?? ""
        return value.trimmingCharacters(in: .whitespaces).isEmpty ? defaultCommand : value
    }

    enum Failure: LocalizedError {
        case exited(Int32, String)
        case invalidCommand
        var errorDescription: String? {
            switch self {
            case .invalidCommand:
                "The editor command in Settings is empty or has unbalanced quotes"

            case let .exited(code, output):
                "Editor command failed (exit \(code))" + (output.isEmpty ? "" : ": \(output)")
            }
        }
    }

    /// Runs the configured command. The template is split into arguments like a shell would
    /// (quotes and backslashes are honoured), then `%file` / `%line` are substituted *inside*
    /// those arguments and the program is executed directly — no shell ever sees the source
    /// path, which comes from the (untrusted) SyncTeX file.
    static func open(file: String, line: Int) async throws {
        guard let template = splitArguments(command), !template.isEmpty else {
            throw Failure.invalidCommand
        }
        let arguments = template.map {
            $0.replacingOccurrences(of: "%file", with: file)
              .replacingOccurrences(of: "%line", with: String(max(line, 1)))
        }
        let path = await loginShellPATH()
        try await run(arguments: arguments, path: path)
    }

    /// Splits a command line into arguments: whitespace separates, '…' is literal, "…" allows
    /// \" and \\ escapes, and a backslash outside quotes escapes the next character.
    /// Returns nil for unbalanced quotes.
    nonisolated static func splitArguments(_ line: String) -> [String]? {
        var args: [String] = []
        var current = ""
        var inArgument = false
        var quote: Character?
        var escape = false
        for c in line {
            if escape {
                current.append(c); escape = false; inArgument = true
                continue
            }
            switch (quote, c) {
            case (nil, "\\"), ("\"", "\\"):
                escape = true
            case (nil, "'"), (nil, "\""):
                quote = c; inArgument = true
            case ("'", "'"), ("\"", "\""):
                quote = nil
            case (nil, _) where c.isWhitespace:
                if inArgument { args.append(current); current = ""; inArgument = false }
            default:
                current.append(c); inArgument = true
            }
        }
        guard quote == nil, !escape else { return nil }
        if inArgument { args.append(current) }
        return args
    }

    /// The PATH of the user's login shell (GUI apps get a minimal PATH), looked up once.
    private static var cachedPATH: String?

    private static func loginShellPATH() async -> String {
        if let cachedPATH { return cachedPATH }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let fallback = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let path = (try? await output(of: shell, ["-l", "-c", "printf %s \"$PATH\""])) ?? ""
        let result = path.isEmpty ? fallback : path
        cachedPATH = result
        return result
    }

    @concurrent
    private static func output(of executable: String, _ arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @concurrent
    private static func run(arguments: [String], path: String) async throws {
        let process = Process()
        // /usr/bin/env looks the program up in PATH, like a shell would.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path
        process.environment = environment
        // stderr goes to a file, not a pipe: editors that launch a GUI app (mvim, subl, …) hand
        // their stderr to it, so a pipe would never reach EOF.
        let errorURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pkspdfview-editor-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errorURL) }
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorHandle
        try process.run()
        process.waitUntilExit()
        try? errorHandle.close()
        if process.terminationStatus != 0 {
            let data = (try? Data(contentsOf: errorURL)) ?? Data()
            let output = String(decoding: data.prefix(2000), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.exited(process.terminationStatus, output)
        }
    }
}
