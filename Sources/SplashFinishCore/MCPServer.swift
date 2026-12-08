import Darwin
import Foundation

/// The Model Context Protocol server behind `splash-finish mcp` and the local HTTP endpoint.
///
/// It offers one tool, `ask_choice`: a question with choices shown as a Splash Finish card
/// over the question socket (`QuestionTransport`). Each call gets its own socket and card, and
/// calls run in parallel. The answer goes back in the same call, exactly once. A cancelled
/// call or a closed connection closes the card and sends nothing; a timeout or "Skip"
/// returns an error result. There is never a default answer.
public enum MCP {
    public static let latestProtocolVersion = "2025-06-18"
    /// Versions this server speaks; anything else is answered with the latest one.
    public static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let toolName = "ask_choice"
    public static let defaultTimeout: TimeInterval = 900
    public static let timeoutRange: ClosedRange<Int> = 30...86400
    public static let progressInterval: TimeInterval = 15
    public static let maxQuestionCharacters = 4000
    public static let maxOptions = 30
    public static let maxMessageBytes = 4_194_304

    public struct Configuration: @unchecked Sendable {
        /// How long a call waits for the person.
        public var timeout: TimeInterval
        /// How long the app has to connect after the link opens.
        public var connectTimeout: TimeInterval
        public var progressInterval: TimeInterval
        public var socketDirectory: URL
        /// Opens the app with the question id; false when it cannot be reached.
        public var launch: @Sendable (String) -> Bool
        public var environment: [String: String]
        public var version: String

        public init(timeout: TimeInterval = MCP.defaultTimeout, connectTimeout: TimeInterval = 5,
                    progressInterval: TimeInterval = MCP.progressInterval,
                    socketDirectory: URL = QuestionTransport.defaultDirectory,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    version: String = "0.0.0", launch: @escaping @Sendable (String) -> Bool) {
            self.timeout = timeout; self.connectTimeout = connectTimeout; self.progressInterval = progressInterval
            self.socketDirectory = socketDirectory; self.environment = environment; self.version = version
            self.launch = launch
        }
    }

