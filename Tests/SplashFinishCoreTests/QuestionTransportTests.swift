import Darwin
import XCTest
@testable import SplashFinishCore

/// A stand-in for the app's end of the question socket.
final class FakeQuestionApp: @unchecked Sendable {
    final class Connection {
        let fd: Int32
        private var buffer = Data()
        init?(path: String) {
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: path.utf8); buffer[path.utf8.count] = 0
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard result == 0 else { Darwin.close(fd); return nil }
        }
        /// One JSON line, or nil on EOF or after five seconds.
        func readObject() -> [String: Any]? {
            let deadline = Date().addingTimeInterval(5)
            while true {
                if let newline = buffer.firstIndex(of: 10) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    return (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
                }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let left = deadline.timeIntervalSinceNow
                guard left > 0, poll(&descriptor, 1, Int32(left * 1000)) > 0 else { return nil }
                var chunk = [UInt8](repeating: 0, count: 65536)
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { return nil }
                buffer.append(contentsOf: chunk[0..<count])
            }
        }
        func send(_ object: [String: Any]) {
            let data = try! JSONSerialization.data(withJSONObject: object) + Data([10])
            _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
        func sendRaw(_ text: String) { _ = text.utf8CString.withUnsafeBytes { write(fd, $0.baseAddress, $0.count - 1) } }
        func close() { Darwin.close(fd) }
    }

    let directory: URL
    private let script: (Connection) -> Void
    private let done = DispatchSemaphore(value: 0)
    private(set) var launchedIDs = [String]()
    private(set) var connected = false

    init(directory: URL, script: @escaping (Connection) -> Void) {
        self.directory = directory; self.script = script
    }
    /// The transport's launcher: connect on another thread, as the app would.
    func launch(_ id: String) -> Bool {
        launchedIDs.append(id)
        let path = directory.appendingPathComponent(id + ".sock").path
        Thread.detachNewThread { [self] in
            if let connection = Connection(path: path) {
                connected = true
                script(connection)
                connection.close()
            }
            done.signal()
        }
        return true
    }
    func waitUntilDone(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "fake app did not finish", file: file, line: line)
    }
}

