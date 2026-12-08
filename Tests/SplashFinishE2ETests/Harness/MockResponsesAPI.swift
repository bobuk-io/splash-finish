import Foundation

/// The OpenAI Responses API for Codex, on a `MockModelServer`.
///
/// It registers `POST /v1/responses` and answers every request with a server-sent event stream
/// (`response.created`, one `response.output_item.done`, `response.completed`), as Codex reads it
/// for a provider with `wire_api = "responses"`. For each request:
///
/// - a turn of a scenario added with `ask` whose request offers `request_user_input_async` and
///   whose input does not hold that call yet gets the call: a `function_call` with the
///   scenario's call id and `{"questions": …}` (in the tool's namespace, when it has one);
/// - every other request gets a short assistant message: the turn after the call, the turn of a
///   queued answer, and Codex's side requests (thread titles), which are not turns of the
///   conversation (`x-codex-turn-metadata` `thread_source` other than `user`).
///
/// Codex sends the whole conversation in every request (`store: false`), so the last user
/// message of a request is what started its turn; `envelopes(scenario:)` reads the
/// `<send_user_message_question_reply>` ones.
final class MockResponsesAPI: @unchecked Sendable {
    static let toolName = "request_user_input_async"
    /// What the mock says when it has nothing to ask.
    static let doneText = "Thanks, noted."
    static let replyStart = "<send_user_message_question_reply>"
    static let replyEnd = "</send_user_message_question_reply>"

    struct Ask {
        let callID: String
        let questions: [[String: Any]]
    }

    /// One reply envelope that reached the mock as the last user message of a turn.
    struct Envelope {
        let requestNumber: Int
        let conversation: String?
        /// The envelope's entries: `answer`, `question`, `questionItemId`.
        let entries: [[String: Any]]
        let text: String
    }

    let server: MockModelServer
    private let lock = NSLock()
    private var asks = [String: Ask]()

    init(server: MockModelServer) {
        self.server = server
        server.route("POST", "/v1/responses") { [weak self] request, response in
            guard let self else { return response.text("gone", status: 500) }
            self.answer(request, response)
        }
    }

    /// The turn whose first user message names `marker` gets one `request_user_input_async` call
    /// with `questions` (each `{"title": …, "options": [...]}`) and the call id `callID`.
    func ask(marker: String, callID: String, questions: [[String: Any]]) {
        server.addScenario(marker)
        lock.lock(); asks[marker] = Ask(callID: callID, questions: questions); lock.unlock()
    }

    // MARK: Reading requests

    /// The `/v1/responses` requests of a scenario, turns and side requests alike.
    func requests(scenario: String) -> [MockRequest] {
        server.requests(scenario: scenario).filter { $0.path == "/v1/responses" }
    }

    /// The requests of a scenario that are turns of its conversation (no title requests).
    func turns(scenario: String) -> [MockRequest] { requests(scenario: scenario).filter(Self.isTurn) }

    /// Reply envelopes that started a turn of the scenario, in arrival order.
    func envelopes(scenario: String) -> [Envelope] {
        turns(scenario: scenario).compactMap { request in
            guard let text = Self.lastUserMessage(request), let entries = Self.envelopeEntries(text) else { return nil }
            return Envelope(requestNumber: request.number, conversation: Self.conversation(request), entries: entries, text: text)
        }
    }

    /// The Codex thread a request belongs to: `client_metadata.thread_id`, else `prompt_cache_key`.
    static func conversation(_ request: MockRequest) -> String? {
        if let metadata = request.json?["client_metadata"] as? [String: Any], let thread = metadata["thread_id"] as? String {
            return thread
        }
        return request.json?["prompt_cache_key"] as? String
    }

    /// False for Codex's side requests: their turn metadata names another `thread_source` (e.g. `thread_title`).
    static func isTurn(_ request: MockRequest) -> Bool {
        guard let header = request.headers["x-codex-turn-metadata"],
              let metadata = (try? JSONSerialization.jsonObject(with: Data(header.utf8))) as? [String: Any],
              let source = metadata["thread_source"] as? String else { return true }
        return source == "user"
    }

