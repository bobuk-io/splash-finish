import Darwin
import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// The deterministic question scenarios with real models and the person's own logins:
///
/// - Codex: two `request_user_input_async` questions, one answered with Submit (`codex queue`);
///   only that card closes, and the reply envelope with the answer reaches the thread.
/// - Claude: `AskUserQuestion` answered in Splash Finish, and left with Answer in terminal and
///   answered in Claude Code's own question; the `tool_result` carries the chosen option.
/// - agy: `agy -p` calls `ask_choice` of `SplashFinish mcp` (stdio, from per-session
///   `--settings`); agy prints the option chosen on the card.
///
/// Runs only with `SPLASH_FINISH_LIVE=1` (see `LiveGate`, docs/testing.md); never a train or
/// release check. One session at a time, short prompts that ask for the tool directly, the
/// cheapest model unless `SPLASH_FINISH_LIVE_<CLIENT>_MODEL` says otherwise. A model that does
/// not call the tool fails the test with a clear message; nothing retries. Logins are copied
/// or passed as described in `LiveCredentials`; afterwards the person's login and settings
/// files are unchanged and their history does not mention the test.
final class LiveQuestionsTests: XCTestCase {
    override func setUpWithError() throws { try LiveGate.requireLive() }

    /// Seconds a model has to call the tool after the prompt.
    static let toolTimeout: TimeInterval = 180

    // MARK: Codex

