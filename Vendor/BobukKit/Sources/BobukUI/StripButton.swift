// A tiny icon button for a window strip, from lowkey's GlyphButton: hover and press backgrounds,
// red hover for destructive glyphs, click modifiers for the action (⌘-click), first-mouse clicks
// and button accessibility. Window controls go here, never into the window's content.
import AppKit

@MainActor public final class StripButton: NSView {
    public enum Role: Sendable {
        /// Destructive for `.close` and `.terminate`, normal otherwise.
        case automatic, normal, destructive
    }

    /// On a visible window a change turns the old glyph out and the new one in (X ⇄ Q while ⌘ is
    /// held); hidden windows and Reduce Motion switch at once.
    public var glyph: Glyph {
        didSet {
            guard glyph != oldValue else { return }
            if animatesGlyphChange { beginGlyphTransition(from: oldValue, at: clock()) }
            else { endGlyphTransition() }
            needsDisplay = true
        }
    }
    /// Tooltip and accessibility label; include the shortcut: "Close · ⌘W".
    public var label: String { didSet { toolTip = label } }
    public var isEnabled = true { didSet { needsDisplay = true } }
    public var role: Role = .automatic { didSet { needsDisplay = true } }
    /// Called on click with the modifiers held (⌘-click), and with `[]` from accessibility.
    public var onPress: ((NSEvent.ModifierFlags) -> Void)?
    /// Explicit colors; nil uses the enclosing `ChromeWindow`'s style, then `.system`.
    public var style: ChromeStyle? { didSet { needsDisplay = true } }

    /// Seconds a glyph change takes: quick, but long enough to see.
    public static let glyphTransitionDuration: CFTimeInterval = 0.2

    private var hovering = false
    /// The glyph being replaced and when the change started.
    private(set) var glyphTransition: (from: Glyph, start: CFTimeInterval)?
    private var transitionTimer: Timer?
    /// Tests animate buttons that are not on screen, on their own clock.
    var animatesOffscreen = false
    var clock: () -> CFTimeInterval = CACurrentMediaTime
    private var pressed = false
    private var trackingArea: NSTrackingArea?

    public init(glyph: Glyph, label: String, onPress: ((NSEvent.ModifierFlags) -> Void)? = nil) {
        self.glyph = glyph
        self.label = label
        self.onPress = onPress
        super.init(frame: .zero)
        toolTip = label
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    public override var isFlipped: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override var intrinsicContentSize: NSSize { NSSize(width: ChromeMetrics.buttonWidth, height: ChromeMetrics.stripHeight) }

    var resolvedStyle: ChromeStyle { style ?? (window as? ChromeWindow)?.chromeStyle ?? .system }
    var isDestructive: Bool {
        switch role {
        case .automatic: glyph.isDestructive
        case .normal: false
        case .destructive: true
        }
    }

    public override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    public override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    public override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        needsDisplay = true
    }

    public override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != pressed { pressed = inside; needsDisplay = true }
    }

    public override func mouseUp(with event: NSEvent) {
        let fire = pressed && isEnabled && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        needsDisplay = true
        if fire { onPress?(event.modifierFlags) }
    }

    var animatesGlyphChange: Bool {
        (animatesOffscreen || window?.isVisible == true) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func beginGlyphTransition(from old: Glyph, at now: CFTimeInterval) {
        var start = now
        // Changed back before the turn finished (⌘ tapped): reverse from where it is.
        if let current = glyphTransition, current.from == glyph, let progress = glyphTransitionProgress(at: now) {
            start = now - (1 - progress) * Self.glyphTransitionDuration
        }
        glyphTransition = (old, start)
        guard transitionTimer == nil, !animatesOffscreen else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                if self.glyphTransitionProgress(at: self.clock()) == nil { self.endGlyphTransition() }
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        transitionTimer = timer
    }

    /// Linear progress of the current change, 0…1; nil when none is running.
    func glyphTransitionProgress(at now: CFTimeInterval) -> CGFloat? {
        guard let transition = glyphTransition else { return nil }
        let progress = (now - transition.start) / Self.glyphTransitionDuration
        return progress < 1 ? max(0, CGFloat(progress)) : nil
    }

    private func endGlyphTransition() {
        glyphTransition = nil
        transitionTimer?.invalidate()
        transitionTimer = nil
    }

    /// The color the glyph is drawn in now.
    func glyphColor() -> NSColor {
        let style = resolvedStyle
        if !isEnabled { return style.muted.withAlphaComponent(0.35) }
        if hovering, isDestructive, let red = style.destructiveHover { return red }
        return hovering ? style.ink : style.muted
    }

    public override func draw(_ dirtyRect: NSRect) {
        let style = resolvedStyle
        if isEnabled && (hovering || pressed) {
            style.ink.withAlphaComponent(pressed ? 0.16 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 0), xRadius: 3, yRadius: 3).fill()
        }
        let side = min(bounds.height - 2, ChromeMetrics.glyphSide)
        let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        let color = glyphColor()
        guard let transition = glyphTransition, let linear = glyphTransitionProgress(at: clock()) else {
            glyph.draw(in: rect, color: color)
            return
        }
        // Ease out: the old glyph turns away and shrinks while the new one turns in and grows.
        let t = 1 - pow(1 - linear, 3)
        Self.draw(transition.from, in: rect, color: color, alpha: 1 - t, angle: .pi / 2 * t, scale: 1 - 0.45 * t)
        Self.draw(glyph, in: rect, color: color, alpha: t, angle: -.pi / 2 * (1 - t), scale: 0.55 + 0.45 * t)
    }

    private static func draw(_ glyph: Glyph, in rect: NSRect, color: NSColor, alpha: CGFloat, angle: CGFloat, scale: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setAlpha(alpha)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: angle)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -rect.midX, y: -rect.midY)
        glyph.draw(in: rect, color: color)
        context.restoreGState()
    }

    // Accessibility: a plain button.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .button }
    public override func accessibilityLabel() -> String? { label }
    public override func isAccessibilityEnabled() -> Bool { isEnabled }
    public override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress?([])
        return true
    }

    /// Simulates a click, for tests and keyboard handlers.
    public func performPress(modifiers: NSEvent.ModifierFlags = []) {
        guard isEnabled else { return }
        onPress?(modifiers)
    }
}
