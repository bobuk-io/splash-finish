import AppKit
import BobukCore
import Observation
import OSLog
import SplashFinishCore

@MainActor @Observable final class AppModel {
    private(set) var inbox = Inbox()
    private(set) var selection = KeyboardSelection()
    private(set) var questions: [String: QuestionForm] = [:]
    private(set) var questionErrors: [String: String] = [:]
    private(set) var submittingQuestions = Set<String>()
    @ObservationIgnored private var questionConnections: [String: QuestionConnection] = [:]
    /// Folder of the question sockets and the way back to a source; tests replace both.
    @ObservationIgnored var questionDirectory = QuestionTransport.defaultDirectory
    @ObservationIgnored var navigate: (AgentEvent, AppModel, @escaping (Bool) -> Void) -> Void = SourceNavigator.open
    var message: String?
    var maxListHeight: CGFloat = 420
    @ObservationIgnored var onChange: ((Bool) -> Void)?
    @ObservationIgnored private let state: StateFile
    @ObservationIgnored let defaults: UserDefaults
    /// Do Not Disturb of this Mac; tests replace it.
    @ObservationIgnored var isFocusActive: () -> Bool = { FocusStatus.isDoNotDisturbActive() }
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var timerDeadline: Date?
    @ObservationIgnored private var persistTimer: Timer?
    @ObservationIgnored private let logger = Logger(subsystem: Splash.bundleID, category: "inbox")

    init(stateURL: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        respectFocus = defaults.object(forKey: "respectFocus") as? Bool ?? true
        let stateURL = stateURL ?? AppPaths.splashFinish().state
        state = StateFile(url: stateURL)
        do { inbox = try state.load() }
        catch {
            message = "Could not restore the inbox. See Console for details."
            logger.error("State load failed: \(error.localizedDescription, privacy: .public)")
            // Preserve corrupt state instead of silently overwriting the only copy.
            if FileManager.default.fileExists(atPath: stateURL.path) {
                try? SafeFile.write(Data(contentsOf: stateURL),
                                     to: stateURL.appendingPathExtension("unreadable-\(UUID().uuidString)"))
            }
        }
        // Connections are ephemeral; discard stale placeholders after an app restart.
        inbox.discardQuestionPlaceholders()
        selection.reconcile(keys: orderedKeys)
        scheduleWake()
    }
    /// An open question card replaces its client's own attention entry for the same session.
    /// Codex asks asynchronously and keeps working, so behind its cards only the `phase=question`
    /// entry hides; a permission request or failure of that session stays in the inbox.
    var items: [AgentEvent] {
        inbox.items.filter { event in
            guard event.status == .attention, QuestionTask.id(fromTask: event.task) == nil else { return true }
            let agent = Inbox.agentKey(event.agent)
            if agent == "codex", event.phase != "question" { return true }
            return !questions.values.contains { $0.session == event.task && Inbox.agentKey($0.kind.displayName) == agent }
        }
    }
    var attention: [AgentEvent] { items.filter { $0.status == .attention } }
    var completed: [AgentEvent] { items.filter { $0.status == .done } }
    private var orderedKeys: [String] { (attention + completed).map(\.key) }
    var selectedKey: String? { selection.key }
    var selectedEvent: AgentEvent? { (attention + completed).first { $0.key == selection.key } }
    func moveSelection(_ direction: Int) { selection.move(direction, keys: orderedKeys) }
    var isSnoozed: Bool { inbox.snoozedUntil.map { $0 > Date() } ?? false }
    /// A restored inbox opens at launch the way a fresh event would, including Focus.
    var revealsAtLaunch: Bool { shouldReveal(!inbox.items.isEmpty && !isSnoozed) }

