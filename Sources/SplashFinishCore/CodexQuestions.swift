import BobukCore
import CryptoKit
import Foundation

/// One question of a Codex `request_user_input_async` call.
///
/// Codex shows each question with the id `["request_user_input_async","<tool call>",<index>]`
/// (JSON, as `serde_json::to_string` writes it) and takes an answer for exactly that question
/// from a user message holding the `<send_user_message_question_reply>` envelope. See
/// docs/codex-questions.md.
public struct CodexQuestion: Codable, Equatable, Sendable {
    public var session: String
    /// The `tool_use_id` of the call, which is also the id of the Codex message that shows it.
    public var item: String
    public var index: Int
    public var title: String
    /// Suggested answers. Empty for a free-text question; free text is always allowed.
    public var options: [String]

    public init(session: String, item: String, index: Int, title: String, options: [String] = []) {
        self.session = session; self.item = item; self.index = index; self.title = title; self.options = options
    }

    public var questionItemID: String { CodexQuestions.questionItemID(item: item, index: index) }
}

/// What a Codex question card needs besides the form: where to send the answer.
public struct CodexQuestionSource: Codable, Equatable, Sendable {
    /// The Codex session (thread) id.
    public var session: String
    /// The `tool_use_id` of the `request_user_input_async` call.
    public var item: String
    /// The question index of the card; nil while the form still holds every question of the call.
    public var index: Int?
    /// The absolute path of `codex` in the hook's environment. Without it the card is read-only.
    public var codexPath: String?
    /// `CODEX_HOME` of the hook's environment, when it was set.
    public var codexHome: String?

    public init(session: String, item: String, index: Int? = nil, codexPath: String? = nil, codexHome: String? = nil) {
        self.session = session; self.item = item; self.index = index; self.codexPath = codexPath; self.codexHome = codexHome
    }
}

public enum CodexQuestions {
    public static let toolName = "request_user_input_async"
    public static let replyStart = "<send_user_message_question_reply>"
    public static let replyEnd = "</send_user_message_question_reply>"
    /// Codex drops the envelope for longer ids and bounds the quoted question to this size.
    public static let maxIDBytes = 512
    public static let maxQuestions = 20
    public static let maxOptions = 30

