import CryptoKit
import Darwin
import Foundation
import XCTest
import SplashFinishCore

/// Real interactive Codex CLIs in PTYs, against `MockResponsesAPI`, in the root's `CODEX_HOME`:
///
/// - Splash Finish's hooks are installed there by `IntegrationInstaller`;
/// - `config.toml` has a custom provider (`wire_api = "responses"`, the mock's `base_url`, a fake
///   key from `SFE2E_MOCK_OPENAI_KEY`), `approval_policy = "never"`, `sandbox_mode = "read-only"`,
///   no feature flags, the work folder trusted and every installed hook trusted the way Codex
///   persists trust (`[hooks.state."<CODEX_HOME>/hooks.json:<event>:<i>:<j>"] trusted_hash`);
/// - Codex runs as `codex --no-alt-screen "<prompt>"`, without
///   `--dangerously-bypass-hook-trust` and without `-c` overrides, both of which keep the TUI off
///   the app-server daemon. The sessions and `codex queue` therefore share the daemon at
///   `<CODEX_HOME>/app-server-control/app-server-control.sock`.
///
/// A hook-trust or project-trust prompt is never answered: `failOnTrustPrompt` fails the test
/// with the screen. `stop()` ends the sessions, runs `codex app-server daemon stop` with the
/// same environment and ends the daemon's updater, so nothing keeps running under the root.
@MainActor final class CodexSession {
    /// Not a key: the mock accepts anything, and the real API is never reached.
    static let apiKey = "sk-splash-finish-e2e-not-a-key"
    static let keyVariable = "SFE2E_MOCK_OPENAI_KEY"
    /// A catalog model whose entry lists `request_user_input_async`.
    static let model = "gpt-6.2-sol"
    /// Texts of Codex's hook-trust and folder-trust prompts.
    static let trustPrompts = ["Hooks need review", "Trust all and continue", "Continue without trusting",
                               "Do you trust", "trust the contents", "Trust this folder"]

    let root: E2ERoot
    let server: MockModelServer
    let api: MockResponsesAPI
    private(set) var ptys = [PTYDriver]()
    private var stopped = false

    /// Starts the mock, installs the hooks and writes `config.toml`; `run` starts a Codex session.
    init(root: E2ERoot, app: AppHarness) throws {
        self.root = root
        server = MockModelServer(logFile: root.logs.appendingPathComponent("model-server.log"))
        server.models = [Self.model]
        api = MockResponsesAPI(server: server)
        try server.start()
        try app.installIntegrations([.codex])
        root.set(Self.keyVariable, Self.apiKey)
        try writeConfig()
    }

    var hooksFile: URL { root.codexHome.appendingPathComponent("hooks.json") }
    var configFile: URL { root.codexHome.appendingPathComponent("config.toml") }
    /// The app-server daemon's control socket under the temporary `CODEX_HOME`.
    var daemonSocket: URL { root.codexHome.appendingPathComponent("app-server-control/app-server-control.sock") }

    /// `codex --no-alt-screen "<prompt>"` in the root's work folder.
    func run(prompt: String) throws -> PTYDriver {
        let codex = try E2EGate.program("codex")
        let pty = try PTYDriver(executable: codex, arguments: ["--no-alt-screen", prompt],
                                environment: root.environment, directory: root.work, columns: 120, rows: 50)
        root.track(pty.pid)
        ptys.append(pty)
        return pty
    }

    /// Fails with the screen when Codex shows a hook-trust or project-trust prompt.
    func failOnTrustPrompt(_ pty: PTYDriver) throws {
        let screen = pty.screen
        if let prompt = Self.trustPrompts.first(where: { screen.contains($0) }) {
            throw E2EError("Codex shows a trust prompt (\"\(prompt)\"); the test never answers it. Screen:\n\(screen)")
        }
    }

