import CryptoKit
import Darwin
import Foundation
import XCTest

/// Gating of the live suite (`LiveQuestionsTests`), which talks to real models with the
/// person's own logins.
///
/// - It runs only with `SPLASH_FINISH_LIVE=1`; without it every live test is skipped. It is
///   never a train or release check.
/// - `SPLASH_FINISH_LIVE_<CLIENT>_MODEL` (`CODEX`, `CLAUDE`, `AGY`) picks the model instead of
///   the cheapest default.
enum LiveGate {
    static var enabled: Bool { E2EGate.caller["SPLASH_FINISH_LIVE"] == "1" }

    static func requireLive() throws {
        guard enabled else { throw XCTSkip("live tests run only with SPLASH_FINISH_LIVE=1") }
    }

    /// `SPLASH_FINISH_LIVE_<CLIENT>_MODEL`, when set and not empty.
    static func modelOverride(_ client: String) -> String? {
        let value = E2EGate.caller["SPLASH_FINISH_LIVE_\(client.uppercased())_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}

/// The person's logins, read and never written.
///
/// - Codex: `auth.json` of the person's `CODEX_HOME` (or `~/.codex`) is copied into the root's
///   `CODEX_HOME` with an empty `refresh_token`, so the copy can never refresh, rotate or
///   invalidate the person's login. A token that expires in under 15 minutes skips the test.
/// - Claude: `CLAUDE_CODE_OAUTH_TOKEN`, or the access token read from the login Keychain with
///   `security find-generic-password -w` (10 s limit), passed to Claude Code as
///   `CLAUDE_CODE_OAUTH_TOKEN`. Nothing is written to the Keychain or to any file of the person.
/// - agy: a login that lives in the macOS Keychain skips the test (agy would reach that item
///   from any `HOME`); `GEMINI_API_KEY` of the caller is passed through; a file login is copied
///   alone into the root's `HOME`.
enum LiveCredentials {
    /// Tokens closer than this to their expiry skip the test instead of refreshing.
    static let minimumLifetime: TimeInterval = 15 * 60
    static var personHome: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    // MARK: Codex

    /// The person's Codex home: `CODEX_HOME` of the caller, else `~/.codex`.
    static var codexSource: URL {
        if let home = E2EGate.caller["CODEX_HOME"], home.hasPrefix("/") { return URL(fileURLWithPath: home, isDirectory: true) }
        return personHome.appendingPathComponent(".codex", isDirectory: true)
    }

    /// Copies `auth.json` into `codexHome` without its refresh token (0600).
    static func copyCodexLogin(into codexHome: URL) throws {
        let source = codexSource.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: source),
              var auth = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw XCTSkip("no Codex login at \(source.path): run codex login")
        }
        if var tokens = auth["tokens"] as? [String: Any] {
            guard let access = tokens["access_token"] as? String, let expiry = jwtExpiry(access) else {
                throw XCTSkip("the Codex login has no readable access token: run codex to refresh your login")
            }
            guard expiry.timeIntervalSinceNow >= minimumLifetime else {
                throw XCTSkip("the Codex access token expires in under 15 minutes: run codex to refresh your login")
            }
            // Codex needs the field; an empty one can never refresh the person's login.
            tokens["refresh_token"] = ""
            auth["tokens"] = tokens
        } else if (auth["OPENAI_API_KEY"] as? String)?.isEmpty ?? true {
            throw XCTSkip("the Codex login at \(source.path) has neither tokens nor an API key: run codex login")
        }
        let copy = try JSONSerialization.data(withJSONObject: auth, options: [.sortedKeys])
        try writePrivate(copy, to: codexHome.appendingPathComponent("auth.json"))
    }

    /// The `exp` claim of a JWT.
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// The cheapest model of the account that has `request_user_input_async`, from the person's
    /// `models_cache.json` (read only); `SPLASH_FINISH_LIVE_CODEX_MODEL` wins.
    static func codexModel() -> String {
        if let model = LiveGate.modelOverride("codex") { return model }
        let fallback = "gpt-6.2-sol"
        guard let data = try? Data(contentsOf: codexSource.appendingPathComponent("models_cache.json")),
              let cache = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = cache["models"] as? [[String: Any]] else { return fallback }
        return cheapestCodexModel(models) ?? fallback
    }

    /// Among listed models that offer the async question tool: "affordable"/"mini" first, then
    /// "fast", then anything not called the most capable; ties by Codex's own priority.
    static func cheapestCodexModel(_ models: [[String: Any]]) -> String? {
        func rank(_ model: [String: Any]) -> Int {
            let text = ((model["description"] as? String ?? "") + " " + (model["slug"] as? String ?? "")).lowercased()
            if ["affordable", "cheap", "mini", "nano", "lite"].contains(where: text.contains) { return 0 }
            if text.contains("fast") { return 1 }
            if text.contains("capable") || text.contains("max") { return 3 }
            return 2
        }
        return models
            .filter { ($0["experimental_supported_tools"] as? [String] ?? []).contains("request_user_input_async") }
            .filter { ($0["visibility"] as? String ?? "list") == "list" }
            .min { (rank($0), ($0["priority"] as? Int) ?? 999) < (rank($1), ($1["priority"] as? Int) ?? 999) }?["slug"] as? String
    }

    // MARK: Claude

    static var claudeConfigSource: URL {
        if let dir = E2EGate.caller["CLAUDE_CONFIG_DIR"], dir.hasPrefix("/") { return URL(fileURLWithPath: dir, isDirectory: true) }
        return personHome.appendingPathComponent(".claude", isDirectory: true)
    }

    /// Keychain services Claude Code uses: `Claude Code-credentials-<first 8 hex of
    /// sha256(CLAUDE_CONFIG_DIR)>` when the caller sets the folder, then the plain one.
    static var claudeKeychainServices: [String] {
        var services = [String]()
        if let dir = E2EGate.caller["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            let hash = SHA256.hash(data: Data(dir.utf8)).map { String(format: "%02x", $0) }.joined()
            services.append("Claude Code-credentials-\(hash.prefix(8))")
        }
        services.append("Claude Code-credentials")
        return services
    }

    /// The OAuth access token for `CLAUDE_CODE_OAUTH_TOKEN`.
    static func claudeToken() throws -> String {
        if let token = E2EGate.caller["CLAUDE_CODE_OAUTH_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            return token
        }
        let file = claudeConfigSource.appendingPathComponent(".credentials.json")
        if let data = try? Data(contentsOf: file), let token = try claudeAccessToken(credentials: data) { return token }
        let account = E2EGate.caller["USER"] ?? NSUserName()
        for service in claudeKeychainServices {
            // Read only: -w prints the secret; nothing is ever added or changed.
            let result = runLimited("/usr/bin/security", ["find-generic-password", "-s", service, "-a", account, "-w"], seconds: 10)
            if result.timedOut { throw XCTSkip("reading the Claude login from the Keychain took over 10 s (allow access, or set CLAUDE_CODE_OAUTH_TOKEN)") }
            guard result.status == 0, let token = try claudeAccessToken(credentials: Data(result.output.utf8)) else { continue }
            return token
        }
        throw XCTSkip("no Claude login: set CLAUDE_CODE_OAUTH_TOKEN (claude setup-token) or log in with claude")
    }

    /// `claudeAiOauth.accessToken` of Claude Code's credentials JSON; skips when it expires soon.
    static func claudeAccessToken(credentials: Data) throws -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: credentials)) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        if let expires = (oauth["expiresAt"] as? NSNumber)?.doubleValue,
           Date(timeIntervalSince1970: expires / 1000).timeIntervalSinceNow < minimumLifetime {
            throw XCTSkip("the Claude access token expires in under 15 minutes: run claude to refresh your login")
        }
        return token
    }

    // MARK: agy

    static var agySource: URL { personHome.appendingPathComponent(".gemini", isDirectory: true) }
    /// File logins agy may keep instead of the Keychain, relative to `~/.gemini`.
    static let agyLoginFiles = ["antigravity-cli/auth.json", "antigravity-cli/credentials.json", "antigravity-cli/oauth_creds.json",
                                "oauth_creds.json"]

    /// What the agy session needs for its login: variables to add, after the login file (if
    /// any) was copied into `home`. Skips when the login lives in the Keychain.
    static func agyLogin(into home: URL) throws -> [String: String] {
        // Attributes only (no -w): finding the item reads no secret.
        let keychain = runLimited("/usr/bin/security", ["find-generic-password", "-s", "gemini", "-a", "antigravity"], seconds: 10)
        if keychain.status == 0 {
            throw XCTSkip("agy keeps its login in the macOS Keychain (service gemini, account antigravity); the live agy test copies only a file login and never uses the Keychain")
        }
        if let key = E2EGate.caller["GEMINI_API_KEY"], !key.isEmpty { return ["GEMINI_API_KEY": key] }
        for name in agyLoginFiles {
            let source = agySource.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: source) else { continue }
            let target = home.appendingPathComponent(".gemini", isDirectory: true).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writePrivate(data, to: target)
            return [:]
        }
        throw XCTSkip("no agy login file under \(agySource.path) and no GEMINI_API_KEY")
    }

    // MARK: Helpers

    static func writePrivate(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw E2EError("Could not write \(url.path)") }
        defer { close(fd) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw E2EError("Could not write \(url.path)") }
    }

    /// Runs a short command with a time limit; standard error is dropped.
    static func runLimited(_ executable: String, _ arguments: [String], seconds: TimeInterval,
                           environment: [String: String]? = nil, directory: URL? = nil) -> (status: Int32, output: String, timedOut: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let collected = LockedData()
        pipe.fileHandleForReading.readabilityHandler = { handle in collected.append(handle.availableData) }
        guard (try? process.run()) != nil else { return (-1, "", false) }
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        let timedOut = process.isRunning
        if timedOut { process.terminate(); usleep(200_000); if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        collected.append(pipe.fileHandleForReading.readDataToEndOfFile())
        return (process.terminationStatus, String(decoding: collected.data, as: UTF8.self), timedOut)
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    func append(_ data: Data) { lock.lock(); storage.append(data); lock.unlock() }
    var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
}

/// The person's login and settings files before a live test, to check afterwards that the
/// test changed none of them, and history files, to check that the test's marker never
/// reached them. History is not compared byte for byte: the person may use the agent at the
/// same time.
struct PersonalFiles {
    let watched: [URL]
    let history: [URL]
    private let before: [String: String]

    init(watched: [URL], history: [URL]) {
        self.watched = watched; self.history = history
        before = Dictionary(uniqueKeysWithValues: watched.map { ($0.path, Self.fingerprint($0)) })
    }

    static func fingerprint(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "missing" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Watched files whose content changed since `init`.
    var changed: [String] { watched.filter { before[$0.path] != Self.fingerprint($0) }.map(\.path) }

    /// History files that mention `marker`.
    func mentioning(_ marker: String) -> [String] {
        history.filter { url in
            guard let data = try? Data(contentsOf: url) else { return false }
            return data.range(of: Data(marker.utf8)) != nil
        }.map(\.path)
    }

    static var codex: PersonalFiles {
        let home = LiveCredentials.codexSource
        return PersonalFiles(watched: ["auth.json", "config.toml", "hooks.json"].map { home.appendingPathComponent($0) },
                             history: ["history.jsonl", "session_index.jsonl"].map { home.appendingPathComponent($0) })
    }
    static var claude: PersonalFiles {
        let dir = LiveCredentials.claudeConfigSource
        return PersonalFiles(watched: ["settings.json", ".credentials.json"].map { dir.appendingPathComponent($0) },
                             history: [dir.appendingPathComponent("history.jsonl")])
    }
    static var agy: PersonalFiles {
        let dir = LiveCredentials.agySource
        return PersonalFiles(watched: (["antigravity-cli/settings.json", "config/config.json", "config/hooks.json",
                                        "config/mcp_config.json", "settings.json"] + LiveCredentials.agyLoginFiles)
                                .map { dir.appendingPathComponent($0) },
                             history: [dir.appendingPathComponent("antigravity-cli/history.jsonl")])
    }
}
