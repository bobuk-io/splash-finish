import Darwin
import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

final class CLITests: XCTestCase {
    @MainActor func testDisabledWorkerNotifyReturnsBeforeParsingOrDelivery() {
        let previous = ProcessInfo.processInfo.environment["SPLASH_FINISH_DISABLED"]
        defer {
            if let previous { setenv("SPLASH_FINISH_DISABLED", previous, 1) }
            else { unsetenv("SPLASH_FINISH_DISABLED") }
        }
        setenv("SPLASH_FINISH_DISABLED", "1", 1)
        XCTAssertEqual(CLI.run(["notify", "--invalid"]), 0)
        XCTAssertEqual(CLI.run(["hook", "pi"]), 0)
        setenv("SPLASH_FINISH_DISABLED", "0", 1)
        XCTAssertEqual(CLI.run(["notify", "--invalid"]), 1, "Only the exact opt-out value 1 suppresses notifications")
    }

    @MainActor func testQuestionHookIsRoutedOnlyForAskUserQuestion() {
        XCTAssertEqual(CLI.hookRoute(["hook", "claude", "AskUserQuestion", "--managed-splash-finish"]), .claudeQuestion)
        XCTAssertEqual(CLI.hookRoute(["hook", "claude", "--managed-splash-finish"]), .events)
        XCTAssertEqual(CLI.hookRoute(["hook", "claude", "Bash"]), .events)
        XCTAssertEqual(CLI.hookRoute(["hook", "codex", "AskUserQuestion"]), .events)
        XCTAssertEqual(CLI.hookRoute(["notify", "claude", "AskUserQuestion"]), .events)
    }
    @MainActor func testDisabledQuestionHookPrintsNoDecision() {
        // Opted-out workers get `{}` before stdin is read.
        XCTAssertEqual(CLI.runClaudeQuestionHook(environment: ["SPLASH_FINISH_DISABLED": "1"]), 0)
    }
    @MainActor func testInstallSkillsQuestionsOption() throws {
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "claude", "--questions", "on"]),
                       .init(install: true, agents: [.claude], claudeQuestions: true))
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "claude", "--questions", "off"]),
                       .init(install: true, agents: [.claude], claudeQuestions: false))
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "claude"]),
                       .init(install: true, agents: [.claude], claudeQuestions: nil))
        XCTAssertEqual(try CLI.skillsRequest(["install-skills"]).agents, AgentKind.allCases)
        XCTAssertEqual(try CLI.skillsRequest(["uninstall-skills", "--agent", "antigravity"]),
                       .init(install: false, agents: [.agy], claudeQuestions: nil))
        for bad in [["install-skills", "--agent", "claude", "--questions", "yes"],
                    ["install-skills", "--agent", "claude", "--questions"],
                    ["install-skills", "--agent", "claude", "--questions", "on", "--questions", "off"],
                    ["install-skills", "--agent", "pi", "--questions", "on"],
                    ["uninstall-skills", "--agent", "claude", "--questions", "off"],
                    ["install-skills", "--agent", "nobody"]] {
            XCTAssertThrowsError(try CLI.skillsRequest(bad), bad.joined(separator: " "))
        }
    }
    @MainActor func testDoctorReportsClaudeQuestionState() {
        let on = CLI.doctorLines([IntegrationStatus(agent: .claude, state: .installed, detail: "Installed.", claudeQuestionsEnabled: true)])
        XCTAssertTrue(on.contains("  Questions: on. AskUserQuestion is answered in Splash Finish."), "\(on)")
        let off = CLI.doctorLines([IntegrationStatus(agent: .claude, state: .installed, detail: "Installed.")])
        XCTAssertTrue(off.contains { $0.hasPrefix("  Questions: off.") && $0.contains("--questions on") }, "\(off)")
        XCTAssertFalse(CLI.doctorLines([IntegrationStatus(agent: .codex, state: .installed, detail: "x")]).contains { $0.contains("Questions") })
    }

    // MARK: - MCP

    @MainActor func testMCPTimeoutOption() throws {
        XCTAssertEqual(try CLI.mcpTimeout(["mcp"]), 900)
        XCTAssertEqual(try CLI.mcpTimeout(["mcp", "--timeout", "30"]), 30)
        XCTAssertEqual(try CLI.mcpTimeout(["mcp", "--timeout", "86400"]), 86400)
        XCTAssertEqual(try CLI.mcpTimeout(["mcp", "--timeout", "1200"]), 1200)
        for bad in [["mcp", "--timeout", "29"], ["mcp", "--timeout", "86401"], ["mcp", "--timeout", "0"],
                    ["mcp", "--timeout", "-5"], ["mcp", "--timeout", "1.5"], ["mcp", "--timeout", "soon"],
                    ["mcp", "--timeout"], ["mcp", "--other", "1"]] {
            XCTAssertThrowsError(try CLI.mcpTimeout(bad), bad.joined(separator: " "))
        }
        // An out-of-range value fails before the server reads stdin.
        XCTAssertEqual(CLI.run(["mcp", "--timeout", "10"]), 1)
    }

    @MainActor func testMCPConfigurationUsesTestSocketFolderWithoutOpeningTheApp() {
        let configuration = CLI.mcpConfiguration(timeout: 45, environment: ["SPLASH_FINISH_QUESTION_DIR": "/tmp/sfq-cli"])
        XCTAssertEqual(configuration.timeout, 45)
        XCTAssertEqual(configuration.socketDirectory.path, "/tmp/sfq-cli")
        XCTAssertTrue(configuration.launch("id"))
        XCTAssertEqual(CLI.mcpConfiguration(timeout: 900, environment: [:]).socketDirectory, QuestionTransport.defaultDirectory)
    }

    @MainActor func testSkillsRequestForLocalApps() throws {
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "lmstudio"]),
                       .init(install: true, agents: [], claudeQuestions: nil, apps: [.lmstudio]))
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "claude-desktop"]),
                       .init(install: true, agents: [], claudeQuestions: nil, apps: [.claudeDesktop]))
        XCTAssertEqual(try CLI.skillsRequest(["uninstall-skills", "--agent", "lmstudio"]).apps, [.lmstudio])
        // all installs only the agent integrations, and removes LM Studio too.
        XCTAssertEqual(try CLI.skillsRequest(["install-skills"]).apps, [])
        XCTAssertEqual(try CLI.skillsRequest(["install-skills", "--agent", "all"]).apps, [])
        XCTAssertEqual(try CLI.skillsRequest(["uninstall-skills"]).apps, [.lmstudio])
        XCTAssertEqual(try CLI.skillsRequest(["uninstall-skills"]).agents, AgentKind.allCases)
        XCTAssertThrowsError(try CLI.skillsRequest(["install-skills", "--agent", "lmstudio", "--questions", "on"]))
    }

    @MainActor func testInstallSkillsClaudeDesktopBuildsAndOpensTheBundle() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("splash-finish-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let config = home.appendingPathComponent("config")
        let previousOpen = CLI.openFile
        var opened = [URL]()
        CLI.installerContext = (home, ["SPLASH_FINISH_HOME": config.path])
        CLI.openFile = { opened.append($0) }
        defer { CLI.installerContext = nil; CLI.openFile = previousOpen; try? FileManager.default.removeItem(at: home) }

        XCTAssertEqual(CLI.run(["install-skills", "--agent", "claude-desktop"]), 0)
        let bundle = config.appendingPathComponent("splash-finish.mcpb")
        XCTAssertEqual(opened, [bundle], "the bundle is opened in Claude through the replaceable open")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        // Nothing else was installed.
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".lmstudio").path))
    }

    @MainActor func testInstallSkillsLMStudioAndAllLeaveItOutOnInstallAndRemoveItOnUninstall() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("splash-finish-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let previousOpen = CLI.openFile
        CLI.installerContext = (home, ["SPLASH_FINISH_HOME": home.appendingPathComponent("config").path])
        CLI.openFile = { XCTFail("nothing is opened: \($0)") }
        defer { CLI.installerContext = nil; CLI.openFile = previousOpen; try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".lmstudio/mcp.json")
        func servers() throws -> [String: Any] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
            return object?["mcpServers"] as? [String: Any] ?? [:]
        }

        // install-skills with all leaves LM Studio out.
        XCTAssertEqual(CLI.run(["install-skills"]), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/settings.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))

        XCTAssertEqual(CLI.run(["install-skills", "--agent", "lmstudio"]), 0)
        let entry = try XCTUnwrap(try servers()["splash-finish"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, CLI.executable)
        XCTAssertEqual(entry["args"] as? [String], ["mcp"])

        // Another install with all keeps it; uninstall with all removes it.
        XCTAssertEqual(CLI.run(["install-skills"]), 0)
        XCTAssertNotNil(try servers()["splash-finish"])
        XCTAssertEqual(CLI.run(["uninstall-skills"]), 0)
        XCTAssertNil(try servers()["splash-finish"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".pi/agent/extensions/splash-finish.ts").path))
    }

    // MARK: - Codex questions

    func testHookCodexSendsEveryQuestionAndTheCodexPathOverTheSocket() throws {
        let codex = try FakeCodex(); defer { codex.remove() }
        let sockets = URL(fileURLWithPath: "/tmp/sfc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sockets) }
        let codexHome = codex.folder.appendingPathComponent("codex-home").path
        let environment = ["PATH": "/nonexistent:\(codex.folder.path)", "CODEX_HOME": codexHome,
                           "HOME": codex.folder.path, "SPLASH_FINISH_QUESTION_DIR": sockets.path,
                           "SPLASH_FINISH_HOME": codex.folder.appendingPathComponent("config").path]
        let payload: [String: Any] = [
            "session_id": "thread-1", "hook_event_name": "PostToolUse", "tool_name": "request_user_input_async",
            "tool_use_id": "call_7", "cwd": "/tmp/demo", "transcript_path": "/tmp/t.jsonl",
            "tool_input": ["questions": [["title": "Which database?", "options": ["Postgres", "SQLite"]],
                                         ["title": "Name the service"],
                                         ["title": "Deploy now?", "options": ["Yes", "No", "Later"]]]],
            "tool_response": ["accepted": true]]
        let input = try JSONSerialization.data(withJSONObject: payload)
        let form = try XCTUnwrap(CLI.codexQuestionForm(input: input, environment: environment, source: nil))
        XCTAssertEqual(form.codex?.codexPath, codex.path)
        XCTAssertEqual(form.codex?.codexHome, codexHome)
        XCTAssertNil(CLI.codexQuestionForm(input: input, environment: ["PATH": "/nonexistent"], source: nil)?.codex?.codexPath,
                     "without codex on PATH the card is read-only")

        // The fake app reads the form from the private socket and confirms it.
        let received = LockedBox<[String: Any]>()
        let delivered = CLI.deliverCodexQuestions(form, environment: environment) { id in
            let path = sockets.appendingPathComponent(id + ".sock").path
            Thread.detachNewThread {
                guard let socket = UnixClient(path: path) else { return }
                received.value = socket.readObject()
                socket.write(#"{"type":"received"}"# + "\n")
                socket.close()
            }
            return true
        }
        XCTAssertTrue(delivered)
        let object = try XCTUnwrap(received.value)
        let questions = try XCTUnwrap(object["questions"] as? [[String: Any]])
        XCTAssertEqual(questions.map { $0["prompt"] as? String }, ["Which database?", "Name the service", "Deploy now?"])
        XCTAssertEqual(questions.map { ($0["options"] as? [Any])?.count }, [2, 0, 3])
        XCTAssertEqual(questions.map { $0["id"] as? String }, (0..<3).map { #"["request_user_input_async","call_7",\#($0)]"# })
        let source = try XCTUnwrap(object["codex"] as? [String: Any])
        XCTAssertEqual(source["codexPath"] as? String, codex.path)
        XCTAssertEqual(source["session"] as? String, "thread-1")
        XCTAssertEqual(source["item"] as? String, "call_7")
        XCTAssertEqual(object["client"] as? String, "codex")
        XCTAssertTrue(codex.calls.isEmpty, "the hook never runs codex")
        // With a test socket folder and no fake app, nothing is opened and the delivery fails quickly.
        XCTAssertFalse(CLI.deliverCodexQuestions(form, environment: environment))
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: Value?
    var value: Value? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// The app's side of a question socket, for tests.
final class UnixClient {
    let fd: Int32
    init?(path: String) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8); $0[path.utf8.count] = 0 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { Darwin.close(fd); return nil }
    }
    func readObject() -> [String: Any]? {
        var buffer = Data(); var chunk = [UInt8](repeating: 0, count: 65536)
        while buffer.firstIndex(of: 10) == nil {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
        return (try? JSONSerialization.jsonObject(with: buffer.prefix(upTo: buffer.firstIndex(of: 10)!))) as? [String: Any]
    }
    func write(_ text: String) { _ = text.utf8CString.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count - 1) } }
    func close() { Darwin.close(fd) }
}
