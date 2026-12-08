import Foundation
import XCTest
import SplashFinishCore

/// A real interactive Claude Code in a PTY, against `MockMessagesAPI`, in the root's
/// `CLAUDE_CONFIG_DIR`:
///
/// - Splash Finish's hooks are installed there by `IntegrationInstaller`, questions on;
/// - `.claude.json` marks onboarding done, the work folder trusted and the fake key accepted,
///   so no first-run dialog stands between the prompt and the question;
/// - the environment has `ANTHROPIC_BASE_URL` (the mock), a fake `ANTHROPIC_API_KEY` and
///   `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`: nothing leaves the machine and no login of
///   the person is read.
///
/// `claude "<prompt>"` starts with the prompt already sent.
@MainActor final class ClaudeSession {
    /// Not a key: the mock accepts anything, and the real API is never reached.
    static let apiKey = "sk-ant-api03-splash-finish-e2e-not-a-key-000000000000AA"

    let root: E2ERoot
    let server: MockModelServer
    let api: MockMessagesAPI
    private(set) var pty: PTYDriver?

    /// Starts the mock, installs the hooks and writes the configuration; `run` starts Claude Code.
    init(root: E2ERoot, app: AppHarness) throws {
        self.root = root
        server = MockModelServer(logFile: root.logs.appendingPathComponent("model-server.log"))
        api = MockMessagesAPI(server: server)
        try server.start()
        try app.installIntegrations([.claude], claudeQuestions: true)
        try Self.writeClaudeJSON(root: root, approvedKey: Self.apiKey)
        root.set("ANTHROPIC_BASE_URL", server.baseURL.absoluteString)
        root.set("ANTHROPIC_API_KEY", Self.apiKey)
        root.set("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
        root.set("DISABLE_AUTOUPDATER", "1")
        root.set("CLAUDE_CODE_DISABLE_TERMINAL_TITLE", "1")
    }

    /// `claude <arguments…> "<prompt>"` in the root's work folder; `--debug-file` logs every
    /// hook's output to `logs/claude-debug.txt` (and puts the root in Claude Code's command line,
    /// so `pgrep -f <root>` finds it too).
    func run(prompt: String, arguments: [String] = []) throws -> PTYDriver {
        let claude = try E2EGate.program("claude")
        let pty = try PTYDriver(executable: claude,
                                arguments: ["--debug-file", debugLog.path] + arguments + [prompt],
                                environment: root.environment, directory: root.work, columns: 120, rows: 50)
        root.track(pty.pid)
        self.pty = pty
        return pty
    }

    /// Ends Claude Code, saves its screen in `logs/claude-screen.txt` and stops the mock.
    func stop() {
        if let pty {
            pty.terminate()
            try? pty.screen.write(to: root.logs.appendingPathComponent("claude-screen.txt"), atomically: true, encoding: .utf8)
        }
        server.stop()
    }

    var debugLog: URL { root.logs.appendingPathComponent("claude-debug.txt") }

    // MARK: Configuration

    /// Onboarding done, the work folder trusted (as `/tmp/…` and `/private/tmp/…`) and, for the
    /// mock, the fake key approved.
    static func writeClaudeJSON(root: E2ERoot, approvedKey: String?) throws {
        let trusted: [String: Any] = ["hasTrustDialogAccepted": true, "hasCompletedProjectOnboarding": true,
                                      "projectOnboardingSeenCount": 1, "allowedTools": [String]()]
        var folders = Set([root.work.path, root.work.resolvingSymlinksInPath().path])
        if root.work.path.hasPrefix("/private/") { folders.insert(String(root.work.path.dropFirst("/private".count))) }
        var config: [String: Any] = [
            "hasCompletedOnboarding": true,
            "lastOnboardingVersion": "9.9.9",
            "lastReleaseNotesSeen": "9.9.9",
            "theme": "dark",
            "numStartups": 1,
            "autoUpdates": false,
            "projects": Dictionary(uniqueKeysWithValues: folders.map { ($0, trusted) }),
        ]
        if let approvedKey { config["customApiKeyResponses"] = ["approved": [String(approvedKey.suffix(20))], "rejected": [String]()] }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: root.claudeConfig.appendingPathComponent(".claude.json"))
    }

