import BobukCore
import Foundation

/// Selection uses the same attention-first order as the visible inbox.
public struct KeyboardSelection: Equatable, Sendable {
    public private(set) var key: String?
    private var indexHint = 0

    public init() {}

    /// Keep selection on the same notification across updates and reordering.
    /// If it was removed, select the item now occupying its previous position.
    public mutating func reconcile(keys: [String]) {
        guard !keys.isEmpty else { key = nil; indexHint = 0; return }
        if let key, let index = keys.firstIndex(of: key) { indexHint = index; return }
        indexHint = min(indexHint, keys.count - 1)
        key = keys[indexHint]
    }

    public mutating func move(_ direction: Int, keys: [String]) {
        reconcile(keys: keys)
        guard !keys.isEmpty else { return }
        indexHint = min(max(indexHint + direction.signum(), 0), keys.count - 1)
        key = keys[indexHint]
    }
}

public enum PanelKeyAction: Equatable, Sendable {
    case snooze, dismissNotification, previous, next, open, hideInbox, clearCompleted

    /// Keys without a modifier; the ⌘ shortcuts are in `command`.
    public static func from(keyCode: UInt16, hasCommandModifiers: Bool, isRepeat: Bool) -> Self? {
        guard !hasCommandModifiers else { return nil }
        switch keyCode {
        case VirtualKey.escape: return isRepeat ? nil : .snooze
        case VirtualKey.delete: return isRepeat ? nil : .dismissNotification  // Backspace, not forward Delete
        case VirtualKey.up: return .previous
        case VirtualKey.down: return .next
        case VirtualKey.returnKey, VirtualKey.keypadEnter: return isRepeat ? nil : .open
        default: return nil
        }
    }

    /// ⌘W and ⇧⌘⌫. `latin` is the character of the key on a Latin layout; the caller rules out ⌥ and ⌃.
    public static func command(keyCode: UInt16, latin: String?, shift: Bool) -> Self? {
        if keyCode == VirtualKey.delete { return shift ? .clearCompleted : nil }
        return latin == "w" && !shift ? .hideInbox : nil
    }

    /// One-shot keys whose auto-repeat the panel swallows instead of passing it on; arrows repeat.
    public static func isOneShot(keyCode: UInt16) -> Bool {
        [VirtualKey.escape, VirtualKey.delete, VirtualKey.returnKey, VirtualKey.keypadEnter].contains(keyCode)
    }
}
