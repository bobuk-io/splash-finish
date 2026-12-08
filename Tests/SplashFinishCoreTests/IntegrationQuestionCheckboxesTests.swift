import XCTest
@testable import SplashFinishCore

final class IntegrationQuestionCheckboxesTests: XCTestCase {
    private func claude(_ enabled: Bool) -> IntegrationStatus {
        IntegrationStatus(agent: .claude, state: .installed, detail: "", claudeQuestionsEnabled: enabled)
    }
    private func pi(_ state: IntegrationState, rich: Bool = false, askDetected: Bool = false) -> IntegrationStatus {
        IntegrationStatus(agent: .pi, state: state, detail: "", richQuestionsEnabled: rich, piAskDetected: askDetected)
    }

    func testClaudeFollowsInstalledSetting() {
        XCTAssertTrue(IntegrationQuestionCheckboxes(statuses: [claude(true)]).claudeQuestions)
        XCTAssertFalse(IntegrationQuestionCheckboxes(statuses: [claude(false)]).claudeQuestions)
    }

    func testInstalledPiFollowsRichSetting() {
        XCTAssertTrue(IntegrationQuestionCheckboxes(statuses: [pi(.installed, rich: true)]).richPi)
        XCTAssertFalse(IntegrationQuestionCheckboxes(statuses: [pi(.installed, rich: false, askDetected: true)]).richPi)
    }

    func testNotInstalledPiPreselectsWhenAskDetected() {
        XCTAssertTrue(IntegrationQuestionCheckboxes(statuses: [pi(.notInstalled, askDetected: true)]).richPi)
        XCTAssertFalse(IntegrationQuestionCheckboxes(statuses: [pi(.notInstalled, askDetected: false)]).richPi)
    }

    func testMissingAgentsGiveFalse() {
        XCTAssertEqual(IntegrationQuestionCheckboxes(statuses: []),
                       IntegrationQuestionCheckboxes(claudeQuestions: false, richPi: false))
    }

    func testBothValuesFromOneList() {
        let checkboxes = IntegrationQuestionCheckboxes(statuses: [claude(true), pi(.installed, rich: false)])
        XCTAssertEqual(checkboxes, IntegrationQuestionCheckboxes(claudeQuestions: true, richPi: false))
    }
}