    /// The `ask_choice` definition for `tools/list`. `outputSchema` exists from 2025-06-18 on.
    public static func tool(protocolVersion: String) -> [String: Any] {
        var tool: [String: Any] = [
            "name": toolName,
            "title": "Ask the person a question with choices",
            "description": """
                Ask the person at this Mac a question with choices in Splash Finish and wait for their answer. \
                Use it when you need a decision from the person. The result lists the chosen option labels \
                (and their own answer when allow_custom is true). When the person skips the question or does not \
                answer in time, the result is an error: do not assume an answer and do not ask again unless needed.
                """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "question": ["type": "string", "maxLength": maxQuestionCharacters,
                                 "description": "The question, in plain text."],
                    "options": ["type": "array", "minItems": 1, "maxItems": maxOptions,
                                "description": "The choices, each with a short unique label.",
                                "items": ["type": "object",
                                          "properties": ["label": ["type": "string", "description": "A short, unique label."],
                                                         "description": ["type": "string", "description": "Optional details."]],
                                          "required": ["label"]]],
                    "multiple": ["type": "boolean", "default": false,
                                 "description": "Let the person choose several options."],
                    "allow_custom": ["type": "boolean", "default": false,
                                     "description": "Let the person type their own answer."],
                    "client": ["type": "string", "description": "Who asks, shown on the card. Defaults to the MCP client's name."],
                    "project": ["type": "string", "description": "Optional project name shown on the card."]
                ] as [String: Any],
                "required": ["question", "options"]
            ] as [String: Any],
            "annotations": ["title": "Ask the person", "readOnlyHint": true, "openWorldHint": false]
        ]
        if protocolVersion >= "2025-06-18" {
            tool["outputSchema"] = [
                "type": "object",
                "properties": ["selected": ["type": "array", "items": ["type": "string"]],
                               "custom": ["type": "string"]] as [String: Any],
                "required": ["selected"]
            ] as [String: Any]
        }
        return tool
    }

    /// A checked `ask_choice` call.
    public struct Choice: Equatable, Sendable {
        public var question: String
        public var labels: [String]
        public var descriptions: [String?]
        public var multiple: Bool
        public var allowCustom: Bool
        public var client: String?
        public var project: String

        /// The arguments of a call, or a message for the model.
        public static func parse(_ arguments: Any?) -> Result<Choice, ChoiceError> {
            guard let arguments = arguments as? [String: Any] else { return .failure(.init("arguments must be an object")) }
            let known: Set<String> = ["question", "options", "multiple", "allow_custom", "client", "project"]
            if let unknown = arguments.keys.sorted().first(where: { !known.contains($0) }) {
                return .failure(.init("unknown argument \(unknown)"))
            }
            guard let question = arguments["question"] as? String,
                  !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.init("question must be a non-empty string"))
            }
            guard question.count <= maxQuestionCharacters else {
                return .failure(.init("question must be at most \(maxQuestionCharacters) characters"))
            }
            guard let options = arguments["options"] as? [Any], (1...maxOptions).contains(options.count) else {
                return .failure(.init("options must be a list of 1 to \(maxOptions) items"))
            }
            var labels = [String](), descriptions = [String?]()
            for option in options {
                guard let option = option as? [String: Any], let label = option["label"] as? String,
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, label.utf8.count <= 1000 else {
                    return .failure(.init("each option needs a non-empty label of at most 1000 bytes"))
                }
                guard !labels.contains(label) else { return .failure(.init("option labels must be unique")) }
                let description = option["description"]
                guard description == nil || description is NSNull
                        || (description as? String).map({ $0.utf8.count <= 4000 }) == true else {
                    return .failure(.init("an option description must be a string of at most 4000 bytes"))
                }
                labels.append(label)
                descriptions.append((description as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
            func flag(_ name: String) -> Bool?? {
                guard let value = arguments[name], !(value is NSNull) else { return .some(nil) }
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return .some(number.boolValue)
            }
            guard let multiple = flag("multiple"), let custom = flag("allow_custom") else {
                return .failure(.init("multiple and allow_custom must be true or false"))
            }
            func text(_ name: String, limit: Int) -> String?? {
                guard let value = arguments[name], !(value is NSNull) else { return .some(nil) }
                guard let string = value as? String, string.utf8.count <= limit else { return nil }
                return .some(string)
            }
            guard let client = text("client", limit: 200), let project = text("project", limit: 400) else {
                return .failure(.init("client and project must be short strings"))
            }
            return .success(Choice(question: question, labels: labels, descriptions: descriptions,
                                   multiple: multiple ?? false, allowCustom: custom ?? false,
                                   client: client.flatMap { $0.isEmpty ? nil : $0 },
                                   project: AgentEvent.clean(project ?? "", limit: 100)))
        }

        /// The card. Option values are their positions, so labels need no escaping.
        public func form(clientName: String) -> QuestionForm {
            let options = labels.indices.map { QuestionForm.Option(value: String($0), label: labels[$0], description: descriptions[$0]) }
            return QuestionForm(client: .mcp(client ?? clientName),
                                capabilities: .init(custom: allowCustom, multiple: multiple, notes: false),
                                questions: [.init(id: "q", label: multiple ? "Choose any" : "Choose one", prompt: question,
                                                  type: multiple ? "multi" : "single", options: options)],
                                project: project)
        }

        /// The tool result for an accepted answer.
        public func result(for response: QuestionResponse) -> [String: Any] {
            let answer = response.answers["q"]
            let chosen = Set(answer?.values ?? [])
            let selected = labels.indices.filter { chosen.contains(String($0)) }.map { labels[$0] }
            let custom = answer?.customText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var structured: [String: Any] = ["selected": selected]
            if !custom.isEmpty { structured["custom"] = custom }
            // The text block carries the same JSON for clients without structuredContent.
            let text = (try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            return ["content": [["type": "text", "text": text]], "structuredContent": structured, "isError": false]
        }
    }

    public struct ChoiceError: Error, Equatable {
        public var message: String
        public init(_ message: String) { self.message = message }
    }

    public static func errorResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": true]
    }

    /// One JSON-RPC message on one line, without escaped slashes.
    public static func encode(_ message: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]))
            ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#.utf8)
    }
    public static func errorResponse(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    /// A key for a JSON-RPC id: strings and numbers never collide.
    static func key(for id: Any?) -> String? {
        switch id {
        case let string as String: return "s:" + string
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): return "n:" + number.stringValue
        default: return nil
        }
    }
}

/// The state of one MCP connection: a stdio process or one HTTP session.
public final class MCPSession: @unchecked Sendable {
    public typealias Send = @Sendable ([String: Any]) -> Void

    private final class Call {
        let transport: QuestionTransport
        var timer: DispatchSourceTimer?
        var progress = 0
        init(transport: QuestionTransport) { self.transport = transport }
    }

