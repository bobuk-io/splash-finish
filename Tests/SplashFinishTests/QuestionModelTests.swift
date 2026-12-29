import AppKit
import XCTest
import SplashFinishCore
@testable import SplashFinish

final class QuestionModelTests: XCTestCase {
    private let items = [QuestionForm.Item(id: "q0", label: "Database", prompt: "Which database?", type: "single",
                                           options: [.init(value: "0", label: "Postgres", description: "Relational")])]

    @MainActor func testSharedQuestionIDFindsANonPiQuestion() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(stateURL: root.appendingPathComponent("state.json"))
        model.respectFocus = false
        let id = String(repeating: "ab", count: 16)
        let form = QuestionForm(client: .claude, capabilities: .init(custom: true, multiple: true, notes: false),
                                questions: items, project: "demo", session: "session-1")
        // Claude's own attention entry for the session gives way to the question card.
        model.receive(AgentEvent(task: "session-1", agent: "Claude Code", status: .attention, title: "Needs input"))
        model.present(form, id: id)
        let card = try XCTUnwrap(model.attention.first { $0.task == QuestionTask.prefix + id })
        XCTAssertEqual(card.agent, "Claude Code")
        XCTAssertEqual(card.detail, "AskUserQuestion")
        XCTAssertEqual(model.questionID(for: card), id)
        XCTAssertEqual(model.attention.map(\.task), [QuestionTask.prefix + id])
        // Another agent cannot borrow the card through the same task name.
        XCTAssertNil(model.questionID(for: AgentEvent(task: QuestionTask.prefix + id, agent: "pi", status: .attention, title: "x")))
        model.clear()
        XCTAssertEqual(model.questionID(for: try XCTUnwrap(model.attention.first)), id, "clearing keeps pending questions")

