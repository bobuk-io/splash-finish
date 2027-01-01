import AppKit
import BobukCore
import SplashFinishCore

@MainActor enum CLI {
    /// Single source of truth is version.env, injected into Info.plist by package_app.sh.
    static var version: String {
        AppBundle.version
    }
    static let help = """
    Splash Finish \(version) — a landing strip for your AI agents

    Usage: splash-finish <command> [options]

      show                         Show the inbox
      notify                       Send an agent event (see options below)
      snooze                       Hide until a new notification arrives, up to 15 minutes
      clear                        Dismiss every notification and hide
      status [--raw]               Summarize the inbox, or print full JSON with --raw
      doctor                       Diagnose agent integrations
      install-skills               Install agent skills, hooks and extensions
      uninstall-skills             Remove only Splash Finish integrations
      mcp [--timeout N]            MCP server with the ask_choice tool on stdin/stdout;
                                   N seconds to wait for an answer, 30-86400 (default 900)
      version                      Print the version

    notify options:
      --agent NAME                 Agent display name (required)
      --task ID                    Stable session/task identifier (required)
      --status done|attention|running   Default: done; running removes a stale entry
      --title TEXT                 A short result or question
      --detail TEXT                Supporting text
      --project NAME               Project label (default: working directory)
      --source-url URL             Optional link to the originating session
      --run INTEGER                Optional monotonic run generation
      --sequence INTEGER           Optional sequence within the run

    install-skills / uninstall-skills options:
      --agent all|claude|codex|copilot|agy|pi|omp   Default: all
      --agent lmstudio             Add the MCP server to ~/.lmstudio/mcp.json
      --agent claude-desktop       Build splash-finish.mcpb and open it in Claude
                                   (all installs neither; uninstall with all removes LM Studio)
      --questions on|off           install-skills only: answer Claude Code's AskUserQuestion
                                   in Splash Finish. Off on a first install; a reinstall
                                   without it keeps the current state.

    Examples:
      splash-finish install-skills
      splash-finish notify --agent Codex --task auth --title 'Authentication fixed'
      splash-finish install-skills --agent claude --questions on
      splash-finish install-skills --agent lmstudio
      splash-finish uninstall-skills --agent pi

    Hooks are observers, not permission gates. The optional Claude Code question hook
    runs only for AskUserQuestion. Codex hooks require trust via /hooks.
    """

