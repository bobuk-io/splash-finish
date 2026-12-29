import Darwin
import XCTest
@testable import SplashFinishCore

/// A stand-in for the app that watches a socket folder, as the real app answers a link.
/// Every new question socket gets its own connection and thread; `script` gets the form
/// and the connection. Works for sockets made by this process and by other processes.
final class WatchingQuestionApp: @unchecked Sendable {
    let directory: URL
    private let script: ([String: Any], FakeQuestionApp.Connection) -> Void
    private let lock = NSLock()
    private var seen = Set<String>()
    private var stopped = false
    private var opened = 0
    private var finished = 0
    /// What each card saw after the script: "closed", "result", "eof" and so on.
    private(set) var cards = [[String: Any]]()

    init(directory: URL, script: @escaping ([String: Any], FakeQuestionApp.Connection) -> Void) {
        self.directory = directory; self.script = script
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        Thread.detachNewThread { [self] in watch() }
    }
    deinit { stop() }
    func stop() { lock.lock(); stopped = true; lock.unlock() }

    /// Sockets seen in the folder, before the app connects to them.
    var connections: Int { lock.lock(); defer { lock.unlock() }; return seen.count }
    /// Cards whose form has arrived. Wait for this before a cancel: an earlier one ends the call
    /// with no card, so there is nothing to close.
    var openedCards: Int { lock.lock(); defer { lock.unlock() }; return opened }
    var finishedCards: Int { lock.lock(); defer { lock.unlock() }; return finished }

    private func watch() {
        while true {
            lock.lock(); let stop = stopped; lock.unlock()
            if stop { return }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasSuffix(".sock") {
                lock.lock(); let isNew = seen.insert(name).inserted; lock.unlock()
                guard isNew else { continue }
                let path = directory.appendingPathComponent(name).path
                Thread.detachNewThread { [self] in serve(path) }
            }
            usleep(10_000)
        }
    }
    private func serve(_ path: String) {
        var connection: FakeQuestionApp.Connection?
        for _ in 0..<100 {
            connection = FakeQuestionApp.Connection(path: path)
            if connection != nil { break }
            usleep(10_000)
        }
        guard let connection else { return }
        if let form = connection.readObject() {
            lock.lock(); opened += 1; lock.unlock()
            script(form, connection)
        }
        connection.close()
        lock.lock(); finished += 1; lock.unlock()
    }

    /// Waits until `count` cards have finished.
    func waitForCards(_ count: Int, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while finishedCards < count && Date() < deadline { usleep(10_000) }
        XCTAssertGreaterThanOrEqual(finishedCards, count, "cards did not finish", file: file, line: line)
    }
}

/// Condition helper for asynchronous tests.
func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        usleep(10_000)
    }
    return true
}

/// The value index of an option label in a form the MCP server sent.
func optionValue(_ form: [String: Any], label: String) -> String? {
    let questions = form["questions"] as? [[String: Any]]
    let options = questions?.first?["options"] as? [[String: Any]] ?? []
    return options.first { $0["label"] as? String == label }?["value"] as? String
}

/// A newline-delimited JSON-RPC client over two file descriptors.
final class MCPLineClient: @unchecked Sendable {
    let input: Int32   // We write here.
    let output: Int32  // We read here.
    private var buffer = Data()
    private(set) var received = [[String: Any]]()
    private(set) var rawLines = [String]()
    private var returned = Set<Int>()

    init(input: Int32, output: Int32) { self.input = input; self.output = output }
    /// A client on duplicates of a process's pipes, so closing stdin does not touch the Pipe's own descriptor.
    convenience init(process stdin: Pipe, stdout: Pipe) {
        self.init(input: dup(stdin.fileHandleForWriting.fileDescriptor), output: dup(stdout.fileHandleForReading.fileDescriptor))
    }

