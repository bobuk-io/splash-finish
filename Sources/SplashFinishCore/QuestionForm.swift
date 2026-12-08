import Foundation

/// Who asked a question shown in the shared question form.
public enum QuestionClient: Equatable, Sendable {
    case pi, claude, codex
    /// An MCP client that called `ask_choice`, with the name it reported.
    case mcp(String)

    /// Display name used for the inbox card and its header.
    public var displayName: String {
        switch self {
        case .pi: return "pi"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .mcp(let name):
            let cleaned = AgentEvent.clean(name, limit: 40)
            return cleaned.isEmpty ? "MCP" : cleaned
        }
    }
    /// The button that closes the card and leaves the question to the client.
    public var leaveLabel: String {
        switch self {
        case .pi: return "Answer in pi"
        case .claude: return "Answer in terminal"
        case .codex: return "Answer in Codex"
        case .mcp: return "Skip"
        }
    }
    public var leaveHelp: String {
        switch self {
        case .pi: return "Close this card and continue in the original pi dialog"
        case .claude: return "Close this card; Claude Code asks the question in the terminal"
        case .codex: return "Close this card and answer in Codex"
        case .mcp: return "Close this card without an answer"
        }
    }
    /// Whether leaving the card opens the terminal or app the question came from.
    /// pi keeps its earlier behavior (only Orca and Rex); an MCP "Skip" stays put.
    public var returnsToSource: Bool {
        switch self {
        case .claude, .codex: return true
        case .pi, .mcp: return false
        }
    }
    /// The tool or extension that delivered the form.
    public var via: String {
        switch self {
        case .pi: return "pi-agent-ask"
        case .claude: return "AskUserQuestion"
        case .codex: return "Codex question"
        case .mcp: return "ask_choice"
        }
    }
}

