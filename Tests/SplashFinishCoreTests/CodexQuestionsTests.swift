import BobukCore
import Darwin
import XCTest
@testable import SplashFinishCore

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
    /// Every call's arguments, then `CODEX_HOME=…`.
    var calls: [[String]] {
        guard let data = FileManager.default.contents(atPath: path + ".calls") else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\u{1e}").map {
            $0.split(separator: "\0", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        }
    }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

final class CodexQuestionsTests: XCTestCase {
    static let threeQuestions: [String: Any] = [
        "session_id": "thread-1", "hook_event_name": "PostToolUse", "tool_name": "request_user_input_async",
        "tool_use_id": "call_7", "cwd": "/tmp/demo", "transcript_path": "/tmp/t.jsonl",
        "tool_input": ["questions": [
            ["title": "Which database?", "options": ["Postgres", "SQLite"]],
            ["title": "Name the service"],
            ["title": "Deploy now?", "options": ["Yes", "No", "Later"]],
        ]],
        "tool_response": "{\"accepted\":true}",
    ]

    func testParserKeepsEveryQuestionOptionAndIndex() throws {
        let questions = try XCTUnwrap(CodexQuestions.parse(postToolUse: Self.threeQuestions))
        XCTAssertEqual(questions, [
            CodexQuestion(session: "thread-1", item: "call_7", index: 0, title: "Which database?", options: ["Postgres", "SQLite"]),
            CodexQuestion(session: "thread-1", item: "call_7", index: 1, title: "Name the service", options: []),
            CodexQuestion(session: "thread-1", item: "call_7", index: 2, title: "Deploy now?", options: ["Yes", "No", "Later"]),
        ])
        XCTAssertEqual(questions.map(\.questionItemID), (0..<3).map { #"["request_user_input_async","call_7",\#($0)]"# })
        // Not accepted, or another tool: no questions.
        var rejected = Self.threeQuestions; rejected["tool_response"] = ["accepted": false]
        XCTAssertNil(CodexQuestions.parse(postToolUse: rejected))
        var other = Self.threeQuestions; other["tool_name"] = "shell"
        XCTAssertNil(CodexQuestions.parse(postToolUse: other))

        // The inbox entry from #3 still names the first question and counts the rest.
        let event = try XCTUnwrap(HookEvent.parse(agent: "codex", input: JSONSerialization.data(withJSONObject: Self.threeQuestions)))
        XCTAssertEqual(event.title, "Which database?")
        XCTAssertEqual(event.detail, "+2 more questions — waiting for your input")
        XCTAssertEqual(event.phase, "question")
    }

    func testQuestionItemIDMatchesSerdeJSON() {
        XCTAssertEqual(CodexQuestions.questionItemID(item: "a\"b\\c/d\n", index: 4),
                       #"["request_user_input_async","a\"b\\c/d\n",4]"#)
    }

    func testFormCardsAndReplies() throws {
        let questions = try XCTUnwrap(CodexQuestions.parse(postToolUse: Self.threeQuestions))
        let form = try XCTUnwrap(CodexQuestions.form(questions, project: "demo", source: nil, codexPath: "/opt/codex", codexHome: "/tmp/ch"))
        XCTAssertNoThrow(try form.validated(), "a free-text Codex question has no options")
        XCTAssertEqual(form.questions.map(\.options.count), [2, 0, 3])
        XCTAssertFalse(form.isReadOnly)
        var readOnly = form; readOnly.codex?.codexPath = nil
        XCTAssertTrue(readOnly.isReadOnly)

        let cards = CodexQuestions.cards(from: form)
        XCTAssertEqual(cards.map { $0.form.codex?.index }, [0, 1, 2])
        XCTAssertEqual(Set(cards.map(\.id)).count, 3)
        XCTAssertEqual(cards[0].id, CodexQuestions.cardID(session: "thread-1", questionItemID: questions[0].questionItemID))
        XCTAssertTrue(cards.allSatisfy { $0.id.count == 32 })

        let card = cards[0].form
        let option = try XCTUnwrap(CodexQuestions.reply(card: card, response: .init(answers: [card.questions[0].id: .init(values: ["1"])])))
        XCTAssertEqual(option.answer, "SQLite")
        XCTAssertEqual(option.question.questionItemID, questions[0].questionItemID)
        let text = try XCTUnwrap(CodexQuestions.reply(card: cards[1].form, response: .init(answers: [cards[1].form.questions[0].id: .init(values: [], customText: " billing ")])))
        XCTAssertEqual(text.answer, "billing")
        XCTAssertNil(CodexQuestions.reply(card: card, response: .init(answers: [card.questions[0].id: .init(values: [])])))
    }

    func testEnvelopeRoundTripsAndIsRecognizedInPrompts() throws {
        let question = CodexQuestion(session: "s", item: "call_7", index: 0, title: "Which\ndatabase?")
        let envelope = CodexQuestions.replyEnvelope([(question, "Postgres, \"of course\"")])
        XCTAssertTrue(envelope.hasPrefix("<send_user_message_question_reply>\n["))
        let body = envelope.dropFirst(CodexQuestions.replyStart.count).dropLast(CodexQuestions.replyEnd.count)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: String]])
        XCTAssertEqual(entries, [["questionItemId": #"["request_user_input_async","call_7",0]"#,
                                  "question": "Which database?", "answer": "Postgres, \"of course\""]])
        XCTAssertEqual(CodexQuestions.answeredIDs(prompt: envelope), [question.questionItemID])
        let ide = "# Context from my IDE setup:\n\n## Open tabs:\n- a.rs\n\n## My request for Codex:\n" + envelope
        XCTAssertEqual(CodexQuestions.answeredIDs(prompt: ide), [question.questionItemID])
        // Codex Desktop writes a single object too.
        let one = #"<send_user_message_question_reply>{"questionItemId":"q","question":"Q","answer":"A"}</send_user_message_question_reply>"#
        XCTAssertEqual(CodexQuestions.answeredIDs(prompt: one), ["q"])
        XCTAssertNil(CodexQuestions.answeredIDs(prompt: "Use Postgres"))
        XCTAssertNil(CodexQuestions.answeredIDs(prompt: "see " + envelope))
    }