    public let configuration: MCP.Configuration
    private let lock = NSLock()
    private var calls = [String: Call]()
    private var closed = false
    private let running = DispatchGroup()
    public private(set) var protocolVersion = MCP.latestProtocolVersion
    public private(set) var clientName = "MCP"

    public init(configuration: MCP.Configuration) { self.configuration = configuration }

    /// Calls still waiting for the person.
    public var pendingCalls: Int { lock.lock(); defer { lock.unlock() }; return calls.count }

    /// Handles one message. `respond` gets the one response of a request (never for
    /// notifications or cancelled calls); `notify` gets progress notifications of that request.
    public func handle(_ message: Any, respond: @escaping Send, notify: @escaping Send = { _ in }) {
        guard let message = message as? [String: Any] else {
            respond(MCP.errorResponse(id: nil, code: -32600, message: "Invalid Request: batches are not supported"))
            return
        }
        let id = message["id"]
        guard let method = message["method"] as? String else { return } // A response to us: we send no requests.
        let isRequest = id != nil && !(id is NSNull)
        if !isRequest {
            if method == "notifications/cancelled", let params = message["params"] as? [String: Any],
               let key = MCP.key(for: params["requestId"]) {
                cancel(key)
            }
            return
        }
        guard MCP.key(for: id) != nil, message["jsonrpc"] as? String == "2.0" else {
            respond(MCP.errorResponse(id: id, code: -32600, message: "Invalid Request"))
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        func reply(_ result: [String: Any]) { respond(["jsonrpc": "2.0", "id": id!, "result": result]) }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = MCP.protocolVersions.contains(requested) ? requested : MCP.latestProtocolVersion
            let name = ((params["clientInfo"] as? [String: Any])?["title"] as? String)
                ?? ((params["clientInfo"] as? [String: Any])?["name"] as? String) ?? ""
            lock.lock()
            protocolVersion = version
            if !name.isEmpty { clientName = String(name.prefix(200)) }
            lock.unlock()
            reply(["protocolVersion": version,
                   "capabilities": ["tools": ["listChanged": false]],
                   "serverInfo": ["name": "splash-finish", "title": "Splash Finish", "version": configuration.version],
                   "instructions": "Use ask_choice to ask the person a question with choices; the answer comes back in the result."])
        case "ping":
            reply([:])
        case "tools/list":
            lock.lock(); let version = protocolVersion; lock.unlock()
            reply(["tools": [MCP.tool(protocolVersion: version)]])
        case "tools/call":
            guard params["name"] as? String == MCP.toolName else {
                respond(MCP.errorResponse(id: id, code: -32602, message: "Unknown tool: \(params["name"] as? String ?? "")"))
                return
            }
            startCall(id: id!, params: params, respond: respond, notify: notify)
        default:
            respond(MCP.errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func startCall(id: Any, params: [String: Any], respond: @escaping Send, notify: @escaping Send) {
        let key = MCP.key(for: id)!
        func reply(_ result: [String: Any]) { respond(["jsonrpc": "2.0", "id": id, "result": result]) }
        guard configuration.environment["SPLASH_FINISH_DISABLED"] != "1" else {
            reply(MCP.errorResult("Splash Finish questions are turned off for this process (SPLASH_FINISH_DISABLED=1). Ask the person another way."))
            return
        }
        let choice: MCP.Choice
        switch MCP.Choice.parse(params["arguments"]) {
        case .success(let value): choice = value
        case .failure(let error): reply(MCP.errorResult("Invalid ask_choice arguments: \(error.message)")); return
        }
        lock.lock()
        guard !closed else { lock.unlock(); return }
        guard calls[key] == nil else {
            lock.unlock()
            respond(MCP.errorResponse(id: id, code: -32600, message: "A call with this id is already running"))
            return
        }
        let form = choice.form(clientName: clientName)
        let transport = QuestionTransport(directory: configuration.socketDirectory, connectTimeout: configuration.connectTimeout,
                                          answerTimeout: configuration.timeout, launch: configuration.launch)
        let call = Call(transport: transport)
        calls[key] = call
        if let token = (params["_meta"] as? [String: Any])?["progressToken"],
           token is String || (token as? NSNumber).map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) == true {
            let timer = DispatchSource.makeTimerSource(queue: .global())
            let interval = configuration.progressInterval
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self, weak call] in
                guard let self, let call else { return }
                // Under the lock, so no progress follows the response.
                self.lock.lock(); defer { self.lock.unlock() }
                guard self.calls[key] === call else { return }
                call.progress += 1
                var progress: [String: Any] = ["progressToken": token, "progress": call.progress]
                // `message` exists from 2025-03-26 on.
                if self.protocolVersion >= "2025-03-26" { progress["message"] = "Waiting for an answer in Splash Finish" }
                notify(["jsonrpc": "2.0", "method": "notifications/progress", "params": progress])
            }
            call.timer = timer
            timer.resume()
        }
        running.enter()
        lock.unlock()

        let timeout = Int(configuration.timeout)
        let thread = Thread { [weak self] in
            let outcome = transport.ask(form)
            defer { self?.running.leave() }
            guard let self else { return }
            self.lock.lock()
            guard self.calls[key] === call else { self.lock.unlock(); return } // Cancelled: no answer.
            self.calls.removeValue(forKey: key)
            call.timer?.cancel()
            let result: [String: Any]?
            switch outcome {
            case .answered(let response): result = choice.result(for: response)
            case .declined: result = MCP.errorResult("skipped: the person closed the question without an answer. Do not assume an answer.")
            case .timedOut: result = MCP.errorResult("no answer: the person did not answer within \(timeout) seconds. Do not assume an answer.")
            case .unavailable: result = MCP.errorResult("no answer: Splash Finish could not show the question. Open Splash Finish.app and try again, or ask the person another way.")
            case .cancelled: result = nil
            }
            // Sent while holding the lock: a late progress notification cannot follow it.
            if let result { respond(["jsonrpc": "2.0", "id": id, "result": result]) }
            self.lock.unlock()
        }
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// The client cancelled the call: the card goes away and no answer is sent.
    private func cancel(_ key: String) {
        lock.lock()
        let call = calls.removeValue(forKey: key)
        lock.unlock()
        call?.timer?.cancel()
        call?.transport.cancel()
    }

    /// Cancels one request by its JSON-RPC id, as `notifications/cancelled` does.
    public func cancel(requestID: Any?) {
        if let key = MCP.key(for: requestID) { cancel(key) }
    }

    /// The connection is gone: every card goes away, no answer is sent, and new calls are refused.
    /// Waits up to `wait` seconds for the cards to close.
    public func close(wait: TimeInterval = 3) {
        lock.lock()
        closed = true
        let open = calls.values
        calls.removeAll()
        lock.unlock()
        for call in open { call.timer?.cancel(); call.transport.cancel() }
        _ = running.wait(timeout: .now() + wait)
    }
}

/// `splash-finish mcp`: newline-delimited JSON-RPC on stdin and stdout.
/// stdout carries only protocol messages; diagnostics go to `log` (stderr).
public final class MCPStdioServer: @unchecked Sendable {
    public let session: MCPSession
    private let input: Int32
    private let output: Int32
    private let writeLock = NSLock()
    private let log: @Sendable (String) -> Void

