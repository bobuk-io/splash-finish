import Darwin
import Foundation
import XCTest

/// Gating of the end-to-end suite.
///
/// - The suite runs only with `SPLASH_FINISH_E2E=1`; plain `swift test` skips it.
/// - Programs (`codex`, `claude`, `uv`) are found only through `PATH`. A missing one skips the
///   test with `missing program: <name>`, or fails it with `SPLASH_FINISH_E2E_REQUIRE=1`.
/// - `swift test` exits 0 when tests are skipped or none match, so every check runs through
///   `Tests/E2E/expect_tests.sh EXPECT FILTER`.
enum E2EGate {
    static var caller: [String: String] { ProcessInfo.processInfo.environment }
    static var enabled: Bool { caller["SPLASH_FINISH_E2E"] == "1" }
    static var required: Bool { caller["SPLASH_FINISH_E2E_REQUIRE"] == "1" }

    /// Skips the test unless the suite is turned on.
    static func requireSuite() throws {
        guard enabled else { throw XCTSkip("end-to-end tests run only with SPLASH_FINISH_E2E=1") }
    }

    /// The program on the caller's `PATH`.
    static func program(_ name: String) throws -> URL {
        if let found = lookup(name, path: caller["PATH"] ?? "") { return found }
        let message = "missing program: \(name)"
        if required { throw E2EError(message) }
        throw XCTSkip(message)
    }

    static func lookup(_ name: String, path: String) -> URL? {
        for folder in path.split(separator: ":") where !folder.isEmpty {
            let candidate = URL(fileURLWithPath: String(folder), isDirectory: true).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               access(candidate.path, X_OK) == 0 {
                return candidate
            }
        }
        return nil
    }
}

struct E2EError: LocalizedError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}

/// What `swift build` made for the tests: the SplashFinish binary and its integration resources.
enum E2EBuild {
    /// `.build/<triple>/debug`, the folder of the test bundle.
    static var products: URL {
        let bundle = Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" } ?? Bundle.main
        return bundle.bundleURL.deletingLastPathComponent()
    }
    static func splashFinish() throws -> URL {
        let url = products.appendingPathComponent("SplashFinish")
        guard access(url.path, X_OK) == 0 else { throw E2EError("SplashFinish is not built at \(url.path); run swift build first") }
        return url
    }
    static func integrations() throws -> URL {
        let url = products.appendingPathComponent("SplashFinish_SplashFinish.bundle/Integrations", isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else { throw E2EError("Integration resources are missing at \(url.path)") }
        return url
    }
    /// `Tests/E2E` of this checkout.
    static var scripts: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("E2E", isDirectory: true)
    }
}

/// The temporary root of one test: HOME, CODEX_HOME, CLAUDE_CONFIG_DIR, SPLASH_FINISH_HOME and
/// the question folder all live in it, and every child process gets `environment`, which points
/// into it. Teardown kills the children's process groups and reports anything still running
/// with the root in its command line (`pgrep -f <root>`).
final class E2ERoot: @unchecked Sendable {
    /// `/private/tmp/sfe2e-XXXXXXXX`: short, because Unix socket paths are limited to 103 bytes.
    let url: URL
    var path: String { url.path }
    var home: URL { url.appendingPathComponent("home", isDirectory: true) }
    var codexHome: URL { url.appendingPathComponent("codex-home", isDirectory: true) }
    var claudeConfig: URL { url.appendingPathComponent("claude-config", isDirectory: true) }
    var splashHome: URL { url.appendingPathComponent("splash-finish", isDirectory: true) }
    /// `SPLASH_FINISH_QUESTION_DIR`: question sockets and the `links` file.
    var questions: URL { url.appendingPathComponent("q", isDirectory: true) }
    var bin: URL { url.appendingPathComponent("bin", isDirectory: true) }
    var logs: URL { url.appendingPathComponent("logs", isDirectory: true) }
    var work: URL { url.appendingPathComponent("work", isDirectory: true) }
    var temporary: URL { url.appendingPathComponent("tmp", isDirectory: true) }
    /// The SplashFinish binary under the root (a link to the built one), so its command line names the root.
    var splashFinish: URL { bin.appendingPathComponent("SplashFinish") }