    func receive(_ incoming: AgentEvent) {
        let event = closeCodexCards(for: incoming)
        do {
            let received = try inbox.receive(event)
            // Finish a snooze whose deadline passed before its timer ran, so a
            // steady stream of events cannot keep the panel hidden.
            let woke = inbox.wakeIfDue()
            selection.reconcile(keys: orderedKeys)
            persist(); scheduleWake(); onChange?(shouldReveal(received || (woke && !inbox.items.isEmpty)))
        } catch { report(error) }
    }
    var respectFocus: Bool
    @ObservationIgnored private var focusCache: (checked: Date, active: Bool)?
    /// While Do Not Disturb is on the event still lands in the inbox and updates the
    /// badge, but the panel does not open until the user asks for it.
    private func shouldReveal(_ received: Bool) -> Bool {
        guard received, respectFocus else { return received }
        if let cache = focusCache, Date().timeIntervalSince(cache.checked) < 5 { return !cache.active }
        let active = isFocusActive()
        focusCache = (Date(), active)
        return !active
    }
    func openQuestion(id: String) {
        guard questionConnections[id] == nil, let connection = QuestionConnection(id: id, directory: questionDirectory) else { return }
        questionConnections[id] = connection
        connection.onQuestion = { [weak self] question in self?.present(question, id: id) }
        connection.onDelivery = { [weak self] form in
            self?.questionConnections.removeValue(forKey: id)
            self?.presentCodex(form)
        }
        connection.onResult = { [weak self] ok, error in
            guard let self else { return }
            self.submittingQuestions.remove(id)
            let client = self.questions[id]?.kind.displayName ?? "The agent"
            self.questionErrors[id] = ok ? nil : (error ?? "\(client) did not accept the answer.")
        }
        connection.onEnd = { [weak self] in
            guard let self else { return }
            let lostConfirmation = self.submittingQuestions.remove(id) != nil
            let failure = self.questionErrors[id]
            let form = self.questions[id]
            if lostConfirmation || failure != nil {
                self.message = failure ?? "Answer confirmation was lost. Check the question in \(form?.kind.displayName ?? "the agent")."
            }
            self.questions.removeValue(forKey: id)
            self.questionErrors.removeValue(forKey: id)
            self.questionConnections.removeValue(forKey: id)
            if let form { self.inbox.dismiss(key: Self.questionEvent(form, id: id).key) }
            self.selection.reconcile(keys: self.orderedKeys)
            self.persist(); self.scheduleWake(); self.onChange?(lostConfirmation || failure != nil)
        }
        connection.start()
    }
    /// The inbox card for an open question of any client.
    static func questionEvent(_ form: QuestionForm, id: String) -> AgentEvent {
        AgentEvent(task: QuestionTask.prefix + id, agent: form.kind.displayName, status: .attention,
                   title: "Question awaiting your answer", detail: form.kind.via, project: form.project,
                   source: form.eventSource)
    }
    /// Shows a form that arrived on a question connection.
    func present(_ form: QuestionForm, id: String) {
        questions[id] = form
        receive(Self.questionEvent(form, id: id))
    }
    func answerQuestion(id: String, value: QuestionResponse) {
        if let form = questions[id], form.codex != nil { answerCodex(id: id, form: form, value: value); return }
        guard let connection = questionConnections[id], !submittingQuestions.contains(id) else { return }
        questionErrors[id] = nil; submittingQuestions.insert(id)
        if !connection.answer(value) {
            submittingQuestions.remove(id); questionErrors[id] = "Answer is too large or the connection is unavailable."
        }
    }
    // MARK: - Codex questions