    @MainActor func testCodexTwoQuestionsOneAnswered() async throws {
        // In the test body, not setUp: XCTest counts an error thrown in setUp as skipped too.
        let codex = try E2EGate.program("codex")
        let personal = PersonalFiles.codex
        let (root, app) = try E2ESession.start(self)
        try LiveCredentials.copyCodexLogin(into: root.codexHome)
        let model = LiveCredentials.codexModel()
        let session = LiveCodex(root: root, codex: codex)
        addTeardownBlock { @MainActor in session.stop() }
        try session.writeConfig(model: model)
        try app.installIntegrations([.codex])
        let trusted = try await session.trustHooks()
        XCTAssertGreaterThan(trusted, 0, "no Splash Finish hook in hooks/list")
        try await session.startDaemon()

        let marker = "SFLIVE-\(Self.shortID())"
        let color = "\(marker) color: which color?", size = "\(marker) size: which size?"
        let prompt = """
            Call request_user_input_async exactly once, right now, with these two questions and nothing else: \
            1) title "\(color)" with options ["Red", "Blue"]; 2) title "\(size)" with options ["Small", "Large"]. \
            Do not run commands or read files. After the call, end your turn and wait for my answers.
            """
        let pty = try session.run(prompt: prompt)

        var cards = [(id: String, form: QuestionForm)]()
        do {
            try await app.waitUntil("two Codex question cards", timeout: Self.toolTimeout) {
                cards = app.questions.filter { $0.value.codex != nil && $0.value.questions.first?.prompt.contains(marker) == true }
                    .sorted { ($0.value.codex?.index ?? 0) < ($1.value.codex?.index ?? 0) }.map { ($0.key, $0.value) }
                return cards.count >= 2
            }
        } catch {
            let called = session.rolloutText().contains(CodexQuestions.toolName)
            throw E2EError("""
                Codex (\(model)) \(called ? "called request_user_input_async, but the cards did not arrive" : "did not call request_user_input_async") \
                within \(Int(Self.toolTimeout)) s; the live test does not retry. Cards: \(cards.count). Screen:
                \(pty.screen)
                """)
        }
        XCTAssertEqual(cards.count, 2)
        let (colorID, colorCard) = cards[0], (sizeID, sizeCard) = cards[1]
        XCTAssertEqual(colorCard.client, "codex")
        XCTAssertTrue(colorCard.questions.first?.prompt.contains("color") == true, "\(colorCard.questions)")
        XCTAssertTrue(sizeCard.questions.first?.prompt.contains("size") == true, "\(sizeCard.questions)")
        XCTAssertNotNil(colorCard.codex?.codexPath, "without a codex path the card is read-only")
        XCTAssertEqual(colorCard.codex?.codexHome, root.codexHome.path)

        // Submit runs `codex queue` against the root's daemon.
        let labels = colorCard.questions.first?.options.map(\.label) ?? []
        if labels.contains("Blue") { try app.answer(colorID, selecting: ["Blue"]) } else { try app.answer(colorID, custom: "Blue") }
        do {
            try await app.waitUntil("the answered card to close", timeout: CodexQueue.timeLimit + 15) { app.questions[colorID] == nil }
        } catch {
            throw E2EError("\(error); card error: \(app.model.questionErrors[colorID] ?? "none")")
        }

        // Codex got the answer: the thread has the reply envelope with it.
        try await app.waitUntil("the reply envelope in the Codex thread", timeout: 60) {
            session.rolloutStrings().contains { $0.contains(CodexQuestions.replyStart) && $0.contains(#""answer":"Blue""#) }
        }
        // Its UserPromptSubmit closes only the answered card.
        try await app.waitUntil("the question-reply event", timeout: 30) {
            app.links.contains { $0.absoluteString.contains("question-reply") }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNotNil(app.questions[sizeID], "the unanswered card stays open")
        XCTAssertEqual(app.linkErrors, [])

        pty.terminate()
        session.stop()
        XCTAssertEqual(personal.changed, [], "the person's Codex login and settings stay unchanged")
        XCTAssertEqual(personal.mentioning(marker), [], "the person's Codex history never sees the test")
    }

    // MARK: Claude

    @MainActor func testClaudeAnswer() async throws {
        let marker = "SFLIVE-\(Self.shortID())"
        try await claudeScenario(marker: marker) { app, id, _ in
            try app.answer(id, selecting: ["Pelican"])
            try await app.waitUntil("the answered card to close", timeout: 15) { app.questions[id] == nil }
        }
    }

    @MainActor func testClaudeAnswerInTerminal() async throws {
        let marker = "SFLIVE-\(Self.shortID())"
        try await claudeScenario(marker: marker) { app, id, pty in
            app.leave(id)
            try await app.waitUntil("the left card to close", timeout: 15) { app.questions[id] == nil }
            // Claude Code's own question: pick Pelican by its number.
            var number: Character?
            try await app.waitUntil("Claude Code's question with Pelican", timeout: 30) {
                number = Self.optionNumber("Pelican", screen: pty.screen); return number != nil
            }
            pty.send(String(number!))
            // A single question may go to a review tab before it is sent.
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if pty.screen.contains("Submit answers") { pty.send("\r"); break }
                if !pty.screen.contains("Pelican") { break }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Asks one AskUserQuestion with Walrus and Pelican; `respond` picks Pelican one way or another;
    /// then the tool_result in the transcript carries Pelican.
    @MainActor private func claudeScenario(marker: String,
                                           respond: (AppHarness, String, PTYDriver) async throws -> Void) async throws {
        _ = try E2EGate.program("claude")
        let token = try LiveCredentials.claudeToken()
        let personal = PersonalFiles.claude
        let (root, app) = try E2ESession.start(self)
        let model = LiveGate.modelOverride("claude") ?? "haiku"
        try app.installIntegrations([.claude], claudeQuestions: true)
        try ClaudeSession.writeClaudeJSON(root: root, approvedKey: nil)
        root.set("CLAUDE_CODE_OAUTH_TOKEN", token)
        root.set("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
        root.set("DISABLE_AUTOUPDATER", "1")
        root.set("CLAUDE_CODE_DISABLE_TERMINAL_TITLE", "1")
        let debugLog = root.logs.appendingPathComponent("claude-debug.txt")
        let question = "\(marker): which animal?"
        let prompt = """
            Call the AskUserQuestion tool right now with exactly one question: question "\(question)", header "Animal", \
            multiSelect false, options "Walrus" and "Pelican" (one short description each). Do nothing else first. \
            After the answer, reply with only the chosen animal.
            """
        let pty = try PTYDriver(executable: try E2EGate.program("claude"),
                                arguments: ["--model", model, "--debug-file", debugLog.path, prompt],
                                environment: root.environment, directory: root.work, columns: 120, rows: 50)
        root.track(pty.pid)
        addTeardownBlock { @MainActor in
            pty.terminate()
            try? pty.screen.write(to: root.logs.appendingPathComponent("claude-screen.txt"), atomically: true, encoding: .utf8)
        }

        let card: (id: String, form: QuestionForm)
        do {
            card = try await app.waitForQuestion(timeout: Self.toolTimeout) { $0.questions.first?.prompt.contains(marker) == true }
        } catch {
            let called = Self.claudeToolUses(root).isEmpty == false
            throw E2EError("""
                Claude (\(model)) \(called ? "called AskUserQuestion, but no card arrived" : "did not call AskUserQuestion") \
                within \(Int(Self.toolTimeout)) s; the live test does not retry. Screen:
                \(pty.screen)
                """)
        }
        XCTAssertEqual(card.form.client, "claude")
        XCTAssertEqual(Set(card.form.questions.first?.options.map(\.label) ?? []), ["Walrus", "Pelican"])
        try await respond(app, card.id, pty)

        var result: String?
        do {
            try await app.waitUntil("the AskUserQuestion tool_result", timeout: 60) {
                result = Self.claudeToolUses(root).compactMap(\.result).first; return result != nil
            }
        } catch { throw E2EError("\(error). Screen:\n\(pty.screen)") }
        XCTAssertTrue(result?.contains("Pelican") == true, result ?? "")
        XCTAssertFalse(result?.contains("Walrus") == true, result ?? "")
        XCTAssertEqual(app.linkErrors, [])

        pty.terminate()
        XCTAssertEqual(personal.changed, [], "the person's Claude settings stay unchanged")
        XCTAssertEqual(personal.mentioning(marker), [], "the person's Claude history never sees the test")
    }

    /// AskUserQuestion calls in the root's transcripts, with the text of their tool_result.
    nonisolated static func claudeToolUses(_ root: E2ERoot) -> [(id: String, result: String?)] {
        let lines = ClaudeSession.transcript(root: root)
        func blocks(_ line: [String: Any]) -> [[String: Any]] {
            (line["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        }
        let ids = lines.flatMap(blocks).filter { $0["type"] as? String == "tool_use" && $0["name"] as? String == "AskUserQuestion" }
            .compactMap { $0["id"] as? String }
        return ids.map { id in
            let block = lines.flatMap(blocks).first { $0["type"] as? String == "tool_result" && $0["tool_use_id"] as? String == id }
            let text: String? = block.map { block in
                if let text = block["content"] as? String { return text }
                return (block["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            return (id, text)
        }
    }

    /// The digit Claude Code shows before `label` ("2. Pelican").
    nonisolated static func optionNumber(_ label: String, screen: String) -> Character? {
        for line in screen.split(separator: "\n") where line.contains(label) {
            let pattern = try! NSRegularExpression(pattern: #"([1-9])\.\s+"# + NSRegularExpression.escapedPattern(for: label))
            let text = String(line)
            if let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range(at: 1), in: text) { return text[range].first }
        }
        return nil
    }

    // MARK: agy

    @MainActor func testAgyMCP() async throws {
        let agy = try E2EGate.program("agy")
        let personal = PersonalFiles.agy
        let (root, app) = try E2ESession.start(self)
        for (name, value) in try LiveCredentials.agyLogin(into: root.home) { root.set(name, value) }
        let model = try LiveGate.modelOverride("agy") ?? agyFlash(agy, root: root)

        // Per-session settings: SplashFinish mcp over stdio, its tools allowed. Never saved by agy.
        let settings: [String: Any] = [
            "mcpServers": ["splash-finish": [
                "command": root.splashFinish.path, "args": ["mcp", "--timeout", "240"],
                "env": ["SPLASH_FINISH_QUESTION_DIR": root.questions.path, "SPLASH_FINISH_HOME": root.splashHome.path],
            ] as [String: Any]],
            "permissions": ["allow": ["mcp(*)"]],
            "trustedWorkspaces": [root.work.path],
        ]
        let settingsFile = root.url.appendingPathComponent("agy-settings.json")
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsFile)

        let marker = "SFLIVE-\(Self.shortID())"
        let prompt = """
            Call the ask_choice tool of the splash-finish MCP server right now with question "\(marker): which animal?" \
            and options ["Walrus", "Pelican"]. Do nothing else. Then reply with only the option it returned.
            """
        let process = try root.spawn("agy", agy, ["-p", prompt, "--model", model, "--settings", settingsFile.path,
                                                  "--print-timeout", "300s"])
        let card: (id: String, form: QuestionForm)
        do {
            card = try await app.waitForQuestion(timeout: Self.toolTimeout) { $0.questions.first?.prompt.contains(marker) == true }
        } catch {
            process.terminate()
            throw E2EError("""
                agy (\(model)) did not call ask_choice within \(Int(Self.toolTimeout)) s; the live test does not retry.
                stdout:
                \(process.standardOutput.suffix(2000))
                stderr:
                \(process.standardError.suffix(3000))
                """)
        }
        XCTAssertEqual(Set(card.form.questions.first?.options.map(\.label) ?? []), ["Walrus", "Pelican"])
        try app.answer(card.id, selecting: ["Pelican"])
        try await app.waitUntil("the answered card to close", timeout: 15) { app.questions[card.id] == nil }

        guard let status = await process.exit(within: 180) else {
            process.terminate()
            throw E2EError("agy did not finish within 180 s after the answer.\nstdout:\n\(process.standardOutput.suffix(2000))")
        }
        XCTAssertEqual(status, 0, process.standardError.suffix(3000).description)
        XCTAssertTrue(process.standardOutput.contains("Pelican"), "agy got the chosen option: \(process.standardOutput.suffix(2000))")
        XCTAssertFalse(process.standardOutput.contains("Walrus"), process.standardOutput.suffix(2000).description)
        XCTAssertEqual(app.linkErrors, [])
        XCTAssertEqual(personal.changed, [], "the person's agy login and settings stay unchanged")
        XCTAssertEqual(personal.mentioning(marker), [], "the person's agy history never sees the test")
    }

    /// The first Flash model `agy models` lists for the account.
    @MainActor private func agyFlash(_ agy: URL, root: E2ERoot) throws -> String {
        let list = LiveCredentials.runLimited(agy.path, ["models"], seconds: 60, environment: root.environment, directory: root.work)
        let ids = list.output.split(separator: "\n").compactMap { $0.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init) }
        guard let flash = ids.first(where: { $0.lowercased().contains("flash") }) else {
            throw E2EError("agy models lists no Flash model (\(ids.prefix(12).joined(separator: ", "))); set SPLASH_FINISH_LIVE_AGY_MODEL")
        }
        return flash
    }

    // MARK: Helpers

    nonisolated static func shortID() -> String { String(UUID().uuidString.prefix(8)) }
}

/// A real Codex CLI in a PTY in the root's `CODEX_HOME`, with the person's login copied by
/// `LiveCredentials`:
///
/// - `config.toml` holds the model (reasoning low), the trusted work folder and the trust of
///   Splash Finish's hooks, taken from `hooks/list` of `codex app-server` (the hashes Codex itself
///   computes), so the hooks run without `--dangerously-bypass-hook-trust`;
/// - the root's own app-server daemon is started first, so the TUI and `codex queue` from the
///   card share it. Nothing is passed with `-c`: command-line overrides keep the TUI off the daemon.
@MainActor final class LiveCodex {
    let root: E2ERoot
    let codex: URL
    private(set) var pty: PTYDriver?
    private var daemonStarted = false

    init(root: E2ERoot, codex: URL) { self.root = root; self.codex = codex }

    var config: URL { root.codexHome.appendingPathComponent("config.toml") }

    func writeConfig(model: String) throws {
        var folders = [root.work.path]
        if root.work.path.hasPrefix("/private/") { folders.append(String(root.work.path.dropFirst("/private".count))) }
        var text = """
            model = \(Self.toml(model))
            model_reasoning_effort = "low"
            check_for_update_on_startup = false

            [tui]
            screen_reader_detection_done = true

            [tui.model_availability_nux]
            \(Self.toml(model)) = 4

            """
        for folder in folders { text += "\n[projects.\(Self.toml(folder))]\ntrust_level = \"trusted\"\n" }
        try text.write(to: config, atomically: true, encoding: .utf8)
    }

    /// Trusts every hook `hooks/list` reports for the work folder; returns how many.
    func trustHooks() async throws -> Int {
        let requests = [
            #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"splash-finish-e2e","version":"1"}}}"#,
            #"{"method":"initialized"}"#,
            "{\"id\":2,\"method\":\"hooks/list\",\"params\":{\"cwds\":[\(Self.toml(root.work.path))]}}",
        ].joined(separator: "\n") + "\n"
        let file = root.url.appendingPathComponent("hooks-list.jsonl")
        try requests.write(to: file, atomically: true, encoding: .utf8)
        // stdin stays open until the answer is read; the process group goes with the root.
        let server = try root.spawn("codex-hooks-list", URL(fileURLWithPath: "/bin/sh"),
                                    ["-c", "{ cat \"$1\"; sleep 60; } | \"$2\" app-server", "sh", file.path, codex.path])
        defer { killpg(server.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(60)
        var response: [String: Any]?
        while response == nil {
            for line in server.standardOutput.split(separator: "\n") {
                if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                   object["id"] as? Int == 2 { response = object }
            }
            if response != nil { break }
            guard Date() < deadline else { throw E2EError("codex app-server did not answer hooks/list.\n\(server.standardError.suffix(2000))") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let result = response?["result"] as? [String: Any] else { throw E2EError("hooks/list failed: \(response ?? [:])") }
        let hooks = (result["data"] as? [[String: Any]] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        var trust = ""
        var count = 0
        for hook in hooks {
            guard let key = hook["key"] as? String, let hash = hook["currentHash"] as? String,
                  (hook["command"] as? String)?.contains(root.splashFinish.path) == true else { continue }
            trust += "\n[hooks.state.\(Self.toml(key))]\ntrusted_hash = \(Self.toml(hash))\n"
            count += 1
        }
        let handle = try FileHandle(forWritingTo: config)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(trust.utf8)); try handle.close()
        return count
    }

    /// `codex app-server daemon start` in the root: it installs the daemon from this CLI into
    /// the root's `CODEX_HOME` and starts it with the root's environment.
    func startDaemon() async throws {
        let start = try root.spawn("codex-daemon-start", codex, ["app-server", "daemon", "start"])
        guard let status = await start.exit(within: 120) else { throw E2EError("codex app-server daemon start did not finish") }
        guard status == 0 else { throw E2EError("codex app-server daemon start failed (\(status)):\n\(start.standardError.suffix(2000))") }
        daemonStarted = true
    }

    func run(prompt: String) throws -> PTYDriver {
        let pty = try PTYDriver(executable: codex, arguments: [prompt], environment: root.environment,
                                directory: root.work, columns: 120, rows: 50)
        root.track(pty.pid)
        self.pty = pty
        return pty
    }

    /// Ends the TUI, stops the daemon and ends what the daemon left running in the root.
    func stop() {
        if let pty {
            pty.terminate()
            try? pty.screen.write(to: root.logs.appendingPathComponent("codex-screen.txt"), atomically: true, encoding: .utf8)
            self.pty = nil
        }
        guard daemonStarted else { return }
        daemonStarted = false
        _ = LiveCredentials.runLimited(codex.path, ["app-server", "daemon", "stop"], seconds: 30,
                                       environment: root.environment, directory: root.work)
        // The daemon's helper (pid-update-loop) runs from the root's CODEX_HOME and outlives `stop`.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let left = daemonProcesses()
            if left.isEmpty { return }
            for pid in left { kill(pid, SIGTERM) }
            usleep(200_000)
        }
        for pid in daemonProcesses() { kill(pid, SIGKILL) }
    }

    private func daemonProcesses() -> [pid_t] {
        let packages = root.codexHome.appendingPathComponent("packages").path
        return E2ERoot.run("/usr/bin/pgrep", ["-f", "--", packages]).split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    // MARK: Rollout

    /// Every session file under the root's `CODEX_HOME/sessions`, as text.
    func rolloutText() -> String {
        let sessions = root.codexHome.appendingPathComponent("sessions", isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return "" }
        var text = ""
        for case let file as URL in walker where file.pathExtension == "jsonl" {
            text += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        return text
    }

    /// Every string value in the session files.
    func rolloutStrings() -> [String] {
        var strings = [String]()
        func collect(_ value: Any) {
            switch value {
            case let text as String: strings.append(text)
            case let array as [Any]: array.forEach(collect)
            case let object as [String: Any]: object.values.forEach(collect)
            default: break
            }
        }
        for line in rolloutText().split(separator: "\n") {
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) { collect(object) }
        }
        return strings
    }

    /// A TOML basic string (also a JSON string).
    nonisolated static func toml(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7f { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}