    // MARK: Transcript

    /// Every line of every session transcript under `CLAUDE_CONFIG_DIR/projects`.
    func transcript() -> [[String: Any]] { Self.transcript(root: root) }
    nonisolated static func transcript(root: E2ERoot) -> [[String: Any]] {
        let projects = root.claudeConfig.appendingPathComponent("projects", isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: projects, includingPropertiesForKeys: nil) else { return [] }
        var lines = [[String: Any]]()
        for case let file as URL in walker where file.pathExtension == "jsonl" {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            for line in text.split(separator: "\n") {
                if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { lines.append(object) }
            }
        }
        return lines
    }

    /// The `input` of the transcript's `tool_use` block with `id`.
    func transcriptToolUse(_ id: String) -> [String: Any]? {
        for line in transcript() {
            let content = (line["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            if let block = content.first(where: { $0["type"] as? String == "tool_use" && $0["id"] as? String == id }) {
                return block["input"] as? [String: Any]
            }
        }
        return nil
    }
}

/// What a terminal of `columns` × `rows` shows after `data`: a small VT100 screen.
///
/// Claude Code redraws only the cells that change and moves the cursor over the rest, so the
/// plain text of its output (`PTYDriver.plain`) can split words ("A se ver"). This replays the
/// cursor moves and erases instead. Characters count one cell each; colors and modes are ignored.
struct TerminalScreen {
    let columns: Int
    let rows: Int
    private(set) var cells: [[Character]]
    private var row = 0, column = 0
    private var saved = (0, 0)
    private var top = 0, bottom: Int

    init(columns: Int, rows: Int) {
        self.columns = columns; self.rows = rows; bottom = rows - 1
        cells = Array(repeating: Array(repeating: " ", count: columns), count: rows)
    }

    init(_ data: Data, columns: Int, rows: Int) {
        self.init(columns: columns, rows: rows)
        feed(data)
    }

    /// The rows, trailing spaces removed, joined with line breaks.
    var text: String {
        cells.map { String($0).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }.joined(separator: "\n")
    }

    mutating func feed(_ data: Data) {
        let scalars = Array(String(decoding: data, as: UTF8.self).unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar.value {
            case 0x1b:
                guard index < scalars.count else { return }
                let kind = scalars[index]; index += 1
                switch kind {
                case "[":
                    var parameters = ""
                    while index < scalars.count, (0x20...0x3f).contains(scalars[index].value) {
                        parameters.unicodeScalars.append(scalars[index]); index += 1
                    }
                    guard index < scalars.count else { return }
                    csi(Character(scalars[index]), parameters); index += 1
                case "]", "P", "_", "^":
                    while index < scalars.count {
                        if scalars[index].value == 0x07 { index += 1; break }
                        if scalars[index].value == 0x1b, index + 1 < scalars.count, scalars[index + 1] == "\\" { index += 2; break }
                        index += 1
                    }
                case "(", ")", "*", "+": index += 1
                case "7": saved = (row, column)
                case "8": (row, column) = saved
                case "M": if row == top { scroll(down: 1) } else { row = max(0, row - 1) }
                case "D": lineFeed()
                case "E": column = 0; lineFeed()
                case "c": self = TerminalScreen(columns: columns, rows: rows)
                default: break
                }
            case 0x0d: column = 0
            case 0x0a, 0x0b, 0x0c: lineFeed()
            case 0x08: column = max(0, column - 1)
            case 0x09: column = min(columns - 1, (column / 8 + 1) * 8)
            case 0x00..<0x20, 0x7f: break
            default: put(Character(scalar))
            }
        }
    }

    private mutating func put(_ character: Character) {
        if column >= columns { column = 0; lineFeed() }
        cells[row][column] = character
        column += 1
    }

    private mutating func lineFeed() {
        if row == bottom { scroll(up: 1) } else { row = min(rows - 1, row + 1) }
    }