    struct Options {
        var values = [String: String]()
        init(_ args: ArraySlice<String>, allowed: Set<String>, flags: Set<String> = []) throws {
            var index = args.startIndex
            while index < args.endIndex {
                let key = args[index]
                guard key.hasPrefix("--"), allowed.contains(key) else { throw EventError.invalid("Unknown option: \(key)") }
                if flags.contains(key) {
                    guard values[key] == nil else { throw EventError.invalid("Repeated option: \(key)") }
                    values[key] = "true"; index += 1; continue
                }
                guard index + 1 < args.endIndex, values[key] == nil else {
                    throw EventError.invalid("Missing or repeated value for \(key)")
                }
                values[key] = args[index + 1]; index += 2
            }
        }
        subscript(_ name: String) -> String? { values["--" + name] }
    }
    static var executable: String {
        AppBundle.executableURL.path
    }
    /// SwiftPM's resource bundle, found without `Bundle.module` and its build-directory fallback.
    nonisolated static let resourceBundleName = "SplashFinish_SplashFinish.bundle"
    static var resources: Bundle? { AppBundle.resourceBundle(named: resourceBundleName) }
    /// Tests point the installer at a temporary HOME and environment.
    static var installerContext: (home: URL, environment: [String: String])?
    static func integrationInstaller() throws -> IntegrationInstaller {
        guard let resources = resources?.url(forResource: "Integrations", withExtension: nil) else {
            throw EventError.invalid("Integration resources are missing; reinstall the app")
        }
        if let context = installerContext {
            return IntegrationInstaller(home: context.home, environment: context.environment,
                                        executable: executable, resources: resources)
        }
        return IntegrationInstaller(executable: executable, resources: resources)
    }
    /// Opens a file with its app, e.g. the .mcpb in Claude. Tests replace it.
    /// Not `ChildProcess`: the Integrations window calls this on the main thread, and only
    /// `waitUntilExit` keeps the main run loop going while Claude starts.
    static var openFile: (URL) throws -> Void = { url in
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw EventError.invalid("Could not open \(url.lastPathComponent)") }
    }
    /// `SPLASH_FINISH_QUESTION_DIR` (tests): the question sockets live in that folder, and every
    /// `splash-finish://` link goes into `<dir>/links` as one line instead of `/usr/bin/open`.
    nonisolated static func testQuestionDirectory(_ environment: [String: String]) -> URL? {
        environment["SPLASH_FINISH_QUESTION_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }
    /// The question socket folder of this environment.
    nonisolated static func questionDirectory(_ environment: [String: String]) -> URL {
        testQuestionDirectory(environment) ?? QuestionTransport.defaultDirectory
    }
    /// Opens a `splash-finish://` link in the app in the background; false when that fails.
    /// The only way a link reaches `/usr/bin/open`. Tests replace it.
    nonisolated(unsafe) static var openLink: @Sendable (URL) -> Bool = { url in
        runOpen(link: url, application: AppBundle.applicationURL)
    }
    /// Waits for `open` as long as it takes and drops its output. Only the command line calls it,
    /// so it may block its thread.
    nonisolated static func runOpen(link url: URL, application: URL?, executable: String = "/usr/bin/open") -> Bool {
        // A parent that ignores SIGCHLD passes that on to a hook; `ChildProcess` then loses the exit code.
        signal(SIGCHLD, SIG_DFL)
        let request = ChildProcessRequest(
            executable: executable, arguments: ["-g"] + (application.map { ["-a", $0.path] } ?? []) + [url.absoluteString],
            environment: ProcessInfo.processInfo.environment, timeLimit: .infinity, outputLimit: 0)
        return ChildProcess.runBlocking(request, cancel: ChildProcessCancel()).end == .exited(0)
    }
    /// Hands a link to the app: `<dir>/links` under `SPLASH_FINISH_QUESTION_DIR`, `openLink` otherwise.
    nonisolated static func deliverLink(_ url: URL, environment: [String: String]) -> Bool {
        guard let folder = testQuestionDirectory(environment) else { return openLink(url) }
        return appendLink(url, to: folder)
    }
    /// Appends `url` and a newline to `<folder>/links` in one write; the folder is private (0700).
    nonisolated static func appendLink(_ url: URL, to folder: URL) -> Bool {
        if mkdir(folder.path, 0o700) != 0 && errno != EEXIST { return false }
        let fd = Darwin.open(folder.appendingPathComponent("links").path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let line = Array((url.absoluteString + "\n").utf8)
        return line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == line.count
    }
    /// Opens the question link from any thread; false when the app cannot be reached.
    nonisolated static func openQuestionLink(id: String,
                                             environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let url = URL(string: "\(DeepLink.scheme)://question?id=\(id)") else { return false }
        return deliverLink(url, environment: environment)
    }
    static func send(_ url: URL, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard deliverLink(url, environment: environment) else {
            throw EventError.invalid("Could not contact Splash Finish. Install and open Splash Finish.app first.")
        }
    }
    /// Cheap read of the persisted inbox; used to skip no-op hook work.
    private static func hasInboxEntry(_ key: String, environment: [String: String]) -> Bool {
        guard let inbox = try? StateFile(url: AppPaths.splashFinish(environment: environment).state).load() else { return false }
        return inbox.items.contains { $0.key == key }
    }
    enum HookRoute: Equatable { case claudeQuestion, events }
    /// `hook claude AskUserQuestion …` is the opt-in question hook; every other hook observes events.
    static func hookRoute(_ args: [String]) -> HookRoute {
        args.count >= 3 && args[0] == "hook" && args[1] == "claude" && args[2] == ClaudeQuestionHook.toolName
            ? .claudeQuestion : .events
    }
    /// Prints exactly one JSON line: an answer with `allow`, or `{}` so Claude Code asks as usual.
    static func runClaudeQuestionHook(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard environment["SPLASH_FINISH_DISABLED"] != "1" else { print(ClaudeQuestionHook.passThrough); return 0 }
        var input = Data()
        while let chunk = try? FileHandle.standardInput.read(upToCount: 16384), !chunk.isEmpty {
            input.append(chunk)
            if input.count > 1_048_576 { print(ClaudeQuestionHook.passThrough); return 0 }
        }
        print(claudeQuestionHookOutput(input: input, environment: environment, watchCaller: true))
        return 0
    }
    /// The answer of the question hook for `input`. `SPLASH_FINISH_QUESTION_DIR` moves the socket.
    /// `watchCaller` ends the wait when Claude Code ends the call (it handles this process's signals).
    static func claudeQuestionHookOutput(input: Data, environment: [String: String],
                                         watchCaller: Bool = false) -> String {
        // Only the random id travels in the link; the form goes over the private socket.
        let transport = QuestionTransport(directory: questionDirectory(environment)) { id in
            openQuestionLink(id: id, environment: environment)
        }
        let watchers = watchCaller ? transport.stopWhenCallerEnds() : []
        let hook = ClaudeQuestionHook(environment: environment, transport: transport,
                                      source: SourceNavigator.capture(environment: environment))
        return withExtendedLifetime(watchers) { hook.run(input: input) }
    }
    struct SkillsRequest: Equatable {
        var install: Bool
        var agents: [AgentKind]
        var claudeQuestions: Bool?
        /// MCP clients: only by name, and LM Studio on uninstall with all.
        var apps: [LocalAppKind] = []
    }
    static func skillsRequest(_ args: [String]) throws -> SkillsRequest {
        guard let command = args.first, ["install-skills", "uninstall-skills"].contains(command) else {
            throw EventError.invalid("Expected install-skills or uninstall-skills")
        }
        let install = command == "install-skills"
        let options = try Options(args.dropFirst(), allowed: install ? ["--agent", "--questions"] : ["--agent"])
        let selection = options["agent"] ?? "all"
        let agents: [AgentKind]
        var apps = [LocalAppKind]()
        if selection == "all" { agents = AgentKind.allCases; apps = install ? [] : [.lmstudio] }
        else if selection == "antigravity" { agents = [.agy] }
        else if let agent = AgentKind(rawValue: selection) { agents = [agent] }
        else if let app = LocalAppKind(rawValue: selection) { agents = []; apps = [app] }
        else { throw EventError.invalid("Agent must be all, claude, codex, copilot, agy, pi, omp, lmstudio or claude-desktop") }
        var questions: Bool?
        if let value = options["questions"] {
            guard value == "on" || value == "off" else { throw EventError.invalid("--questions must be on or off") }
            guard agents.contains(.claude) else { throw EventError.invalid("--questions needs --agent claude") }
            questions = value == "on"
        }
        return SkillsRequest(install: install, agents: agents, claudeQuestions: questions, apps: apps)
    }
    /// `mcp [--timeout N]`: seconds to wait for the person, 30 to 86400.
    static func mcpTimeout(_ args: [String]) throws -> TimeInterval {
        let options = try Options(args.dropFirst(), allowed: ["--timeout"])
        guard let value = options["timeout"] else { return MCP.defaultTimeout }
        guard let seconds = Int(value), MCP.timeoutRange.contains(seconds) else {
            throw EventError.invalid("--timeout must be a whole number of seconds from \(MCP.timeoutRange.lowerBound) to \(MCP.timeoutRange.upperBound)")
        }
        return TimeInterval(seconds)
    }
    /// The MCP configuration of this process. `SPLASH_FINISH_QUESTION_DIR` moves the question
    /// sockets for tests and sends the question links to `<dir>/links` instead of the app.
    nonisolated static func mcpConfiguration(timeout: TimeInterval,
                                             environment: [String: String] = ProcessInfo.processInfo.environment) -> MCP.Configuration {
        MCP.Configuration(timeout: timeout, socketDirectory: questionDirectory(environment), environment: environment,
                          version: AppBundle.version, launch: { openQuestionLink(id: $0, environment: environment) })
    }
    /// The form `hook codex` hands to the app for an accepted `request_user_input_async`: every
    /// question, and the absolute `codex` path of this environment (the app has no Homebrew PATH).
    nonisolated static func codexQuestionForm(input: Data, environment: [String: String], source: EventSource?) -> QuestionForm? {
        guard input.count <= 1_048_576, let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let questions = CodexQuestions.parse(postToolUse: json), !questions.isEmpty else { return nil }
        let project = (json["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let home = environment["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        return CodexQuestions.form(questions, project: project, source: source,
                                   codexPath: CodexQuestions.locateCodex(environment: environment), codexHome: home)
    }
    /// Sends Codex questions over the private question socket and returns once the app has them.
    /// `SPLASH_FINISH_QUESTION_DIR` moves the socket and the question link for tests.
    nonisolated static func deliverCodexQuestions(_ form: QuestionForm, environment: [String: String],
                                                  launch: ((String) -> Bool)? = nil) -> Bool {
        let transport = QuestionTransport(directory: questionDirectory(environment), connectTimeout: 5,
                                          launch: launch ?? { openQuestionLink(id: $0, environment: environment) })
        return transport.deliver(form)
    }
    /// Serves MCP on stdin/stdout until stdin closes. stdout carries only the protocol.
    static func runMCP(timeout: TimeInterval) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let server = MCPStdioServer(configuration: mcpConfiguration(timeout: timeout)) { line in
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        // The client ended the process: close every card, send nothing.
        let watchers = [SIGTERM, SIGINT, SIGHUP].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { server.session.close(); exit(0) }
            source.resume()
            return source
        }
        FileHandle.standardError.write(Data("Splash Finish MCP server \(version): ask_choice, timeout \(Int(timeout)) s\n".utf8))
        withExtendedLifetime(watchers) { server.run() }
        return 0
    }
    static func doctorLines(_ statuses: [IntegrationStatus]) -> [String] {
        let formatter = ISO8601DateFormatter()
        var lines = [String]()
        for item in statuses {
            lines.append("\(item.agent.rawValue): \(item.state.rawValue)")
            lines.append("  \(item.detail)")
            if item.agent == .claude {
                lines.append(item.claudeQuestionsEnabled
                    ? "  Questions: on. AskUserQuestion is answered in Splash Finish."
                    : "  Questions: off. Claude Code asks in the terminal; turn on with: install-skills --agent claude --questions on")
            }
            if item.agent == .pi {
                lines.append(item.piAskDetected ? "  pi-agent-ask detected; run install-skills to enable rich questions." : "  pi-agent-ask not detected globally; install: pi install npm:pi-agent-ask (project-local installs may still work).")
            }
            lines.append("  Last event: \(item.lastEvent.map { formatter.string(from: $0) } ?? "none recorded")")
        }
        return lines
    }
    /// `hook <agent> …` for one input: sends the event, hands Codex questions to the app and
    /// returns the line to print (nil for Copilot, which reads no output). Best effort: it never
    /// fails the agent's run and logs nothing agent-facing.
    static func hookOutput(_ args: [String], input: Data, environment: [String: String]) -> String? {
        let isAgy = args.count >= 2 && (args[1] == "agy" || args[1] == "antigravity")
        let agyEvent = isAgy && args.count >= 3 && args[2] != "--managed-splash-finish" ? args[2] : nil
        let output: String? = isAgy ? (agyEvent == "PreToolUse" ? "{\"decision\":\"allow\"}" : "{}")
            : (args.count >= 2 && args[1] == "copilot" ? nil : "{}")
        guard args.count >= 2, input.count <= 1_048_576 else { return output }
        let discriminator: String?
        if isAgy { discriminator = agyEvent }
        else if args[1] == "copilot" && args.count == 4 && args[3] == "--managed-splash-finish" { discriminator = args[2] }
        else { discriminator = nil }
        guard var event = try? HookEvent.parse(agent: args[1], input: input, event: discriminator),
              event.phase != "copilot-progress" else { return output }
        // Claude Code, Codex and Antigravity run hooks on tool calls / model invocations.
        // A running update only clears an existing entry, so skip process inspection
        // and deep-link IPC entirely when the inbox has nothing to clear.
        let shouldSend: Bool
        if isAgy {
            shouldSend = event.status != .running || hasInboxEntry(event.key, environment: environment)
        } else {
            shouldSend = args[1] == "copilot" || event.status != .running || event.phase != "progress"
                || hasInboxEntry(event.key, environment: environment)
        }
        if shouldSend {
            event.source = SourceNavigator.capture(environment: environment)
            if isAgy && event.hookTimestamp == nil {
                event.hookTimestamp = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            }
            guard let url = try? DeepLink.eventURL(event), (try? send(url, environment: environment)) != nil else { return output }
        }
        // Codex questions: the cards with every question go over the private socket.
        if args[1] == "codex", event.phase == "question",
           let form = codexQuestionForm(input: input, environment: environment, source: event.source) {
            _ = deliverCodexQuestions(form, environment: environment)
        }
        return output
    }
    static func run(_ args: [String]) -> Int32 {
        guard let command = args.first else { return 0 }
        // The question hook prints `{}` itself when the worker opts out.
        if hookRoute(args) == .claudeQuestion { return runClaudeQuestionHook() }
        // Managed worker processes must never notify the human directly.
        if ["hook", "notify"].contains(command), ProcessInfo.processInfo.environment["SPLASH_FINISH_DISABLED"] == "1" {
            if command == "hook", args.count >= 2, args[1] == "agy" || args[1] == "antigravity" {
                let isPreTool = args.count >= 3 && args[2] == "PreToolUse"
                print(isPreTool ? "{\"decision\":\"allow\"}" : "{}")
            }
            return 0
        }
        // Hook output must never deny tools, alter prompts or fail the agent's run.
        if command == "hook" {
            guard args.count >= 2 else { return 0 }
            var input = Data()
            while let chunk = try? FileHandle.standardInput.read(upToCount: 16384), !chunk.isEmpty {
                input.append(chunk)
                if input.count > 1_048_576 { break }
            }
            if let output = hookOutput(args, input: input, environment: ProcessInfo.processInfo.environment) { print(output) }
            return 0
        }
        do {
            switch command {
            case "help", "--help", "-h": print(help)
            case "version", "--version": print(version)
            case "show", "snooze", "clear":
                guard args.count == 1 else { throw EventError.invalid("\(command) takes no arguments") }
                try send(URL(string: "\(DeepLink.scheme)://\(command)")!)
            case "status":
                let options = try Options(args.dropFirst(), allowed: ["--raw"], flags: ["--raw"])
                let state = try StateFile(url: AppPaths.splashFinish().state).load()
                if options["raw"] != nil {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    print(String(decoding: try encoder.encode(state), as: UTF8.self))
                } else {
                    let formatter = ISO8601DateFormatter()
                    print("attention: \(state.attention.count)  completed: \(state.completed.count)  snoozed: \(state.snoozedUntil.map { formatter.string(from: $0) } ?? "no")")
                    // Newest first, matching how the panel groups attention before completed.
                    for event in (state.attention + state.completed).reversed() {
                        print([event.status.rawValue, event.agent, event.project, MessageText.plain(event.title, limit: 160)]
                            .filter { !$0.isEmpty }.joined(separator: " | "))
                    }
                    if !state.items.isEmpty { print("Use --raw for the full JSON state.") }
                }
            case "doctor":
                guard args.count == 1 else { throw EventError.invalid("doctor takes no arguments") }
                let inbox = try StateFile(url: AppPaths.splashFinish().state).load()
                let statuses = try integrationInstaller().inspect(inbox: inbox)
                doctorLines(statuses).forEach { print($0) }
            case "notify":
                let options = try Options(args.dropFirst(), allowed: ["--agent", "--task", "--status", "--title", "--detail", "--project", "--source-url", "--run", "--sequence"])
                guard let agent = options["agent"], let task = options["task"],
                      let status = EventStatus(rawValue: options["status"] ?? "done") else {
                    throw EventError.invalid("notify requires --agent, --task and a valid --status")
                }
                var source = SourceNavigator.capture() ?? EventSource()
                source.url = options["source-url"] ?? source.url
                let run = options["run"].flatMap(Int64.init), sequence = options["sequence"].flatMap(Int64.init)
                guard (options["run"] == nil && options["sequence"] == nil) || (run != nil && sequence != nil) else {
                    throw EventError.invalid("--run and --sequence must both be integers")
                }
                let event = AgentEvent(task: task, agent: agent, status: status, title: options["title"] ?? "",
                                       detail: options["detail"] ?? "", project: options["project"] ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent,
                                       source: source, run: run, sequence: sequence)
                try send(DeepLink.eventURL(event))
            case "install-skills", "uninstall-skills":
                let request = try skillsRequest(args)
                let installer = try integrationInstaller()
                if !request.agents.isEmpty {
                    try installer.run(install: request.install, agents: request.agents,
                                      claudeQuestions: request.claudeQuestions).forEach { print($0) }
                }
                try installer.runLocalApps(install: request.install, apps: request.apps, version: version,
                                           open: openFile).forEach { print($0) }
            case "mcp":
                return runMCP(timeout: try mcpTimeout(args))
            default: throw EventError.invalid("Unknown command: \(command). Try splash-finish --help")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Splash Finish: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
