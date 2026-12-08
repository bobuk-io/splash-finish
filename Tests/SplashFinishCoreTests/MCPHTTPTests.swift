import BobukCore
import Darwin
import XCTest
@testable import SplashFinishCore

/// One raw HTTP/1.1 request over a TCP socket to 127.0.0.1, so a test can drop it mid-call.
final class RawHTTPRequest {
    let fd: Int32
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { Darwin.close(fd); return nil }
    }
    func send(method: String = "POST", path: String = MCPHTTPServer.path, headers: [String: String], body: Data) {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1", "Content-Length: \(body.count)"]
        lines += headers.map { "\($0.key): \($0.value)" }
        let data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    /// Reads until the server closes the connection.
    func readAll(timeout: TimeInterval = 10) -> (status: Int, headers: [String: String], body: Data)? {
        var buffer = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let left = deadline.timeIntervalSinceNow
            guard left > 0, poll(&descriptor, 1, Int32(left * 1000)) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            buffer.append(contentsOf: chunk[0..<count])
        }
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let status = Int(head.first?.split(separator: " ").dropFirst().first ?? "") ?? 0
        var headers = [String: String]()
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return (status, headers, Data(buffer[end.upperBound...]))
    }
    func close() { Darwin.close(fd) }
}

final class MCPHTTPTests: XCTestCase {
    var directory: URL!
    var server: MCPHTTPServer!
    let token = String(repeating: "ab", count: 32)

