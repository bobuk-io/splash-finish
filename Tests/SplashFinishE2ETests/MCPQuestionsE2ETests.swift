import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// `ask_choice` from the official MCP Python client (`Tests/E2E/mcp_client.py`, run with
/// `uv run --script`) to a real `AppModel`, over both transports:
///
/// - stdio: the built `SplashFinish mcp --timeout 30`, with `SPLASH_FINISH_QUESTION_DIR` set, so
///   its question link goes to `<dir>/links` and it waits on a socket in that folder;
/// - HTTP: an in-process `MCPHTTPServer` on a free port with a temporary Bearer token, over
///   Streamable HTTP. The app's port 47821 is never used.
///
/// Each transport has three scenarios: an answer (selected and custom come back in
/// `structuredContent`), a cancel (the card goes away and no answer is sent) and a timeout (an
/// error that starts with `no answer`, with no default answer).
final class MCPQuestionsE2ETests: XCTestCase {
    enum Transport: String { case stdio, http }
    /// Seconds the in-process HTTP server waits for an answer; the stdio server waits 30.
    static let httpTimeout: TimeInterval = 5

    override func setUpWithError() throws { try E2EGate.requireSuite() }

    @MainActor func testStdioAnswer() async throws { try await answer(.stdio) }
    @MainActor func testStdioCancel() async throws { try await cancel(.stdio) }
    @MainActor func testStdioTimeout() async throws { try await timeout(.stdio) }
    @MainActor func testHTTPAnswer() async throws { try await answer(.http) }
    @MainActor func testHTTPCancel() async throws { try await cancel(.http) }
    @MainActor func testHTTPTimeout() async throws { try await timeout(.http) }

    // MARK: Scenarios

    @MainActor private func answer(_ transport: Transport) async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("uv")
        let (root, app) = try E2ESession.start(self)
        let marker = "SFE2E-MCP-\(transport.rawValue)-answer"
        let client = try startClient(transport, root: root, scenario: "answer", marker: marker,
                                     options: ["Postgres", "SQLite", "MySQL"], flags: ["--multiple", "--allow-custom"])
        let (id, form) = try await app.waitForQuestion(timeout: 120) { $0.questions.first?.prompt.contains(marker) == true }
        XCTAssertEqual(form.questions.first?.options.map(\.label), ["Postgres", "SQLite", "MySQL"])
        XCTAssertEqual(form.questions.first?.type, "multi")
        XCTAssertTrue(form.allowsCustomAnswer)
        XCTAssertTrue(app.links.contains(URL(string: "splash-finish://question?id=\(id)")!), "\(app.links)")
        try app.answer(id, selecting: ["Postgres", "MySQL"], custom: "Redis too")

