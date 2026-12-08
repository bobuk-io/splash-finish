import BobukCore
import Darwin
import Foundation

/// The token of the local MCP endpoint: 64 random hex characters, created once and kept at
/// mode 0600 in `Application Support/Splash Finish/mcp-token`. Never log it.
public enum MCPToken {
    public static let fileName = "mcp-token"

    public static func url(paths: AppPaths = .splashFinish()) -> URL { paths.file(fileName) }

    /// Reads the token, creating it on first use.
    public static func load(paths: AppPaths = .splashFinish()) throws -> String {
        let url = url(paths: paths)
        try SafeFile.check(url)
        if let token = try read(url) { return token }
        try SafeFile.prepareDirectory(url.deletingLastPathComponent())
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            // Another process created it first.
            if errno == EEXIST, let token = try read(url) { return token }
            throw EventError.invalid("Could not create the MCP token file")
        }
        defer { close(fd) }
        let data = Array((token + "\n").utf8)
        guard Darwin.write(fd, data, data.count) == data.count, fchmod(fd, 0o600) == 0 else {
            unlink(url.path)
            throw EventError.invalid("Could not write the MCP token file")
        }
        return token
    }

    private static func read(_ url: URL) throws -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw EventError.invalid("The MCP token file is not a regular file owned by you: \(url.path)")
        }
        if info.st_mode & 0o077 != 0 { chmod(url.path, 0o600) }
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else {
            throw EventError.invalid("The MCP token file is damaged; delete it to create a new token: \(url.path)")
        }
        return text
    }
}

