import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// The harness itself, with no agent or uv: the reduced environment, links from the real CLI
/// into the model, the installer, the PTY driver, the mock model server and the leftover check.
final class HarnessE2ETests: XCTestCase {
    override func setUpWithError() throws { try E2EGate.requireSuite() }

    @MainActor func testChildEnvironmentPointsIntoTheRoot() throws {
        let (root, _) = try E2ESession.start(self)
        let environment = root.environment
        for name in ["HOME", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "SPLASH_FINISH_HOME", "SPLASH_FINISH_QUESTION_DIR", "TMPDIR",
                     "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"] {
            XCTAssertTrue(environment[name]?.hasPrefix(root.path + "/") == true, "\(name)=\(environment[name] ?? "nil")")
        }
        XCTAssertEqual(environment.keys.filter(E2ERoot.isForeign), [])
        XCTAssertTrue(environment["PATH"]?.hasPrefix(root.bin.path + ":") == true)
        let allowed: Set<String> = ["PATH", "LANG", "TERM", "SHELL", "USER", "LOGNAME", "NO_COLOR", "UV_CACHE_DIR", "UV_PYTHON_INSTALL_DIR"]
        for (name, value) in environment where value.hasPrefix("/") && !value.hasPrefix(root.path) {
            XCTAssertTrue(allowed.contains(name), "\(name)=\(value) points outside the root")
        }
    }

    /// The real CLI under the reduced environment: links land in the folder and reach the model.
    @MainActor func testCLILinksReachTheModel() async throws {
        let (root, app) = try E2ESession.start(self)
        let notify = try root.spawn("notify", root.splashFinish, ["notify", "--agent", "E2E", "--task", "harness-1",
                                                                  "--status", "attention", "--title", "Harness check"])
        let status = await notify.exit(within: 30)
        XCTAssertEqual(status, 0, notify.standardError)
        try await app.waitUntil("the event in the inbox", timeout: 10) {
            app.model.items.contains { $0.task == "harness-1" && $0.title == "Harness check" }
        }
        XCTAssertEqual(app.links.count, 1)
        XCTAssertEqual(app.links.first?.host, "event")
        XCTAssertEqual(app.linkErrors, [])
    }

    @MainActor func testInstallerWritesOnlyIntoTheRoot() throws {
        let (root, app) = try E2ESession.start(self)
        try app.installIntegrations([.claude, .codex], claudeQuestions: true)
        let settings = try String(contentsOf: root.claudeConfig.appendingPathComponent("settings.json"), encoding: .utf8)
        XCTAssertTrue(settings.contains(root.splashFinish.path), settings)
        XCTAssertTrue(settings.contains("AskUserQuestion"), settings)
        let codexFiles = try FileManager.default.contentsOfDirectory(atPath: root.codexHome.path)
        XCTAssertFalse(codexFiles.isEmpty)
        let codexText = codexFiles.compactMap { try? String(contentsOf: root.codexHome.appendingPathComponent($0), encoding: .utf8) }
            .joined()
        XCTAssertTrue(codexText.contains(root.splashFinish.path), codexText)
    }

    @MainActor func testPTYDriverAnswersTheCursorQueryAndStripsANSI() async throws {
        let (root, _) = try E2ESession.start(self)
        let script = #"stty raw -echo; printf '\033[6n'; IFS= read -r -d R reply; stty sane; "#
            + #"printf '\033[1;31mcursor:%s\033[0m\033[3Cdone\r\n' "${reply#*[}"; sleep 30"#
        let pty = try PTYDriver(executable: URL(fileURLWithPath: "/bin/bash"), arguments: ["-c", script, root.path],
                                environment: root.environment, directory: root.work)
        root.track(pty.pid)
        defer { pty.terminate() }
        let text = try await pty.waitFor("done", timeout: 10)
        XCTAssertTrue(text.contains("cursor:1;1   done"), text)
        XCTAssertFalse(text.contains("\u{1b}"), text)
        XCTAssertEqual(PTYDriver.plain(Data("\u{1b}]0;title\u{07}a\u{1b}[2Cb\r\nc\u{1b}[5;1Hd\u{1b}(Be".utf8)), "a  b\nc\nde")
    }

    @MainActor func testMockModelServerRoutesScenariosAndLogsEverything() async throws {
        let (root, _) = try E2ESession.start(self)
        let server = MockModelServer(logFile: root.logs.appendingPathComponent("model-server.log"))
        server.addScenario("SFE2E-ONE")
        server.route("POST", "/v1/echo") { request, response in
            let events = response.events()
            events.send(event: "scenario", json: ["scenario": request.scenario ?? "none"])
            events.send(data: "line one\nline two")
            events.finish()
        }
        try server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)

        let (models, modelsResponse) = try await session.data(from: server.baseURL.appendingPathComponent("v1/models"))
        XCTAssertEqual((modelsResponse as? HTTPURLResponse)?.statusCode, 200)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: models) as? [String: Any])
        XCTAssertEqual((list["data"] as? [[String: Any]])?.first?["id"] as? String, "mock-model")

        var request = URLRequest(url: server.baseURL.appendingPathComponent("v1/echo"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["input": [
            ["role": "user", "content": [["type": "input_text", "text": "<environment_context/>"]]],
            ["role": "user", "content": [["type": "input_text", "text": "Please run SFE2E-ONE now"]]]]])
        let (stream, streamResponse) = try await session.data(for: request)
        XCTAssertEqual((streamResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "text/event-stream")
        XCTAssertEqual(String(decoding: stream, as: UTF8.self),
                       "event: scenario\ndata: {\"scenario\":\"SFE2E-ONE\"}\n\ndata: line one\ndata: line two\n\n")

        var unknown = URLRequest(url: server.baseURL.appendingPathComponent("v1/nothing"))
        unknown.httpMethod = "POST"; unknown.httpBody = Data("{}".utf8)
        let (text, unknownResponse) = try await session.data(for: unknown)
        XCTAssertEqual((unknownResponse as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertTrue(String(decoding: text, as: UTF8.self).hasPrefix("mock model server: unknown request"))

        XCTAssertEqual(server.requests.map(\.path), ["/v1/models", "/v1/echo", "/v1/nothing"])
        XCTAssertEqual(server.requests(scenario: "SFE2E-ONE").map(\.number), [2])
        XCTAssertEqual(server.requests[1].userText, "Please run SFE2E-ONE now")
        XCTAssertEqual(server.unknownRequests.map(\.path), ["/v1/nothing"])
        let log = try String(contentsOf: root.logs.appendingPathComponent("model-server.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("#3 POST /v1/nothing scenario=- UNKNOWN"), log)
    }

    @MainActor func testLeftoverProcessesAreFound() async throws {
        let (root, _) = try E2ESession.start(self)
        // Started outside the root's process groups, so only `pgrep -f <root>` finds it.
        let stray = Process()
        stray.executableURL = URL(fileURLWithPath: "/bin/sh")
        stray.arguments = ["-c", "sleep 30; :", root.path]  // `; :` keeps sh from exec-ing sleep
        try stray.run()
        defer { stray.terminate() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(root.leftoverProcesses().contains { $0.hasPrefix("\(stray.processIdentifier) ") }, "\(root.leftoverProcesses())")
        stray.terminate(); stray.waitUntilExit()
        XCTAssertEqual(root.leftoverProcesses(), [])
    }
}
