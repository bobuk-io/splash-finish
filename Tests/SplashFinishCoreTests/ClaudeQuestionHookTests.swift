import XCTest
@testable import SplashFinishCore

final class ClaudeQuestionHookTests: XCTestCase {
    var directory: URL!
    override func setUp() { directory = makeSocketDirectory() }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private let questions: [[String: Any]] = [
        ["question": "Which database should we use?", "header": "Database", "multiSelect": false,
         "options": [["label": "Postgres", "description": "Relational, hosted"],
                     ["label": "SQLite", "description": "A single local file"]]],
        ["question": "Which features ship first?", "header": "Features", "multiSelect": true,
         "options": [["label": "Auth", "description": "Sign in"], ["label": "Billing", "description": "Stripe"],
                     ["label": "Search", "description": "Full text"]]]
    ]
    private func input(tool: String = "AskUserQuestion", event: String = "PreToolUse",
                       toolInput: [String: Any]? = nil) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "session_id": "session-1", "transcript_path": "/tmp/t.jsonl", "cwd": "/code/demo",
            "permission_mode": "default", "hook_event_name": event, "tool_name": tool,
            "tool_input": toolInput ?? ["questions": questions], "tool_use_id": "toolu_1"
        ])
    }
    private func hook(environment: [String: String] = [:], answerTimeout: TimeInterval = 30,
                      launch: @escaping (String) -> Bool) -> ClaudeQuestionHook {
        ClaudeQuestionHook(environment: environment,
                           transport: QuestionTransport(directory: directory, connectTimeout: 2, answerTimeout: answerTimeout, launch: launch))
    }
    private func parse(_ output: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any] ?? ["unparsable": output]
    }

    func testAnswersComeBackAsUpdatedInput() throws {
        for (first, second, expected) in [
            // A chosen label; multiple choice joined with ", " plus a custom answer as text.
            (["values": ["1"]], ["values": ["0", "2"], "customText": " Export "],
             ["Which database should we use?": "SQLite", "Which features ship first?": "Auth, Search, Export"]),
            // A custom answer alone; multiple labels in option order.
            (["values": [String](), "customText": "DuckDB"], ["values": ["2", "1"]],
             ["Which database should we use?": "DuckDB", "Which features ship first?": "Billing, Search"])
        ] as [([String: Any], [String: Any], [String: String])] {
            var form: [String: Any]?, result: [String: Any]?
            let app = FakeQuestionApp(directory: directory) { connection in
                form = connection.readObject()
                connection.send(["kind": "answer", "answers": ["q0": first, "q1": second]])
                result = connection.readObject()
            }
            let output = parse(hook(launch: app.launch).run(input: input()))
            app.waitUntilDone()

            let shown = try XCTUnwrap(form)
            XCTAssertEqual(shown["client"] as? String, "claude")
            XCTAssertEqual(shown["project"] as? String, "demo")
            let items = try XCTUnwrap(shown["questions"] as? [[String: Any]])
            XCTAssertEqual(items.map { $0["label"] as? String }, ["Database", "Features"])
            XCTAssertEqual(items.map { $0["type"] as? String }, ["single", "multi"])
            let options = try XCTUnwrap(items[0]["options"] as? [[String: Any]])
            XCTAssertEqual(options.map { $0["description"] as? String }, ["Relational, hosted", "A single local file"])
            XCTAssertEqual(result?["ok"] as? Bool, true)

            let specific = try XCTUnwrap(output["hookSpecificOutput"] as? [String: Any], "\(output)")
            XCTAssertEqual(specific["hookEventName"] as? String, "PreToolUse")
            XCTAssertEqual(specific["permissionDecision"] as? String, "allow")
            let updated = try XCTUnwrap(specific["updatedInput"] as? [String: Any])
            XCTAssertTrue((updated["questions"] as? NSArray)?.isEqual(to: questions) == true, "questions are unchanged")
            XCTAssertEqual(updated["answers"] as? [String: String], expected)
            XCTAssertEqual(Set(updated.keys), ["questions", "answers"])
        }
    }

    func testAnswerInTerminalPassesThrough() {
        let app = FakeQuestionApp(directory: directory) { connection in
            _ = connection.readObject()  // The card was shown; the person pressed "Answer in terminal".
        }
        XCTAssertEqual(hook(launch: app.launch).run(input: input()), "{}")
        app.waitUntilDone()
    }

    func testUnreachableAppPassesThrough() {
        XCTAssertEqual(hook(launch: { _ in false }).run(input: input()), "{}")
        let silent = ClaudeQuestionHook(environment: [:],
                                        transport: QuestionTransport(directory: directory, connectTimeout: 0.2, launch: { _ in true }))
        XCTAssertEqual(silent.run(input: input()), "{}")
    }

    func testDisabledWorkerPassesThroughWithoutOpeningTheApp() {
        var launched = false
        XCTAssertEqual(hook(environment: ["SPLASH_FINISH_DISABLED": "1"], launch: { _ in launched = true; return true }).run(input: input()), "{}")
        XCTAssertFalse(launched)
    }

    func testTimeoutPassesThrough() {
        var closing: [String: Any]?
        let app = FakeQuestionApp(directory: directory) { connection in
            _ = connection.readObject(); closing = connection.readObject()
        }
        XCTAssertEqual(hook(answerTimeout: 0.5, launch: app.launch).run(input: input()), "{}")
        app.waitUntilDone()
        XCTAssertEqual(closing?["type"] as? String, "closed", "the card goes away")
        XCTAssertEqual(QuestionTransport(launch: { _ in true }).answerTimeout, 3590)
    }

    func testBadInputAndOtherToolsPassThroughWithoutOpeningTheApp() {
        var launched = false
        let hook = hook(launch: { _ in launched = true; return true })
        let option = ["label": "A"]
        var cases: [Data] = [
            Data("not json".utf8), Data("[]".utf8), Data(),
            input(tool: "Bash", toolInput: ["command": "ls"]),
            input(tool: "AskUserQuestionX"),
            input(event: "PostToolUse"),
            input(toolInput: [:]),
            input(toolInput: ["questions": []]),
            input(toolInput: ["questions": Array(repeating: questions[0], count: 5)]),
            input(toolInput: ["questions": [questions[0], questions[0]]]),
            input(toolInput: ["questions": [["question": "Q?", "options": []]]]),
            input(toolInput: ["questions": [["question": "", "options": [option]]]]),
            input(toolInput: ["questions": [["question": "Q?", "options": [option], "multiSelect": "yes"]]]),
            input(toolInput: ["questions": [["question": "Q?", "options": [["label": 3]]]]]),
            input(toolInput: ["questions": [["question": "Q?", "header": 7, "options": [option]]]])
        ]
        cases.append(Data(repeating: 32, count: 1_100_000))
        for data in cases { XCTAssertEqual(hook.run(input: data), "{}") }
        XCTAssertFalse(launched)
    }

    func testRejectsAnswersThatDoNotFit() throws {
        let request = try XCTUnwrap(ClaudeQuestionHook.request(from: input()))
        let bad = [
            QuestionResponse(answers: ["q0": .init(values: ["0", "1"]), "q1": .init(values: ["0"])]),
            QuestionResponse(answers: ["q0": .init(values: ["0"])]),
            QuestionResponse(answers: ["q0": .init(values: ["9"]), "q1": .init(values: ["0"])]),
            QuestionResponse(answers: ["q0": .init(values: []), "q1": .init(values: ["0"])])
        ]
        for response in bad { XCTAssertNil(ClaudeQuestionHook.output(for: request, response: response)) }
    }
}
