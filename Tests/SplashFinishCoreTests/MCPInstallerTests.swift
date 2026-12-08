import BobukCore
import XCTest
@testable import SplashFinishCore

/// LM Studio's mcp.json and the Claude Desktop bundle, in a temporary HOME only.
final class MCPInstallerTests: XCTestCase {
    var home: URL!
    var resources: URL!
    let executable = "/Applications/Splash Finish.app/Contents/MacOS/SplashFinish"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("splash-finish-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        resources = project.appendingPathComponent("Sources/SplashFinish/Resources/Integrations")
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func installer(executable: String? = nil) -> IntegrationInstaller {
        IntegrationInstaller(home: home, environment: [:], executable: executable ?? self.executable, resources: resources)
    }
    private var config: URL { home.appendingPathComponent(".lmstudio/mcp.json") }
    private func servers() throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
        return object?["mcpServers"] as? [String: Any] ?? [:]
    }
    private func backups() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: config.deletingLastPathComponent().path)
            .filter { $0.contains("splash-finish-backup") }
    }
    private func noOpen(_ url: URL) throws { XCTFail("nothing is opened for LM Studio: \(url)") }

    func testLMStudioEntryIsAddedKeptIdempotentAndRemoved() throws {
        let other: [String: Any] = ["command": "npx", "args": ["-y", "@example/server"]]
        let original: [String: Any] = ["mcpServers": ["other": other], "keep": true]
        try SafeFile.write(JSONSerialization.data(withJSONObject: original), to: config)

        let messages = try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertTrue(messages.joined().contains("lmstudio"))
        var current = try servers()
        let entry = try XCTUnwrap(current["splash-finish"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, executable)
        XCTAssertEqual(entry["args"] as? [String], ["mcp"])
        XCTAssertTrue((current["other"] as? NSDictionary)?.isEqual(to: other) == true, "other servers stay")
        XCTAssertEqual(try backups().count, 1, "a backup before the change")
        XCTAssertEqual(installer().localAppStatus(.lmstudio).state, .installed)

        // Nothing changes: the file is not rewritten and no backup is made.
        let first = try Data(contentsOf: config)
        let modified = try FileManager.default.attributesOfItem(atPath: config.path)[.modificationDate] as? Date
        usleep(20_000)
        _ = try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertEqual(try Data(contentsOf: config), first)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.modificationDate] as? Date, modified)
        XCTAssertEqual(try backups().count, 1)

        // Another copy of the app updates its own entry.
        XCTAssertEqual(installer(executable: "/Users/me/Applications/Splash Finish.app/Contents/MacOS/SplashFinish")
            .localAppStatus(.lmstudio).state, .updateAvailable)

        _ = try installer().runLocalApps(install: false, apps: [.lmstudio], version: "1.0", open: noOpen)
        current = try servers()
        XCTAssertNil(current["splash-finish"])
        XCTAssertNotNil(current["other"])
        let restored = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? NSDictionary
        XCTAssertEqual(restored?["keep"] as? Bool, true)
        XCTAssertEqual(installer().localAppStatus(.lmstudio).state, .notInstalled)
        // A second removal changes nothing.
        let after = try Data(contentsOf: config)
        _ = try installer().runLocalApps(install: false, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertEqual(try Data(contentsOf: config), after)
    }

    func testInstallCreatesMissingConfigAndUninstallWithoutConfigDoesNothing() throws {
        _ = try installer().runLocalApps(install: false, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        _ = try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertNotNil(try servers()["splash-finish"])
        XCTAssertEqual(try backups().count, 0, "nothing to back up")
    }

    func testForeignSplashFinishEntryIsNotTouched() throws {
        let theirs: [String: Any] = ["mcpServers": ["splash-finish": ["url": "http://example.com/mcp"], "other": ["command": "x"]]]
        try SafeFile.write(JSONSerialization.data(withJSONObject: theirs), to: config)
        let before = try Data(contentsOf: config)
        XCTAssertThrowsError(try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen))
        XCTAssertEqual(try Data(contentsOf: config), before)
        _ = try installer().runLocalApps(install: false, apps: [.lmstudio], version: "1.0", open: noOpen)
        XCTAssertEqual(try Data(contentsOf: config), before, "uninstall leaves someone else's entry alone")
        XCTAssertEqual(installer().localAppStatus(.lmstudio).state, .error)
        XCTAssertEqual(try backups().count, 0)

        // A command of another program under the same name is not ours either.
        try SafeFile.write(JSONSerialization.data(withJSONObject: ["mcpServers": ["splash-finish": ["command": "/usr/local/bin/other", "args": ["mcp"]]]]), to: config)
        XCTAssertThrowsError(try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen))
    }

    func testInvalidConfigIsRefused() throws {
        try SafeFile.write(Data("{\"mcpServers\": []}".utf8), to: config)
        let before = try Data(contentsOf: config)
        XCTAssertThrowsError(try installer().runLocalApps(install: true, apps: [.lmstudio], version: "1.0", open: noOpen))
        XCTAssertEqual(try Data(contentsOf: config), before)
    }

    // MARK: - Claude Desktop

    private func unzip(_ bundle: URL) throws -> URL {
        let folder = home.appendingPathComponent("unzipped-\(UUID().uuidString)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", bundle.path, "-d", folder.path]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "unzip reads the bundle")
        return folder
    }

    func testClaudeDesktopBundleHasMCPB03FieldsAndTheRightCommand() throws {
        var opened = [URL]()
        let messages = try installer().runLocalApps(install: true, apps: [.claudeDesktop], version: "2.4", open: { opened.append($0) })
        let bundle = installer().claudeDesktopBundle
        XCTAssertEqual(opened, [bundle])
        XCTAssertEqual(bundle.lastPathComponent, "splash-finish.mcpb")
        XCTAssertTrue(bundle.path.hasPrefix(home.appendingPathComponent("Library/Application Support/Splash Finish").path))
        XCTAssertTrue(messages.joined(separator: "\n").contains("Settings → Extensions"))
        let mode = try FileManager.default.attributesOfItem(atPath: bundle.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        let folder = try unzip(bundle)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as? [String: Any])
        // Required by MCPB 0.3.
        XCTAssertEqual(manifest["manifest_version"] as? String, "0.3")
        XCTAssertEqual(manifest["name"] as? String, "splash-finish")
        XCTAssertEqual(manifest["version"] as? String, "2.4.0")
        XCTAssertFalse((manifest["description"] as? String ?? "").isEmpty)
        XCTAssertFalse(((manifest["author"] as? [String: Any])?["name"] as? String ?? "").isEmpty)
        let server = try XCTUnwrap(manifest["server"] as? [String: Any])
        XCTAssertEqual(server["type"] as? String, "binary")
        XCTAssertEqual(Set(server.keys), ["type", "entry_point", "mcp_config"])
        let entryPoint = try XCTUnwrap(server["entry_point"] as? String)
        let mcpConfig = try XCTUnwrap(server["mcp_config"] as? [String: Any])
        XCTAssertEqual(mcpConfig["command"] as? String, "${__dirname}/" + entryPoint)
        XCTAssertEqual((manifest["compatibility"] as? [String: Any])?["platforms"] as? [String], ["darwin"])
        XCTAssertEqual((manifest["tools"] as? [[String: Any]])?.map { $0["name"] as? String }, ["ask_choice"])
        // The 0.3 schema is strict: no other top-level keys.
        let allowed: Set<String> = ["$schema", "dxt_version", "manifest_version", "name", "display_name", "version", "description",
                                    "long_description", "author", "repository", "homepage", "documentation", "support", "icon",
                                    "icons", "screenshots", "localization", "server", "tools", "tools_generated", "prompts",
                                    "prompts_generated", "keywords", "license", "privacy_policies", "compatibility",
                                    "user_config", "_meta"]
        XCTAssertTrue(Set(manifest.keys).isSubset(of: allowed), "\(Set(manifest.keys).subtracting(allowed))")

        // The entry point is inside the bundle, executable, and runs this app's `mcp`.
        let wrapper = folder.appendingPathComponent(entryPoint)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: wrapper.path))
        let script = try String(contentsOf: wrapper, encoding: .utf8)
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(script.contains("exec '\(executable)' mcp \"$@\""), script)
        XCTAssertEqual(installer().localAppStatus(.claudeDesktop).state, .installed)

        // Uninstall removes the built file; the extension itself is removed in Claude.
        _ = try installer().runLocalApps(install: false, apps: [.claudeDesktop], version: "2.4", open: { _ in XCTFail() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
    }

    func testWrapperQuotesThePathAndVersionsBecomeSemver() {
        XCTAssertTrue(MCPBundle.wrapper(executable: "/tmp/it's here/SplashFinish").contains("exec '/tmp/it'\\''s here/SplashFinish' mcp"))
        XCTAssertEqual(MCPBundle.semver("0.3"), "0.3.0")
        XCTAssertEqual(MCPBundle.semver("1.2.3-beta"), "1.2.3-beta")
        XCTAssertEqual(MCPBundle.semver("dev"), "0.0.0")
    }

    func testZipCRCMatchesKnownValue() {
        XCTAssertEqual(Zip.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testPasteSnippetsForAppsWithoutAConfigFile() {
        XCTAssertEqual(installer().stdioSnippet, "Command: \(executable)\nArguments: mcp")
        let http = IntegrationInstaller.httpSnippet(url: "http://127.0.0.1:47821/mcp", token: "TOKEN", timeout: 900)
        XCTAssertTrue(http.contains("URL: http://127.0.0.1:47821/mcp"))
        XCTAssertTrue(http.contains("Authorization: Bearer TOKEN"))
        XCTAssertTrue(http.contains("960 seconds"))
    }
}
