import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// Real interactive Claude Code (`claude "<prompt>"` in a PTY) asks `AskUserQuestion` through
/// Splash Finish's opt-in PreToolUse hook, against `MockMessagesAPI` (see `ClaudeSession`):
///
/// - answer: the card is answered with `answerQuestion`; the next model request carries a
///   `tool_result` with the answers, and the transcript keeps the questions as the model sent them;
/// - Answer in terminal: `leaveQuestion` makes the hook print `{}`, Claude Code shows its own
///   question with the same options, and bytes written to the PTY pick the answer that reaches
///   the model.
///
/// Afterwards nothing runs with the root in its command line (`pgrep -f <root>`).
final class ClaudeQuestionsE2ETests: XCTestCase {
    override func setUpWithError() throws { try E2EGate.requireSuite() }

    static let databaseQuestion = "Which database should the app use?"
    static let featuresQuestion = "Which features should the first release have?"

    /// A single choice with option descriptions, and a multiSelect.
    static let questions: [[String: Any]] = [
        ["question": databaseQuestion, "header": "Database", "multiSelect": false, "options": [
            ["label": "Postgres", "description": "A server next to the app"],
            ["label": "SQLite", "description": "One file in the app folder"],
        ]],
        ["question": featuresQuestion, "header": "Features", "multiSelect": true, "options": [
            ["label": "Auth", "description": "Sign in with email"],
            ["label": "Search", "description": "Full text search"],
            ["label": "Export", "description": "CSV files"],
        ]],
    ]

    @MainActor func testAnswerInSplashFinish() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("claude")
        let (root, app) = try E2ESession.start(self)
        let claude = try ClaudeSession(root: root, app: app)
        addTeardownBlock { @MainActor in claude.stop() }
        let marker = "SFE2E-CLAUDE-answer"
        let toolUseID = claude.api.askUserQuestion(marker: marker, questions: Self.questions)
        let pty = try claude.run(prompt: "\(marker): ask me how to set up the app")

        let (id, form) = try await waitForCard(app, pty: pty, claude: claude)
        XCTAssertEqual(form.client, "claude")
        XCTAssertEqual(form.questions.map(\.prompt), [Self.databaseQuestion, Self.featuresQuestion])
        XCTAssertEqual(form.questions.map(\.type), ["single", "multi"])
        XCTAssertEqual(form.questions.first?.options.map(\.label), ["Postgres", "SQLite"])
        XCTAssertEqual(form.questions.first?.options.map(\.description), ["A server next to the app", "One file in the app folder"])
        XCTAssertEqual(form.questions.last?.options.map(\.label), ["Auth", "Search", "Export"])
        try app.answer(id, selecting: ["SQLite", "Auth", "Search"])

