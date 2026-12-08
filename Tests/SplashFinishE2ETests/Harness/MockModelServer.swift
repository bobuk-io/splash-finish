import Darwin
import Foundation

/// One request to the mock model server, as logged.
struct MockRequest: @unchecked Sendable {
    /// 1, 2, 3… in arrival order.
    let number: Int
    let method: String
    /// The path without the query, e.g. `/v1/responses`.
    let path: String
    let query: String?
    /// Header names in lowercase.
    let headers: [String: String]
    let body: Data
    /// The body as a JSON object, when it is one.
    let json: [String: Any]?
    /// Text of the first user message that names a scenario, or of the first user message.
    let userText: String?
    /// The marker of the scenario this request belongs to.
    let scenario: String?
    /// True when no route answered it.
    var unknown: Bool = false

    var text: String { String(decoding: body, as: UTF8.self) }
}

/// The answer to one request. A handler calls exactly one of `send`, `text`, `json` or `events`.
final class MockResponse: @unchecked Sendable {
    fileprivate let fd: Int32
    fileprivate(set) var answered = false
    /// The connection stays open for the next request unless the client asked to close it.
    fileprivate var keepAlive: Bool

    fileprivate init(fd: Int32, keepAlive: Bool) { self.fd = fd; self.keepAlive = keepAlive }

    func send(status: Int, contentType: String, body: Data, headers: [String: String] = [:]) {
        guard !answered else { return }
        answered = true
        var head = "HTTP/1.1 \(status) \(MockModelServer.reason(status))\r\nContent-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        MockModelServer.write(fd, Data((head + "\r\n").utf8) + body)
    }
    func text(_ text: String, status: Int = 200) {
        send(status: status, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
    }
    func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        send(status: status, contentType: "application/json", body: body, headers: headers)
    }
    /// Starts a `text/event-stream` answer (chunked); finish it with `SSEWriter.finish()`.
    func events(status: Int = 200, headers: [String: String] = [:]) -> SSEWriter {
        precondition(!answered, "a response is sent once")
        answered = true
        var head = "HTTP/1.1 \(status) \(MockModelServer.reason(status))\r\nContent-Type: text/event-stream\r\n"
            + "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        MockModelServer.write(fd, Data((head + "\r\n").utf8))
        return SSEWriter(fd: fd)
    }
}

/// Server-sent events on one response, one chunk per event.
final class SSEWriter: @unchecked Sendable {
    private let fd: Int32
    private var finished = false
    fileprivate init(fd: Int32) { self.fd = fd }

    /// `event: <name>` (when given) and one `data:` line per line of `data`.
    func send(event: String? = nil, data: String) {
        var text = event.map { "event: \($0)\n" } ?? ""
        for line in data.split(separator: "\n", omittingEmptySubsequences: false) { text += "data: \(line)\n" }
        chunk(text + "\n")
    }
    /// `data` is a JSON object, sent on one line.
    func send(event: String? = nil, json: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        send(event: event, data: String(decoding: data, as: UTF8.self))
    }
    func comment(_ text: String) { chunk(": \(text)\n\n") }
    /// Ends the stream; the connection can carry the next request.
    func finish() {
        guard !finished else { return }
        finished = true
        MockModelServer.write(fd, Data("0\r\n\r\n".utf8))
    }
    private func chunk(_ text: String) {
        guard !finished else { return }
        let body = Data(text.utf8)
        MockModelServer.write(fd, Data(String(body.count, radix: 16).utf8) + Data("\r\n".utf8) + body + Data("\r\n".utf8))
    }
}

/// A model API on 127.0.0.1 for the end-to-end tests: HTTP/1.1, a free port, every request logged.
///
/// The core knows no model protocol. It
/// - matches each request to a scenario by a marker in the first user message (`addScenario`);
/// - answers `GET /v1/models` with `models`;
/// - hands every other request to the route registered for its method and path (`route`), whose
///   handler answers with `MockResponse` — JSON, text or server-sent events;
/// - answers anything else with a short text (404) and logs it as unknown.
///
/// Protocols live in their own files and only register routes: the OpenAI Responses protocol for
/// Codex, the Anthropic Messages protocol for Claude Code.
final class MockModelServer: @unchecked Sendable {
    typealias Handler = @Sendable (MockRequest, MockResponse) throws -> Void

