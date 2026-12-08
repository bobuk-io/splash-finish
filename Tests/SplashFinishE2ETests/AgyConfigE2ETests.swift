import Foundation
import XCTest
@testable import SplashFinish

/// The configuration the live agy test gives agy (`AgyConfig`), read back by the real agy CLI
/// with no model and no login: `agy --settings <file> mcp list` in the root's `HOME` lists
/// `splash-finish` with the root's SplashFinish, and the session settings carry only
/// `settings.json` keys.
final class AgyConfigE2ETests: XCTestCase {
    override func setUpWithError() throws { try E2EGate.requireSuite() }

    @MainActor func testAgySeesSplashFinishMCP() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        let agy = try E2EGate.program("agy")
        let (root, _) = try E2ESession.start(self)
        let settings = try AgyConfig.write(root: root, usesAPIKey: true)

        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any] ?? [:]
        XCTAssertNil(object["mcpServers"], "--settings ignores mcpServers; the server belongs in mcp_config.json")
        XCTAssertEqual(object["modelProvider"] as? String, "gemini", "agy uses GEMINI_API_KEY only with modelProvider gemini")
        let withoutKey = try AgyConfig.write(root: root, usesAPIKey: false)
        XCTAssertNil((try JSONSerialization.jsonObject(with: Data(contentsOf: withoutKey)) as? [String: Any])?["modelProvider"])
        try AgyConfig.write(root: root, usesAPIKey: true)

        // Twice: agy's first run in a fresh HOME migrates its config and must keep the server.
        for run in 1...2 {
            let list = LiveCredentials.runLimited(agy.path, ["--settings", settings.path, "mcp", "list"], seconds: 60,
                                                  environment: root.environment, directory: root.work)
            XCTAssertFalse(list.timedOut, "agy mcp list timed out")
            XCTAssertEqual(list.status, 0, list.output)
            let line = list.output.split(separator: "\n").first { $0.hasPrefix(AgyConfig.serverName + " ") }.map(String.init)
            let row = try XCTUnwrap(line, "run \(run): agy mcp list does not list \(AgyConfig.serverName):\n\(list.output)")
            XCTAssertTrue(row.contains("stdio"), row)
            XCTAssertTrue(row.contains("enabled"), row)
            XCTAssertTrue(row.contains("\(root.splashFinish.path) mcp --timeout 240"), row)
        }
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: AgyConfig.mcpConfig(root))) as? [String: Any]
        let server = (saved?["mcpServers"] as? [String: Any])?[AgyConfig.serverName] as? [String: Any]
        XCTAssertEqual(server?["env"] as? [String: String],
                       ["SPLASH_FINISH_QUESTION_DIR": root.questions.path, "SPLASH_FINISH_HOME": root.splashHome.path])
    }
}