/// The question form every client sends over the question socket. pi's extension
/// predates `client` and `capabilities`, so a form without them is a pi form.
public struct QuestionForm: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Identifiable, Sendable {
        public var id: String { value }
        public var value: String
        public var label: String
        public var description: String?
        public var recommended: Bool?
        public init(value: String, label: String, description: String? = nil, recommended: Bool? = nil) {
            self.value = value; self.label = label; self.description = description; self.recommended = recommended
        }
    }
    public struct Item: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var label: String
        public var prompt: String
        public var context: String?
        /// "single" or "multi".
        public var type: String
        public var options: [Option]
        public var isMultiple: Bool { type == "multi" }
        public init(id: String, label: String, prompt: String, context: String? = nil, type: String, options: [Option]) {
            self.id = id; self.label = label; self.prompt = prompt; self.context = context; self.type = type; self.options = options
        }
    }
    /// What the client can take back. Missing values use the client's defaults.
    public struct Capabilities: Codable, Equatable, Sendable {
        public var custom: Bool?
        public var multiple: Bool?
        public var notes: Bool?
        public init(custom: Bool? = nil, multiple: Bool? = nil, notes: Bool? = nil) {
            self.custom = custom; self.multiple = multiple; self.notes = notes
        }
    }

    public var client: String?
    public var clientName: String?
    public var capabilities: Capabilities?
    public var title: String?
    public var questions: [Item]
    public var project: String
    public var session: String?
    public var orca: OrcaSource?
    public var rex: RexSource?
    /// Where the question came from, e.g. the terminal app, for "Answer in terminal".
    public var source: EventSource?
    /// A Codex `request_user_input_async` question: where an answer goes through `codex queue`.
    public var codex: CodexQuestionSource?

    public init(client: QuestionClient, capabilities: Capabilities? = nil, title: String? = nil, questions: [Item],
                project: String, session: String? = nil, source: EventSource? = nil) {
        switch client {
        case .pi: self.client = "pi"
        case .claude: self.client = "claude"
        case .codex: self.client = "codex"
        case .mcp(let name): self.client = "mcp"; self.clientName = name
        }
        self.capabilities = capabilities; self.title = title; self.questions = questions
        self.project = project; self.session = session; self.source = source
    }

    public var kind: QuestionClient {
        switch client {
        case nil, "pi": return .pi
        case "claude": return .claude
        case "codex": return .codex
        default: return .mcp(clientName ?? "")
        }
    }
    /// The card header: "<CLIENT> / <PROJECT>".
    public var header: String {
        let client = kind.displayName.uppercased()
        return project.isEmpty ? client : "\(client) / \(project.uppercased())"
    }
    public var allowsCustomAnswer: Bool { capabilities?.custom ?? true }
    public var allowsMultipleChoice: Bool { capabilities?.multiple ?? true }
    /// Note fields are a pi-agent-ask feature; other clients have nowhere to put them.
    public var showsNotes: Bool { kind == .pi && (capabilities?.notes ?? true) }
    /// A Codex question without a `codex` path to answer through: shown, never submitted.
    public var isReadOnly: Bool { kind == .codex && codex?.codexPath == nil }
    /// The source used for the inbox card and for returning to the client.
    public var eventSource: EventSource? {
        source ?? rex.map { EventSource(bundleID: RexSource.bundleID, rex: $0) }
            ?? orca.map { EventSource(bundleID: OrcaSource.bundleID, orca: $0) }
    }

    public static let maxBytes = 131_072

    public func validated() throws -> Self {
        guard !questions.isEmpty, questions.count <= 20,
              Set(questions.map(\.id)).count == questions.count else { throw EventError.invalid("Invalid question list") }
        for item in questions {
            guard !item.id.isEmpty, item.id.utf8.count <= 512, item.type == "single" || item.type == "multi",
                  item.type == "single" || allowsMultipleChoice,
                  // Codex questions may be free text only.
                  !item.options.isEmpty || (kind == .codex && allowsCustomAnswer), item.options.count <= 30,
                  Set(item.options.map(\.value)).count == item.options.count,
                  item.options.allSatisfy({ !$0.value.isEmpty && $0.value.utf8.count <= 512 }) else {
                throw EventError.invalid("Invalid question")
            }
        }
        if let clientName, clientName.utf8.count > 200 { throw EventError.invalid("Invalid client name") }
        if let codex {
            guard kind == .codex, !codex.session.isEmpty, codex.session.utf8.count <= 512, codex.item.utf8.count <= 512,
                  codex.index.map({ $0 >= 0 }) ?? true,
                  codex.codexPath.map({ $0.hasPrefix("/") && $0.utf8.count <= 1024 }) ?? true,
                  codex.codexHome.map({ $0.hasPrefix("/") && $0.utf8.count <= 1024 }) ?? true else {
                throw EventError.invalid("Invalid Codex question")
            }
        }
        if let orca { _ = try orca.validated() }
        if let rex { _ = try rex.validated() }
        if let url = source?.url, !AgentEvent.isSafeSourceURL(url) { throw EventError.invalid("Unsupported source URL scheme") }
        if let orca = source?.orca { _ = try orca.validated() }
        if let rex = source?.rex { _ = try rex.validated() }
        return self
    }

    /// Checks an answer against this form. Returns nil when it is valid, or a message for the card.
    public func problem(with response: QuestionResponse) -> String? {
        guard response.kind == "answer" else { return "Unknown response." }
        for item in questions {
            guard let answer = response.answers[item.id] else { return "Answer every question." }
            let values = answer.values ?? []
            guard Set(values).count == values.count,
                  values.allSatisfy({ value in item.options.contains { $0.value == value } }) else { return "Invalid choice." }
            let custom = answer.customText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !custom.isEmpty && !allowsCustomAnswer { return "This client does not take a custom answer." }
            if custom.utf8.count > 16000 { return "The answer is too long." }
            if !item.isMultiple && (values.count > 1 || (!values.isEmpty && !custom.isEmpty)) { return "Choose one answer." }
            if values.isEmpty && custom.isEmpty { return "Answer every question." }
        }
        guard Set(response.answers.keys).isSubset(of: Set(questions.map(\.id))) else { return "Unknown question." }
        return nil
    }
}

/// The answer the app sends back. Same encoding pi-agent-ask's extension validates.
public struct QuestionResponse: Codable, Equatable, Sendable {
    public struct Answer: Codable, Equatable, Sendable {
        public var values: [String]?
        public var customText: String?
        public var note: String?
        public var optionNotes: [String: String]?
        public init(values: [String], customText: String? = nil, note: String? = nil, optionNotes: [String: String]? = nil) {
            self.values = values; self.customText = customText; self.note = note; self.optionNotes = optionNotes
        }
    }
    public var kind: String
    public var answers: [String: Answer]
    public init(answers: [String: Answer]) { kind = "answer"; self.answers = answers }
}
