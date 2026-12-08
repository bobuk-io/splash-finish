import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// Real interactive Codex CLI (`codex --no-alt-screen "<prompt>"` in a PTY) asks
/// `request_user_input_async` against `MockResponsesAPI`; Splash Finish's PostToolUse hook hands
/// the questions to a real `AppModel`, and an answer goes back through the real `codex queue`
/// (the hook's `codexPath`) and the app-server daemon of the temporary `CODEX_HOME` (see
/// `CodexSession`). Codex runs without `--dangerously-bypass-hook-trust`: its hooks are trusted
/// through `config.toml`, and a trust prompt fails the test.
///
/// - one answer: two questions, two cards; answering card 1 with «B» sends exactly one envelope
///   with only question 1, card 2 stays open and Codex still lists question 2;
/// - two sessions (issue #9): two sessions with the same question title and call id; «red» and
///   «blue» each reach only their own conversation.
///
/// Afterwards the daemon is stopped and nothing runs with the root in its command line.
final class CodexQuestionsE2ETests: XCTestCase {
    override func setUpWithError() throws { try E2EGate.requireSuite() }

    static let firstTitle = "Which plan letter fits the sfe2e app?"
    static let secondTitle = "Which badge colour suits sfe2e-q2?"
    static let questions: [[String: Any]] = [
        ["title": firstTitle, "options": ["A", "B", "C"]],
        ["title": secondTitle, "options": ["teal", "plum"]],
    ]

    @MainActor func testOneAnswer() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("codex")
        let (root, app) = try E2ESession.start(self)
        let codex = try CodexSession(root: root, app: app)
        addTeardownBlock { @MainActor in codex.stop() }
        let marker = "SFE2E-CODEX-one"
        let callID = "call_sfe2e_one_answer"
        codex.api.ask(marker: marker, callID: callID, questions: Self.questions)
        let pty = try codex.run(prompt: "\(marker): ask me two questions")
        try await codex.waitForDaemon([pty])

        let cards = try await waitForCards(app, count: 2, codex: codex, ptys: [pty])
        let first = try XCTUnwrap(cards.first { $0.form.questions.first?.prompt == Self.firstTitle }, "\(cards.map(\.form))")
        let second = try XCTUnwrap(cards.first { $0.form.questions.first?.prompt == Self.secondTitle }, "\(cards.map(\.form))")
        XCTAssertEqual(first.form.client, "codex")
        XCTAssertEqual(first.form.questions.first?.options.map(\.label), ["A", "B", "C"])
        XCTAssertEqual(second.form.questions.first?.options.map(\.label), ["teal", "plum"])
        XCTAssertEqual(first.form.codex?.item, callID)
        XCTAssertEqual(first.form.codex?.codexHome, root.codexHome.path)
        let codexPath = try XCTUnwrap(first.form.codex?.codexPath, "the hook found no codex")
        XCTAssertEqual(codexPath, try E2EGate.program("codex").path)
        let session = try XCTUnwrap(first.form.codex?.session)
        XCTAssertEqual(MockResponsesAPI.conversation(try XCTUnwrap(codex.api.turns(scenario: marker).first)), session)

        // The first turn ends (call, its output, the mock's text) with both questions pending in Codex.
        try await waitForTurnEnd(codex, scenario: marker, pty: pty, minimum: 2)
        try await waitForScreen(pty, containing: [Self.firstTitle, Self.secondTitle], codex: codex)

        // Nothing has been sent yet: the daemon is there for `codex queue`.
        XCTAssertNil(codex.daemonSocketProblem())
        let before = codex.api.requests(scenario: marker).count
        try app.answer(first.id, selecting: ["B"])

        let envelope = try await waitForEnvelopes(codex, scenario: marker, count: 1, pty: pty)[0]
        XCTAssertEqual(envelope.conversation, session)
        XCTAssertEqual(envelope.entries.count, 1, envelope.text)
        XCTAssertEqual(envelope.entries.first?["questionItemId"] as? String,
                       CodexQuestions.questionItemID(item: callID, index: 0), envelope.text)
        XCTAssertEqual(envelope.entries.first?["answer"] as? String, "B", envelope.text)
        XCTAssertEqual(envelope.entries.first?["question"] as? String, Self.firstTitle, envelope.text)
        XCTAssertFalse(envelope.text.contains(Self.secondTitle), envelope.text)