    private let lock = NSLock()
    private var children = [E2EProcess]()
    private var extra = [String: String]()

    init() throws {
        var template = Array("/private/tmp/sfe2e-XXXXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw E2EError("mkdtemp failed: \(String(cString: strerror(errno)))") }
        url = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        for folder in [home, codexHome, claudeConfig, splashHome, bin, logs, work, temporary,
                       url.appendingPathComponent("xdg/config"), url.appendingPathComponent("xdg/cache"),
                       url.appendingPathComponent("xdg/data"), url.appendingPathComponent("xdg/state")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        guard mkdir(questions.path, 0o700) == 0 else { throw E2EError("Could not create \(questions.path)") }
        try FileManager.default.createSymbolicLink(at: splashFinish, withDestinationURL: E2EBuild.splashFinish())
    }

    /// Variables a test adds for its children, e.g. a mock model server's address.
    func set(_ name: String, _ value: String) { lock.lock(); extra[name] = value; lock.unlock() }

    /// The reduced environment of every child process. It starts empty: no Orca, Rex, agterm,
    /// CM or terminal variables of the caller get through. Only `PATH` (to find the agents and
    /// their runtimes) and uv's shared caches come from outside the root.
    var environment: [String: String] {
        let caller = E2EGate.caller
        var environment: [String: String] = [
            "HOME": home.path,
            "CODEX_HOME": codexHome.path,
            "CLAUDE_CONFIG_DIR": claudeConfig.path,
            "SPLASH_FINISH_HOME": splashHome.path,
            "SPLASH_FINISH_QUESTION_DIR": questions.path,
            "TMPDIR": temporary.path + "/",
            "XDG_CONFIG_HOME": url.appendingPathComponent("xdg/config").path,
            "XDG_CACHE_HOME": url.appendingPathComponent("xdg/cache").path,
            "XDG_DATA_HOME": url.appendingPathComponent("xdg/data").path,
            "XDG_STATE_HOME": url.appendingPathComponent("xdg/state").path,
            "PATH": bin.path + ":" + (caller["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"),
            "LANG": "en_US.UTF-8",
            "TERM": "xterm-256color",
            "SHELL": "/bin/sh",
            "USER": caller["USER"] ?? NSUserName(),
            "LOGNAME": caller["LOGNAME"] ?? NSUserName(),
            "NO_COLOR": "1",
        ]
        environment.merge(UVCaches.shared.environment) { current, _ in current }
        lock.lock(); environment.merge(extra) { _, new in new }; lock.unlock()
        return environment
    }

    /// True for names that would point a child at the caller's terminal or workspace.
    static func isForeign(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["ORCA", "REX", "AGTERM", "WEZTERM", "TERM_PROGRAM", "ITERM", "CM_", "CLAUDECODE", "CODEX_SANDBOX"]
            .contains { upper.hasPrefix($0) }
    }

    /// Starts a child in its own process group; its output goes to `logs/<name>.out` and `.err`.
    @discardableResult
    func spawn(_ name: String, _ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
               directory: URL? = nil) throws -> E2EProcess {
        let process = try E2EProcess(executable: executable, arguments: arguments, environment: environment ?? self.environment,
                                     directory: directory ?? work, stdout: logs.appendingPathComponent("\(name).out"),
                                     stderr: logs.appendingPathComponent("\(name).err"))
        track(process.pid)
        return process
    }

    private var groups = Set<pid_t>()
    /// A process group that teardown kills, e.g. a PTY child.
    func track(_ group: pid_t) { lock.lock(); groups.insert(group); lock.unlock() }

    /// Processes still running with the root in their command line, as `pid command` lines.
    func leftoverProcesses() -> [String] {
        let output = Self.run("/usr/bin/pgrep", ["-f", "--", path])
        let pids = output.split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 != getpid() }
        return pids.map { pid in
            let command = Self.run("/bin/ps", ["-o", "command=", "-p", String(pid)]).trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(pid) \(command)"
        }.filter { !$0.hasSuffix(" ") }
    }

    /// Kills every process group, then returns what still ran with the root in its command line
    /// (and kills that too). The caller fails the test when the list is not empty.
    func teardown() -> [String] {
        lock.lock(); let all = groups; groups.removeAll(); lock.unlock()
        for group in all { killpg(group, SIGTERM) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, all.contains(where: { killpg($0, 0) == 0 }) { usleep(50_000) }
        for group in all where killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        for group in all { var status: Int32 = 0; _ = waitpid(group, &status, WNOHANG) }
        usleep(200_000)
        let left = leftoverProcesses()
        for line in left { if let pid = Int32(line.split(separator: " ").first ?? "") { kill(pid, SIGKILL) } }
        return left
    }

    /// Removes the root after a passing test; a failing one keeps it for its logs.
    func remove() { try? FileManager.default.removeItem(at: url) }

    /// Runs a short system command and returns its standard output.
    static func run(_ executable: String, _ arguments: [String]) -> String {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// uv's download cache and Python installs, shared with the caller so a test does not download
/// Python and packages into every root. They hold no agent or Splash Finish data.
struct UVCaches {
    static let shared = UVCaches()
    let environment: [String: String]
    private init() {
        guard let uv = E2EGate.lookup("uv", path: E2EGate.caller["PATH"] ?? "") else { environment = [:]; return }
        var environment = [String: String]()
        let cache = E2ERoot.run(uv.path, ["cache", "dir"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let python = E2ERoot.run(uv.path, ["python", "dir"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cache.isEmpty { environment["UV_CACHE_DIR"] = cache }
        if !python.isEmpty { environment["UV_PYTHON_INSTALL_DIR"] = python }
        self.environment = environment
    }
}

/// A child process in its own process group (`posix_spawn` with `POSIX_SPAWN_SETPGROUP`).
final class E2EProcess: @unchecked Sendable {
    let pid: pid_t
    let stdoutURL: URL
    let stderrURL: URL
    private let lock = NSLock()
    private var status: Int32?

    init(executable: URL, arguments: [String], environment: [String: String], directory: URL,
         stdout: URL, stderr: URL) throws {
        stdoutURL = stdout; stderrURL = stderr
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, stdout.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, stderr.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addchdir_np(&actions, directory.path)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setpgroup(&attributes, 0)
        // Start from default signal handling, whatever the test runner ignores.
        var defaults = sigset_t(); sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var empty = sigset_t(); sigemptyset(&empty)
        posix_spawnattr_setsigmask(&attributes, &empty)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let argv = CStrings([executable.path] + arguments)
        let envp = CStrings(environment.map { "\($0.key)=\($0.value)" }.sorted())
        var child: pid_t = 0
        let result = posix_spawn(&child, executable.path, &actions, &attributes, argv.pointers, envp.pointers)
        guard result == 0 else { throw E2EError("Could not start \(executable.lastPathComponent): \(String(cString: strerror(result)))") }
        pid = child
    }

    /// The exit status once the process has ended (128 + signal for a signal).
    var exitStatus: Int32? {
        lock.lock(); defer { lock.unlock() }
        if status == nil {
            var raw: Int32 = 0
            if waitpid(pid, &raw, WNOHANG) == pid {
                let signal = raw & 0x7f
                status = signal == 0 ? (raw >> 8) & 0xff : 128 + signal
            }
        }
        return status
    }

    /// Waits without blocking the main actor; nil when the process is still running at the deadline.
    func exit(within seconds: TimeInterval) async -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let status = exitStatus { return status }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return exitStatus
    }

    var standardOutput: String { (try? String(contentsOf: stdoutURL, encoding: .utf8)) ?? "" }
    var standardError: String { (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? "" }

    func terminate() {
        guard exitStatus == nil else { return }
        killpg(pid, SIGTERM)
    }
}

/// A NULL-terminated `char *[]` that lives as long as this value.
final class CStrings {
    private(set) var pointers: [UnsafeMutablePointer<CChar>?]
    init(_ strings: [String]) { pointers = strings.map { strdup($0) } + [nil] }
    deinit { pointers.forEach { free($0) } }
}