    func send(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object) + Data([10])
        _ = data.withUnsafeBytes { write(input, $0.baseAddress, $0.count) }
    }
    func closeInput() { close(input) }

    /// The next message, or nil on EOF or timeout.
    func next(timeout: TimeInterval = 10) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                rawLines.append(String(decoding: line, as: UTF8.self))
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                    XCTFail("stdout carried a line that is not JSON-RPC: \(String(decoding: line, as: UTF8.self))")
                    return nil
                }
                received.append(object)
                return object
            }
            var descriptor = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
            let left = deadline.timeIntervalSinceNow
            guard left > 0, poll(&descriptor, 1, Int32(left * 1000)) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = read(output, &chunk, chunk.count)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
    /// Reads until the response with `id`; notifications on the way are kept in `received`.
    func response(id: Any, timeout: TimeInterval = 10) -> [String: Any]? {
        // A response read earlier while waiting for another one.
        if let index = received.indices.first(where: { !returned.contains($0) && received[$0]["method"] == nil
                                                       && MCP.key(for: received[$0]["id"]) == MCP.key(for: id) }) {
            returned.insert(index); return received[index]
        }
        let deadline = Date().addingTimeInterval(timeout)
        while let message = next(timeout: max(0.01, deadline.timeIntervalSinceNow)) {
            if message["method"] == nil && MCP.key(for: message["id"]) == MCP.key(for: id) {
                returned.insert(received.count - 1); return message
            }
        }
        return nil
    }
    func responses(for id: Any) -> [[String: Any]] {
        received.filter { $0["method"] == nil && MCP.key(for: $0["id"]) == MCP.key(for: id) }
    }

    func initialize(version: String = "2025-06-18", name: String = "Test Client") -> [String: Any]? {
        send(["jsonrpc": "2.0", "id": 0, "method": "initialize",
              "params": ["protocolVersion": version, "capabilities": [:], "clientInfo": ["name": name, "version": "1"]]])
        let reply = response(id: 0)
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return reply
    }
}

func askChoice(id: Any, question: String = "Which database?", labels: [String] = ["Postgres", "SQLite"],
               multiple: Bool = false, custom: Bool = false, client: String? = nil, progressToken: Any? = nil) -> [String: Any] {
    var arguments: [String: Any] = ["question": question, "multiple": multiple, "allow_custom": custom,
                                    "options": labels.map { ["label": $0, "description": "About \($0)"] }]
    if let client { arguments["client"] = client }
    var params: [String: Any] = ["name": "ask_choice", "arguments": arguments]
    if let progressToken { params["_meta"] = ["progressToken": progressToken] }
    return ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": params]
}

final class MCPServerTests: XCTestCase {
    var directory: URL!
    private var server: MCPStdioServer!
    private var client: MCPLineClient!
    private var serverDone: DispatchSemaphore!

    override func setUp() { directory = makeSocketDirectory() }
    override func tearDown() {
        client?.closeInput()
        if let serverDone { _ = serverDone.wait(timeout: .now() + 5) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Runs an in-process stdio server on two pipes.
    private func startServer(timeout: TimeInterval = 30, progressInterval: TimeInterval = MCP.progressInterval,
                             environment: [String: String] = [:]) {
        var toServer: [Int32] = [-1, -1], fromServer: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&toServer), 0); XCTAssertEqual(pipe(&fromServer), 0)
        let configuration = MCP.Configuration(timeout: timeout, connectTimeout: 5, progressInterval: progressInterval,
                                              socketDirectory: directory, environment: environment,
                                              version: "1.2.3", launch: { _ in true })
        server = MCPStdioServer(configuration: configuration, input: toServer[0], output: fromServer[1])
        client = MCPLineClient(input: toServer[1], output: fromServer[0])
        let done = DispatchSemaphore(value: 0)
        serverDone = done
        let server = server!
        Thread.detachNewThread {
            server.run()
            close(toServer[0]); close(fromServer[1])
            done.signal()
        }
    }