    /// Model ids `/v1/models` lists.
    var models = ["mock-model"]
    private(set) var port: UInt16 = 0
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private let lock = NSLock()
    private var routes = [String: Handler]()
    private var markers = [String]()
    private var log = [MockRequest]()
    private var listener: Int32 = -1
    private var clients = Set<Int32>()
    private let logFile: URL?

    /// `logFile` gets one entry per request, body included, for reading after a failure.
    init(logFile: URL? = nil) { self.logFile = logFile }

    deinit { stop() }

    // MARK: Registration

    /// Registers the handler of `method path` (path without query, e.g. `/v1/messages`).
    func route(_ method: String = "POST", _ path: String, handler: @escaping Handler) {
        lock.lock(); routes[method.uppercased() + " " + path] = handler; lock.unlock()
    }
    /// Requests whose first user message contains `marker` belong to that scenario.
    func addScenario(_ marker: String) {
        lock.lock(); if !markers.contains(marker) { markers.append(marker) }; lock.unlock()
    }

    // MARK: Log

    var requests: [MockRequest] { lock.lock(); defer { lock.unlock() }; return log }
    func requests(scenario: String) -> [MockRequest] { requests.filter { $0.scenario == scenario } }
    var unknownRequests: [MockRequest] { requests.filter(\.unknown) }

    // MARK: Lifecycle

    /// Binds 127.0.0.1 on a free port and starts accepting.
    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw E2EError("socket failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 32) == 0 else { close(fd); throw E2EError("Could not listen on 127.0.0.1") }
        var actual = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        lock.lock(); listener = fd; port = UInt16(bigEndian: actual.sin_port); lock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.start()
    }