        try await app.waitUntil("card 1 to close", timeout: 15) { app.questions[first.id] == nil }
        try await waitForScreen(pty, containing: [Self.secondTitle], codex: codex)
        // No second envelope (and no other request) within 5 s after the answered turn.
        try await Task.sleep(nanoseconds: 5_000_000_000)
        XCTAssertEqual(codex.api.envelopes(scenario: marker).count, 1)
        XCTAssertEqual(codex.api.requests(scenario: marker).count, before + 1,
                       "requests after the answer: \(codex.api.requests(scenario: marker).dropFirst(before).map(\.number))")
        XCTAssertNotNil(app.questions[second.id], "card 2 must stay open")
        XCTAssertEqual(app.model.questionErrors[first.id], nil)
        let screen = pty.screen
        XCTAssertTrue(screen.contains(Self.secondTitle), "Codex no longer lists question 2. Screen:\n\(screen)")
        try finish(codex)
        XCTAssertEqual(app.linkErrors, [])
    }

    @MainActor func testTwoSessions() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("codex")
        let (root, app) = try E2ESession.start(self)
        let codex = try CodexSession(root: root, app: app)
        addTeardownBlock { @MainActor in codex.stop() }
        let title = "Which colour should the sfe2e badge be?"
        let callID = "call_sfe2e_shared"
        let markers = ["SFE2E-CODEX-red", "SFE2E-CODEX-blue"]
        let answers = ["SFE2E-CODEX-red": "red", "SFE2E-CODEX-blue": "blue"]
        for marker in markers { codex.api.ask(marker: marker, callID: callID, questions: [["title": title, "options": ["red", "blue"]]]) }
        // Both start at once.
        let ptys = try markers.map { try codex.run(prompt: "\($0): ask me one question") }
        try await codex.waitForDaemon(ptys)

        let cards = try await waitForCards(app, count: 2, codex: codex, ptys: ptys)
        XCTAssertEqual(Set(cards.compactMap { $0.form.codex?.item }), [callID])
        XCTAssertEqual(Set(cards.compactMap { $0.form.questions.first?.prompt }), [title])
        var sessions = [String: String]()
        for (marker, pty) in zip(markers, ptys) {
            try await waitForTurnEnd(codex, scenario: marker, pty: pty, minimum: 2)
            let turn = try XCTUnwrap(codex.api.turns(scenario: marker).first)
            sessions[marker] = try XCTUnwrap(MockResponsesAPI.conversation(turn))
        }
        XCTAssertEqual(Set(sessions.values).count, 2, "\(sessions)")
        XCTAssertEqual(Set(cards.compactMap { $0.form.codex?.session }), Set(sessions.values))

        XCTAssertNil(codex.daemonSocketProblem())
        for marker in markers {
            let card = try XCTUnwrap(cards.first { $0.form.codex?.session == sessions[marker] })
            try app.answer(card.id, selecting: [answers[marker]!])
        }
        for (marker, pty) in zip(markers, ptys) {
            let envelope = try await waitForEnvelopes(codex, scenario: marker, count: 1, pty: pty)[0]
            XCTAssertEqual(envelope.conversation, sessions[marker])
            XCTAssertEqual(envelope.entries.count, 1, envelope.text)
            XCTAssertEqual(envelope.entries.first?["answer"] as? String, answers[marker], envelope.text)
            XCTAssertEqual(envelope.entries.first?["questionItemId"] as? String,
                           CodexQuestions.questionItemID(item: callID, index: 0), envelope.text)
        }
        try await app.waitUntil("both cards to close", timeout: 15) { cards.allSatisfy { app.questions[$0.id] == nil } }
        try await Task.sleep(nanoseconds: 5_000_000_000)
        for marker in markers {
            let envelopes = codex.api.envelopes(scenario: marker)
            XCTAssertEqual(envelopes.map { $0.entries.first?["answer"] as? String }, [answers[marker]], "\(marker): \(envelopes.map(\.text))")
            XCTAssertTrue(envelopes.allSatisfy { $0.conversation == sessions[marker] }, marker)
        }
        try finish(codex)
        XCTAssertEqual(app.linkErrors, [])
    }

    /// The copy of Codex's hook trust hash, on hooks whose hashes the real Codex 0.172.0 accepted
    /// (no "Hooks need review" prompt) when this test was written, and on the installer's hooks.
    @MainActor func testHookTrustHash() throws {
        XCTAssertEqual(try CodexSession.hookHash(event: "Stop", matcher: nil, handler: ["type": "command", "command": "true", "timeout": 3]),
                       "sha256:53dac8c5feaef3fa564d088de5a55337f522ebea375fc486f76cc50440d96e19")
        XCTAssertEqual(try CodexSession.hookHash(event: "SessionEnd", matcher: nil,
                                                 handler: ["type": "command", "command": #"echo '$x' "/a""#, "timeout": 3]),
                       "sha256:78a2606ea1d8107aea20e2c0a36611893ee3ef7ba7dfea5398d66b7109677fe5")
        XCTAssertThrowsError(try CodexSession.hookHash(event: "Stop", matcher: nil,
                                                       handler: ["type": "command", "command": "true", "onFailure": "block"]))

        let (root, app) = try E2ESession.start(self)
        try app.installIntegrations([.codex])
        let hooks = root.codexHome.appendingPathComponent("hooks.json")
        let states = try CodexSession.hookTrust(hooksJSON: Data(contentsOf: hooks), path: hooks.path)
        let labels = ["interrupt", "permission_request", "post_tool_use", "session_end", "stop", "user_prompt_submit"]
        XCTAssertEqual(states.map(\.key), labels.map { "\(hooks.path):\($0):0:0" })
        XCTAssertTrue(states.allSatisfy { $0.hash.hasPrefix("sha256:") && $0.hash.count == 71 }, "\(states)")
    }

    // MARK: Helpers

    /// `count` Codex cards, with the mock's requests and the screens on a timeout.
    @MainActor private func waitForCards(_ app: AppHarness, count: Int, codex: CodexSession,
                                         ptys: [PTYDriver]) async throws -> [(id: String, form: QuestionForm)] {
        do {
            try await app.waitUntil("\(count) Codex question cards", timeout: 120) {
                for pty in ptys where (try? codex.failOnTrustPrompt(pty)) == nil { return true }
                return app.questions.values.filter { $0.codex != nil }.count >= count
            }
            for pty in ptys { try codex.failOnTrustPrompt(pty) }
        } catch {
            let requests = codex.server.requests.map { "#\($0.number) \($0.method) \($0.path) \($0.scenario ?? "-")" }
            throw E2EError("\(error)\nrequests: \(requests)\n" + ptys.map { "screen:\n\($0.screen)" }.joined(separator: "\n"))
        }
        let cards = app.questions.filter { $0.value.codex != nil }.sorted { $0.key < $1.key }.map { (id: $0.key, form: $0.value) }
        XCTAssertEqual(cards.count, count, "\(cards.map(\.form))")
        return cards
    }

    /// The turn that holds the call ends: at least `minimum` turn requests of the scenario, the
    /// mock's text on the screen, and no new request for a second.
    @MainActor private func waitForTurnEnd(_ codex: CodexSession, scenario: String, pty: PTYDriver, minimum: Int) async throws {
        let deadline = Date().addingTimeInterval(60)
        var last = -1, stableSince = Date()
        while true {
            try codex.failOnTrustPrompt(pty)
            let count = codex.api.requests(scenario: scenario).count
            if count != last { last = count; stableSince = Date() }
            if codex.api.turns(scenario: scenario).count >= minimum, pty.screen.contains(MockResponsesAPI.doneText),
               Date().timeIntervalSince(stableSince) >= 1 { return }
            guard Date() < deadline else {
                throw E2EError("The first turn of \(scenario) did not end. Requests: \(count). Screen:\n\(pty.screen)")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Waits for `count` reply envelopes of the scenario at the mock.
    @MainActor private func waitForEnvelopes(_ codex: CodexSession, scenario: String, count: Int,
                                             pty: PTYDriver) async throws -> [MockResponsesAPI.Envelope] {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let envelopes = codex.api.envelopes(scenario: scenario)
            if envelopes.count >= count { return envelopes }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let last = codex.api.turns(scenario: scenario).last.flatMap(MockResponsesAPI.lastUserMessage) ?? "-"
        throw E2EError("No reply envelope of \(scenario) reached the mock. Last user message: \(last)\nscreen:\n\(pty.screen)")
    }

    /// Waits until the terminal's screen shows every one of `needles`.
    @MainActor private func waitForScreen(_ pty: PTYDriver, containing needles: [String], codex: CodexSession,
                                          timeout: TimeInterval = 30) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            try codex.failOnTrustPrompt(pty)
            let screen = pty.screen
            if needles.allSatisfy(screen.contains) { return }
            guard Date() < deadline else {
                throw E2EError("The terminal does not show \(needles.filter { !screen.contains($0) }). Screen:\n\(screen)")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Ends Codex, its daemon and the mock; then nothing runs with the root in its command line.
    @MainActor private func finish(_ codex: CodexSession) throws {
        codex.stop()
        XCTAssertEqual(codex.root.leftoverProcesses(), [], "pgrep -f \(codex.root.path)")
        XCTAssertEqual(codex.server.unknownRequests.map(\.path), [])
    }
}