    /// Waits for the daemon's socket under the temporary root; a trust prompt fails at once.
    func waitForDaemon(_ ptys: [PTYDriver], timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            for pty in ptys { try failOnTrustPrompt(pty) }
            guard let problem = daemonSocketProblem() else { return }
            guard Date() < deadline else {
                throw E2EError("No app-server daemon socket of the temporary root after \(Int(timeout)) s: \(problem). Screen:\n\(ptys.first?.screen ?? "")")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Nil when the daemon of the temporary `CODEX_HOME` listens; else what is missing.
    ///
    /// On Unix, Codex 47a3465 binds the daemon's listener at a protected path and puts a
    /// rendezvous symlink at `<CODEX_HOME>/app-server-control/app-server-control.sock`
    /// (`protected_socket_path`, codex-rs/app-server-transport/src/transport/unix_socket.rs): the
    /// target is `/private/tmp/codex-daemon-<uid>/<sha256 of the canonical rendezvous path>`, so
    /// it belongs to this `CODEX_HOME` only and never to the person's own daemon. The check wants
    /// the rendezvous under the root, the target named for it, and a socket at the target.
    func daemonSocketProblem() -> String? {
        let path = daemonSocket.path
        guard path.hasPrefix(root.path + "/") else { return "\(path) is not under \(root.path)" }
        var info = stat()
        guard lstat(path, &info) == 0 else { return "nothing at \(path)" }
        if (info.st_mode & S_IFMT) == S_IFLNK {
            let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
            let expected = Self.protectedSocketPath(rendezvous: daemonSocket)
            guard target == expected else { return "\(path) points to \(target), not \(expected)" }
        }
        guard Self.isSocket(path) else { return "\(path) does not lead to a socket" }
        return nil
    }

    /// Codex's `protected_socket_path`: the shared daemon directory (`/tmp` resolved, then
    /// `codex-daemon-<euid>`) joined with the lowercase hex SHA-256 of the rendezvous path with its
    /// folder resolved.
    static func protectedSocketPath(rendezvous: URL) -> String {
        let canonical = canonicalPath(rendezvous.deletingLastPathComponent().path) + "/" + rendezvous.lastPathComponent
        let hash = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(canonicalPath("/tmp"))/codex-daemon-\(geteuid())/\(hash)"
    }

    /// `realpath(3)`, like Rust's `fs::canonicalize`; `URL.resolvingSymlinksInPath` would drop `/private`.
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// True when `path`, its symlinks followed, is a Unix socket.
    static func isSocket(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
    }

    /// Ends the sessions, saves their screens in `logs/codex-screen-<n>.txt`, stops the daemon
    /// (`codex app-server daemon stop`, same environment) and its updater, then the mock.
    func stop() {
        guard !stopped else { return }
        stopped = true
        for (index, pty) in ptys.enumerated() {
            pty.terminate()
            try? pty.screen.write(to: root.logs.appendingPathComponent("codex-screen-\(index + 1).txt"), atomically: true, encoding: .utf8)
        }
        if let codex = E2EGate.lookup("codex", path: E2EGate.caller["PATH"] ?? ""),
           let process = try? root.spawn("codex-daemon-stop", codex, ["app-server", "daemon", "stop"]) {
            let deadline = Date().addingTimeInterval(20)
            while process.exitStatus == nil && Date() < deadline { usleep(50_000) }
            process.terminate()
        }
        stopUpdater()
        server.stop()
    }

    /// `daemon stop` leaves the daemon's updater (`codex app-server daemon pid-update-loop`)
    /// running; it handles SIGTERM. Its pid is in `app-server-daemon/daemon-updater.pid`, and it
    /// is ended only when its command line names this root.
    private func stopUpdater() {
        let file = root.codexHome.appendingPathComponent("app-server-daemon/daemon-updater.pid")
        guard let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 1 else { return }
        let command = E2ERoot.run("/bin/ps", ["-o", "command=", "-p", String(pid)])
        guard command.contains(root.path) else { return }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(50_000) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    // MARK: Configuration

    /// The provider, the policies, the trusted work folder and the trusted hooks.
    private func writeConfig() throws {
        var text = """
        # Splash Finish end-to-end test: a temporary CODEX_HOME. No feature flags.
        model = "\(Self.model)"
        model_provider = "sfe2e-mock"
        approval_policy = "never"
        sandbox_mode = "read-only"
        check_for_update_on_startup = false

        [analytics]
        enabled = false

        [model_providers.sfe2e-mock]
        name = "Splash Finish E2E mock"
        base_url = "\(server.baseURL.absoluteString)/v1"
        wire_api = "responses"
        env_key = "\(Self.keyVariable)"


        """
        var folders = [root.work.path]
        let resolved = root.work.resolvingSymlinksInPath().path
        if !folders.contains(resolved) { folders.append(resolved) }
        for folder in folders {
            text += "[projects.\(Self.tomlString(folder))]\ntrust_level = \"trusted\"\n\n"
        }
        let hooks = try Data(contentsOf: hooksFile)
        for state in try Self.hookTrust(hooksJSON: hooks, path: hooksFile.path) {
            text += "[hooks.state.\(Self.tomlString(state.key))]\ntrusted_hash = \(Self.tomlString(state.hash))\n\n"
        }
        try text.write(to: configFile, atomically: true, encoding: .utf8)
    }

    /// A TOML basic string.
    static func tomlString(_ text: String) -> String { jsonString(text) }

    // MARK: Hook trust

    /// The trust state Codex would persist for every handler of a `hooks.json` at `path`: the
    /// key `<path>:<event>:<group>:<handler>` and its hash.
    static func hookTrust(hooksJSON data: Data, path: String) throws -> [(key: String, hash: String)] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = object["hooks"] as? [String: Any] else { throw E2EError("\(path) has no hooks object") }
        var states = [(key: String, hash: String)]()
        for event in hooks.keys.sorted() {
            guard let label = eventLabels[event] else { throw E2EError("Unknown Codex hook event \(event)") }
            guard let groups = hooks[event] as? [[String: Any]] else { throw E2EError("Bad groups for \(event)") }
            for (groupIndex, group) in groups.enumerated() {
                let handlers = group["hooks"] as? [[String: Any]] ?? []
                for (handlerIndex, handler) in handlers.enumerated() {
                    let hash = try hookHash(event: event, matcher: group["matcher"] as? String, handler: handler)
                    states.append(("\(path):\(label):\(groupIndex):\(handlerIndex)", hash))
                }
            }
        }
        return states
    }

    /// Codex's `hook_event_key_label` (codex-rs/hooks/src/lib.rs at 47a3465).
    static let eventLabels = [
        "PreToolUse": "pre_tool_use", "PermissionRequest": "permission_request", "PostToolUse": "post_tool_use",
        "PreCompact": "pre_compact", "PostCompact": "post_compact", "PreModelRequest": "pre_model_request",
        "PostModelRequest": "post_model_request", "SessionStart": "session_start", "SessionEnd": "session_end",
        "UserPromptSubmit": "user_prompt_submit", "SubagentStart": "subagent_start", "SubagentStop": "subagent_stop",
        "Stop": "stop", "Interrupt": "interrupt",
    ]
    /// Events whose matcher counts (`matcher_pattern_for_event`, codex-rs/hooks/src/events/common.rs).
    static let matcherEvents: Set<String> = ["PreToolUse", "PermissionRequest", "PostToolUse", "SessionStart", "SessionEnd",
                                             "SubagentStart", "SubagentStop", "PreCompact", "PostCompact"]

    /// The trust hash of one command handler, as Codex 47a3465 computes it in `hook_hash`
    /// (codex-rs/hooks/src/engine/discovery.rs) with `version_for_toml`
    /// (codex-rs/config/src/fingerprint.rs):
    ///
    /// 1. the identity is `NormalizedHookIdentity { event_name, #[serde(flatten)] MatcherGroup }`:
    ///    `event_name` is the event's key label, `matcher` the group's matcher for events that
    ///    use one (`matcher_pattern_for_event`), `hooks` the one normalized handler;
    /// 2. the normalized command handler (`append_matcher_groups`) has `type = "command"`, the
    ///    `command`, `timeout` = `normalize_command_hook` (SessionEnd and Interrupt: default 1,
    ///    clamped to 1…3; others: default 600, at least 1), `async`, and `statusMessage` when set;
    ///    `commandWindows` is dropped, and TOML omits the `None` fields;
    /// 3. the identity becomes a TOML value, then JSON with every object's keys sorted, written
    ///    compactly by `serde_json::to_vec`; the hash is `sha256:` and the lowercase hex SHA-256.
    ///
    /// Fields the installer never writes (`onFailure`, `additionalContextLimit`, `commandWindows`,
    /// other handler types) are refused rather than guessed.
    static func hookHash(event: String, matcher: String?, handler: [String: Any]) throws -> String {
        guard let label = eventLabels[event] else { throw E2EError("Unknown Codex hook event \(event)") }
        guard handler["type"] as? String == "command", let command = handler["command"] as? String else {
            throw E2EError("Only command hooks are hashed: \(handler)")
        }
        let known: Set<String> = ["type", "command", "timeout", "async", "statusMessage"]
        if let extra = handler.keys.first(where: { !known.contains($0) }) {
            throw E2EError("Hook field \(extra) is not covered by the copy of Codex's trust hash")
        }
        let given = (handler["timeout"] as? NSNumber)?.intValue
        let timeout = (event == "SessionEnd" || event == "Interrupt") ? min(max(given ?? 1, 1), 3) : max(given ?? 600, 1)
        var normalized: [String: Any] = ["type": "command", "command": command, "timeout": timeout,
                                         "async": (handler["async"] as? Bool) ?? false]
        if let status = handler["statusMessage"] as? String { normalized["statusMessage"] = status }
        var identity: [String: Any] = ["event_name": label, "hooks": [normalized]]
        if matcherEvents.contains(event), let matcher { identity["matcher"] = matcher }
        let digest = SHA256.hash(data: Data(canonicalJSON(identity).utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// `serde_json::to_vec` of a value whose objects are sorted: no spaces, keys in byte order.
    static func canonicalJSON(_ value: Any) -> String {
        switch value {
        case let text as String: return jsonString(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        case let array as [Any]: return "[" + array.map(canonicalJSON).joined(separator: ",") + "]"
        case let object as [String: Any]:
            let keys = object.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            return "{" + keys.map { jsonString($0) + ":" + canonicalJSON(object[$0]!) }.joined(separator: ",") + "}"
        default: return "null"
        }
    }

    /// A JSON string literal with serde_json's escaping (no escaped slashes, UTF-8 kept).
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}
