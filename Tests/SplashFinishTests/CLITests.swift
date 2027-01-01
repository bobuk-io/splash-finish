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
        // With a test socket folder and no app, nothing is opened: the link goes to <dir>/links and
        // the delivery fails once nobody connects.
        let previousOpen = CLI.openLink
        let opened = LinkRecorder()
        CLI.openLink = { opened.add($0); return true }
        defer { CLI.openLink = previousOpen }
        XCTAssertFalse(CLI.deliverCodexQuestions(form, environment: environment))
        XCTAssertEqual(opened.urls, [])
        let links = try String(contentsOf: sockets.appendingPathComponent("links"), encoding: .utf8)
        XCTAssertTrue(links.hasPrefix("splash-finish://question?id="), links)
    }

    // MARK: - /usr/bin/open

    func testOpenLinkPassesExactArgumentsAndReportsTheResult() throws {
        // `FakeCodex` stands in for `open`: it records its arguments and CODEX_HOME, prints, and can fail.
        let open = try FakeCodex(); defer { open.remove() }
        let previous = ProcessInfo.processInfo.environment["CODEX_HOME"]
        setenv("CODEX_HOME", "/inherited home", 1)
        defer { if let previous { setenv("CODEX_HOME", previous, 1) } else { unsetenv("CODEX_HOME") } }
        let link = try XCTUnwrap(URL(string: "splash-finish://event?title=It's%20$HOME&detail=a;b"))
        let app = URL(fileURLWithPath: "/Applications/It's \"Splash\" Finish.app")

        XCTAssertTrue(CLI.runOpen(link: link, application: app, executable: open.path))
        // A hook may inherit an ignored SIGCHLD from its agent: success stays success.
        signal(SIGCHLD, SIG_IGN)
        defer { signal(SIGCHLD, SIG_DFL) }
        XCTAssertTrue(CLI.runOpen(link: link, application: nil, executable: open.path))
        XCTAssertEqual(open.calls, [["-g", "-a", app.path, link.absoluteString, "CODEX_HOME=/inherited home"],
                                    ["-g", link.absoluteString, "CODEX_HOME=/inherited home"]])

        open.fail()
        XCTAssertFalse(CLI.runOpen(link: link, application: app, executable: open.path), "a nonzero exit")
        XCTAssertFalse(CLI.runOpen(link: link, application: app, executable: open.path + "-missing"))
    }

    // MARK: - SPLASH_FINISH_QUESTION_DIR

    /// With the variable, every transport waits on a socket in that folder and every link goes to
    /// `<dir>/links`; without it, the links go to `openLink` (`/usr/bin/open`) as before.
    @MainActor func testQuestionFolderTakesEveryLinkInsteadOfOpen() throws {
        let previousOpen = CLI.openLink
        let opened = LinkRecorder()
        // Without the folder, event links "open" and question links fail, so nothing waits on the app.
        CLI.openLink = { opened.add($0); return $0.host == "event" }
        defer { CLI.openLink = previousOpen }
        let home = URL(fileURLWithPath: "/tmp/sfl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("q", isDirectory: true)
        let base = ["HOME": home.path, "PATH": "/nonexistent", "SPLASH_FINISH_HOME": home.appendingPathComponent("config").path]
        let isolated = base.merging(["SPLASH_FINISH_QUESTION_DIR": folder.path]) { $1 }
        func links() -> [String] {
            ((try? String(contentsOf: folder.appendingPathComponent("links"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let stop = try json(["session_id": "s-stop", "hook_event_name": "Stop", "cwd": "/tmp/demo",
                             "last_assistant_message": "Done"])
        let codex = try json([
            "session_id": "thread-1", "hook_event_name": "PostToolUse", "tool_name": "request_user_input_async",
            "tool_use_id": "call_7", "cwd": "/tmp/demo",
            "tool_input": ["questions": [["title": "Which database?", "options": ["Postgres", "SQLite"]]]],
            "tool_response": ["accepted": true]])
        let ask = try json([
            "session_id": "s-ask", "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "cwd": "/tmp/demo",
            "tool_input": ["questions": [["question": "Which color?", "header": "Color",
                                          "options": [["label": "Red"], ["label": "Blue"]]]]]])

        // hook claude Stop: one event link.
        XCTAssertEqual(CLI.hookOutput(["hook", "claude", "--managed-splash-finish"], input: stop, environment: isolated), "{}")
        XCTAssertEqual(links().count, 1)
        XCTAssertTrue(links()[0].hasPrefix("splash-finish://event?"), links()[0])
        XCTAssertTrue(links()[0].contains("task=s-stop"), links()[0])

        // hook codex: the event link, then the question link, and it waits for the app on the socket.
        let codexApp = FakeQuestionApp(folder: folder, reply: [#"{"type":"received"}"#])
        XCTAssertEqual(CLI.hookOutput(["hook", "codex", "--managed-splash-finish"], input: codex, environment: isolated), "{}")
        let codexID = try XCTUnwrap(codexApp.finish())
        XCTAssertEqual(codexApp.form?["client"] as? String, "codex")
        XCTAssertEqual(links().count, 3)
        XCTAssertTrue(links()[1].hasPrefix("splash-finish://event?") && links()[1].contains("task=thread-1"), links()[1])
        XCTAssertEqual(links()[2], "splash-finish://question?id=\(codexID)")

        // hook claude AskUserQuestion: the question link, and the answer from the socket.
        let askApp = FakeQuestionApp(folder: folder, reply: [#"{"kind":"answer","answers":{"q0":{"values":["1"]}}}"#])
        let output = CLI.claudeQuestionHookOutput(input: ask, environment: isolated)
        let askID = try XCTUnwrap(askApp.finish())
        XCTAssertTrue(output.contains(#""permissionDecision":"allow""#) && output.contains(#""Which color?":"Blue""#), output)
        XCTAssertEqual(links().last, "splash-finish://question?id=\(askID)")

        // mcp: an ask_choice call waits on the folder's socket after its question link.
        let mcpApp = FakeQuestionApp(folder: folder, reply: [#"{"kind":"answer","answers":{"q":{"values":["0"]}}}"#])
        let session = MCPSession(configuration: CLI.mcpConfiguration(timeout: 30, environment: isolated))
        let answered = expectation(description: "ask_choice answered")
        let result = LockedBox<[String: Any]>()
        session.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                        "params": ["name": "ask_choice", "arguments": ["question": "Ship it?", "options": [["label": "Yes"], ["label": "No"]]]]],
                       respond: { result.value = $0; answered.fulfill() })
        wait(for: [answered], timeout: 10)
        let mcpID = try XCTUnwrap(mcpApp.finish())
        let structured = (result.value?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["selected"] as? [String], ["Yes"], "\(String(describing: result.value))")
        XCTAssertEqual(links().last, "splash-finish://question?id=\(mcpID)")
        XCTAssertEqual(links().count, 5)
        XCTAssertEqual(opened.urls, [], "nothing is opened with SPLASH_FINISH_QUESTION_DIR")

        // Without the variable, the same calls go to open and nothing is written to the folder.
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(CLI.hookOutput(["hook", "claude", "--managed-splash-finish"], input: stop, environment: base), "{}")
        XCTAssertEqual(CLI.hookOutput(["hook", "codex", "--managed-splash-finish"], input: codex, environment: base), "{}")
        XCTAssertEqual(CLI.claudeQuestionHookOutput(input: ask, environment: base), ClaudeQuestionHook.passThrough)
        XCTAssertFalse(CLI.mcpConfiguration(timeout: 30, environment: base).launch(String(repeating: "a", count: 32)))
        XCTAssertEqual(opened.urls.map(\.host), ["event", "event", "question", "question", "question"])
        XCTAssertTrue(opened.urls[0].absoluteString.contains("task=s-stop"))
        XCTAssertTrue(opened.urls[1].absoluteString.contains("task=thread-1"))
        XCTAssertEqual(opened.urls[4].absoluteString, "splash-finish://question?id=" + String(repeating: "a", count: 32))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}

final class LinkRecorder: @unchecked Sendable {
    private let lock = NSLock(); private var stored = [URL]()
    func add(_ url: URL) { lock.lock(); stored.append(url); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// The app's side of one question socket in `folder`, on a background thread: it waits for the
/// socket, reads the form and writes `reply` lines.
final class FakeQuestionApp: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let box = LockedBox<(id: String, form: [String: Any]?)>()
    init(folder: URL, reply: [String]) {
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        Thread.detachNewThread { [box, done] in
            defer { done.signal() }
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                if let name = names.first(where: { $0.hasSuffix(".sock") && !existing.contains($0) }),
                   let socket = UnixClient(path: folder.appendingPathComponent(name).path) {
                    let form = socket.readObject()
                    reply.forEach { socket.write($0 + "\n") }
                    // Wait for the other side to finish (result and closed), then close.
                    _ = socket.readObject()
                    socket.close()
                    box.value = (String(name.dropLast(5)), form)
                    return
                }
                usleep(20_000)
            }
        }
    }
    /// The socket id once the exchange is over; nil when no socket appeared.
    func finish() -> String? { done.wait(); return box.value?.id }
    var form: [String: Any]? { box.value?.form }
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