/// A short socket folder under /tmp: Unix socket paths are limited to 104 bytes.
func makeSocketDirectory() -> URL {
    URL(fileURLWithPath: "/tmp/sfq-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
}

final class QuestionTransportTests: XCTestCase {
    var directory: URL!
    override func setUp() { directory = makeSocketDirectory() }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private var form: QuestionForm {
        QuestionForm(client: .mcp("LM Studio"), questions: [
            .init(id: "q", label: "Color", prompt: "Pick a color", type: "single",
                  options: [.init(value: "r", label: "Red"), .init(value: "g", label: "Green", description: "Calm")])
        ], project: "demo")
    }

    func testSendsFormConfirmsAnswerAndCloses() throws {
        var received: [String: Any]?, results = [[String: Any]]()
        let app = FakeQuestionApp(directory: directory) { connection in
            received = connection.readObject()
            connection.sendRaw("not json\n")
            results.append(connection.readObject() ?? [:])
            connection.send(["kind": "answer", "answers": ["q": ["values": ["nope"]]]])
            results.append(connection.readObject() ?? [:])
            connection.send(["kind": "answer", "answers": ["q": ["values": ["g"]]]])
            results.append(connection.readObject() ?? [:])
            results.append(connection.readObject() ?? [:])
            XCTAssertNil(connection.readObject(), "the hook closes after confirming")
        }
        let transport = QuestionTransport(directory: directory, launch: app.launch)
        let outcome = transport.ask(form)
        app.waitUntilDone()
        XCTAssertEqual(outcome, .answered(QuestionResponse(answers: ["q": .init(values: ["g"])])))
        XCTAssertEqual(received?["client"] as? String, "mcp")
        XCTAssertEqual(received?["clientName"] as? String, "LM Studio")
        XCTAssertEqual(results.map { $0["ok"] as? Bool }, [false, false, true, nil])
        XCTAssertEqual(results.last?["type"] as? String, "closed")
        // The deep link carries only a random id; the socket file is gone afterwards.
        let id = try XCTUnwrap(app.launchedIDs.first)
        XCTAssertNotNil(id.wholeMatch(of: #/[0-9a-f]{32}/#))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id + ".sock").path))
        let info = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((info[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testClosingTheCardDeclines() {
        let app = FakeQuestionApp(directory: directory) { _ = $0.readObject() }
        XCTAssertEqual(QuestionTransport(directory: directory, launch: app.launch).ask(form), .declined)
        app.waitUntilDone()
    }

    func testUnreachableAppAndMissingConnection() {
        XCTAssertEqual(QuestionTransport(directory: directory, launch: { _ in false }).ask(form), .unavailable)
        let start = Date()
        XCTAssertEqual(QuestionTransport(directory: directory, connectTimeout: 0.3, launch: { _ in true }).ask(form), .unavailable)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], "no socket is left behind")
    }

    func testTimeoutAndCancelTellTheAppToClose() {
        var closing: [String: Any]?
        let app = FakeQuestionApp(directory: directory) { connection in
            _ = connection.readObject(); closing = connection.readObject()
        }
        XCTAssertEqual(QuestionTransport(directory: directory, answerTimeout: 0.5, launch: app.launch).ask(form), .timedOut)
        app.waitUntilDone()
        XCTAssertEqual(closing?["type"] as? String, "closed")

        var transport: QuestionTransport!
        let cancelling = FakeQuestionApp(directory: directory) { connection in
            _ = connection.readObject(); transport.cancel(); closing = connection.readObject()
        }
        transport = QuestionTransport(directory: directory, launch: cancelling.launch)
        closing = nil
        XCTAssertEqual(transport.ask(form), .cancelled)
        cancelling.waitUntilDone()
        XCTAssertEqual(closing?["type"] as? String, "closed")

        var stop = false
        let stopping = QuestionTransport(directory: directory, launch: { _ in true })
        stopping.shouldStop = { stop }
        stop = true
        XCTAssertEqual(stopping.ask(form), .cancelled)
    }

    func testRefusesASharedFolder() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        var launched = false
        XCTAssertEqual(QuestionTransport(directory: directory, launch: { _ in launched = true; return true }).ask(form), .unavailable)
        XCTAssertFalse(launched)
    }

    func testFormDefaultsAndClientLabels() throws {
        let pi = try JSONDecoder().decode(QuestionForm.self, from: Data("""
        {"questions":[{"id":"a","label":"A","prompt":"?","type":"multi","options":[{"value":"1","label":"One"}]}],"project":"demo","session":"s"}
        """.utf8))
        XCTAssertEqual(pi.kind, .pi, "pi-agent-ask forms predate the client field")
        XCTAssertEqual(pi.header, "PI / DEMO")
        XCTAssertTrue(pi.showsNotes)
        XCTAssertEqual(QuestionForm(client: .claude, questions: pi.questions, project: "demo").header, "CLAUDE CODE / DEMO")
        XCTAssertFalse(QuestionForm(client: .claude, questions: pi.questions, project: "demo").showsNotes)
        XCTAssertEqual([QuestionClient.pi, .claude, .codex, .mcp("LM Studio")].map(\.leaveLabel),
                       ["Answer in pi", "Answer in terminal", "Answer in Codex", "Skip"])
        XCTAssertEqual(QuestionClient.mcp("LM Studio").displayName, "LM Studio")
        let single = QuestionForm(client: .codex, capabilities: .init(multiple: false), questions: pi.questions, project: "demo")
        XCTAssertThrowsError(try single.validated(), "multiple choice needs the client to take it")
        let noCustom = QuestionForm(client: .mcp("x"), capabilities: .init(custom: false), questions: pi.questions, project: "demo")
        XCTAssertNotNil(noCustom.problem(with: QuestionResponse(answers: ["a": .init(values: [], customText: "mine")])))
        XCTAssertNil(noCustom.problem(with: QuestionResponse(answers: ["a": .init(values: ["1"])])))
    }
}