        let result = try await waitForToolResult(claude, scenario: marker, pty: pty)
        XCTAssertEqual(result.toolUseID, toolUseID)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("\"\(Self.databaseQuestion)\"=\"SQLite\""), result.text)
        XCTAssertTrue(result.text.contains("\"\(Self.featuresQuestion)\"=\"Auth, Search\""), result.text)
        try await app.waitUntil("the answered card to close", timeout: 10) { app.questions[id] == nil }
        try await hookAllowed(claude)

        // The transcript keeps the call as the model made it: descriptions and multiSelect included.
        var input: [String: Any]?
        try await app.waitUntil("the tool_use in the transcript", timeout: 15) {
            input = claude.transcriptToolUse(toolUseID); return input != nil
        }
        XCTAssertEqual(input?["questions"] as? NSArray, Self.questions as NSArray, "\(input ?? [:])")
        try await waitForScreen(pty, containing: [MockMessagesAPI.doneText])
        try finish(claude)
        XCTAssertEqual(app.linkErrors, [])
    }

    @MainActor func testAnswerInTerminal() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("claude")
        let (root, app) = try E2ESession.start(self)
        let claude = try ClaudeSession(root: root, app: app)
        addTeardownBlock { @MainActor in claude.stop() }
        let marker = "SFE2E-CLAUDE-terminal"
        let toolUseID = claude.api.askUserQuestion(marker: marker, questions: Self.questions)
        let pty = try claude.run(prompt: "\(marker): ask me how to set up the app")

        let (id, _) = try await waitForCard(app, pty: pty, claude: claude)
        app.leave(id)
        try await app.waitUntil("the left card to close", timeout: 10) { app.questions[id] == nil }
        try await hookPrintedPassThrough(claude)

        // Claude Code's own question, with the same options and descriptions.
        try await waitForScreen(pty, containing: ["Database", "Features", "Submit", Self.databaseQuestion,
                                                  "1. Postgres", "A server next to the app", "2. SQLite", "One file in the app folder"])
        pty.send("1")  // Postgres; a single choice goes on to the next question
        try await waitForScreen(pty, containing: [Self.featuresQuestion, "[ ] Auth", "Sign in with email", "[ ] Search",
                                                  "Full text search", "[ ] Export", "CSV files"])
        pty.send("3")  // toggles Export
        try await waitForScreen(pty, containing: ["[✔] Export"])
        pty.send("\t")  // to the Submit tab
        try await waitForScreen(pty, containing: ["Submit answers", "Database:  Postgres", "Features:  Export"])
        pty.send("\r")

        let result = try await waitForToolResult(claude, scenario: marker, pty: pty)
        XCTAssertEqual(result.toolUseID, toolUseID)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("\"\(Self.databaseQuestion)\"=\"Postgres\""), result.text)
        XCTAssertTrue(result.text.contains("\"\(Self.featuresQuestion)\"=\"Export\""), result.text)
        try await waitForScreen(pty, containing: [MockMessagesAPI.doneText])
        try finish(claude)
        XCTAssertEqual(app.linkErrors, [])
    }

    // MARK: Helpers

    /// The hook's card, with the mock's requests and the screen on a timeout.
    @MainActor private func waitForCard(_ app: AppHarness, pty: PTYDriver, claude: ClaudeSession) async throws -> (id: String, form: QuestionForm) {
        do {
            return try await app.waitForQuestion(timeout: 90) { $0.questions.first?.prompt == Self.databaseQuestion }
        } catch {
            let requests = claude.server.requests.map { "#\($0.number) \($0.method) \($0.path) \($0.scenario ?? "-")" }
            throw E2EError("\(error)\nrequests: \(requests)\nscreen:\n\(pty.screen)")
        }
    }

    /// The first `tool_result` of the scenario that reaches the mock.
    @MainActor private func waitForToolResult(_ claude: ClaudeSession, scenario: String, pty: PTYDriver) async throws -> MockMessagesAPI.ToolResult {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let result = claude.api.toolResults(scenario: scenario).first { return result }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw E2EError("No tool_result reached the mock.\nscreen:\n\(pty.screen)")
    }

    /// Waits until the terminal's screen shows every one of `needles`.
    @MainActor private func waitForScreen(_ pty: PTYDriver, containing needles: [String], timeout: TimeInterval = 30) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let screen = pty.screen
            if needles.allSatisfy(screen.contains) { return }
            guard Date() < deadline else {
                throw E2EError("The terminal does not show \(needles.filter { !screen.contains($0) }). Screen:\n\(screen)")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Ends Claude Code and the mock; then nothing runs with the root in its command line.
    @MainActor private func finish(_ claude: ClaudeSession) throws {
        claude.stop()
        XCTAssertEqual(claude.root.leftoverProcesses(), [], "pgrep -f \(claude.root.path)")
        XCTAssertEqual(claude.server.unknownRequests.map(\.path), [])
    }

    /// Waits for `needle` in Claude Code's debug log, which records every hook's output.
    @MainActor private func waitForDebugLog(_ claude: ClaudeSession, _ needle: String, what: String) async throws {
        let deadline = Date().addingTimeInterval(15)
        while true {
            let log = (try? String(contentsOf: claude.debugLog, encoding: .utf8)) ?? ""
            if log.contains(needle) { return }
            guard Date() < deadline else {
                let lines = log.split(separator: "\n").filter { $0.contains("PreToolUse:AskUserQuestion") }
                throw E2EError("\(what). The hook's log lines:\n\(lines.joined(separator: "\n"))")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// The question hook printed exactly `{}`: no decision, Claude Code asks itself.
    @MainActor private func hookPrintedPassThrough(_ claude: ClaudeSession) async throws {
        try await waitForDebugLog(claude, #""Hook PreToolUse:AskUserQuestion (PreToolUse) success:\n{}""#,
                                  what: "The question hook did not print {}")
    }

    /// The question hook allowed the call with the answers from Splash Finish.
    @MainActor private func hookAllowed(_ claude: ClaudeSession) async throws {
        try await waitForDebugLog(claude, "Answered in Splash Finish", what: "The question hook did not answer")
    }
}
