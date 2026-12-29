import AppKit
import XCTest
import BobukUI
import SplashFinishCore
@testable import SplashFinish

/// The inbox panel's key handling, checked on a panel that is never shown. Events are built and
/// passed to the panel directly; nothing is posted to the system.
@MainActor final class SplashPanelTests: XCTestCase {
    /// Records the edit actions that reach it as the panel's first responder.
    private final class EditTarget: NSView {
        var received = [String]()
        override var acceptsFirstResponder: Bool { true }
        @objc func paste(_ sender: Any?) { received.append("paste") }
        @objc func copy(_ sender: Any?) { received.append("copy") }
        @objc func cut(_ sender: Any?) { received.append("cut") }
        @objc func undo(_ sender: Any?) { received.append("undo") }
        @objc override func selectAll(_ sender: Any?) { received.append("selectAll") }
    }
    /// Says it is key, so keys work on it, and is never shown.
    private final class KeyPanel: SplashPanel {
        override var isKeyWindow: Bool { true }
    }

    private func command(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = .command, repeated: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: repeated, keyCode: keyCode))
    }

    func testInboxNeverDismissesItself() {
        let panel = SplashPanel(size: CGSize(width: 470, height: 350))
        XCTAssertFalse(panel.dismissesOnResignKey)
        XCTAssertFalse(panel.dismissesOnEscape)
        XCTAssertFalse(panel.dismissesOnCommandW)
        XCTAssertTrue(panel.routesEditCommands)
        XCTAssertFalse(panel.swallowsOtherCommandKeys)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
    }

    func testEditCommandsAreRoutedAndInboxShortcutsReachSwiftUI() throws {
        let panel = SplashPanel(size: CGSize(width: 470, height: 350))
        let target = EditTarget(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        panel.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 470, height: 350))
        panel.contentView?.addSubview(target)
        XCTAssertTrue(panel.makeFirstResponder(target))
        // ⌘V, ⌘C and ⌘A reach the focused field: there is no Edit menu in this accessory app.
        for (key, code) in [("v", UInt16(9)), ("c", 8), ("a", 0), ("x", 7), ("z", 6)] {
            XCTAssertTrue(panel.performKeyEquivalent(with: try command(key, keyCode: code)), "⌘\(key)")
        }
        XCTAssertEqual(target.received, ["paste", "copy", "selectAll", "cut", "undo"])
        // ⌘1 (an option) and ⌘↩ (Submit) are SwiftUI shortcuts of the content: the panel must
        // neither swallow them nor dismiss itself.
        for (key, code) in [("1", UInt16(18)), ("\r", 36)] {
            XCTAssertFalse(panel.performKeyEquivalent(with: try command(key, keyCode: code)), "⌘\(key) must not be swallowed")
        }
    }

    func testInboxCommandsActOnceAndOnlyInTheKeyPanel() throws {
        let size = CGSize(width: 470, height: 350), shifted: NSEvent.ModifierFlags = [.command, .shift]
        let panel = KeyPanel(size: size)
        var actions = [PanelKeyAction]()
        panel.onKeyAction = { actions.append($0); return true }
        XCTAssertTrue(panel.performKeyEquivalent(with: try command("w", keyCode: 13)))
        XCTAssertTrue(panel.performKeyEquivalent(with: try command("\u{7f}", keyCode: 51, flags: shifted)))
        XCTAssertEqual(actions, [.hideInbox, .clearCompleted])
        // Repeats are taken and do nothing.
        XCTAssertTrue(panel.performKeyEquivalent(with: try command("w", keyCode: 13, repeated: true)))
        XCTAssertTrue(panel.performKeyEquivalent(with: try command("\u{7f}", keyCode: 51, flags: shifted, repeated: true)))
        panel.sendEvent(try command("\u{7f}", keyCode: 51, flags: [], repeated: true))
        XCTAssertEqual(actions.count, 2)
        // Neighbours of the two shortcuts are not theirs.
        for (key, code, flags) in [("w", 13, shifted), ("w", 13, [.command, .option]), ("\u{7f}", 51, .command),
                                   ("\u{7f}", 51, [.command, .shift, .control])] as [(String, UInt16, NSEvent.ModifierFlags)] {
            XCTAssertFalse(panel.performKeyEquivalent(with: try command(key, keyCode: code, flags: flags)), "\(key) \(flags)")
        }
        panel.sendEvent(try command("\u{7f}", keyCode: 51, flags: []))
        XCTAssertEqual(actions, [.hideInbox, .clearCompleted, .dismissNotification])

        // Another window of the app has the keys: the inbox does not listen.
        let background = SplashPanel(size: size)
        background.onKeyAction = { _ in XCTFail("not the key window"); return true }
        XCTAssertFalse(background.performKeyEquivalent(with: try command("w", keyCode: 13)))
        XCTAssertFalse(background.performKeyEquivalent(with: try command("\u{7f}", keyCode: 51, flags: shifted)))
        XCTAssertFalse(panel.isVisible || background.isVisible)
    }
}
