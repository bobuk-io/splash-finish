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
}