    private mutating func scroll(up count: Int) {
        for _ in 0..<count {
            cells.remove(at: top)
            cells.insert(Array(repeating: " ", count: columns), at: bottom)
        }
    }
    private mutating func scroll(down count: Int) {
        for _ in 0..<count {
            cells.remove(at: bottom)
            cells.insert(Array(repeating: " ", count: columns), at: top)
        }
    }

    private mutating func erase(row target: Int, from start: Int, to end: Int) {
        guard start <= end else { return }
        for index in max(0, start)...min(columns - 1, end) { cells[target][index] = " " }
    }

    private mutating func csi(_ final: Character, _ text: String) {
        let isPrivate = text.hasPrefix("?") || text.hasPrefix(">") || text.hasPrefix("<") || text.hasPrefix("=")
        let numbers = (isPrivate ? String(text.dropFirst()) : text).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        func value(_ index: Int, _ fallback: Int = 1) -> Int {
            guard index < numbers.count, let number = numbers[index], number > 0 else { return fallback }
            return number
        }
        func clamp() { row = min(max(row, 0), rows - 1); column = min(max(column, 0), columns - 1) }
        if isPrivate {
            // Alternate screen on or off: a clean screen either way.
            if text.hasPrefix("?"), ["1049", "1047", "47"].contains(where: { numbers.contains(Int($0)) }), "hl".contains(final) {
                cells = Array(repeating: Array(repeating: " ", count: columns), count: rows)
                if final == "h" { row = 0; column = 0 }
            }
            return
        }
        switch final {
        case "A": row -= value(0); clamp()
        case "B", "e": row += value(0); clamp()
        case "C", "a": column += value(0); clamp()
        case "D": column -= value(0); clamp()
        case "E": row += value(0); column = 0; clamp()
        case "F": row -= value(0); column = 0; clamp()
        case "G", "`": column = value(0) - 1; clamp()
        case "d": row = value(0) - 1; clamp()
        case "H", "f": row = value(0) - 1; column = value(1) - 1; clamp()
        case "J":
            switch value(0, 0) {
            case 0:
                erase(row: row, from: column, to: columns - 1)
                for below in (row + 1)..<rows { erase(row: below, from: 0, to: columns - 1) }
            case 1:
                for above in 0..<row { erase(row: above, from: 0, to: columns - 1) }
                erase(row: row, from: 0, to: column)
            default:
                for any in 0..<rows { erase(row: any, from: 0, to: columns - 1) }
            }
        case "K":
            switch value(0, 0) {
            case 0: erase(row: row, from: column, to: columns - 1)
            case 1: erase(row: row, from: 0, to: column)
            default: erase(row: row, from: 0, to: columns - 1)
            }
        case "X": erase(row: row, from: column, to: column + value(0) - 1)
        case "P":
            let count = min(value(0), columns - column)
            cells[row].removeSubrange(column..<(column + count))
            cells[row].append(contentsOf: Array(repeating: " ", count: count))
        case "@":
            let count = min(value(0), columns - column)
            cells[row].insert(contentsOf: Array(repeating: " ", count: count), at: column)
            cells[row].removeLast(count)
        case "L":
            if (top...bottom).contains(row) {
                for _ in 0..<value(0) { cells.remove(at: bottom); cells.insert(Array(repeating: " ", count: columns), at: row) }
            }
        case "M":
            if (top...bottom).contains(row) {
                for _ in 0..<value(0) { cells.remove(at: row); cells.insert(Array(repeating: " ", count: columns), at: bottom) }
            }
        case "S": scroll(up: value(0))
        case "T": scroll(down: value(0))
        case "r":
            top = value(0) - 1; bottom = value(1, rows) - 1
            if top >= bottom || bottom >= rows { top = 0; bottom = rows - 1 }
            row = 0; column = 0
        case "s": saved = (row, column)
        case "u": (row, column) = saved
        default: break
        }
    }
}

extension PTYDriver {
    /// The terminal's screen now (`TerminalScreen` of everything printed).
    var screen: String { TerminalScreen(raw, columns: Int(columns), rows: Int(rows)).text }
}