    override func setUpWithError() throws {
        directory = makeSocketDirectory()
        let configuration = MCP.Configuration(timeout: 30, connectTimeout: 5, progressInterval: 1, socketDirectory: directory,
                                              environment: [:], version: "1.2.3", launch: { _ in true })
        server = MCPHTTPServer(configuration: configuration, token: token)
        try server.start(port: 0) // An ephemeral port on 127.0.0.1.
    }
    override func tearDown() {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func post(_ object: [String: Any], token: String? = nil, session: String? = nil, origin: String? = nil,
                      accept: String = "application/json, text/event-stream")
        -> (status: Int, headers: [String: String], body: Data)? {
        guard let request = RawHTTPRequest(port: server.port) else { return nil }
        defer { request.close() }
        var headers = ["Content-Type": "application/json", "Accept": accept]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        if let session { headers["Mcp-Session-Id"] = session; headers["MCP-Protocol-Version"] = "2025-06-18" }
        if let origin { headers["Origin"] = origin }
        request.send(headers: headers, body: try! JSONSerialization.data(withJSONObject: object))
        return request.readAll()
    }
    private func json(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    private func initialize() throws -> String {
        let reply = try XCTUnwrap(post(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                        "params": ["protocolVersion": "2025-06-18", "capabilities": [:],
                                                   "clientInfo": ["name": "Bionic", "version": "1"]]], token: token))
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["content-type"], "application/json")
        XCTAssertEqual((json(reply.body)?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        let session = try XCTUnwrap(reply.headers["mcp-session-id"])
        let initialized = post(["jsonrpc": "2.0", "method": "notifications/initialized"], token: token, session: session)
        XCTAssertEqual(initialized?.status, 202)
        return session
    }

    func testListensOnLoopbackOnly() {
        XCTAssertTrue(server.url.hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(server.url.hasSuffix("/mcp"))
        XCTAssertNotEqual(server.port, 0)
    }

    // (d) initialize, tools/list and tools/call with the right token.
    func testInitializeListAndCallWithToken() throws {
        let app = WatchingQuestionApp(directory: directory) { form, connection in
            XCTAssertEqual(form["clientName"] as? String, "Bionic")
            connection.send(["kind": "answer", "answers": ["q": ["values": [optionValue(form, label: "Postgres")!]]]])
            XCTAssertEqual(connection.readObject()?["ok"] as? Bool, true)
        }
        defer { app.stop() }
        let session = try initialize()
        let list = try XCTUnwrap(post(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], token: token, session: session))
        XCTAssertEqual(list.status, 200)
        let tools = (json(list.body)?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.map { $0["name"] as? String }, ["ask_choice"])

        // A client that takes only JSON gets one JSON response.
        let call = try XCTUnwrap(post(askChoice(id: 3), token: token, session: session, accept: "application/json"))
        XCTAssertEqual(call.status, 200)
        let result = try XCTUnwrap(json(call.body)?["result"] as? [String: Any])
        XCTAssertEqual(json(call.body)?["id"] as? Int, 3)
        XCTAssertEqual((result["structuredContent"] as? [String: Any])?["selected"] as? [String], ["Postgres"])
        app.waitForCards(1)
    }

    func testToolsCallStreamsWhenTheClientAcceptsSSE() throws {
        let app = WatchingQuestionApp(directory: directory) { form, connection in
            usleep(1_300_000) // Long enough for one progress notification.
            connection.send(["kind": "answer", "answers": ["q": ["values": ["1"]]]])
            _ = connection.readObject()
        }
        defer { app.stop() }
        let session = try initialize()
        let call = try XCTUnwrap(post(askChoice(id: "s", progressToken: 4), token: token, session: session))
        XCTAssertEqual(call.status, 200)
        XCTAssertEqual(call.headers["content-type"], "text/event-stream")
        let events = String(decoding: call.body, as: UTF8.self).components(separatedBy: "\n")
            .filter { $0.hasPrefix("data: ") }.compactMap { json(Data($0.dropFirst(6).utf8)) }
        XCTAssertEqual(events.last?["id"] as? String, "s")
        XCTAssertEqual(((events.last?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["selected"] as? [String], ["SQLite"])
        XCTAssertTrue(events.dropLast().allSatisfy { $0["method"] as? String == "notifications/progress" })
        XCTAssertGreaterThanOrEqual(events.count, 2)
    }

    // (d) A missing or wrong token gets 401 and shows no card.
    func testMissingOrWrongTokenGets401AndNoCard() throws {
        let app = WatchingQuestionApp(directory: directory) { _, _ in }
        defer { app.stop() }
        let session = try initialize()
        for bad in [nil, "wrong", String(repeating: "cd", count: 32), token + "x"] as [String?] {
            let reply = try XCTUnwrap(post(askChoice(id: 1), token: bad, session: session))
            XCTAssertEqual(reply.status, 401, bad ?? "no token")
            XCTAssertEqual(reply.headers["www-authenticate"], "Bearer")
            XCTAssertNil(json(reply.body))
        }
        let initialize = try XCTUnwrap(post(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]], token: "nope"))
        XCTAssertEqual(initialize.status, 401)
        XCTAssertNil(initialize.headers["mcp-session-id"])
        usleep(200_000)
        XCTAssertEqual(app.connections, 0, "no card without the token")
    }

    func testOriginIsChecked() throws {
        let app = WatchingQuestionApp(directory: directory) { _, _ in }
        defer { app.stop() }
        let foreign = try XCTUnwrap(post(askChoice(id: 1), token: token, origin: "https://example.com"))
        XCTAssertEqual(foreign.status, 403)
        let local = try XCTUnwrap(post(["jsonrpc": "2.0", "id": 1, "method": "ping"], token: token, origin: "http://localhost:3000"))
        XCTAssertEqual(local.status, 200)
        XCTAssertEqual(local.headers["access-control-allow-origin"], "http://localhost:3000")
        XCTAssertTrue(MCPHTTPServer.isLoopbackOrigin("http://127.0.0.1:8080"))
        XCTAssertFalse(MCPHTTPServer.isLoopbackOrigin("http://127.0.0.1.example.com"))
        XCTAssertFalse(MCPHTTPServer.isLoopbackOrigin("null"))
        XCTAssertEqual(app.connections, 0)
    }

    func testUnknownSessionPathAndMethod() throws {
        XCTAssertEqual(post(["jsonrpc": "2.0", "id": 1, "method": "ping"], token: token, session: "missing")?.status, 404)
        let request = try XCTUnwrap(RawHTTPRequest(port: server.port))
        request.send(method: "GET", headers: ["Authorization": "Bearer \(token)"], body: Data())
        XCTAssertEqual(request.readAll()?.status, 405)
        request.close()
        let other = try XCTUnwrap(RawHTTPRequest(port: server.port))
        other.send(path: "/other", headers: ["Authorization": "Bearer \(token)"], body: Data("{}".utf8))
        XCTAssertEqual(other.readAll()?.status, 404)
        other.close()
    }

    // (d) A dropped request closes the card and sends no answer.
    func testDroppedRequestClosesCardAndSendsNoAnswer() throws {
        let sawClosed = expectation(description: "card closed")
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            XCTAssertNil(connection.readObject())
            sawClosed.fulfill()
        }
        defer { app.stop() }
        let session = try initialize()
        let request = try XCTUnwrap(RawHTTPRequest(port: server.port))
        request.send(headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json",
                               "Accept": "application/json", "Mcp-Session-Id": session],
                     body: try JSONSerialization.data(withJSONObject: askChoice(id: 1)))
        XCTAssertTrue(waitUntil { app.connections == 1 })
        usleep(200_000)
        request.close()
        wait(for: [sawClosed], timeout: 10)
        // The session still works and has nothing pending.
        XCTAssertEqual(post(["jsonrpc": "2.0", "id": 2, "method": "ping"], token: token, session: session)?.status, 200)
    }