    /// Every question of an accepted PostToolUse `request_user_input_async` payload, in order.
    /// Nil for any other payload.
    public static func parse(postToolUse json: [String: Any]) -> [CodexQuestion]? {
        guard json["hook_event_name"] as? String == "PostToolUse", json["tool_name"] as? String == toolName,
              let session = json["session_id"] as? String, !session.isEmpty else { return nil }
        let response = (json["tool_response"] as? [String: Any]) ?? (json["tool_response"] as? String).flatMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        guard response?["accepted"] as? Bool == true else { return nil }
        let input = (json["tool_input"] as? [String: Any]) ?? (json["tool_input"] as? String).flatMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        let item = json["tool_use_id"] as? String ?? ""
        let raw = input?["questions"] as? [Any] ?? []
        var questions = [CodexQuestion]()
        for (index, value) in raw.prefix(maxQuestions).enumerated() {
            guard let object = value as? [String: Any], let title = object["title"] as? String,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let options = (object["options"] as? [Any] ?? []).compactMap { $0 as? String }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 512 }
            questions.append(CodexQuestion(session: session, item: item, index: index, title: title,
                                           options: Array(options.prefix(maxOptions))))
        }
        return questions
    }

    /// `["request_user_input_async","<item>",<index>]` exactly as Codex writes it.
    public static func questionItemID(item: String, index: Int) -> String {
        "[\(jsonString(toolName)),\(jsonString(item)),\(index)]"
    }

    /// A JSON string literal with serde_json's escaping (no escaped slashes).
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// The message `codex queue` sends: Codex's own reply envelope with one entry per answer.
    public static func replyEnvelope(_ replies: [(question: CodexQuestion, answer: String)]) -> String {
        let entries = replies.map { reply -> String in
            // Codex bounds the quoted question to 512 bytes on one line.
            var title = reply.question.title.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            while title.utf8.count > maxIDBytes { title.removeLast() }
            return "{\"answer\":\(jsonString(reply.answer)),\"question\":\(jsonString(title)),\"questionItemId\":\(jsonString(reply.question.questionItemID))}"
        }
        return "\(replyStart)\n[\(entries.joined(separator: ","))]\n\(replyEnd)"
    }

    /// The question ids a prompt answers, when the prompt is a reply envelope (optionally after
    /// Codex's IDE context prefix). Nil for an ordinary prompt.
    public static func answeredIDs(prompt: String) -> [String]? {
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("# Context from my IDE setup:\n") {
            guard let range = text.range(of: "\n## My request for Codex:\n", options: .backwards) else { return nil }
            text = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix(replyStart), text.hasSuffix(replyEnd), text.utf8.count <= 1_048_576 else { return nil }
        let body = String(text.dropFirst(replyStart.count).dropLast(replyEnd.count))
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed]) else { return nil }
        let entries: [Any] = (json as? [Any]) ?? [json]
        let ids = entries.compactMap { ($0 as? [String: Any])?["questionItemId"] as? String }
        guard !ids.isEmpty, ids.count == entries.count else { return nil }
        return Array(ids.prefix(maxQuestions))
    }

    /// The form the `hook codex` process sends over the question socket: every question of the call.
    public static func form(_ questions: [CodexQuestion], project: String, source: EventSource?,
                            codexPath: String?, codexHome: String?) -> QuestionForm? {
        let usable = questions.filter { $0.questionItemID.utf8.count <= maxIDBytes }
        guard let first = usable.first else { return nil }
        let items = usable.map { question in
            QuestionForm.Item(id: question.questionItemID, label: "Question \(question.index + 1)",
                              prompt: question.title, type: "single",
                              options: question.options.enumerated().map { .init(value: String($0.offset), label: $0.element) })
        }
        var form = QuestionForm(client: .codex, capabilities: .init(custom: true, multiple: false, notes: false),
                                questions: items, project: project, session: first.session, source: source)
        form.codex = CodexQuestionSource(session: first.session, item: first.item, codexPath: codexPath, codexHome: codexHome)
        return form
    }

    /// One card per question, so an answer in Codex closes only its own card.
    public static func cards(from form: QuestionForm) -> [(id: String, form: QuestionForm)] {
        guard form.kind == .codex, let codex = form.codex else { return [] }
        return form.questions.compactMap { item in
            guard let index = index(of: item.id, item: codex.item) else { return nil }
            var card = form
            card.questions = [item]
            card.codex?.index = index
            return (cardID(session: codex.session, questionItemID: item.id), card)
        }
    }

    /// The question index inside an id of this call, or nil for an id of another call.
    static func index(of questionItemID: String, item: String) -> Int? {
        guard let array = try? JSONSerialization.jsonObject(with: Data(questionItemID.utf8)) as? [Any], array.count == 3,
              array[0] as? String == toolName, array[1] as? String == item,
              let number = array[2] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue), number.intValue >= 0 else { return nil }
        return number.intValue
    }

    /// A stable card id, so a hook that runs twice cannot show the same question twice.
    public static func cardID(session: String, questionItemID: String) -> String {
        let digest = SHA256.hash(data: Data("codex\n\(session)\n\(questionItemID)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The answer of a one-question card: the chosen option's text or the person's own text.
    public static func reply(card: QuestionForm, response: QuestionResponse) -> (question: CodexQuestion, answer: String)? {
        guard let codex = card.codex, let index = codex.index, card.questions.count == 1, let item = card.questions.first,
              card.problem(with: response) == nil, let answer = response.answers[item.id] else { return nil }
        let custom = answer.customText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = custom.isEmpty ? (answer.values?.first.flatMap { value in item.options.first { $0.value == value }?.label } ?? "") : custom
        guard !text.isEmpty else { return nil }
        return (CodexQuestion(session: codex.session, item: codex.item, index: index, title: item.prompt,
                              options: item.options.map(\.label)), text)
    }

    /// The first executable `codex` on PATH, as an absolute path.
    public static func locateCodex(environment: [String: String]) -> String? {
        for folder in (environment["PATH"] ?? "").split(separator: ":") where folder.hasPrefix("/") {
            let path = URL(fileURLWithPath: String(folder)).appendingPathComponent("codex").path
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue,
               FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

/// Runs `codex queue --thread <session> --message <envelope>` once.
public enum CodexQueue {
    public static let timeLimit: TimeInterval = 60

    public static func request(codexPath: String, session: String, message: String, codexHome: String?,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> ChildProcessRequest {
        // The app has no Homebrew PATH; a `codex` launcher may need `node` next to it.
        let folder = URL(fileURLWithPath: codexPath).deletingLastPathComponent().path
        var env = ["PATH": "\(folder):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { env[key] = environment[key] }
        if let codexHome, !codexHome.isEmpty { env["CODEX_HOME"] = codexHome }
        return ChildProcessRequest(executable: codexPath, arguments: ["queue", "--thread", session, "--message", message],
                                   environment: env, workingDirectory: environment["HOME"] ?? "/",
                                   timeLimit: timeLimit, outputLimit: 65536)
    }

    /// Nil on success, or the message the card shows.
    public static func problem(_ outcome: ChildProcessOutcome) -> String? {
        switch outcome.end {
        case .exited(0): return nil
        case .exited(let code):
            let text = MessageText.plain(outcome.stderrText.isEmpty ? outcome.stdoutText : outcome.stderrText, limit: 300)
            return text.isEmpty ? "codex queue failed (exit \(code))." : "codex queue failed: \(text)"
        case .timedOut: return "codex queue did not finish in \(Int(timeLimit)) seconds."
        case .cancelled: return "codex queue was cancelled."
        case .notStarted(let errno): return "Could not start codex (\(String(cString: strerror(errno))))."
        }
    }
}
