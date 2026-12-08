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
}