    /// The text of the last `input` item that is a user message.
    static func lastUserMessage(_ request: MockRequest) -> String? {
        let input = request.json?["input"] as? [[String: Any]] ?? []
        guard let item = input.last(where: { $0["role"] as? String == "user" && ($0["type"] as? String ?? "message") == "message" }) else {
            return nil
        }
        if let text = item["content"] as? String { return text }
        return (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// The entries of a `<send_user_message_question_reply>` envelope (one object or an array).
    static func envelopeEntries(_ text: String) -> [[String: Any]]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(replyStart), trimmed.hasSuffix(replyEnd) else { return nil }
        let body = String(trimmed.dropFirst(replyStart.count).dropLast(replyEnd.count))
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed]) else { return nil }
        if let object = json as? [String: Any] { return [object] }
        return json as? [[String: Any]]
    }

    /// The namespace of the `request_user_input_async` tool the request offers: `.some(nil)` for a
    /// top-level tool, `.some(name)` inside a namespace, nil when the request does not offer it.
    /// Codex lists its tools in `tools` or in an `additional_tools` input item.
    static func questionToolNamespace(_ json: [String: Any]) -> String?? {
        var lists = [json["tools"] as? [[String: Any]] ?? []]
        for item in json["input"] as? [[String: Any]] ?? [] where item["type"] as? String == "additional_tools" {
            lists.append(item["tools"] as? [[String: Any]] ?? [])
        }
        for tools in lists {
            for tool in tools {
                if tool["type"] as? String == "namespace" {
                    let children = tool["tools"] as? [[String: Any]] ?? []
                    if children.contains(where: { $0["name"] as? String == toolName }) { return .some(tool["name"] as? String) }
                } else if tool["name"] as? String == toolName {
                    return .some(nil)
                }
            }
        }
        return nil
    }

    /// True when the request's input already holds the call or its output.
    static func holdsCall(_ json: [String: Any], callID: String) -> Bool {
        (json["input"] as? [[String: Any]] ?? []).contains {
            ["function_call", "function_call_output"].contains($0["type"] as? String ?? "") && $0["call_id"] as? String == callID
        }
    }

    // MARK: Answers

    private func answer(_ request: MockRequest, _ response: MockResponse) {
        let json = request.json ?? [:]
        lock.lock(); let ask = request.scenario.flatMap { asks[$0] }; lock.unlock()
        let id = "resp_sfe2e_\(request.number)"
        let item: [String: Any]
        if let ask, Self.isTurn(request), !Self.holdsCall(json, callID: ask.callID),
           let namespace = Self.questionToolNamespace(json) {
            let arguments = (try? JSONSerialization.data(withJSONObject: ["questions": ask.questions], options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            var call: [String: Any] = ["type": "function_call", "id": "fc_sfe2e_\(request.number)", "call_id": ask.callID,
                                       "name": Self.toolName, "arguments": arguments, "status": "completed"]
            if let namespace { call["namespace"] = namespace }
            item = call
        } else {
            item = ["type": "message", "role": "assistant", "id": "msg_sfe2e_\(request.number)", "status": "completed",
                    "content": [["type": "output_text", "text": Self.doneText, "annotations": [Any]()]]]
        }
        let usage: [String: Any] = ["input_tokens": 20, "input_tokens_details": NSNull(), "output_tokens": 10,
                                    "output_tokens_details": NSNull(), "total_tokens": 30]
        let events = response.events(headers: ["x-request-id": "req_sfe2e_\(request.number)"])
        events.send(event: "response.created", json: ["type": "response.created", "response": ["id": id]])
        events.send(event: "response.output_item.done", json: ["type": "response.output_item.done", "output_index": 0, "item": item])
        events.send(event: "response.completed", json: ["type": "response.completed", "response": ["id": id, "usage": usage]])
        events.finish()
    }
}
