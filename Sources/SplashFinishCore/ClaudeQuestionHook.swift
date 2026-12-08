import Foundation

/// Claude Code PreToolUse hook for `AskUserQuestion` only.
///
/// It shows the questions in Splash Finish and, when they are answered there,
/// allows the call with the answers filled in. Every other path prints `{}`, so
/// Claude Code asks its usual question in the terminal. It never decides for any
/// other tool.
public struct ClaudeQuestionHook {
    public static let toolName = "AskUserQuestion"
    /// No decision: Claude Code goes on as if there were no hook.
    public static let passThrough = "{}"
    public static let maxQuestions = 4

    public struct Request {
        public var form: QuestionForm
        /// The original `tool_input`, passed back unchanged apart from `answers`.
        public var toolInput: [String: Any]
        /// Question texts in form order; they key the answers.
        public var texts: [String]
    }

    public var environment: [String: String]
    public var transport: QuestionTransport
    public var source: EventSource?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                transport: QuestionTransport, source: EventSource? = nil) {
        self.environment = environment; self.transport = transport; self.source = source
    }

    /// Reads the hook input and returns the single line to print.
    public func run(input: Data) -> String {
        guard environment["SPLASH_FINISH_DISABLED"] != "1",
              let request = Self.request(from: input, source: source) else { return Self.passThrough }
        guard case .answered(let response) = transport.ask(request.form) else { return Self.passThrough }
        return Self.output(for: request, response: response) ?? Self.passThrough
    }

    /// The form for a valid AskUserQuestion PreToolUse input; nil for anything else.
    public static func request(from input: Data, source: EventSource? = nil) -> Request? {
        guard input.count <= 1_048_576,
              let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              json["hook_event_name"] as? String == "PreToolUse",
              json["tool_name"] as? String == toolName,
              let toolInput = json["tool_input"] as? [String: Any],
              let questions = toolInput["questions"] as? [Any],
              (1...maxQuestions).contains(questions.count) else { return nil }
        var items = [QuestionForm.Item](), texts = [String]()
        for (index, raw) in questions.enumerated() {
            guard let question = raw as? [String: Any],
                  let text = question["question"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4000,
                  !texts.contains(text),
                  let options = question["options"] as? [Any], (1...30).contains(options.count) else { return nil }
            let header = question["header"]
            guard header == nil || (header as? String).map({ $0.utf8.count <= 200 }) == true else { return nil }
            let multi = question["multiSelect"]
            guard multi == nil || multi is Bool else { return nil }
            var choices = [QuestionForm.Option]()
            for (number, rawOption) in options.enumerated() {
                guard let option = rawOption as? [String: Any],
                      let label = option["label"] as? String,
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, label.utf8.count <= 1000 else { return nil }
                let description = option["description"]
                guard description == nil || (description as? String).map({ $0.utf8.count <= 4000 }) == true else { return nil }
                choices.append(.init(value: String(number), label: label, description: description as? String))
            }
            let label = (header as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Question \(index + 1)"
            items.append(.init(id: "q\(index)", label: label, prompt: text,
                               type: (multi as? Bool) == true ? "multi" : "single", options: choices))
            texts.append(text)
        }
        let project = (json["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let session = (json["session_id"] as? String).flatMap { $0.isEmpty || $0.utf8.count > 512 ? nil : $0 }
        let form = QuestionForm(client: .claude, capabilities: .init(custom: true, multiple: true, notes: false),
                                questions: items, project: AgentEvent.clean(project, limit: 100),
                                session: session, source: source)
        guard let checked = try? form.validated(),
              let encoded = try? JSONEncoder().encode(checked), encoded.count <= QuestionForm.maxBytes else { return nil }
        return Request(form: checked, toolInput: toolInput, texts: texts)
    }

    /// `answers` keyed by question text: chosen labels joined with ", ", a custom answer as text.
    public static func answers(for request: Request, response: QuestionResponse) -> [String: String]? {
        guard request.form.problem(with: response) == nil else { return nil }
        var result = [String: String]()
        for (item, text) in zip(request.form.questions, request.texts) {
            guard let answer = response.answers[item.id] else { return nil }
            let chosen = Set(answer.values ?? [])
            var parts = item.options.filter { chosen.contains($0.value) }.map(\.label)
            let custom = answer.customText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !custom.isEmpty { parts.append(custom) }
            result[text] = parts.joined(separator: ", ")
        }
        return result
    }

    public static func output(for request: Request, response: QuestionResponse) -> String? {
        guard let answers = answers(for: request, response: response) else { return nil }
        var updated = request.toolInput
        updated["answers"] = answers
        let output: [String: Any] = ["hookSpecificOutput": [
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "permissionDecisionReason": "Answered in Splash Finish",
            "updatedInput": updated
        ]]
        guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

public extension QuestionTransport {
    /// Ends the wait when the hook's parent goes away (Claude Code ended the call)
    /// or on SIGTERM, SIGINT or SIGHUP. Keep the returned sources alive.
    func stopWhenCallerEnds() -> [DispatchSourceSignal] {
        let parent = getppid()
        shouldStop = { getppid() != parent }
        return [SIGTERM, SIGINT, SIGHUP].map { signalNumber in
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
            source.setEventHandler { [weak self] in self?.cancel() }
            source.resume()
            return source
        }
    }
}
