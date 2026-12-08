import Foundation

/// The agy configuration of one root, so `agy -p` in it sees `SplashFinish mcp`:
///
/// - MCP servers live only in `mcp_config.json` of agy's config folder (`$HOME/.gemini/config`,
///   where `agy mcp add` writes too). `--settings` takes only `settings.json` keys and ignores
///   `mcpServers`, so the server never goes there.
/// - Per-session `--settings` (never saved by agy): MCP tools allowed, the work folder trusted,
///   and `"modelProvider": "gemini"` when the login is `GEMINI_API_KEY` (agy ignores the key
///   without it). `--settings` must come before a subcommand (`agy --settings F models`).
enum AgyConfig {
    static let serverName = "splash-finish"

    static func configFolder(_ root: E2ERoot) -> URL {
        root.home.appendingPathComponent(".gemini/config", isDirectory: true)
    }
    static func mcpConfig(_ root: E2ERoot) -> URL { configFolder(root).appendingPathComponent("mcp_config.json") }
    static func settingsFile(_ root: E2ERoot) -> URL { root.url.appendingPathComponent("agy-settings.json") }

    /// Writes the root's `mcp_config.json` and the session settings; returns the settings file.
    @discardableResult
    static func write(root: E2ERoot, usesAPIKey: Bool, timeout: Int = 240) throws -> URL {
        let servers: [String: Any] = ["mcpServers": [serverName: [
            "command": root.splashFinish.path, "args": ["mcp", "--timeout", String(timeout)],
            "env": ["SPLASH_FINISH_QUESTION_DIR": root.questions.path, "SPLASH_FINISH_HOME": root.splashHome.path],
            "disabled": false,
        ] as [String: Any]]]
        try FileManager.default.createDirectory(at: configFolder(root), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: servers, options: [.prettyPrinted, .sortedKeys]).write(to: mcpConfig(root))

        var settings: [String: Any] = [
            "permissions": ["allow": ["mcp(*)"]],
            "trustedWorkspaces": [root.work.path],
        ]
        if usesAPIKey { settings["modelProvider"] = "gemini" }
        let file = settingsFile(root)
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: file)
        return file
    }
}
