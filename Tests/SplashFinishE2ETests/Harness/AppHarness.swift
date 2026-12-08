import Foundation
import XCTest
import SplashFinishCore
@testable import SplashFinish

/// A real `AppModel` in the temporary root, standing in for the running app.
///
/// - It watches the question folder for new sockets and opens each with `openQuestion(id:)`,
///   which connects with the app's own `QuestionConnection` and hands the form to
///   `present` / `presentCodex`.
/// - It reads `<questions>/links`, where the CLI writes every `splash-finish://` link under
///   `SPLASH_FINISH_QUESTION_DIR`, and handles each one as `AppDelegate.handle` does: events go
///   through `DeepLink.parse` into `model.receive`.
/// - Tests answer with `answer` (`answerQuestion(id:value:)`) and leave with `leave`
///   (`leaveQuestion(id:)`). Leaving never goes back to a terminal: `navigate` is replaced.
@MainActor final class AppHarness {
    let root: E2ERoot
    let model: AppModel
    /// Every link read from the links file, in order.
    private(set) var links = [URL]()
    /// Links `DeepLink.parse` or the model refused.
    private(set) var linkErrors = [String]()
    private var opened = Set<String>()
    private var linksRead = 0
    private var pump: Task<Void, Never>?

    init(root: E2ERoot) {
        self.root = root
        model = AppModel(stateURL: root.splashHome.appendingPathComponent("state.json"))
        model.questionDirectory = root.questions
        model.navigate = { _, _, done in done(false) }
        pump = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
    }

    func stop() { pump?.cancel(); pump = nil }

    /// Reads new links, then opens new sockets. Runs on the main actor like the app.
    func poll() {
        readLinks()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.questions.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".sock") {
            open(String(name.dropLast(".sock".count)))
        }
    }

    private func open(_ id: String) {
        guard !opened.contains(id) else { return }
        opened.insert(id)
        model.openQuestion(id: id)
    }

    private func readLinks() {
        let file = root.questions.appendingPathComponent("links")
        guard let data = try? Data(contentsOf: file), data.count > linksRead else { return }
        let fresh = data.dropFirst(linksRead)
        // Only whole lines; a line being written is read on the next pass.
        guard let last = fresh.lastIndex(of: 10) else { return }
        linksRead += fresh.distance(from: fresh.startIndex, to: last) + 1
        for line in fresh[fresh.startIndex...last].split(separator: 10) {
            guard let text = String(data: Data(line), encoding: .utf8), let url = URL(string: text) else {
                linkErrors.append("unreadable link line"); continue
            }
            links.append(url)
            handle(url)
        }
    }

    /// `AppDelegate.handle(_:)` for the links the CLI writes.
    func handle(_ url: URL) {
        guard url.scheme == DeepLink.scheme else { linkErrors.append("not a Splash Finish link: \(url)"); return }
        switch url.host {
        case "event":
            do { model.receive(try DeepLink.parse(url)) } catch {
                linkErrors.append("\(url): \(error)"); model.report(error)
            }
        case "question":
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if items.count == 1, items[0].name == "id", let id = items[0].value { open(id) }
            else { linkErrors.append("bad question link: \(url)") }
        case "show": model.show()
        case "snooze": model.snooze()
        case "clear": model.clear()
        default: linkErrors.append("unknown link: \(url)")
        }
    }

    // MARK: Questions

    /// Open question cards by id.
    var questions: [String: QuestionForm] { model.questions }

    /// Waits for an open card that `matches`; returns its id and form.
    func waitForQuestion(timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line,
                         where matches: (QuestionForm) -> Bool = { _ in true }) async throws -> (id: String, form: QuestionForm) {
        var found: (String, QuestionForm)?
        try await waitUntil("a question card", timeout: timeout) {
            found = self.model.questions.sorted { $0.key < $1.key }.first { matches($0.value) }.map { ($0.key, $0.value) }
            return found != nil
        }
        return found!
    }

    /// Answers a card as Submit does: each question gets the options among `labels` and `custom`
    /// as its own answer. Every label must be an option of some question.
    func answer(_ id: String, selecting labels: [String] = [], custom: String? = nil) throws {
        guard let form = model.questions[id] else { throw E2EError("No open question \(id)") }
        let known = Set(form.questions.flatMap { $0.options.map(\.label) })
        if let missing = labels.first(where: { !known.contains($0) }) {
            throw E2EError("No option \(missing) on the card; it has \(known.sorted())")
        }
        var answers = [String: QuestionResponse.Answer]()
        for item in form.questions {
            answers[item.id] = .init(values: item.options.filter { labels.contains($0.label) }.map(\.value), customText: custom)
        }
        answer(id, value: QuestionResponse(answers: answers))
    }
    /// Sends `value` with `answerQuestion(id:value:)`.
    func answer(_ id: String, value: QuestionResponse) { model.answerQuestion(id: id, value: value) }

    /// "Answer in …" / "Skip": closes the card and leaves the question to the client.
    func leave(_ id: String) { model.leaveQuestion(id: id) }

    // MARK: Waiting

    /// Polls `condition` on the main actor without blocking it.
    func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw E2EError("Timed out after \(Int(timeout)) s waiting for \(what)") }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: Integrations

    /// Installs the hooks into the root's configuration (CLAUDE_CONFIG_DIR, CODEX_HOME …) with
    /// the SplashFinish binary built for the tests, reached through the root's `bin` folder.
    @discardableResult
    func installIntegrations(_ agents: [AgentKind], claudeQuestions: Bool? = nil) throws -> [String] {
        let installer = IntegrationInstaller(home: root.home, environment: root.environment,
                                             executable: root.splashFinish.path, resources: try E2EBuild.integrations())
        return try installer.run(install: true, agents: agents, claudeQuestions: claudeQuestions)
    }
}

/// Setup and teardown shared by the end-to-end test classes.
@MainActor enum E2ESession {
    /// A root and a running app model; teardown stops both, fails the test when a process with
    /// the root in its command line is still running, and removes the root after a pass.
    static func start(_ test: XCTestCase) throws -> (E2ERoot, AppHarness) {
        let root = try E2ERoot()
        let app = AppHarness(root: root)
        test.addTeardownBlock { @MainActor in
            app.stop()
            let left = root.teardown()
            XCTAssertEqual(left, [], "processes still running under \(root.path)")
            if let run = test.testRun, run.totalFailureCount == 0 { root.remove() }
            else { print("E2E root kept for its logs: \(root.path)") }
        }
        return (root, app)
    }
}
