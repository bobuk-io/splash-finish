import Foundation

/// The Anthropic Messages API for Claude Code, on a `MockModelServer`.
///
/// It registers `POST /v1/messages` (server-sent events, or one JSON message when the request
/// does not stream) and `POST /v1/messages/count_tokens`. For each request:
///
/// - a request of a scenario added with `askUserQuestion` that offers the `AskUserQuestion`
///   tool and has not had the call yet gets the call: a `tool_use` with the scenario's questions;
/// - every other request gets a short text and `end_turn` — the turn after the answer, and
///   Claude Code's side requests (titles, summaries), which carry no tools.
///
/// `toolResults(scenario:)` reads the `tool_result` blocks that later requests send back.
final class MockMessagesAPI: @unchecked Sendable {
    static let toolName = "AskUserQuestion"
    /// What the mock says when it has nothing to ask.
    static let doneText = "Thanks, noted."

    struct ToolResult {
        let requestNumber: Int
        let toolUseID: String
        /// The text of the result: a string content or its text parts joined.
        let text: String
        let isError: Bool
    }

    let server: MockModelServer
    private let lock = NSLock()
    /// Scenario marker → the `questions` input of its call.
    private var asks = [String: [[String: Any]]]()

    init(server: MockModelServer) {
        self.server = server
        server.route("POST", "/v1/messages") { [weak self] request, response in
            guard let self else { return response.text("gone", status: 500) }
            self.answer(request, response)
        }
        server.route("POST", "/v1/messages/count_tokens") { _, response in
            response.json(["input_tokens": 12])
        }
    }

    /// The request whose first user message names `marker` gets one `AskUserQuestion` call with `questions`.
    /// Returns the call's `tool_use` id.
    @discardableResult
    func askUserQuestion(marker: String, questions: [[String: Any]]) -> String {
        server.addScenario(marker)
        lock.lock(); asks[marker] = questions; lock.unlock()
        return Self.toolUseID(marker)
    }

    /// `toolu_` and the marker's letters and digits: one call per scenario, so one stable id.
    static func toolUseID(_ marker: String) -> String {
        "toolu_" + String(marker.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// `tool_result` blocks of the scenario's requests, in arrival order, once per request that
    /// carries them (every later request repeats the history; only the first sighting counts).
    func toolResults(scenario: String) -> [ToolResult] {
        var seen = Set<String>()
        var results = [ToolResult]()
        for request in server.requests(scenario: scenario) where request.path == "/v1/messages" {
            for block in Self.blocks(request.json, role: "user", type: "tool_result") {
                guard let id = block["tool_use_id"] as? String, !seen.contains(id) else { continue }
                seen.insert(id)
                results.append(ToolResult(requestNumber: request.number, toolUseID: id, text: Self.text(of: block["content"]),
                                          isError: block["is_error"] as? Bool ?? false))
            }
        }
        return results
    }

    // MARK: Answers

    private func answer(_ request: MockRequest, _ response: MockResponse) {
        let json = request.json ?? [:]
        let model = json["model"] as? String ?? "mock-model"
        let stream = json["stream"] as? Bool ?? false
        let tools = (json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        lock.lock(); let questions = request.scenario.flatMap { asks[$0] }; lock.unlock()
        let called = Self.blocks(json, role: "assistant", type: "tool_use").contains { $0["name"] as? String == Self.toolName }
        let block: [String: Any]
        let stop: String
        if let marker = request.scenario, let questions, tools.contains(Self.toolName), !called {
            block = ["type": "tool_use", "id": Self.toolUseID(marker), "name": Self.toolName, "input": ["questions": questions]]
            stop = "tool_use"
        } else {
            block = ["type": "text", "text": Self.doneText]
            stop = "end_turn"
        }
        let id = "msg_sfe2e_\(request.number)"
        let usage: [String: Any] = ["input_tokens": 20, "output_tokens": 10, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0]
        guard stream else {
            response.json(["id": id, "type": "message", "role": "assistant", "model": model, "content": [block],
                           "stop_reason": stop, "stop_sequence": NSNull(), "usage": usage])
            return
        }
        let events = response.events(headers: ["request-id": "req_sfe2e_\(request.number)"])
        events.send(event: "message_start", json: ["type": "message_start", "message": [
            "id": id, "type": "message", "role": "assistant", "model": model, "content": [Any](),
            "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": usage]])
        if block["type"] as? String == "tool_use" {
            var start = block; start["input"] = [String: Any]()
            events.send(event: "content_block_start", json: ["type": "content_block_start", "index": 0, "content_block": start])
            let input = (try? JSONSerialization.data(withJSONObject: block["input"] ?? [:], options: [.sortedKeys])) ?? Data("{}".utf8)
            // In two parts, as the API streams partial JSON.
            let text = String(decoding: input, as: UTF8.self)
            let middle = text.index(text.startIndex, offsetBy: text.count / 2)
            for part in [String(text[..<middle]), String(text[middle...])] {
                events.send(event: "content_block_delta", json: ["type": "content_block_delta", "index": 0,
                                                                 "delta": ["type": "input_json_delta", "partial_json": part]])
            }
        } else {
            events.send(event: "content_block_start", json: ["type": "content_block_start", "index": 0,
                                                             "content_block": ["type": "text", "text": ""]])
            events.send(event: "content_block_delta", json: ["type": "content_block_delta", "index": 0,
                                                             "delta": ["type": "text_delta", "text": block["text"] ?? ""]])
        }
        events.send(event: "content_block_stop", json: ["type": "content_block_stop", "index": 0])
        events.send(event: "message_delta", json: ["type": "message_delta", "delta": ["stop_reason": stop, "stop_sequence": NSNull()],
                                                   "usage": ["output_tokens": 10]])
        events.send(event: "message_stop", json: ["type": "message_stop"])
        events.finish()
    }

    // MARK: Reading requests

    /// Content blocks of `type` in the messages of `role`.
    static func blocks(_ json: [String: Any]?, role: String, type: String) -> [[String: Any]] {
        let messages = json?["messages"] as? [[String: Any]] ?? []
        return messages.filter { $0["role"] as? String == role }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == type }
    }

    /// A tool result's content as text.
    static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}
