import XCTest
@testable import SplashFinishCore

final class KeyboardNavigationTests: XCTestCase {
    func testSelectionFollowsVisibleOrderAndClampsAtEnds() {
        var selection = KeyboardSelection()
        let keys = ["attention:a", "done:b", "done:c"]
        selection.reconcile(keys: keys)
        XCTAssertEqual(selection.key, "attention:a")
        selection.move(-1, keys: keys)
        XCTAssertEqual(selection.key, "attention:a")
        selection.move(1, keys: keys)
        XCTAssertEqual(selection.key, "done:b")
        selection.move(1, keys: keys)
        selection.move(1, keys: keys)
        XCTAssertEqual(selection.key, "done:c")
    }

    func testSelectionSurvivesReorderingAndPicksNeighborWhenDeleted() {
        var selection = KeyboardSelection()
        selection.reconcile(keys: ["a", "b", "c"])
        selection.move(1, keys: ["a", "b", "c"])
        selection.reconcile(keys: ["b", "a", "c"])
        XCTAssertEqual(selection.key, "b")
        selection.reconcile(keys: ["a", "c"])
        XCTAssertEqual(selection.key, "a")
        selection.reconcile(keys: [])
        XCTAssertNil(selection.key)
        selection.move(1, keys: [])
        XCTAssertNil(selection.key)
        selection.reconcile(keys: ["new"])
        XCTAssertEqual(selection.key, "new")
    }

    /// The selection after the entries of `removed` go, starting on `start`.
    private func selection(_ keys: [String], on start: String, removing removed: Set<String>) -> String? {
        var selection = KeyboardSelection()
        selection.reconcile(keys: keys)
        for _ in 0..<(keys.firstIndex(of: start) ?? 0) { selection.move(1, keys: keys) }
        XCTAssertEqual(selection.key, start)
        selection.reconcile(keys: keys.filter { !removed.contains($0) })
        return selection.key
    }

    func testDismissedEntryHandsTheSelectionToItsPlace() {
        let keys = ["a", "b", "c"]
        XCTAssertEqual(selection(keys, on: "a", removing: ["a"]), "b", "first")
        XCTAssertEqual(selection(keys, on: "b", removing: ["b"]), "c", "middle")
        XCTAssertEqual(selection(keys, on: "c", removing: ["c"]), "b", "last")
        XCTAssertNil(selection(["a"], on: "a", removing: ["a"]))
    }

    func testClearingSeveralEntriesKeepsASurvivorOrTheFormerPlace() {
        let keys = ["ask1", "ask2", "done1", "done2", "done3"]
        let done: Set = ["done1", "done2", "done3"]
        XCTAssertEqual(selection(keys, on: "ask1", removing: done), "ask1")
        XCTAssertEqual(selection(keys, on: "ask2", removing: done), "ask2")
        for key in done { XCTAssertEqual(selection(keys, on: key, removing: done), "ask2", key) }
        XCTAssertNil(selection(["done1", "done2"], on: "done2", removing: done))
    }

    func testRemovalAfterReorderingUsesTheNewPlace() {
        var selection = KeyboardSelection()
        selection.reconcile(keys: ["a", "b", "c"])
        selection.reconcile(keys: ["b", "c", "a"])
        XCTAssertEqual(selection.key, "a")
        selection.reconcile(keys: ["b", "c", "d"])
        XCTAssertEqual(selection.key, "d", "the entry at the place `a` had last")
    }

    func testClearCompletedDropsOnlyFinishedWork() throws {
        var inbox = Inbox()
        inbox.clearCompleted()
        XCTAssertTrue(inbox.items.isEmpty)
        for (task, status) in [("1", EventStatus.done), ("2", .attention), ("3", .done), (QuestionTask.prefix + "4", .attention)] {
            _ = try inbox.receive(AgentEvent(task: task, agent: "Codex", status: status, title: "Task \(task)"))
        }
        inbox.snooze()
        inbox.clearCompleted()
        XCTAssertEqual(inbox.items.map(\.task), ["2", QuestionTask.prefix + "4"])
        XCTAssertNotNil(inbox.snoozedUntil, "a short Snooze goes on while something is left")
        let kept = inbox
        inbox.clearCompleted()
        XCTAssertEqual(inbox, kept)
    }

    func testCommandKeys() {
        XCTAssertEqual(PanelKeyAction.command(keyCode: 13, latin: "w", shift: false), .hideInbox)
        XCTAssertNil(PanelKeyAction.command(keyCode: 13, latin: "w", shift: true))
        XCTAssertEqual(PanelKeyAction.command(keyCode: 51, latin: nil, shift: true), .clearCompleted)
        XCTAssertNil(PanelKeyAction.command(keyCode: 51, latin: nil, shift: false), "⌘⌫ deletes to the line start in a field")
        XCTAssertNil(PanelKeyAction.command(keyCode: 117, latin: nil, shift: true))
        XCTAssertNil(PanelKeyAction.command(keyCode: 8, latin: "c", shift: false))
    }

    func testKeysModifiersAndRepeats() {
        func action(_ key: UInt16, modifiers: Bool = false, repeat repeated: Bool = false) -> PanelKeyAction? {
            PanelKeyAction.from(keyCode: key, hasCommandModifiers: modifiers, isRepeat: repeated)
        }
        XCTAssertEqual(action(53), .snooze)
        XCTAssertEqual(action(51), .dismissNotification)
        XCTAssertEqual(action(126), .previous)
        XCTAssertEqual(action(125), .next)
        XCTAssertEqual(action(36), .open)
        XCTAssertEqual(action(76), .open)
        XCTAssertNil(action(117)) // Forward Delete isn't Backspace.
        XCTAssertNil(action(51, modifiers: true))
        XCTAssertNil(action(53, repeat: true))
        XCTAssertNil(action(51, repeat: true))
        XCTAssertNil(action(36, repeat: true))
        XCTAssertEqual(action(125, repeat: true), .next)
        XCTAssertEqual(([53, 51, 36, 76, 126, 125] as [UInt16]).filter { PanelKeyAction.isOneShot(keyCode: $0) }, [53, 51, 36, 76])
    }
}