    public init(configuration: MCP.Configuration, input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        session = MCPSession(configuration: configuration)
        self.input = input; self.output = output; self.log = log
    }

    private func write(_ message: [String: Any]) {
        let data = MCP.encode(message) + Data([10])
        writeLock.lock(); defer { writeLock.unlock() }
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(output, pointer, left)
                if written < 0 { if errno == EINTR { continue }; return }
                left -= written; pointer = pointer.advanced(by: written)
            }
        }
    }

    /// Reads until stdin closes, then closes every open card. Input keeps being read while calls wait.
    public func run() {
        let send: MCPSession.Send = { [weak self] in self?.write($0) }
        var buffer = Data()
        var skipping = false
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(input, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                if skipping { skipping = false; continue }
                handle(line, send: send)
            }
            if buffer.count > MCP.maxMessageBytes {
                log("Splash Finish MCP: dropped a message over \(MCP.maxMessageBytes) bytes")
                write(MCP.errorResponse(id: nil, code: -32700, message: "Parse error: message too large"))
                buffer.removeAll(); skipping = true
            }
        }
        if !skipping, !buffer.isEmpty { handle(buffer, send: send) }
        session.close()
    }

    private func handle(_ line: Data, send: @escaping MCPSession.Send) {
        let trimmed = line.last == 13 ? line.dropLast() : line
        guard !trimmed.allSatisfy({ $0 == 32 || $0 == 9 }) else { return }
        guard let message = try? JSONSerialization.jsonObject(with: trimmed) else {
            log("Splash Finish MCP: could not parse a message")
            write(MCP.errorResponse(id: nil, code: -32700, message: "Parse error"))
            return
        }
        session.handle(message, respond: send, notify: send)
    }
}