    func testReplyPromptBecomesAQuestionReplyEvent() throws {
        let question = CodexQuestion(session: "thread-1", item: "call_7", index: 0, title: "Which database?")
        let prompt: [String: Any] = ["session_id": "thread-1", "hook_event_name": "UserPromptSubmit", "cwd": "/tmp/demo",
                                     "transcript_path": "/tmp/t.jsonl", "prompt": CodexQuestions.replyEnvelope([(question, "Postgres")])]
        let event = try XCTUnwrap(HookEvent.parse(agent: "codex", input: JSONSerialization.data(withJSONObject: prompt)))
        XCTAssertEqual(event.status, .running)
        XCTAssertEqual(event.phase, "question-reply")
        XCTAssertEqual(event.questionReplies, [question.questionItemID])
        XCTAssertEqual(try DeepLink.parse(DeepLink.eventURL(event)).questionReplies, [question.questionItemID])

        var plain = prompt; plain["prompt"] = "Use Postgres"
        let ordinary = try XCTUnwrap(HookEvent.parse(agent: "codex", input: JSONSerialization.data(withJSONObject: plain)))
        XCTAssertNil(ordinary.phase); XCTAssertNil(ordinary.questionReplies)
        // Claude Code prompts are never read as Codex replies.
        XCTAssertNil(try HookEvent.parse(agent: "claude", input: JSONSerialization.data(withJSONObject: prompt))?.phase)
    }

    func testFakeCodexGetsExactlyOneQueueCall() throws {
        let codex = try FakeCodex(); defer { codex.remove() }
        let codexHome = codex.folder.appendingPathComponent("codex-home").path
        XCTAssertEqual(CodexQuestions.locateCodex(environment: ["PATH": "relative:/nonexistent:\(codex.folder.path)"]), codex.path)
        XCTAssertNil(CodexQuestions.locateCodex(environment: ["PATH": "/nonexistent"]))

        let question = CodexQuestion(session: "thread-1", item: "call_7", index: 2, title: "Deploy now?")
        let envelope = CodexQuestions.replyEnvelope([(question, "Later")])
        let request = CodexQueue.request(codexPath: codex.path, session: "thread-1", message: envelope, codexHome: codexHome,
                                         environment: ["HOME": codex.folder.path])
        let outcome = ChildProcess.runBlocking(request, cancel: ChildProcessCancel())
        XCTAssertNil(CodexQueue.problem(outcome))
        XCTAssertEqual(codex.calls, [["queue", "--thread", "thread-1", "--message", envelope, "CODEX_HOME=\(codexHome)"]])
        XCTAssertEqual(CodexQuestions.answeredIDs(prompt: codex.calls[0][4]), [#"["request_user_input_async","call_7",2]"#])

        codex.fail()
        let failed = ChildProcess.runBlocking(request, cancel: ChildProcessCancel())
        XCTAssertEqual(CodexQueue.problem(failed), "codex queue failed: no thread named thread-1")
    }

    func testDeliverHandsTheFormToTheAppWithoutWaitingForAnAnswer() throws {
        let directory = makeSocketDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let questions = try XCTUnwrap(CodexQuestions.parse(postToolUse: Self.threeQuestions))
        let form = try XCTUnwrap(CodexQuestions.form(questions, project: "demo", source: nil, codexPath: "/opt/codex", codexHome: nil))
        var received: [String: Any]?
        let app = FakeQuestionApp(directory: directory) { connection in
            received = connection.readObject()
            connection.send(["type": "received"])
        }
        let transport = QuestionTransport(directory: directory, connectTimeout: 5, launch: app.launch)
        XCTAssertTrue(transport.deliver(form))
        app.waitUntilDone()
        XCTAssertEqual((received?["questions"] as? [Any])?.count, 3)
        XCTAssertEqual((received?["codex"] as? [String: Any])?["codexPath"] as? String, "/opt/codex")

        let silent = FakeQuestionApp(directory: directory) { _ = $0.readObject() }
        XCTAssertFalse(QuestionTransport(directory: directory, connectTimeout: 1, launch: silent.launch).deliver(form))
        silent.waitUntilDone()
    }
}
