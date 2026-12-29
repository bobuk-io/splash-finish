import AppKit
import BobukUI
import SplashFinishCore

/// One description of an inbox command. The menu, the buttons, the context menu, the shortcut hints
/// and VoiceOver all read it, so they cannot disagree. `SplashPanel` owns the keys.
struct InboxCommand {
    let title: String
    let hint: ShortcutHint
    /// The key equivalent of the menu item.
    let key: String
    let modifiers: NSEvent.ModifierFlags
    private static let backspace = "\u{8}"

    static let hide = InboxCommand(
        title: "Hide Inbox",
        hint: ShortcutHint("⌘W", "hide", help: "Hide the inbox and keep everything in it · ⌘W",
                           accessibilityDescription: "Command W: hide the inbox and keep everything in it"),
        key: "w", modifiers: .command)
    static let dismiss = InboxCommand(
        title: "Dismiss Notification",
        hint: ShortcutHint("⌫", "dismiss", help: "Dismiss the selected notification · ⌫",
                           accessibilityDescription: "Backspace: dismiss the selected notification"),
        key: backspace, modifiers: [])
    static let clearCompleted = InboxCommand(
        title: "Clear Completed",
        hint: ShortcutHint("⇧⌘⌫", "clear completed",
                           help: "Remove completed notifications; requests for attention and questions stay · ⇧⌘⌫",
                           accessibilityDescription: "Shift Command Backspace: remove completed notifications; requests for attention and questions stay"),
        key: backspace, modifiers: [.command, .shift])
}

/// The inbox: a floating, non-activating `BobukPanel` that stays up while the person works in
/// another app. It never dismisses itself: Esc snoozes, ⌘W hides it with everything in it, and the
/// menu or a new event shows it again. Backspace and ⇧⌘⌫ remove notifications, never the panel.
class SplashPanel: BobukPanel {
    var onKeyAction: ((PanelKeyAction) -> Bool)?

    init(size: CGSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size), kind: .floating)
        title = "Splash Finish"
        isMovableByWindowBackground = true
        dismissesOnResignKey = false
        dismissesOnEscape = false
        dismissesOnCommandW = false
        // This accessory app has no Edit menu: ⌘C/⌘V/⌘X/⌘A/⌘Z go to the pi question fields by the
        // Latin key. Other ⌘ shortcuts are not swallowed: ⌘1…⌘9 and ⌘↩ are SwiftUI
        // `.keyboardShortcut`s of the content.
        routesEditCommands = true
        swallowsOtherCommandKeys = false
        onCommandKey = { [weak self] event, _ in self?.handleCommand(event) ?? false }
    }

    /// ⌘W and ⇧⌘⌫ work from a focused text field too: neither edits its text.
    private func handleCommand(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard isKeyWindow, modifiers.subtracting(.shift) == .command,
              let action = PanelKeyAction.command(keyCode: event.keyCode, latin: KeyEquivalent.latin(of: event),
                                                  shift: modifiers.contains(.shift)) else { return false }
        // A held key acts once, and its repeats reach nobody else.
        if !event.isARepeat { _ = onKeyAction?(action) }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, isKeyWindow else { super.sendEvent(event); return }
        // Text editing must never trigger inbox-wide shortcuts or navigation.
        if firstResponder is NSTextView { super.sendEvent(event); return }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Swallow repeats of destructive or one-shot shortcuts rather than passing
        // them to another responder; arrow-key repeats still navigate normally.
        if modifiers.isEmpty, event.isARepeat, PanelKeyAction.isOneShot(keyCode: event.keyCode) { return }
        if let action = PanelKeyAction.from(keyCode: event.keyCode, hasCommandModifiers: !modifiers.isEmpty,
                                            isRepeat: event.isARepeat),
           onKeyAction?(action) == true {
            return
        }
        super.sendEvent(event)
    }
}