    /// One card per question of a Codex `request_user_input_async` call.
    func presentCodex(_ form: QuestionForm) {
        for (id, card) in CodexQuestions.cards(from: form) where questions[id] == nil {
            present(card, id: id)
        }
    }
    /// Submit runs `codex queue` once. A failure keeps the card with the error; nothing retries.
    private func answerCodex(id: String, form: QuestionForm, value: QuestionResponse) {
        guard !submittingQuestions.contains(id), let codex = form.codex else { return }
        guard let path = codex.codexPath else { questionErrors[id] = "Answer this question in Codex."; return }
        guard let reply = CodexQuestions.reply(card: form, response: value) else {
            questionErrors[id] = form.problem(with: value) ?? "Choose an option or write an answer."; return
        }
        questionErrors[id] = nil; submittingQuestions.insert(id)
        let request = CodexQueue.request(codexPath: path, session: codex.session,
                                         message: CodexQuestions.replyEnvelope([reply]), codexHome: codex.codexHome)
        Task { [weak self] in
            let outcome = await ChildProcess.run(request)
            guard let self else { return }
            self.submittingQuestions.remove(id)
            guard self.questions[id] != nil else { return }
            if let problem = CodexQueue.problem(outcome) {
                self.questionErrors[id] = problem
                self.logger.error("codex queue: \(problem, privacy: .public)")
                self.onChange?(false)
            } else {
                self.closeQuestion(id: id)
                self.dismissCodexSessionEntry(form)
            }
        }
    }
    /// Once no card of a Codex session is left, its `phase=question` entry goes too, so the
    /// hidden entry does not come back as a duplicate row.
    private func dismissCodexSessionEntry(_ form: QuestionForm) {
        guard let codex = form.codex, !questions.values.contains(where: { $0.codex?.session == codex.session }) else { return }
        let key = AgentEvent(task: codex.session, agent: form.kind.displayName, status: .attention, title: "").key
        guard inbox.items.contains(where: { $0.key == key && $0.phase == "question" }) else { return }
        inbox.dismiss(key: key); selection.reconcile(keys: orderedKeys)
        persist(); onChange?(false)
    }
    /// Closes a card that has no connection (Codex questions).
    private func closeQuestion(id: String) {
        guard let form = questions.removeValue(forKey: id) else { return }
        questionErrors.removeValue(forKey: id); submittingQuestions.remove(id)
        inbox.dismiss(key: Self.questionEvent(form, id: id).key)
        selection.reconcile(keys: orderedKeys)
        persist(); scheduleWake(); onChange?(false)
    }
    /// A Codex prompt closes Codex cards of its session: a reply envelope only the cards it
    /// answers, any other prompt (or the end of the session) all of them, as for the inbox entry.
    private func closeCodexCards(for event: AgentEvent) -> AgentEvent {
        guard event.status == .running, event.phase != "progress", Inbox.agentKey(event.agent) == "codex" else { return event }
        let session = questions.filter { $0.value.codex?.session == event.task }
        guard !session.isEmpty else {
            var plain = event; if plain.phase == "question-reply" { plain.phase = nil; plain.questionReplies = nil }
            return plain
        }
        let answered = Set(event.questionReplies ?? [])
        for (id, form) in session where event.phase != "question-reply" || form.questions.contains(where: { answered.contains($0.id) }) {
            closeQuestion(id: id)
        }
        // Once no card of the session is left, the session's question entry goes too.
        guard event.phase == "question-reply", !questions.values.contains(where: { $0.codex?.session == event.task }) else { return event }
        var plain = event; plain.phase = nil; plain.questionReplies = nil
        return plain
    }

