import AppKit
import BobukCore
import BobukUI
import SplashFinishCore
import SwiftUI
import XCTest
@testable import SplashFinish

/// Hide Inbox, Dismiss Notification and Clear Completed through the real model, delegate, menu and
/// panel. The panel is never shown, keys go straight to it, and questions come from a local socket.
@MainActor final class InboxCommandTests: XCTestCase {
    /// Says it is key, so keys and the text focus work in it, and is never shown.
    private final class KeyPanel: SplashPanel {
        override var isKeyWindow: Bool { true }
    }

    /// The app without a screen: a temporary home, its own preferences and a recording presenter.
    @MainActor private final class Fixture {
        let root: URL
        let defaults: UserDefaults
        let model: AppModel
        let delegate = AppDelegate()
        let panel = KeyPanel(size: CGSize(width: 470, height: 350))
        let menu: NSMenu
        private(set) var visible = false
        private(set) var shown = [String]()
        private(set) var navigated = [AgentEvent]()
        private let suite: String
        private let previousHome = ProcessInfo.processInfo.environment["SPLASH_FINISH_HOME"]

        init(focus: Bool = false) throws {
            _ = NSApplication.shared
            // Short: a socket path has room for 104 bytes.
            root = FileManager.default.temporaryDirectory.appendingPathComponent("sf\(UUID().uuidString.prefix(6))")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            suite = "io.bobuk.splash-finish.commands.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            setenv("SPLASH_FINISH_HOME", root.path, 1)
            model = AppModel(defaults: defaults)
            delegate.connect(model: model, panel: panel, presenter: PanelPresenter(isVisible: { false }, present: {}, raise: {}, hide: {}))
            menu = delegate.makeMenu(updateTitle: nil)
            model.questionDirectory = root.appendingPathComponent("q")
            model.isFocusActive = { focus }
            model.navigate = { [unowned self] event, _, completion in navigated.append(event); completion(false) }
            delegate.connect(model: model, panel: panel, presenter: PanelPresenter(
                isVisible: { [unowned self] in visible },
                present: { [unowned self] in visible = true; shown.append("present") },
                raise: { [unowned self] in shown.append("raise") },
                hide: { [unowned self] in if visible { shown.append("hide") }; visible = false }))
        }
        func remove() {
            XCTAssertFalse(panel.isVisible, "a test must not show the panel")
            model.onChange = nil
            model.flush()
            panel.close()
            if let previousHome { setenv("SPLASH_FINISH_HOME", previousHome, 1) } else { unsetenv("SPLASH_FINISH_HOME") }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var tasks: [String] { (model.attention + model.completed).map(\.task) }
        var saved: Inbox { get throws { try StateFile(url: root.appendingPathComponent("state.json")).load() } }
        func add(_ status: EventStatus, _ tasks: String...) {
            for task in tasks { model.receive(AgentEvent(task: task, agent: "Codex", status: status, title: "Task \(task)", project: "demo")) }
        }
        func select(_ task: String) throws {
            let index = try XCTUnwrap(tasks.firstIndex(of: task))
            for _ in tasks { model.moveSelection(-1) }
            for _ in 0..<index { model.moveSelection(1) }
            XCTAssertEqual(model.selectedEvent?.task, task)
        }

        /// The route of a key in the running app: ⌘ shortcuts are offered as key equivalents first.
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                       windowNumber: panel.windowNumber, context: nil, characters: characters,
                                                       charactersIgnoringModifiers: characters, isARepeat: repeated, keyCode: code))
            if flags.contains(.command), panel.performKeyEquivalent(with: event) { return }
            panel.sendEvent(event)
        }
        func hide(repeated: Bool = false) throws { try press("w", 13, .command, repeated: repeated) }
        func backspace(repeated: Bool = false) throws { try press("\u{7f}", 51, repeated: repeated) }
        func clearCompleted(repeated: Bool = false) throws { try press("\u{7f}", 51, [.command, .shift], repeated: repeated) }

        func item(_ command: InboxCommand) throws -> NSMenuItem {
            menu.update()
            return try XCTUnwrap(menu.items.first { $0.title == command.title }, command.title)
        }
        func choose(_ command: InboxCommand) throws { menu.performActionForItem(at: menu.index(of: try item(command))) }

        @discardableResult func host() -> NSView {
            // Without a running assistive program SwiftUI builds its accessibility tree only when asked.
            let host = NSHostingView(rootView: delegate.inboxView().environment(\.accessibilityEnabled, true))
            panel.contentView = host
            settle()
            return host
        }
        func settle() {
            model.maxListHeight = 900 // no row below the edge of the list, whatever the screen of this Mac
            for _ in 0..<4 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                panel.contentView?.layoutSubtreeIfNeeded()
            }
        }
        func wait(_ what: String, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(condition(), "timed out: \(what)")
        }

        /// A client that waits on its own local socket for the answer to `form`.
        func ask(_ form: QuestionForm) throws -> Client {
            let client = Client(), model = model, known = Set(model.questions.keys)
            let transport = QuestionTransport(directory: model.questionDirectory, answerTimeout: 30) { id in
                DispatchQueue.main.async { MainActor.assumeIsolated { model.openQuestion(id: id) } }
                return true
            }
            DispatchQueue.global().async { client.finish(transport.ask(form)) }
            wait("the question") { model.questions.count > known.count }
            client.id = try XCTUnwrap(model.questions.keys.first { !known.contains($0) })
            return client
        }
    }

    private final class Client: @unchecked Sendable {
        private let lock = NSLock()
        private var result: QuestionTransport.Outcome?
        var id = ""
        /// nil while the client still waits: nothing was sent to it.
        var outcome: QuestionTransport.Outcome? { lock.lock(); defer { lock.unlock() }; return result }
        func finish(_ outcome: QuestionTransport.Outcome) { lock.lock(); result = outcome; lock.unlock() }
        var task: String { QuestionTask.prefix + id }
    }

    private let form = QuestionForm(client: .claude, capabilities: .init(custom: true, multiple: true, notes: false),
                                    questions: [.init(id: "q0", label: "Stores", prompt: "Which stores?", type: "multi",
                                                      options: [.init(value: "0", label: "Postgres"), .init(value: "1", label: "Redis")])],
                                    project: "demo", session: "session-1")

    // MARK: Hosted controls

    private func find<V: NSView>(_ type: V.Type, in view: NSView) -> V? { views(type, in: view).first }
    private func value(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
    private func tree(_ root: NSObject, depth: Int = 0) -> [NSObject] {
        let children = value("accessibilityChildren", of: root) as? [NSObject] ?? []
        return depth > 30 ? [] : [root] + children.flatMap { tree($0, depth: depth + 1) }
    }
    /// The first element with this label. An unshown list keeps its rows out of the tree, but they
    /// answer at their place on the screen.
    private func element(_ name: String, in host: NSView) throws -> NSObject {
        if let found = tree(host).first(where: { label($0) == name }) { return found }
        let window = try XCTUnwrap(host.window)
        var labels = Set<String>()
        for y in stride(from: host.bounds.minY + 5, to: host.bounds.maxY, by: 10) {
            for x in stride(from: host.bounds.minX + 10, to: host.bounds.maxX, by: 20) {
                let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
                guard let hit = host.accessibilityHitTest(point) as? NSObject else { continue }
                if label(hit) == name { return hit }
                labels.insert(label(hit))
            }
        }
        return try XCTUnwrap(nil, "\(name) in \(labels.sorted())")
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func label(_ element: NSObject) -> String { value("accessibilityLabel", of: element) as? String ?? "" }
    private func help(_ element: NSObject) -> String { value("accessibilityHelp", of: element) as? String ?? "" }
    private func flag(_ name: String, of element: NSObject) -> Bool? {
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector) else { return nil }
        return unsafeBitCast(element.method(for: selector), to: (@convention(c) (NSObject, Selector) -> Bool).self)(element, selector)
    }
    private func isEnabled(_ element: NSObject) -> Bool? { flag("isAccessibilityEnabled", of: element) }
    private func isSelected(_ element: NSObject) -> Bool? { flag("isAccessibilitySelected", of: element) }
    private func push(_ element: NSObject) { element.perform(NSSelectorFromString("accessibilityPerformPress")) }

    // MARK: Hide Inbox

    func testHidingKeepsAPendingFormAndEverythingElse() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "built"); app.add(.attention, "approve")
        let client = try app.ask(form)
        app.model.show()
        let host = app.host()
        // ⌘1 chooses an option, and the person types an answer of their own.
        try app.press("1", 18, .command)
        app.settle()
        XCTAssertEqual(isSelected(try element("Postgres", in: host)), true)
        let field = try XCTUnwrap(find(NSTextField.self, in: host))
        XCTAssertTrue(app.panel.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("DuckDB too", replacementRange: NSRange(location: NSNotFound, length: 0))
        app.settle()
        app.model.flush()
        let inbox = app.model.inbox, selected = app.model.selectedKey
        let saved = try app.saved

        // From the focused field with the key, then from the menu.
        for hide in [{ try app.hide() }, { try app.choose(.hide) }] {
            XCTAssertTrue(app.visible)
            try hide()
            app.settle()
            XCTAssertFalse(app.visible)
            XCTAssertEqual(app.model.inbox, inbox)
            XCTAssertEqual(app.model.selectedKey, selected)
            XCTAssertEqual(try app.saved, saved)
            XCTAssertNotNil(app.model.questions[client.id])
            XCTAssertTrue(app.model.submittingQuestions.isEmpty && app.model.questionErrors.isEmpty)
            XCTAssertNil(client.outcome, "hiding must send nothing to the client")
            XCTAssertTrue(app.navigated.isEmpty)

            app.model.show()
            app.settle()
            XCTAssertTrue(app.visible)
            XCTAssertEqual(find(NSTextField.self, in: host)?.stringValue, "DuckDB too")
            XCTAssertEqual(isSelected(try element("Postgres", in: host)), true)
            XCTAssertEqual(isSelected(try element("Redis", in: host)), false)
        }
        // The connection still works: ⌘↩ sends exactly the form that was kept.
        try app.press("\r", 36, .command)
        app.wait("the answer") { client.outcome != nil }
        guard case .answered(let response) = client.outcome else { return XCTFail("\(String(describing: client.outcome))") }
        XCTAssertEqual(response.answers["q0"], .init(values: ["0"], customText: "DuckDB too"))
    }

    func testHidingKeepsSnoozeAndTheRevealRules() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "one")
        XCTAssertEqual(app.shown, ["present"])
        try app.hide()
        try app.hide(repeated: true)
        XCTAssertFalse(app.visible)
        // Hidden is not snoozed: a repeat or progress stays quiet, news shows the panel again.
        app.add(.done, "one"); app.add(.running, "other")
        XCTAssertFalse(app.visible)
        app.add(.attention, "two")
        XCTAssertTrue(app.visible)
        try app.hide()
        app.model.reopen()
        XCTAssertTrue(app.visible, "opening the app again shows it")
        try app.hide()

        // A timed Snooze keeps its deadline and stays quiet.
        let deadline = Date().addingTimeInterval(3600)
        app.model.show()
        app.model.snooze(until: deadline)
        try app.hide()
        app.add(.done, "three")
        XCTAssertFalse(app.visible)
        XCTAssertEqual(app.model.inbox.snoozedUntil, deadline)
        app.model.show()
        XCTAssertTrue(app.visible && !app.model.isSnoozed)

        // A short one, from Esc, ends with the next event.
        try app.press("\u{1b}", 53)
        XCTAssertFalse(app.visible)
        XCTAssertTrue(app.model.isSnoozed)
        try app.hide()
        XCTAssertTrue(app.model.isSnoozed, "hiding does not end Snooze")
        app.add(.done, "four")
        XCTAssertTrue(app.visible && !app.model.isSnoozed)

        // The timer of a timed Snooze still wakes a hidden inbox.
        app.model.snooze(until: Date().addingTimeInterval(0.1))
        try app.hide()
        app.wait("the end of Snooze") { app.visible }
    }

    func testDoNotDisturbStillHoldsBackAHiddenInbox() throws {
        let app = try Fixture(focus: true); defer { app.remove() }
        app.add(.done, "one")
        XCTAssertFalse(app.visible)
        app.model.show()
        XCTAssertTrue(app.visible, "an explicit opening ignores Do Not Disturb")
        try app.hide()
        app.add(.attention, "two")
        XCTAssertFalse(app.visible)
        XCTAssertEqual(app.tasks, ["two", "one"])
    }

    // MARK: Dismiss Notification

    func testBackspaceRemovesOnlyTheSelectedNotification() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2", "d3"); app.add(.attention, "a1", "a2")
        XCTAssertEqual(app.tasks, ["a1", "a2", "d1", "d2", "d3"])
        try app.select("a1")
        try app.backspace()
        XCTAssertEqual(app.tasks, ["a2", "d1", "d2", "d3"], "a request for attention")
        XCTAssertEqual(app.model.selectedEvent?.task, "a2")
        // The key is still down: the next card stays.
        for _ in 0..<5 { try app.backspace(repeated: true) }
        XCTAssertEqual(app.tasks.count, 4)
        try app.select("d2")
        try app.backspace()
        XCTAssertEqual(app.tasks, ["a2", "d1", "d3"], "a completed one")
        XCTAssertEqual(app.model.selectedEvent?.task, "d3")
        try app.backspace()
        XCTAssertEqual(app.model.selectedEvent?.task, "d1", "the last row gives way to the one before it")
        try app.press("\u{f728}", 117)
        XCTAssertEqual(app.tasks, ["a2", "d1"], "Forward Delete is not Backspace")
        app.model.flush()
        XCTAssertEqual(Set(try app.saved.items.map(\.task)), ["a2", "d1"])
        try app.backspace()
        try app.backspace()
        XCTAssertTrue(app.tasks.isEmpty)
        XCTAssertNil(app.model.selectedKey)
        XCTAssertFalse(app.visible, "an empty inbox hides, as before")
        try app.backspace()
        XCTAssertFalse(app.model.canDismissSelected)
    }

    func testAPendingQuestionIsNeverDismissed() throws {
        let app = try Fixture(); defer { app.remove() }
        let client = try app.ask(form)
        app.add(.done, "built")
        try app.select(client.task)
        app.model.message = "An older notice"
        let inbox = app.model.inbox
        XCTAssertFalse(app.model.canDismissSelected)
        XCTAssertFalse(try app.item(.dismiss).isEnabled)
        try app.backspace()
        try app.choose(.dismiss)
        app.model.dismiss(try XCTUnwrap(app.model.selectedEvent)) // the action of a row
        app.settle()
        XCTAssertEqual(app.model.inbox, inbox)
        XCTAssertEqual(app.model.message, "An older notice")
        XCTAssertNil(client.outcome)
        XCTAssertTrue(app.navigated.isEmpty)

        // The neighbour goes, the question stays.
        try app.select("built")
        try app.backspace()
        XCTAssertEqual(app.tasks, [client.task])
        XCTAssertNil(client.outcome)

        // Leaving is an act of its own, with the button of the card.
        push(try element(form.kind.leaveLabel, in: app.host()))
        app.wait("the refusal") { client.outcome != nil }
        XCTAssertEqual(client.outcome, .declined)
        XCTAssertTrue(app.model.questions.isEmpty && app.tasks.isEmpty)
    }

    // MARK: Clear Completed

    func testClearCompletedKeepsAttentionAndQuestions() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2"); app.add(.attention, "a1")
        let client = try app.ask(form)
        app.add(.done, "d3")
        try app.select("a1")
        try app.clearCompleted()
        XCTAssertEqual(app.tasks, ["a1", client.task])
        XCTAssertEqual(app.model.selectedEvent?.task, "a1", "a survivor keeps the selection")
        XCTAssertNil(client.outcome)
        XCTAssertTrue(app.visible)
        app.model.flush()
        XCTAssertEqual(try app.saved.items.map(\.task), ["a1", client.task])

        // Nothing is eligible now, by key and in the menu.
        let inbox = app.model.inbox
        app.model.message = "An older notice"
        XCTAssertFalse(try app.item(.clearCompleted).isEnabled)
        try app.clearCompleted()
        try app.choose(.clearCompleted)
        XCTAssertEqual(app.model.inbox, inbox)
        XCTAssertEqual(app.model.message, "An older notice")

        // The selected row goes with the others: the row before them takes over.
        app.add(.done, "d4", "d5")
        try app.select("d5")
        try app.clearCompleted(repeated: true)
        XCTAssertEqual(app.tasks.count, 4, "a held key does nothing")
        try app.choose(.clearCompleted)
        XCTAssertEqual(app.model.selectedEvent?.task, client.task)
        XCTAssertNil(client.outcome)

        // Only questions, then nothing at all.
        try app.select("a1")
        try app.backspace()
        try app.clearCompleted()
        XCTAssertEqual(app.tasks, [client.task])
        app.model.leaveQuestion(id: client.id)
        try app.clearCompleted()
        XCTAssertTrue(app.tasks.isEmpty)
        XCTAssertNil(app.model.selectedKey)
    }

    func testTheLinkCommandStillClearsAllButQuestions() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1"); app.add(.attention, "a1")
        let client = try app.ask(form)
        app.delegate.handle(try XCTUnwrap(URL(string: "\(DeepLink.scheme)://clear")))
        XCTAssertEqual(app.tasks, [client.task])
        XCTAssertNil(client.outcome)
        app.model.leaveQuestion(id: client.id)
        app.wait("the refusal") { client.outcome != nil }
        XCTAssertEqual(client.outcome, .declined)
    }

    // MARK: Text fields

    func testAFocusedFieldEditsTextAndStillTakesTheTwoCommands() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2"); app.add(.attention, "a1")
        let client = try app.ask(form)
        app.model.show()
        let host = app.host()
        try app.select("a1")
        let field = try XCTUnwrap(find(NSTextField.self, in: host))
        XCTAssertTrue(app.panel.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        try app.backspace()
        XCTAssertEqual(editor.string, "ab")
        try app.backspace(repeated: true)
        XCTAssertEqual(editor.string, "a", "a held key goes on deleting text")
        XCTAssertEqual(app.tasks.count, 4)
        // ⌘A reaches the field; ⌘C, ⌘V, ⌘X and ⌘Z are in SplashPanelTests, away from the pasteboard.
        try app.press("a", 0, .command)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 1))

        try app.clearCompleted()
        app.settle()
        XCTAssertEqual(app.tasks, ["a1", client.task])
        XCTAssertEqual(find(NSTextField.self, in: host)?.stringValue, "a")
        try app.hide()
        XCTAssertFalse(app.visible)
        XCTAssertEqual(app.tasks, ["a1", client.task])
        XCTAssertNil(client.outcome)
    }

    func testTheOtherKeysKeepTheirMeaning() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2", "d3")
        try app.select("d1")
        try app.press("\u{f701}", 125)
        try app.press("\u{f701}", 125, repeated: true)
        XCTAssertEqual(app.model.selectedEvent?.task, "d3")
        try app.press("\u{f700}", 126)
        try app.press("\r", 36)
        XCTAssertEqual(app.navigated.map(\.task), ["d2"])
        XCTAssertEqual(app.tasks.count, 3)
        try app.press("\u{1b}", 53)
        XCTAssertTrue(app.model.isSnoozed && !app.visible)
        XCTAssertEqual(app.tasks.count, 3)
    }

    // MARK: Menu and controls

    func testMenuItemsFollowTheCommands() throws {
        let app = try Fixture(); defer { app.remove() }
        for command in [InboxCommand.hide, .dismiss, .clearCompleted] {
            let item = try app.item(command)
            XCTAssertEqual(item.keyEquivalent, command.key)
            XCTAssertEqual(item.keyEquivalentModifierMask, command.modifiers)
            XCTAssertEqual(item.toolTip, command.hint.help)
            XCTAssertEqual(item.accessibilityHelp(), command.hint.accessibilityDescription)
            XCTAssertFalse(item.isEnabled, "\(command.title) in an empty, hidden inbox")
        }
        XCTAssertEqual(app.menu.items.filter { $0.keyEquivalent == "w" }.map(\.title), ["Hide Inbox"])
        XCTAssertFalse(app.menu.items.contains { $0.title.localizedCaseInsensitiveContains("clear all") })

        app.add(.attention, "a1")
        XCTAssertEqual([try app.item(.hide).isEnabled, try app.item(.dismiss).isEnabled, try app.item(.clearCompleted).isEnabled], [true, true, false])
        app.add(.done, "d1", "d2")
        XCTAssertTrue(try app.item(.clearCompleted).isEnabled)
        try app.choose(.hide)
        XCTAssertEqual(app.tasks, ["a1", "d1", "d2"])
        // Nobody sees the selection of a hidden inbox; completed work can still go.
        XCTAssertEqual([try app.item(.hide).isEnabled, try app.item(.dismiss).isEnabled, try app.item(.clearCompleted).isEnabled], [false, false, true])
        app.model.show()
        try app.select("d1")
        try app.choose(.dismiss)
        XCTAssertEqual(app.tasks, ["a1", "d2"])
        // The key equivalents of the open menu.
        let clear = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0,
                                                   context: nil, characters: "\u{8}", charactersIgnoringModifiers: "\u{8}", isARepeat: false, keyCode: 51))
        XCTAssertTrue(app.menu.performKeyEquivalent(with: clear))
        XCTAssertEqual(app.tasks, ["a1"])
    }

    func testHostedControlsAgreeWithTheCommands() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2"); app.add(.attention, "a1")
        let client = try app.ask(form)
        try app.select("a1")
        let host = app.host()
        func shows(_ command: InboxCommand) -> Bool { tree(host).contains { label($0) == command.hint.accessibilityDescription } }

        let clear = try element(InboxCommand.clearCompleted.title, in: host)
        XCTAssertEqual(value("accessibilityRole", of: clear) as? String, NSAccessibility.Role.button.rawValue)
        XCTAssertEqual(isEnabled(clear), true)
        XCTAssertTrue(help(clear).contains("questions stay"), help(clear))
        XCTAssertTrue(shows(.hide) && shows(.dismiss) && shows(.clearCompleted))
        XCTAssertFalse(tree(host).contains { label($0).localizedCaseInsensitiveContains("clear all") })
        XCTAssertEqual(isSelected(try element("Source unavailable: Codex, Task a1", in: host)), true)
        XCTAssertEqual(isSelected(try element("Source unavailable: Codex, Task d1", in: host)), false)

        // × removes its own row, not the selected one.
        let close = try element("Dismiss Codex: Task d2", in: host)
        XCTAssertEqual(help(close), InboxCommand.dismiss.title)
        push(close)
        app.settle()
        XCTAssertEqual(app.tasks, ["a1", client.task, "d1"])
        XCTAssertEqual(app.model.selectedEvent?.task, "a1")

        // A selected question takes the Dismiss hint away and does not move the layout.
        let height = host.fittingSize.height
        try app.select(client.task)
        app.settle()
        XCTAssertFalse(shows(.dismiss))
        XCTAssertEqual(host.fittingSize.height, height, accuracy: 0.5)

        push(try element(InboxCommand.clearCompleted.title, in: host))
        app.settle()
        XCTAssertEqual(app.tasks, ["a1", client.task])
        XCTAssertEqual(isEnabled(try element(InboxCommand.clearCompleted.title, in: host)), false)
        XCTAssertFalse(shows(.clearCompleted))
        XCTAssertTrue(shows(.hide))
        XCTAssertNil(client.outcome)
    }

    func testTheContextMenuDismissesItsOwnRow() throws {
        let app = try Fixture(); defer { app.remove() }
        app.add(.done, "d1", "d2")
        try app.select("d1")
        let host = app.host()
        // The title view of the row stands where the person clicks.
        let row = try XCTUnwrap(views(PreviewTextView.self, in: host).first { $0.string == "Task d2" })
        let frame = row.convert(row.bounds, to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
                                                     timestamp: 0, windowNumber: app.panel.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(host.menu(for: click))
        menu.update()
        let index = menu.indexOfItem(withTitle: InboxCommand.dismiss.title)
        XCTAssertGreaterThanOrEqual(index, 0, "\(menu.items.map(\.title))")
        menu.performActionForItem(at: index)
        app.settle()
        XCTAssertEqual(app.tasks, ["d1"])
    }

    /// Selection fills a row, the keyboard focus outlines it, and neither hides the other.
    func testFocusAndSelectionOfARowAreIndependent() throws {
        let tokens = ThemeTokens(colors: ThemePreset.amber.colors(dark: true))
        let event = AgentEvent(task: "one", agent: "Codex", status: .done, title: "Task", project: "demo")
        func picture(selected: Bool, focused: Bool) throws -> (size: NSSize, image: Data) {
            let host = NSHostingView(rootView: NotificationRow(event: event, onOpen: {}, onDismiss: {}, selected: selected, tokens: tokens,
                                                               palette: tokens.pickerPalette(), focusOverride: focused).frame(width: 420))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return (host.frame.size, try XCTUnwrap(bitmap.tiffRepresentation))
        }
        _ = NSApplication.shared
        let all = try [(false, false), (true, false), (false, true), (true, true)].map { try picture(selected: $0.0, focused: $0.1) }
        XCTAssertEqual(Set(all.map(\.image)).count, 4)
        XCTAssertTrue(all.allSatisfy { $0.size == all[0].size })
    }
}