    /// Closes the listener and every open connection.
    func stop() {
        lock.lock()
        let fd = listener; listener = -1
        let open = clients; clients.removeAll()
        lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        for client in open { shutdown(client, SHUT_RDWR) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            guard listener >= 0 else { lock.unlock(); close(client); return }
            clients.insert(client)
            lock.unlock()
            let thread = Thread { [weak self] in
                self?.serve(client)
                self?.lock.lock(); self?.clients.remove(client); self?.lock.unlock()
                close(client)
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    // MARK: HTTP

    private func serve(_ fd: Int32) {
        var buffer = Data()
        while let (head, body, rest) = readRequest(fd, buffer: buffer) {
            buffer = rest
            let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            guard parts.count >= 2 else { return }
            var headers = [String: String]()
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let target = parts[1]
            let path = String(target.split(separator: "?", maxSplits: 1).first ?? "")
            let query = target.contains("?") ? String(target.split(separator: "?", maxSplits: 1)[1]) : nil
            let keepAlive = headers["connection"]?.lowercased() != "close"
            let response = MockResponse(fd: fd, keepAlive: keepAlive)
            handle(method: parts[0].uppercased(), path: path, query: query, headers: headers, body: body, response: response)
            if !response.answered { response.text("mock model server: the handler sent no answer", status: 500) }
            if !keepAlive { return }
        }
    }

    /// One request from `fd`: its head, its body (Content-Length or chunked) and what follows.
    private func readRequest(_ fd: Int32, buffer start: Data) -> (Data, Data, Data)? {
        var buffer = start
        let separator = Data("\r\n\r\n".utf8)
        var headEnd = buffer.range(of: separator)
        while headEnd == nil {
            guard buffer.count < 65536, fill(fd, &buffer) else { return nil }
            headEnd = buffer.range(of: separator)
        }
        guard let headEnd else { return nil }
        let head = Data(buffer[buffer.startIndex..<headEnd.lowerBound])
        var rest = Data(buffer[headEnd.upperBound...])
        let lower = String(decoding: head, as: UTF8.self).lowercased()
        if lower.contains("\r\ntransfer-encoding: chunked") {
            var body = Data()
            while true {
                var found = rest.range(of: Data("\r\n".utf8))
                while found == nil {
                    guard fill(fd, &rest) else { return nil }
                    found = rest.range(of: Data("\r\n".utf8))
                }
                guard let lineEnd = found else { return nil }
                let sizeText = String(decoding: rest[rest.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                guard let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) else { return nil }
                rest = Data(rest[lineEnd.upperBound...])
                while rest.count < size + 2 { guard fill(fd, &rest) else { return nil } }
                if size == 0 {
                    // Trailers are not used; skip to the blank line.
                    while rest.range(of: Data("\r\n".utf8)) == nil { guard fill(fd, &rest) else { return nil } }
                    let end = rest.range(of: Data("\r\n".utf8))!
                    return (head, body, Data(rest[end.upperBound...]))
                }
                body.append(rest[rest.startIndex..<(rest.startIndex + size)])
                rest = Data(rest[(rest.startIndex + size + 2)...])
            }
        }
        var length = 0
        for line in lower.components(separatedBy: "\r\n") where line.hasPrefix("content-length:") {
            length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        while rest.count < length { guard fill(fd, &rest) else { return nil } }
        let body = Data(rest.prefix(length))
        return (head, body, Data(rest.dropFirst(length)))
    }

    private func fill(_ fd: Int32, _ buffer: inout Data) -> Bool {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            buffer.append(contentsOf: chunk[0..<count])
            return true
        }
    }

    private func handle(method: String, path: String, query: String?, headers: [String: String], body: Data, response: MockResponse) {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        lock.lock()
        let known = markers
        let handler = routes[method + " " + path]
        let number = log.count + 1
        lock.unlock()
        let (userText, scenario) = Self.scenario(in: json, markers: known)
        var request = MockRequest(number: number, method: method, path: path, query: query, headers: headers, body: body,
                                  json: json, userText: userText, scenario: scenario)
        if handler == nil && !(method == "GET" && path == "/v1/models") { request.unknown = true }
        lock.lock(); log.append(request); lock.unlock()
        record(request)
        if let handler {
            do { try handler(request, response) }
            catch { if !response.answered { response.text("mock model server: \(error)", status: 500) } }
        } else if method == "GET" && path == "/v1/models" {
            response.json(modelList())
        } else {
            response.text("mock model server: unknown request \(method) \(path)", status: 404)
        }
    }

    /// One list readable as OpenAI (`data[].id`), Anthropic (`data[].type`, `has_more`) and Codex (`models`).
    private func modelList() -> [String: Any] {
        let entries: [[String: Any]] = models.map {
            ["id": $0, "object": "model", "type": "model", "display_name": $0, "created": 1_700_000_000,
             "created_at": "2025-01-01T00:00:00Z", "owned_by": "splash-finish-e2e"]
        }
        return ["object": "list", "data": entries, "has_more": false, "first_id": models.first ?? "",
                "last_id": models.last ?? "", "models": [Any]()]
    }

    private func record(_ request: MockRequest) {
        guard let logFile else { return }
        let entry = "#\(request.number) \(request.method) \(request.path)\(request.query.map { "?" + $0 } ?? "")"
            + " scenario=\(request.scenario ?? "-")\(request.unknown ? " UNKNOWN" : "") bytes=\(request.body.count)\n"
            + String(request.text.prefix(65536)) + "\n\n"
        lock.lock(); defer { lock.unlock() }
        if !FileManager.default.fileExists(atPath: logFile.path) { FileManager.default.createFile(atPath: logFile.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: logFile) else { return }
        handle.seekToEndOfFile(); handle.write(Data(entry.utf8)); try? handle.close()
    }

    // MARK: Scenarios

    /// The user messages of a request body, in order: `input` items (Responses) or `messages`
    /// (Messages, Chat Completions) with role `user`; string content or the `text` of its parts.
    static func userMessages(_ json: [String: Any]?) -> [String] {
        guard let json else { return [] }
        var items = [[String: Any]]()
        if let input = json["input"] as? [[String: Any]] { items = input }
        else if let input = json["input"] as? String { return [input] }
        else if let messages = json["messages"] as? [[String: Any]] { items = messages }
        return items.filter { $0["role"] as? String == "user" }.map { item in
            if let text = item["content"] as? String { return text }
            let parts = item["content"] as? [[String: Any]] ?? []
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
    }

    /// The first user message that contains a marker, and that marker (the earliest in the
    /// text); else the first user message and no scenario. Agents put their own context in
    /// user messages before the prompt, so the first message with a marker counts.
    static func scenario(in json: [String: Any]?, markers: [String]) -> (String?, String?) {
        let messages = userMessages(json)
        for message in messages {
            let found = markers.compactMap { marker in message.range(of: marker).map { ($0.lowerBound, marker) } }
            if let first = found.min(by: { $0.0 < $1.0 }) { return (message, first.1) }
        }
        return (messages.first, nil)
    }

    // MARK: Helpers

    static func write(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, pointer, left)
                if written < 0 { if errno == EINTR { continue }; return }
                left -= written; pointer = pointer.advanced(by: written)
            }
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}