    // notifications/cancelled ends the cancelled SSE request at once, with no answer, and closes its card.
    func testCancelledCallEndsItsRequestWithNoAnswer() throws {
        let sawClosed = expectation(description: "card closed")
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            sawClosed.fulfill()
        }
        defer { app.stop() }
        let session = try initialize()
        let waiting = try XCTUnwrap(RawHTTPRequest(port: server.port))
        defer { waiting.close() }
        waiting.send(headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json",
                               "Accept": "application/json, text/event-stream", "Mcp-Session-Id": session],
                     body: try JSONSerialization.data(withJSONObject: askChoice(id: 7)))
        XCTAssertTrue(waitUntil { app.connections == 1 })
        let cancelled = post(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 7, "reason": "user"]],
                             token: token, session: session)
        XCTAssertEqual(cancelled?.status, 202)
        let started = Date()
        let reply = try XCTUnwrap(waiting.readAll(timeout: 3), "the cancelled request stayed open")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1) // Before the first keepalive.
        XCTAssertEqual(reply.headers["content-type"], "text/event-stream")
        XCTAssertFalse(String(decoding: reply.body, as: UTF8.self).contains("data: "), "no answer is sent")
        wait(for: [sawClosed], timeout: 10)
    }

    // Stop frees the port at once: start, stop, start on the same fixed port.
    func testStartStopStartOnTheSamePort() throws {
        let port = server.port
        server.stop()
        let configuration = MCP.Configuration(timeout: 30, connectTimeout: 5, progressInterval: 1, socketDirectory: directory,
                                              environment: [:], version: "1.2.3", launch: { _ in true })
        for _ in 0..<3 {
            let again = MCPHTTPServer(configuration: configuration, token: token)
            XCTAssertNoThrow(try again.start(port: port))
            XCTAssertEqual(again.port, port)
            again.stop()
        }
        try server.start(port: port)
        XCTAssertEqual(post(["jsonrpc": "2.0", "id": 1, "method": "ping"], token: token)?.status, 200)
    }

    // A stateless call (no Mcp-Session-Id) waiting during stop() has its card closed.
    func testStopClosesTheCardOfAStatelessCall() throws {
        let sawClosed = expectation(description: "card closed")
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            sawClosed.fulfill()
        }
        defer { app.stop() }
        let waiting = try XCTUnwrap(RawHTTPRequest(port: server.port))
        defer { waiting.close() }
        waiting.send(headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json", "Accept": "application/json"],
                     body: try JSONSerialization.data(withJSONObject: askChoice(id: 1)))
        XCTAssertTrue(waitUntil { app.connections == 1 })
        server.stop()
        wait(for: [sawClosed], timeout: 10)
        XCTAssertNil(waiting.readAll(timeout: 3).flatMap { json($0.body)?["result"] })
    }

    func testDeletingTheSessionClosesItsCards() throws {
        let sawClosed = expectation(description: "card closed")
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            sawClosed.fulfill()
        }
        defer { app.stop() }
        let session = try initialize()
        let waiting = try XCTUnwrap(RawHTTPRequest(port: server.port))
        waiting.send(headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json",
                               "Accept": "application/json", "Mcp-Session-Id": session],
                     body: try JSONSerialization.data(withJSONObject: askChoice(id: 1)))
        XCTAssertTrue(waitUntil { app.connections == 1 })
        let delete = try XCTUnwrap(RawHTTPRequest(port: server.port))
        delete.send(method: "DELETE", headers: ["Authorization": "Bearer \(token)", "Mcp-Session-Id": session], body: Data())
        XCTAssertEqual(delete.readAll()?.status, 204)
        delete.close()
        wait(for: [sawClosed], timeout: 10)
        // The waiting request ends without an answer.
        let reply = waiting.readAll()
        XCTAssertNil(reply.flatMap { json($0.body)?["result"] })
        waiting.close()
    }

    func testTokenIsCreatedOnceAt0600() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sf-token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = AppPaths.splashFinish(environment: ["SPLASH_FINISH_HOME": folder.path], home: folder)
        let first = try MCPToken.load(paths: paths)
        XCTAssertNotNil(first.wholeMatch(of: #/[0-9a-f]{64}/#))
        XCTAssertEqual(try MCPToken.load(paths: paths), first)
        let mode = try FileManager.default.attributesOfItem(atPath: MCPToken.url(paths: paths).path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }
}