    /// "Answer in pi", "Answer in terminal", "Answer in Codex" or "Skip": close the card and
    /// leave the question to the client, returning to where it was asked when that is known.
    func leaveQuestion(id: String) {
        let event = inbox.items.first { questionID(for: $0) == id }
        let client = questions[id]?.kind
        // Release the client first and unconditionally: it falls back to its own question
        // whether or not the way back to the terminal works (Rex Remote Control off, several
        // Rex clients, a failing or slow CLI).
        message = nil
        if let form = questions[id], form.codex != nil {
            closeQuestion(id: id); dismissCodexSessionEntry(form)
        } else { questionConnections[id]?.end() }
        guard let event, let source = event.source,
              source.rex != nil || source.orca != nil || client?.returnsToSource == true else { return }
        navigate(event, self) { _ in }
    }
    func openSource(_ event: AgentEvent) {
        message = nil
        navigate(event, self) { [weak self] reachedExactSource in
            guard let self, self.inbox.completeSourceNavigation(event, reachedExactSource: reachedExactSource) else { return }
            self.selection.reconcile(keys: self.orderedKeys)
            self.persist(); self.scheduleWake(); self.onChange?(false)
        }
    }
    /// The open question behind a card, for every client.
    func questionID(for event: AgentEvent) -> String? {
        guard let id = QuestionTask.id(fromTask: event.task), let form = questions[id],
              Inbox.agentKey(event.agent) == Inbox.agentKey(form.kind.displayName) else { return nil }
        return id
    }
    /// Footer notices describe the last thing that went wrong. Any deliberate
    /// action on the inbox starts afresh instead of leaving an old error on screen.
    /// Removes one ordinary notification. A pending question stays: only its own button leaves it.
    func dismiss(_ event: AgentEvent) {
        guard questionID(for: event) == nil else { return }
        message = nil
        inbox.dismiss(key: event.key); selection.reconcile(keys: orderedKeys)
        persist(); scheduleWake(); onChange?(false)
    }
    var canDismissSelected: Bool { selectedEvent.map { questionID(for: $0) == nil } ?? false }
    func dismissSelected() {
        guard let event = selectedEvent else { return }
        dismiss(event)
    }
    var canClearCompleted: Bool { !completed.isEmpty }
    func clearCompleted() {
        guard canClearCompleted else { return }
        message = nil
        inbox.clearCompleted(); selection.reconcile(keys: orderedKeys)
        persist(); scheduleWake(); onChange?(false)
    }
    /// `splash-finish clear` and its link: everything but pending questions.
    func clear() {
        message = nil
        // Pending questions remain visible: clearing a notification must not strand an agent.
        let keep = Set(inbox.items.compactMap { event in questionID(for: event).map { _ in event.key } })
        inbox.dismissAll(except: keep)
        selection.reconcile(keys: orderedKeys)
        persist(); scheduleWake(); onChange?(false)
    }
    func snooze(until deadline: Date? = nil) {
        message = nil
        if let deadline { inbox.snooze(until: deadline) }
        else { inbox.snooze() }
        persist(); scheduleWake(); onChange?(false)
    }
    func unsnooze() {
        guard isSnoozed else { return }
        inbox.reveal(); persist(); scheduleWake(); onChange?(false)
    }
    func show() { inbox.reveal(); persist(); scheduleWake(); onChange?(true) }
    func reopen() {
        if !inbox.isTimedSnoozeActive() { show() }
    }
    func report(_ error: Error) {
        message = error.localizedDescription
        logger.error("\(error.localizedDescription, privacy: .public)")
    }
    /// Coalesce bursts of tool-progress events into a single state write; the file is
    /// small, but a synchronous write on every hook event is wasted I/O.
    private func persist() {
        persistTimer?.invalidate()
        let timer = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
        persistTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    // MARK: - Local MCP endpoint

    static let mcpHTTPKey = "mcpHTTPEnabled"
    @ObservationIgnored private var mcpHTTP: MCPHTTPServer?
    /// The endpoint's URL while it runs.
    private(set) var mcpHTTPURL: String?
    private(set) var mcpHTTPError: String?
    /// Off until the person turns it on in Integrations.
    var mcpHTTPEnabled: Bool { defaults.bool(forKey: Self.mcpHTTPKey) }

    func setMCPHTTP(enabled: Bool) {
        defaults.set(enabled, forKey: Self.mcpHTTPKey)
        if enabled { startMCPHTTP() } else { stopMCPHTTP() }
    }
    func startMCPHTTPIfEnabled() { if mcpHTTPEnabled { startMCPHTTP() } }
    /// Serves `ask_choice` on 127.0.0.1 with the token from Application Support. The app shows
    /// the card itself, so a call needs no deep link.
    private func startMCPHTTP() {
        guard mcpHTTP == nil else { return }
        do {
            let token = try MCPToken.load()
            let configuration = MCP.Configuration(version: AppBundle.version, launch: { [weak self] id in
                Task { @MainActor in self?.openQuestion(id: id) }
                return true
            })
            let server = MCPHTTPServer(configuration: configuration, token: token)
            try server.start()
            mcpHTTP = server; mcpHTTPURL = server.url; mcpHTTPError = nil
        } catch {
            mcpHTTPURL = nil
            mcpHTTPError = error.localizedDescription
            logger.error("MCP endpoint: \(error.localizedDescription, privacy: .public)")
        }
    }
    /// Stops the endpoint; open calls are dropped and their cards close.
    func stopMCPHTTP() {
        guard let server = mcpHTTP else { mcpHTTPError = nil; return }
        mcpHTTP = nil; mcpHTTPURL = nil; mcpHTTPError = nil
        // Free the port now, so turning the endpoint on again cannot find it in use; close cards in the background.
        server.stopListening()
        DispatchQueue.global().async { server.stop() }
    }

    /// Write immediately, e.g. before the app terminates.
    func flush() {
        persistTimer?.invalidate(); persistTimer = nil
        do { try state.save(inbox) } catch { report(error) }
    }
    private func scheduleWake() {
        // Keep a pending timer for the same deadline instead of postponing it.
        if let timer, timer.isValid, timerDeadline == inbox.snoozedUntil { return }
        timer?.invalidate(); timer = nil; timerDeadline = nil
        guard let date = inbox.snoozedUntil else { return }
        timerDeadline = date
        timer = Timer.scheduledTimer(withTimeInterval: max(0.05, date.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil; self.timerDeadline = nil
                let reveal = self.inbox.wakeIfDue()
                if self.inbox.snoozedUntil != nil { self.scheduleWake(); return }
                self.persist()
                self.onChange?(self.shouldReveal(reveal))
            }
        }
    }
}