        let pi = QuestionForm(client: .pi, questions: items, project: "demo", session: "pi-session")
        let piID = String(repeating: "cd", count: 16)
        model.present(pi, id: piID)
        XCTAssertEqual(model.questionID(for: try XCTUnwrap(model.attention.first { $0.agent == "pi" })), piID)
    }

    @MainActor func testResponsesCarryNotesOnlyForPi() {
        var draft = AnswerDraft()
        draft.values = ["0"]; draft.note = "why"; draft.optionNotes = ["0": "because"]; draft.customText = ""
        let claude = QuestionView.response(for: QuestionForm(client: .claude, questions: items, project: "demo"), drafts: ["q0": draft])
        XCTAssertEqual(claude.answers["q0"], .init(values: ["0"]))
        let pi = QuestionView.response(for: QuestionForm(client: .pi, questions: items, project: "demo"), drafts: ["q0": draft])
        XCTAssertEqual(pi.answers["q0"], .init(values: ["0"], note: "why", optionNotes: ["0": "because"]))
        // pi-agent-ask's extension reads this exact encoding.
        let encoded = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(pi)) as! [String: Any]
        XCTAssertEqual(encoded["kind"] as? String, "answer")
        XCTAssertEqual(((encoded["answers"] as? [String: Any])?["q0"] as? [String: Any])?["values"] as? [String], ["0"])
    }

    /// "Answer in terminal" must release the hook even when the way
    /// back to Rex fails (Remote Control off, several clients, a failing CLI) or never answers.
    @MainActor func testLeavingARexQuestionReleasesTheClientWhateverNavigationDoes() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sockets = URL(fileURLWithPath: "/tmp/sfm-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: sockets) }
        let rex = RexSource(session: "session:01a1d6be-ed97-7d65-b0bf-dbccd7256f1a",
                            block: "block:01a1d9ff-f9a9-7831-b1e9-1187fcbf6756")
        let form = QuestionForm(client: .claude, questions: items, project: "demo", session: "session-1",
                                source: EventSource(bundleID: RexSource.bundleID, rex: rex))
        // nil: Rex never answers; false: navigation failed; true: the exact block was reached.
        for (index, navigation) in [nil, false, true].enumerated() {
            let model = AppModel(stateURL: root.appendingPathComponent("state-\(index).json"))
            model.respectFocus = false
            model.questionDirectory = sockets
            var navigated = [AgentEvent]()
            model.navigate = { event, _, completion in
                navigated.append(event)
                if let navigation { completion(navigation) }
            }
            let transport = QuestionTransport(directory: sockets, answerTimeout: 30) { id in
                DispatchQueue.main.async { MainActor.assumeIsolated { model.openQuestion(id: id) } }
                return true
            }
            let finished = expectation(description: "hook released \(index)")
            nonisolated(unsafe) var outcome: QuestionTransport.Outcome?
            DispatchQueue.global().async { outcome = transport.ask(form); finished.fulfill() }
            let deadline = Date().addingTimeInterval(10)
            while model.questions.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            let card = try XCTUnwrap(model.attention.first { model.questionID(for: $0) != nil })
            XCTAssertEqual(card.source?.rex, rex)
            // Dismissing is for ordinary notifications: it never leaves a question.
            model.dismiss(card)
            XCTAssertTrue(navigated.isEmpty)
            model.leaveQuestion(id: try XCTUnwrap(model.questionID(for: card)))
            wait(for: [finished], timeout: 5)
            XCTAssertEqual(outcome, .declined, "the hook prints {} and Claude asks in the terminal")
            XCTAssertEqual(navigated.map(\.source?.rex), [rex], "Splash Finish still tries to return to Rex")
            XCTAssertTrue(model.questions.isEmpty)
            XCTAssertNil(model.attention.first { $0.task.hasPrefix(QuestionTask.prefix) }, "the card goes away")
        }
    }

    // MARK: - Codex questions

    @MainActor private func codexModel() -> (AppModel, URL) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = AppModel(stateURL: root.appendingPathComponent("state.json"))
        model.respectFocus = false
        return (model, root)
    }
    private func codexForm(codexPath: String?, codexHome: String? = nil) throws -> QuestionForm {
        let questions = (0..<3).map {
            CodexQuestion(session: "thread-1", item: "call_7", index: $0, title: "Question \($0)?", options: $0 == 1 ? [] : ["Yes", "No"])
        }
        return try XCTUnwrap(CodexQuestions.form(questions, project: "demo", source: nil, codexPath: codexPath, codexHome: codexHome))
    }
    @MainActor private func cards(_ model: AppModel) -> [String: QuestionForm] { model.questions.filter { $0.value.codex != nil } }
    @MainActor private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }
    private func prompt(_ text: String) throws -> AgentEvent {
        let json: [String: Any] = ["session_id": "thread-1", "hook_event_name": "UserPromptSubmit", "cwd": "/tmp/demo",
                                   "transcript_path": "/tmp/t.jsonl", "prompt": text]
        return try XCTUnwrap(HookEvent.parse(agent: "codex", input: JSONSerialization.data(withJSONObject: json)))
    }

    @MainActor func testCodexQuestionsAreAnswerableOnlyWithACodexPath() throws {
        let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
        // The #3 entry of the session gives way to the cards.
        model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Question 0?", phase: "question"))
        model.presentCodex(try codexForm(codexPath: "/opt/homebrew/bin/codex"))
        XCTAssertEqual(cards(model).count, 3)
        XCTAssertEqual(model.attention.count, 3)
        XCTAssertTrue(model.attention.allSatisfy { model.questionID(for: $0) != nil })
        XCTAssertTrue(cards(model).values.allSatisfy { !$0.isReadOnly }, "Submit is shown")
        model.presentCodex(try codexForm(codexPath: "/opt/homebrew/bin/codex"))
        XCTAssertEqual(cards(model).count, 3, "a repeated delivery adds no cards")

        let (other, otherRoot) = codexModel(); defer { try? FileManager.default.removeItem(at: otherRoot) }
        other.presentCodex(try codexForm(codexPath: nil))
        XCTAssertEqual(cards(other).count, 3)
        XCTAssertTrue(cards(other).values.allSatisfy(\.isReadOnly), "no Submit without codex")
        let id = try XCTUnwrap(cards(other).keys.first)
        let item = try XCTUnwrap(other.questions[id]?.questions.first)
        other.answerQuestion(id: id, value: .init(answers: [item.id: .init(values: [], customText: "x")]))
        XCTAssertEqual(other.questionErrors[id], "Answer this question in Codex.")
        XCTAssertFalse(other.submittingQuestions.contains(id))
    }

    @MainActor func testSubmitQueuesOnceAndAReplyClosesOnlyItsCard() throws {
        let codex = try FakeCodex(); defer { codex.remove() }
        let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appendingPathComponent("codex-home").path
        model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Question 0?", phase: "question"))
        model.presentCodex(try codexForm(codexPath: codex.path, codexHome: codexHome))
        let byIndex = Dictionary(uniqueKeysWithValues: cards(model).map { ($0.value.codex!.index!, $0.key) })

        // Submit on question 2 runs `codex queue` once and closes that card.
        let second = try XCTUnwrap(model.questions[byIndex[2]!])
        model.answerQuestion(id: byIndex[2]!, value: .init(answers: [second.questions[0].id: .init(values: ["1"])]))
        XCTAssertTrue(model.submittingQuestions.contains(byIndex[2]!))
        wait { model.questions[byIndex[2]!] == nil }
        let calls = codex.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(Array(calls[0].prefix(4)), ["queue", "--thread", "thread-1", "--message"])
        XCTAssertEqual(calls[0].last, "CODEX_HOME=\(codexHome)")
        XCTAssertEqual(CodexQuestions.answeredIDs(prompt: calls[0][4]), [#"["request_user_input_async","call_7",2]"#])
        XCTAssertTrue(calls[0][4].contains(#""answer":"No""#))

        // The person answers question 0 in Codex: only that card closes.
        let reply = CodexQuestions.replyEnvelope([(CodexQuestion(session: "thread-1", item: "call_7", index: 0, title: "Question 0?"), "Yes")])
        model.receive(try prompt(reply))
        XCTAssertNil(model.questions[byIndex[0]!])
        XCTAssertNotNil(model.questions[byIndex[1]!])
        XCTAssertEqual(model.attention.count, 1, "the session entry stays hidden behind the last card")

        // A plain prompt closes the session's questions, as in #3.
        model.receive(try prompt("Use Postgres"))
        XCTAssertTrue(cards(model).isEmpty)
        XCTAssertTrue(model.attention.isEmpty)
        XCTAssertEqual(codex.calls.count, 1)
    }

    @MainActor func testLeavingEveryCodexCardAlsoClosesTheSessionEntry() throws {
        for codexPath in ["/opt/codex", nil] as [String?] {
            let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
            model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Question 0?", phase: "question"))
            model.presentCodex(try codexForm(codexPath: codexPath))
            let ids = Array(cards(model).keys)
            model.leaveQuestion(id: ids[0])
            XCTAssertEqual(model.attention.count, 2, "the session entry stays hidden while a card is open")
            XCTAssertTrue(model.attention.allSatisfy { model.questionID(for: $0) != nil })
            ids.dropFirst().forEach { model.leaveQuestion(id: $0) }
            XCTAssertTrue(cards(model).isEmpty)
            XCTAssertTrue(model.attention.isEmpty, "no orphaned session row (codexPath: \(codexPath ?? "nil"))")
        }
    }
    @MainActor func testCodexPermissionRequestStaysVisibleBehindOpenCards() throws {
        let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
        model.presentCodex(try codexForm(codexPath: "/opt/codex"))
        let cardCount = model.attention.count
        // A phase "question" entry of the session still hides behind its cards.
        model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Question 0?", phase: "question"))
        XCTAssertEqual(model.attention.count, cardCount)
        XCTAssertFalse(model.attention.contains { $0.task == "thread-1" })
        // Codex keeps working and asks for a permission in the same session.
        model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Allow rm?"))
        XCTAssertTrue(model.attention.contains { $0.task == "thread-1" && $0.title == "Allow rm?" })
        XCTAssertEqual(model.attention.count, cardCount + 1, "the permission request counts")
        // Answering the cards keeps the pending permission entry.
        Array(cards(model).keys).forEach { model.leaveQuestion(id: $0) }
        XCTAssertTrue(cards(model).isEmpty)
        XCTAssertEqual(model.attention.map(\.title), ["Allow rm?"])
    }
    @MainActor func testLastReplyAlsoClosesTheSessionEntry() throws {
        let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
        model.receive(AgentEvent(task: "thread-1", agent: "Codex", status: .attention, title: "Question 0?", phase: "question"))
        model.presentCodex(try codexForm(codexPath: "/opt/codex"))
        let all = (0..<3).map { (CodexQuestion(session: "thread-1", item: "call_7", index: $0, title: "Question \($0)?"), "a") }
        model.receive(try prompt(CodexQuestions.replyEnvelope(all)))
        XCTAssertTrue(cards(model).isEmpty)
        XCTAssertTrue(model.attention.isEmpty)
    }

    @MainActor func testFailedCodexQueueKeepsTheCardWithItsErrorAndDoesNotRetry() throws {
        let codex = try FakeCodex(); defer { codex.remove() }
        codex.fail()
        let (model, root) = codexModel(); defer { try? FileManager.default.removeItem(at: root) }
        model.presentCodex(try codexForm(codexPath: codex.path))
        let (id, card) = try XCTUnwrap(cards(model).first { $0.value.codex?.index == 1 })
        model.answerQuestion(id: id, value: .init(answers: [card.questions[0].id: .init(values: [], customText: "billing")]))
        wait { !model.submittingQuestions.contains(id) }
        XCTAssertNotNil(model.questions[id], "the card stays")
        XCTAssertEqual(model.questionErrors[id], "codex queue failed: no thread named thread-1")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(codex.calls.count, 1, "no automatic retry")
        XCTAssertTrue(codex.calls[0][4].contains(#""answer":"billing""#))
    }
}

/// A stand-in `codex` in a temporary folder. It records each call and never starts a real Codex.
struct FakeCodex {
    let folder: URL
    var path: String { folder.appendingPathComponent("codex").path }
    init() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("splash-finish-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        { for a in "$@"; do printf '%s\\0' "$a"; done; printf 'CODEX_HOME=%s\\0\\036' "$CODEX_HOME"; } >> "$0.calls"
        if [ -f "$0.fail" ]; then echo "no thread named $3" >&2; exit 3; fi
        echo "Queued message 1 for thread $3."
        """
        try Data(script.utf8).write(to: folder.appendingPathComponent("codex"))
        chmod(path, 0o755)
    }
    func fail() { FileManager.default.createFile(atPath: path + ".fail", contents: Data()) }
    var calls: [[String]] {
        guard let data = FileManager.default.contents(atPath: path + ".calls") else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\u{1e}").map {
            $0.split(separator: "\0", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        }
    }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}