        let report = try await finish(client, within: 60)
        let result = try XCTUnwrap(report["result"] as? [String: Any], "\(report)")
        XCTAssertEqual(result["isError"] as? Bool, false, "\(result)")
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any], "\(result)")
        XCTAssertEqual(structured["selected"] as? [String], ["Postgres", "MySQL"])
        XCTAssertEqual(structured["custom"] as? String, "Redis too")
        XCTAssertEqual(report["tools"] as? [String], ["ask_choice"])
        try await app.waitUntil("the answered card to close", timeout: 10) { app.questions[id] == nil }
        XCTAssertEqual(app.linkErrors, [])
    }

    @MainActor private func cancel(_ transport: Transport) async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("uv")
        let (root, app) = try E2ESession.start(self)
        let marker = "SFE2E-MCP-\(transport.rawValue)-cancel"
        let trigger = root.url.appendingPathComponent("cancel-now")
        let client = try startClient(transport, root: root, scenario: "cancel", marker: marker,
                                     options: ["Yes", "No"], flags: ["--cancel-file", trigger.path, "--linger", "2"])
        let (id, _) = try await app.waitForQuestion(timeout: 120) { $0.questions.first?.prompt.contains(marker) == true }
        // The client cancels the call (notifications/cancelled); nobody answers the card.
        XCTAssertTrue(FileManager.default.createFile(atPath: trigger.path, contents: nil))
        try await app.waitUntil("the cancelled card to go away", timeout: 15) { app.questions[id] == nil }
        XCTAssertFalse(app.model.inbox.items.contains { QuestionTask.id(fromTask: $0.task) == id }, "the inbox entry goes too")

        let report = try await finish(client, within: 60)
        XCTAssertEqual(report["cancelled"] as? Bool, true, "\(report)")
        XCTAssertTrue(report["result"] is NSNull, "no answer reaches the client: \(report)")
        XCTAssertEqual((report["late_responses"] as? [Any])?.count, 0, "the server sent no answer after the cancel: \(report)")
        // Over HTTP the server ends the call's stream without an answer, and the SDK makes up a
        // CONNECTION_CLOSED error for the cancelled id itself; that is the only dropped response.
        let made = report["client_errors"] as? [[String: Any]] ?? []
        XCTAssertTrue(made.allSatisfy { ($0["error"] as? String)?.contains("without a response") == true }, "\(made)")
        XCTAssertEqual(app.linkErrors, [])
    }

    @MainActor private func timeout(_ transport: Transport) async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        _ = try E2EGate.program("uv")
        let (root, app) = try E2ESession.start(self)
        let marker = "SFE2E-MCP-\(transport.rawValue)-timeout"
        let client = try startClient(transport, root: root, scenario: "timeout", marker: marker,
                                     options: ["Left", "Right"], flags: ["--read-timeout", "120"])
        let (id, _) = try await app.waitForQuestion(timeout: 120) { $0.questions.first?.prompt.contains(marker) == true }

        let report = try await finish(client, within: 120)
        let result = try XCTUnwrap(report["result"] as? [String: Any], "\(report)")
        XCTAssertEqual(result["isError"] as? Bool, true, "\(result)")
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(text.hasPrefix("no answer"), text)
        let seconds = transport == .stdio ? 30 : Int(Self.httpTimeout)
        XCTAssertTrue(text.contains("within \(seconds) seconds"), text)
        XCTAssertNil(result["structuredContent"], "no default answer: \(result)")
        try await app.waitUntil("the timed-out card to close", timeout: 10) { app.questions[id] == nil }
    }

    // MARK: Client

    /// Starts `mcp_client.py` against the transport. For HTTP, also the in-process server.
    @MainActor private func startClient(_ transport: Transport, root: E2ERoot, scenario: String, marker: String,
                                        options: [String], flags: [String]) throws -> E2EProcess {
        let uv = try E2EGate.program("uv")
        var arguments = ["run", "--quiet", "--script", E2EBuild.scripts.appendingPathComponent("mcp_client.py").path,
                         "--scenario", scenario, "--question", "Pick one (\(marker))", "--project", "e2e"]
        for option in options { arguments += ["--option", option] }
        arguments += flags
        switch transport {
        case .stdio:
            // `--arg=` keeps argparse from reading the server's own options as the client's.
            arguments += ["--command", root.splashFinish.path, "--arg=mcp", "--arg=--timeout", "--arg=30"]
        case .http:
            var bytes = [UInt8](repeating: 0, count: 24)
            bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
            let token = bytes.map { String(format: "%02x", $0) }.joined()
            // The CLI's own configuration: question links go to <dir>/links, sockets to <dir>.
            let server = MCPHTTPServer(configuration: CLI.mcpConfiguration(timeout: Self.httpTimeout, environment: root.environment),
                                       token: token)
            try server.start(port: 0)
            addTeardownBlock { server.stop() }
            XCTAssertNotEqual(server.port, MCPHTTPServer.defaultPort)
            XCTAssertNotEqual(server.port, 47821)
            arguments += ["--url", server.url, "--token", token]
        }
        return try root.spawn("mcp-client-\(transport.rawValue)-\(scenario)", uv, arguments)
    }

    /// Waits for the client and returns the JSON object it printed last.
    @MainActor private func finish(_ client: E2EProcess, within seconds: TimeInterval) async throws -> [String: Any] {
        guard let status = await client.exit(within: seconds) else {
            client.terminate()
            throw E2EError("mcp_client.py did not finish within \(Int(seconds)) s.\nstderr:\n\(client.standardError.suffix(4000))")
        }
        let line = client.standardOutput.split(separator: "\n").last.map(String.init) ?? ""
        guard let report = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            throw E2EError("mcp_client.py exited \(status) without a report.\nstdout:\n\(client.standardOutput.suffix(2000))\nstderr:\n\(client.standardError.suffix(4000))")
        }
        XCTAssertEqual(status, 0, "mcp_client.py failed: \(report["error"] ?? "")\nstderr:\n\(client.standardError.suffix(4000))")
        return report
    }
}
