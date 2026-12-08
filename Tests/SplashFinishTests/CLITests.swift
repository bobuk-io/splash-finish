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
}