    // (a) initialize, tools/list with the ask_choice schema, tools/call.
    func testInitializeListAndCall() throws {
        let app = WatchingQuestionApp(directory: directory) { form, connection in
            XCTAssertEqual(form["client"] as? String, "mcp")
            XCTAssertEqual(form["clientName"] as? String, "Test Client")
            let capabilities = form["capabilities"] as? [String: Any]
            XCTAssertEqual(capabilities?["custom"] as? Bool, true)
            XCTAssertEqual(capabilities?["notes"] as? Bool, false)
            let item = (form["questions"] as? [[String: Any]])?.first
            XCTAssertEqual(item?["prompt"] as? String, "Which database?")
            XCTAssertEqual((item?["options"] as? [[String: Any]])?.last?["description"] as? String, "About SQLite")
            // A single choice takes one option or one own answer, not both.
            connection.send(["kind": "answer", "answers": ["q": ["values": [optionValue(form, label: "SQLite")!],
                                                                 "customText": "and WAL"]]])
            XCTAssertEqual(connection.readObject()?["ok"] as? Bool, false)
            connection.send(["kind": "answer", "answers": ["q": ["values": [String](), "customText": "  with WAL  "]]])
            XCTAssertEqual(connection.readObject()?["ok"] as? Bool, true)
        }
        defer { app.stop() }
        startServer()
        let initialized = try XCTUnwrap(client.initialize())
        let result = try XCTUnwrap(initialized["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["version"] as? String, "1.2.3")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])

        client.send(["jsonrpc": "2.0", "id": "p", "method": "ping"])
        XCTAssertNotNil(client.response(id: "p")?["result"])

        client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = try XCTUnwrap((client.response(id: 1)?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["ask_choice"])
        let schema = try XCTUnwrap(tools[0]["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["question", "options"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["question", "options", "multiple", "allow_custom", "client", "project"])
        XCTAssertEqual((properties["question"] as? [String: Any])?["maxLength"] as? Int, 4000)
        XCTAssertEqual((properties["options"] as? [String: Any])?["minItems"] as? Int, 1)
        XCTAssertEqual((properties["options"] as? [String: Any])?["maxItems"] as? Int, 30)
        XCTAssertEqual((properties["multiple"] as? [String: Any])?["default"] as? Bool, false)
        XCTAssertEqual((properties["allow_custom"] as? [String: Any])?["default"] as? Bool, false)
        XCTAssertNotNil(tools[0]["outputSchema"])

        client.send(askChoice(id: 2, custom: true))
        let call = try XCTUnwrap(client.response(id: 2)?["result"] as? [String: Any])
        XCTAssertEqual(call["isError"] as? Bool, false)
        let structured = try XCTUnwrap(call["structuredContent"] as? [String: Any])
        XCTAssertEqual(structured["selected"] as? [String], [])
        XCTAssertEqual(structured["custom"] as? String, "with WAL")
        let text = try XCTUnwrap((call["content"] as? [[String: Any]])?.first?["text"] as? String)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
        XCTAssertTrue(parsed.isEqual(to: structured))

        client.send(["jsonrpc": "2.0", "id": 3, "method": "resources/list"])
        XCTAssertEqual((client.response(id: 3)?["error"] as? [String: Any])?["code"] as? Int, -32601)
        app.waitForCards(1)
        XCTAssertEqual(client.responses(for: 2).count, 1)
    }

    func testOlderProtocolHasNoOutputSchemaAndMultipleChoiceWorks() throws {
        let app = WatchingQuestionApp(directory: directory) { form, connection in
            connection.send(["kind": "answer", "answers": ["q": ["values": ["0", "2"]]]])
            _ = connection.readObject()
        }
        defer { app.stop() }
        startServer()
        let initialized = try XCTUnwrap(client.initialize(version: "2024-11-05"))
        XCTAssertEqual((initialized["result"] as? [String: Any])?["protocolVersion"] as? String, "2024-11-05")
        client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = (client.response(id: 1)?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertNil(tools?.first?["outputSchema"])
        client.send(askChoice(id: 2, labels: ["A", "B", "C"], multiple: true))
        let result = client.response(id: 2)?["result"] as? [String: Any]
        XCTAssertEqual((result?["structuredContent"] as? [String: Any])?["selected"] as? [String], ["A", "C"])
    }

    // (b) Two calls with the same question at the same time from one server process.
    func testParallelCallsInOneProcessEachGetTheirOwnAnswer() throws {
        let app = parallelApp()
        defer { app.stop() }
        startServer()
        _ = client.initialize()
        client.send(askChoice(id: 7, client: "Caller A"))
        client.send(askChoice(id: "eight", client: "Caller B"))
        // Input keeps being read while both calls wait.
        client.send(["jsonrpc": "2.0", "id": "ping", "method": "ping"])
        XCTAssertNotNil(client.response(id: "ping"))
        let first = try XCTUnwrap(client.response(id: 7, timeout: 15))
        let second = try XCTUnwrap(client.response(id: "eight", timeout: 15))
        XCTAssertEqual(selected(first), ["Postgres"])
        XCTAssertEqual(selected(second), ["SQLite"])
        app.waitForCards(2)
        XCTAssertNil(client.next(timeout: 0.3), "each answer is sent exactly once")
        XCTAssertEqual(client.responses(for: 7).count, 1)
        XCTAssertEqual(client.responses(for: "eight").count, 1)
    }

    // (b) The same, from two server processes: the executable built by `swift build`.
    func testParallelCallsFromTwoProcessesEachGetTheirOwnAnswer() throws {
        let executable = try builtExecutable()
        let app = parallelApp()
        defer { app.stop() }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sf-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var processes = [(Process, MCPLineClient)]()
        var pipes = [Pipe]()
        for _ in 0..<2 {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["mcp", "--timeout", "60"]
            process.environment = ["HOME": home.path, "SPLASH_FINISH_HOME": home.appendingPathComponent("config").path,
                                   "SPLASH_FINISH_QUESTION_DIR": directory.path, "PATH": "/usr/bin:/bin"]
            let stdin = Pipe(), stdout = Pipe()
            process.standardInput = stdin; process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append((process, MCPLineClient(process: stdin, stdout: stdout)))
            // Our copies are the only write ends left once the Pipe closes its own.
            try stdin.fileHandleForWriting.close()
            pipes += [stdin, stdout]
        }
        defer { withExtendedLifetime(pipes) {} }
        defer { processes.forEach { if $0.0.isRunning { $0.0.terminate() } } }
        let (a, b) = (processes[0].1, processes[1].1)
        XCTAssertNotNil(a.initialize(name: "Caller A")?["result"])
        XCTAssertNotNil(b.initialize(name: "Caller B")?["result"])
        // The same id in both processes: each answer must reach its own caller.
        a.send(askChoice(id: 1)); b.send(askChoice(id: 1))
        let first = try XCTUnwrap(a.response(id: 1, timeout: 20))
        let second = try XCTUnwrap(b.response(id: 1, timeout: 20))
        XCTAssertEqual(selected(first), ["Postgres"])
        XCTAssertEqual(selected(second), ["SQLite"])
        app.waitForCards(2)
        XCTAssertNil(a.next(timeout: 0.3)); XCTAssertNil(b.next(timeout: 0.3))
        // Closing stdin ends the server.
        a.closeInput(); b.closeInput()
        for (process, _) in processes {
            XCTAssertTrue(waitUntil { !process.isRunning })
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }

    /// Waits until both cards are open, then answers "Caller A" with Postgres and "Caller B" with SQLite.
    private func parallelApp() -> WatchingQuestionApp {
        let lock = NSLock()
        var open = 0
        return WatchingQuestionApp(directory: directory) { form, connection in
            lock.lock(); open += 1; lock.unlock()
            // Both calls wait for the person at the same time.
            XCTAssertTrue(waitUntil { lock.lock(); defer { lock.unlock() }; return open == 2 })
            let label = form["clientName"] as? String == "Caller A" ? "Postgres" : "SQLite"
            connection.send(["kind": "answer", "answers": ["q": ["values": [optionValue(form, label: label)!]]]])
            XCTAssertEqual(connection.readObject()?["ok"] as? Bool, true)
        }
    }
    private func selected(_ response: [String: Any]) -> [String]? {
        ((response["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["selected"] as? [String]
    }
    private func builtExecutable() throws -> URL {
        // The .xctest bundle sits next to the products of `swift build`.
        var folder = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<3 {
            let candidate = folder.appendingPathComponent("SplashFinish")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            folder.deleteLastPathComponent()
        }
        throw XCTSkip("Run `swift build` first: the SplashFinish executable was not found next to the tests")
    }

    // (c) notifications/cancelled closes the card and sends no answer.
    func testCancelledCallClosesCardAndSendsNothing() throws {
        let sawClosed = expectation(description: "card closed")
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            XCTAssertNil(connection.readObject(), "the socket closes after the card")
            // A late answer goes nowhere.
            connection.send(["kind": "answer", "answers": ["q": ["values": ["0"]]]])
            sawClosed.fulfill()
        }
        defer { app.stop() }
        startServer()
        _ = client.initialize()
        client.send(askChoice(id: 5, progressToken: "t"))
        XCTAssertTrue(waitUntil { app.openedCards == 1 })
        client.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 5, "reason": "user"]])
        wait(for: [sawClosed], timeout: 10)
        client.send(["jsonrpc": "2.0", "id": 6, "method": "ping"])
        XCTAssertNotNil(client.response(id: 6))
        XCTAssertNil(client.next(timeout: 0.3))
        XCTAssertEqual(client.responses(for: 5).count, 0)
        XCTAssertEqual(server.session.pendingCalls, 0)
    }

    // (c) Closed stdin closes every card and sends no answer.
    func testClosedStdinClosesCardsAndSendsNothing() throws {
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed")
            XCTAssertNil(connection.readObject())
        }
        defer { app.stop() }
        startServer()
        _ = client.initialize()
        client.send(askChoice(id: 1))
        client.send(askChoice(id: 2))
        XCTAssertTrue(waitUntil { app.openedCards == 2 })
        // Give both cards time to receive their form.
        XCTAssertTrue(waitUntil { self.server.session.pendingCalls == 2 })
        usleep(200_000)
        client.closeInput()
        XCTAssertEqual(serverDone.wait(timeout: .now() + 10), .success, "the server ends when stdin closes")
        serverDone = nil
        app.waitForCards(2)
        while client.next(timeout: 0.2) != nil {}
        XCTAssertEqual(client.responses(for: 1).count + client.responses(for: 2).count, 0)
        client = nil
    }

    // (c) A timeout returns isError "no answer" and never a default answer.
    func testTimeoutReturnsNoAnswerError() throws {
        let app = WatchingQuestionApp(directory: directory) { _, connection in
            XCTAssertEqual(connection.readObject()?["type"] as? String, "closed", "the card closes at the timeout")
        }
        defer { app.stop() }
        startServer(timeout: 1)
        _ = client.initialize()
        client.send(askChoice(id: 1))
        let result = try XCTUnwrap(client.response(id: 1)?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertNil(result["structuredContent"])
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        XCTAssertTrue(text.hasPrefix("no answer"), text)
    }

    // (c) "Skip" closes the card; the call returns isError "skipped", never a default answer.
    func testSkipReturnsSkippedError() throws {
        let app = WatchingQuestionApp(directory: directory) { _, _ in } // The card closes without an answer.
        defer { app.stop() }
        startServer()
        _ = client.initialize()
        client.send(askChoice(id: 1))
        let result = try XCTUnwrap(client.response(id: 1)?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertNil(result["structuredContent"])
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        XCTAssertTrue(text.hasPrefix("skipped"), text)
        XCTAssertEqual(client.responses(for: 1).count, 1)
    }

    func testProgressNotificationsStopBeforeTheAnswer() throws {
        let app = WatchingQuestionApp(directory: directory) { form, connection in
            usleep(700_000)
            connection.send(["kind": "answer", "answers": ["q": ["values": ["1"]]]])
            _ = connection.readObject()
        }
        defer { app.stop() }
        startServer(progressInterval: 0.15)
        _ = client.initialize()
        client.send(askChoice(id: 9, progressToken: "tok"))
        XCTAssertNotNil(client.response(id: 9))
        let progress = client.received.filter { $0["method"] as? String == "notifications/progress" }
        XCTAssertGreaterThanOrEqual(progress.count, 2)
        let values = progress.compactMap { ($0["params"] as? [String: Any])?["progress"] as? Int }
        XCTAssertEqual(values, Array(1...values.count), "progress increases")
        XCTAssertTrue(progress.allSatisfy { ($0["params"] as? [String: Any])?["progressToken"] as? String == "tok" })
        usleep(400_000)
        XCTAssertNil(client.next(timeout: 0.1), "no progress after the answer")
    }

    func testDisabledReturnsErrorAtOnceWithoutCard() throws {
        let app = WatchingQuestionApp(directory: directory) { _, _ in }
        defer { app.stop() }
        startServer(environment: ["SPLASH_FINISH_DISABLED": "1"])
        _ = client.initialize()
        client.send(askChoice(id: 1))
        let result = try XCTUnwrap(client.response(id: 1, timeout: 2)?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        usleep(100_000)
        XCTAssertEqual(app.connections, 0)
    }

    func testArgumentChecks() {
        func parse(_ arguments: [String: Any]) -> MCP.Choice? { try? MCP.Choice.parse(arguments).get() }
        let options: [[String: Any]] = [["label": "A"]]
        XCTAssertNotNil(parse(["question": "Q", "options": options]))
        XCTAssertNotNil(parse(["question": String(repeating: "x", count: 4000), "options": options]))
        XCTAssertNil(parse(["question": String(repeating: "x", count: 4001), "options": options]))
        XCTAssertNil(parse(["question": " ", "options": options]))
        XCTAssertNil(parse(["question": "Q", "options": [[String: Any]]()]))
        XCTAssertNotNil(parse(["question": "Q", "options": (0..<30).map { ["label": "o\($0)"] }]))
        XCTAssertNil(parse(["question": "Q", "options": (0..<31).map { ["label": "o\($0)"] }]))
        XCTAssertNil(parse(["question": "Q", "options": [["label": "A"], ["label": "A"]]]))
        XCTAssertNil(parse(["question": "Q", "options": options, "multiple": "yes"]))
        XCTAssertNil(parse(["question": "Q", "options": options, "extra": 1]))
        let choice = parse(["question": "Q", "options": options, "client": "Bionic", "project": "site"])
        XCTAssertEqual(choice?.multiple, false); XCTAssertEqual(choice?.allowCustom, false)
        let form = choice?.form(clientName: "LM Studio")
        XCTAssertEqual(form?.header, "BIONIC / SITE")
        XCTAssertEqual(form?.kind.leaveLabel, "Skip")
        XCTAssertEqual(form?.showsNotes, false)
    }

    func testInvalidArgumentsReturnToolErrorWithoutCard() throws {
        let app = WatchingQuestionApp(directory: directory) { _, _ in }
        defer { app.stop() }
        startServer()
        _ = client.initialize()
        client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                     "params": ["name": "ask_choice", "arguments": ["question": "Q", "options": [String]()]]])
        let result = try XCTUnwrap(client.response(id: 1)?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        client.send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "other", "arguments": [:]]])
        XCTAssertEqual((client.response(id: 2)?["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(app.connections, 0)
    }
}
