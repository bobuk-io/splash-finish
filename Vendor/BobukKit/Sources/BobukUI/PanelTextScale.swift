import SwiftUI

private struct PanelTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

public extension EnvironmentValues {
    /// Text scale of a picker panel: 1 is the standard size. `PickerRow`, `PickerBadge`,
    /// `ShortcutFooter`, `MonoLabel`, `GlyphButton`, `QuietButtonStyle`, `PickerSearchField` and
    /// `scaledFont` follow it; an app sets it once on the panel's root view and scales its own widths
    /// with it. Clamp it with `ChatTextScale`.
    var panelTextScale: CGFloat {
        get { self[PanelTextScaleKey.self] }
        set { self[PanelTextScaleKey.self] = newValue }
    }
}

public extension View {
    /// `.font(.system(size:weight:design:))` with `size` times the panel text scale.
    func scaledFont(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> some View {
        modifier(ScaledFont(size: size, weight: weight, design: design))
    }
}

private struct ScaledFont: ViewModifier {
    @Environment(\.panelTextScale) private var scale
    let size: CGFloat
    let weight: Font.Weight?
    let design: Font.Design?

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight, design: design))
    }
}