/// The local Streamable HTTP endpoint of the MCP server, for clients that take a URL.
///
/// It listens on 127.0.0.1 only, serves one endpoint (`/mcp`), and requires
/// `Authorization: Bearer <token>` on every request; a missing or wrong token gets 401 and
/// shows no card. Requests with an `Origin` other than a loopback one get 403. A request
/// answers with JSON, or with an SSE stream for `tools/call` when the client accepts it.
/// When the request or its session drops, the call is cancelled: the card goes away and no
/// answer is sent. Every response closes its connection.
public final class MCPHTTPServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 47_821
    public static let path = "/mcp"
    /// A client's request timeout should exceed the server's question timeout.
    public static func recommendedClientTimeout(for timeout: TimeInterval) -> Int { Int(timeout) + 60 }
    static let maxHeaderBytes = 16_384
    static let maxConnections = 64

    public let configuration: MCP.Configuration
    private let token: [UInt8]
    private let lock = NSLock()
    /// Held for the whole of `start` and `stopListening`, so a start never overlaps a stop.
    private let lifecycle = NSLock()
    private var listener: Int32 = -1
    private var wake: [Int32] = [-1, -1]
    private var acceptStopped: DispatchSemaphore?
    private var sessions = [String: (session: MCPSession, used: Date)]()
    /// Waiting requests: their session id and the key of their JSON-RPC id.
    private var channels = [ObjectIdentifier: (session: String?, request: String?, channel: Channel)]()
    private var connections = 0
    public private(set) var port: UInt16 = 0

    public init(configuration: MCP.Configuration, token: String) {
        self.configuration = configuration
        self.token = Array(token.utf8)
    }

    public var url: String { "http://127.0.0.1:\(port)\(Self.path)" }
    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return listener >= 0 }

    /// Binds 127.0.0.1:`port` (0 picks a free port) and starts accepting.
    public func start(port requested: UInt16 = MCPHTTPServer.defaultPort) throws {
        lifecycle.lock(); defer { lifecycle.unlock() }
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EventError.invalid("Could not create a socket") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requested.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let reason = errno == EADDRINUSE ? "port \(requested) is in use" : String(cString: strerror(errno))
            close(fd)
            throw EventError.invalid("Could not start the MCP endpoint: \(reason)")
        }
        var actual = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { close(fd); throw EventError.invalid("Could not create a pipe") }
        let stopped = DispatchSemaphore(value: 0)
        listener = fd; wake = pipeFDs; acceptStopped = stopped; port = UInt16(bigEndian: actual.sin_port)
        // The loop holds the server strongly until `stopListening` ends it.
        let thread = Thread { self.acceptLoop(listener: fd, wake: pipeFDs[0], stopped: stopped) }
        thread.start()
    }

    /// Closes the listening socket and returns once it is closed, so the port is free for the
    /// next `start`. Fast: it does not wait for cards. Waiting requests and sessions stay until `stop`.
    public func stopListening() {
        lifecycle.lock(); defer { lifecycle.unlock() }
        lock.lock()
        let fd = listener, pipeFDs = wake, stopped = acceptStopped
        listener = -1; wake = [-1, -1]; acceptStopped = nil
        lock.unlock()
        guard fd >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(pipeFDs[1], &byte, 1)
        stopped?.wait() // The accept loop has closed the listener and the read end of the pipe.
        close(pipeFDs[1])
    }

    /// Stops listening, drops every request and session, and closes their cards.
    /// The port is free when it returns; it waits up to 3 seconds for each session's cards.
    public func stop() {
        stopListening()
        lock.lock()
        let open = sessions.values.map(\.session)
        sessions.removeAll()
        let waiting = channels.values.map(\.channel)
        lock.unlock()
        // A stateless call cancels its own session when its channel is aborted.
        waiting.forEach { $0.abort() }
        open.forEach { $0.close(wait: 3) }
    }

    private func acceptLoop(listener: Int32, wake: Int32, stopped: DispatchSemaphore) {
        defer { close(listener); close(wake); stopped.signal() }
        while true {
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
            let result = poll(&fds, 2, -1)
            if result < 0 { if errno == EINTR { continue }; return }
            if fds[1].revents != 0 { return }
            guard fds[0].revents != 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            let busy = connections >= Self.maxConnections
            if !busy { connections += 1 }
            lock.unlock()
            if busy {
                _ = Self.write(client, Self.response(status: 503, headers: [:], body: Data()))
                close(client); continue
            }
            let thread = Thread { [weak self] in
                defer { close(client) }
                self?.serve(client)
                self?.lock.lock(); self?.connections -= 1; self?.lock.unlock()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    // MARK: - Requests

    struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    /// Reads one request with a 10-second limit; nil when it is malformed or too slow.
    private func readRequest(_ fd: Int32) -> (Request?, Int) {
        let deadline = Date().addingTimeInterval(10)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        func fill() -> Bool {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(left * 1000)) > 0 else { return false }
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return false }
            buffer.append(contentsOf: chunk[0..<count]); return true
        }
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard buffer.count <= Self.maxHeaderBytes else { return (nil, 431) }
            guard fill() else { return (nil, 0) }
            headerEnd = buffer.range(of: separator)
        }
        let head = String(decoding: buffer[buffer.startIndex..<headerEnd!.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return (nil, 400) }
        var headers = [String: String]()
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return (nil, 400) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        var body = Data(buffer[headerEnd!.upperBound...])
        if headers["transfer-encoding"] != nil { return (nil, 411) }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return (nil, 400) }
        guard length <= MCP.maxMessageBytes else { return (nil, 413) }
        while body.count < length {
            let before = buffer.count
            guard fill() else { return (nil, 0) }
            body.append(buffer[before...])
        }
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return (Request(method: String(requestLine[0]), path: path, headers: headers, body: body.prefix(length)), 200)
    }

    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let components = URLComponents(string: origin), let scheme = components.scheme,
              ["http", "https"].contains(scheme.lowercased()), let host = components.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    private func authorized(_ request: Request) -> Bool {
        guard let value = request.header("authorization") else { return false }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        let given = Array(parts[1].trimmingCharacters(in: .whitespaces).utf8)
        // Constant time for a token of the right length.
        guard given.count == token.count else { return false }
        return zip(given, token).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func serve(_ fd: Int32) {
        let (parsed, status) = readRequest(fd)
        guard let request = parsed else {
            if status != 0 { _ = Self.write(fd, Self.response(status: status, headers: [:], body: Data())) }
            return
        }
        var cors = [String: String]()
        if let origin = request.header("origin") {
            guard Self.isLoopbackOrigin(origin) else {
                _ = Self.write(fd, Self.response(status: 403, headers: [:], body: Data("Forbidden origin\n".utf8)))
                return
            }
            cors = ["Access-Control-Allow-Origin": origin, "Vary": "Origin",
                    "Access-Control-Expose-Headers": "Mcp-Session-Id, MCP-Protocol-Version"]
        }
        // A browser preflight cannot carry the token; it shows no card and gets no data.
        if request.method == "OPTIONS", !cors.isEmpty, request.header("access-control-request-method") != nil {
            cors["Access-Control-Allow-Methods"] = "POST, DELETE, OPTIONS"
            cors["Access-Control-Allow-Headers"] = "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID"
            cors["Access-Control-Max-Age"] = "600"
            _ = Self.write(fd, Self.response(status: 204, headers: cors, body: Data()))
            return
        }
        guard authorized(request) else {
            var headers = cors; headers["WWW-Authenticate"] = "Bearer"
            _ = Self.write(fd, Self.response(status: 401, headers: headers, body: Data("Unauthorized\n".utf8)))
            return
        }
        guard request.path == Self.path else {
            _ = Self.write(fd, Self.response(status: 404, headers: cors, body: Data()))
            return
        }
        if let version = request.header("mcp-protocol-version"), !MCP.protocolVersions.contains(version) {
            _ = Self.write(fd, Self.response(status: 400, headers: cors, body: Data("Unsupported MCP-Protocol-Version\n".utf8)))
            return
        }
        switch request.method {
        case "POST": post(request, fd: fd, cors: cors)
        case "DELETE":
            guard let id = request.header("mcp-session-id"), endSession(id) else {
                _ = Self.write(fd, Self.response(status: 404, headers: cors, body: Data())); return
            }
            _ = Self.write(fd, Self.response(status: 204, headers: cors, body: Data()))
        default:
            var headers = cors; headers["Allow"] = "POST, DELETE"
            _ = Self.write(fd, Self.response(status: 405, headers: headers, body: Data()))
        }
    }

    private func endSession(_ id: String) -> Bool {
        lock.lock()
        let session = sessions.removeValue(forKey: id)?.session
        let waiting = channels.values.filter { $0.session == id }.map(\.channel)
        lock.unlock()
        guard let session else { return false }
        waiting.forEach { $0.abort() }
        session.close(wait: 3)
        return true
    }

    private func post(_ request: Request, fd: Int32, cors: [String: String]) {
        func json(_ status: Int, _ object: [String: Any], extra: [String: String] = [:]) {
            var headers = cors.merging(extra) { $1 }
            headers["Content-Type"] = "application/json"
            _ = Self.write(fd, Self.response(status: status, headers: headers, body: MCP.encode(object)))
        }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) else {
            json(400, MCP.errorResponse(id: nil, code: -32700, message: "Parse error")); return
        }
        guard let object = message as? [String: Any] else {
            json(400, MCP.errorResponse(id: nil, code: -32600, message: "Invalid Request: batches are not supported")); return
        }
        let id = object["id"]
        let isRequest = object["method"] is String && id != nil && !(id is NSNull)
        // Find or create the session.
        var sessionID = request.header("mcp-session-id")
        let session: MCPSession
        var extra = [String: String]()
        if isRequest && object["method"] as? String == "initialize" {
            var bytes = [UInt8](repeating: 0, count: 16)
            bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
            let newID = bytes.map { String(format: "%02x", $0) }.joined()
            session = MCPSession(configuration: configuration)
            lock.lock()
            pruneSessions()
            sessions[newID] = (session, Date())
            lock.unlock()
            sessionID = newID
            extra["Mcp-Session-Id"] = newID
        } else if let existing = sessionID {
            lock.lock()
            let found = sessions[existing]
            if found != nil { sessions[existing]?.used = Date() }
            lock.unlock()
            guard let found else { json(404, MCP.errorResponse(id: id, code: -32001, message: "Session not found")); return }
            session = found.session
        } else {
            // No session: the request stands alone.
            session = MCPSession(configuration: configuration)
        }
        guard isRequest else {
            session.handle(object, respond: { _ in })
            // A cancelled call of a stored session: end its waiting request at once, with no answer.
            if let sessionID, object["method"] as? String == "notifications/cancelled",
               let params = object["params"] as? [String: Any], let request = MCP.key(for: params["requestId"]) {
                lock.lock()
                let cancelled = channels.values.filter { $0.session == sessionID && $0.request == request }.map(\.channel)
                lock.unlock()
                cancelled.forEach { $0.abort() }
            }
            var headers = cors; headers["Content-Length"] = "0"
            _ = Self.write(fd, Self.response(status: 202, headers: headers, body: Data()))
            return
        }
        let accept = request.header("accept")?.lowercased() ?? ""
        let streams = object["method"] as? String == "tools/call" && accept.contains("text/event-stream")
        let channel = Channel()
        let key = ObjectIdentifier(channel)
        lock.lock(); channels[key] = (sessionID, MCP.key(for: id), channel); lock.unlock()
        defer { lock.lock(); channels.removeValue(forKey: key); lock.unlock() }
        session.handle(object, respond: { channel.push($0, final: true) }, notify: { channel.push($0, final: false) })

        if streams {
            var headers = cors.merging(extra) { $1 }
            headers["Content-Type"] = "text/event-stream"
            headers["Cache-Control"] = "no-cache"
            guard Self.write(fd, Self.response(status: 200, headers: headers, body: nil)) else {
                session.cancel(requestID: id); return
            }
        }
        let keepAlive = max(1, configuration.progressInterval)
        var lastWrite = Date()
        while true {
            switch channel.wait(socket: fd, timeout: max(0.05, keepAlive - Date().timeIntervalSince(lastWrite))) {
            case .dropped:
                // The request went away: close the card and send nothing.
                session.cancel(requestID: id); return
            case .aborted:
                // Stop, a deleted session or notifications/cancelled. Cancelling an ended call does nothing;
                // it closes the card of a stateless call, whose session nobody else holds.
                session.cancel(requestID: id); return
            case .idle:
                if streams {
                    guard Self.write(fd, Data(": waiting for the person\n\n".utf8)) else { session.cancel(requestID: id); return }
                }
                lastWrite = Date() // Without SSE too, so the next wait is a full interval and not a 50 ms poll.
            case .messages(let messages):
                for (message, final) in messages {
                    if streams {
                        guard Self.write(fd, Data("event: message\ndata: ".utf8) + MCP.encode(message) + Data("\n\n".utf8)) else {
                            if !final { session.cancel(requestID: id) }
                            return
                        }
                        lastWrite = Date()
                    } else if final {
                        json(200, message, extra: extra)
                    }
                    if final { return }
                }
            }
        }
    }

    /// Forgets sessions idle for a day that have nothing pending. Call with the lock held.
    private func pruneSessions() {
        let old = Date().addingTimeInterval(-86_400)
        for (id, entry) in sessions where entry.used < old && entry.session.pendingCalls == 0 {
            sessions.removeValue(forKey: id)
        }
    }

    // MARK: - Writing

    static func response(status: Int, headers: [String: String], body: Data?) -> Data {
        let reasons = [200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 401: "Unauthorized",
                       403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 411: "Length Required",
                       413: "Payload Too Large", 431: "Request Header Fields Too Large", 503: "Service Unavailable"]
        var lines = ["HTTP/1.1 \(status) \(reasons[status] ?? "Error")", "Connection: close"]
        var headers = headers
        if let body, headers["Content-Length"] == nil { headers["Content-Length"] = String(body.count) }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { lines.append("\(name): \(value)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + (body ?? Data())
    }

    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, pointer, left)
                if written < 0 { if errno == EINTR { continue }; return false }
                left -= written; pointer = pointer.advanced(by: written)
            }
            return true
        }
    }

    /// Messages for one waiting request, handed from the call's thread to the connection's.
    final class Channel: @unchecked Sendable {
        enum Event { case messages([([String: Any], Bool)]), idle, dropped, aborted }
        private let lock = NSLock()
        private var queue = [([String: Any], Bool)]()
        private var aborted = false
        private var pipeFDs: [Int32] = [-1, -1]

        init() { _ = pipe(&pipeFDs) }
        deinit { close(pipeFDs[0]); close(pipeFDs[1]) }

        func push(_ message: [String: Any], final: Bool) {
            lock.lock(); queue.append((message, final)); lock.unlock()
            signal()
        }
        func abort() { lock.lock(); aborted = true; lock.unlock(); signal() }
        private func signal() { var byte: UInt8 = 1; _ = Darwin.write(pipeFDs[1], &byte, 1) }

        /// Waits for messages, the end of the request, or `timeout` seconds.
        func wait(socket: Int32, timeout: TimeInterval) -> Event {
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                lock.lock()
                if aborted { lock.unlock(); return .aborted }
                if !queue.isEmpty { let ready = queue; queue.removeAll(); lock.unlock(); return .messages(ready) }
                lock.unlock()
                let left = deadline.timeIntervalSinceNow
                guard left > 0 else { return .idle }
                var fds = [pollfd(fd: socket, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: pipeFDs[0], events: Int16(POLLIN), revents: 0)]
                let result = poll(&fds, 2, Int32(max(1, left * 1000)))
                if result < 0 && errno != EINTR { return .dropped }
                if fds[1].revents != 0 {
                    var drain = [UInt8](repeating: 0, count: 64)
                    _ = read(pipeFDs[0], &drain, drain.count)
                }
                if fds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return .dropped }
                if fds[0].revents & Int16(POLLIN) != 0 {
                    // Extra bytes after the request are ignored; end of stream means the client left.
                    var scratch = [UInt8](repeating: 0, count: 4096)
                    let count = read(socket, &scratch, scratch.count)
                    if count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN) { return .dropped }
                }
            }
        }
    }
}
