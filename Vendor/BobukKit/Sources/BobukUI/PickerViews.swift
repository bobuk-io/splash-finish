import SwiftUI

/// Layout/highlight only. Apps retain native Button semantics, context menus and actions.
public struct PickerRow<Content: View>: View {
    private let selected: Bool
    private let palette: PickerPalette
    private let content: Content
    @State private var hovering = false
    @Environment(\.panelTextScale) private var scale

    public init(selected: Bool, palette: PickerPalette, @ViewBuilder content: () -> Content) {
        self.selected = selected
        self.palette = palette
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.horizontal, PickerMetrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: PickerMetrics.rowHeight * scale, alignment: .center)
            .background(RoundedRectangle(cornerRadius: PickerMetrics.rowRadius)
                .fill(Color(nsColor: selected ? palette.selection
                             : palette.text.withAlphaComponent(hovering ? 0.06 : 0))))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// A fixed column, not an NSTextField whose cell insets shift the glyphs upwards.
public struct PickerBadge: View {
    private let title: String
    private let width: CGFloat
    private let palette: PickerPalette
    private let emphasized: Bool
    @Environment(\.panelTextScale) private var scale

    /// `width` is at the standard text size, as `PickerMetrics.badgeWidth(for:)` returns it.
    public init(_ title: String, width: CGFloat, palette: PickerPalette, emphasized: Bool = true) {
        self.title = title
        self.width = width
        self.palette = palette
        self.emphasized = emphasized
    }

    public var body: some View {
        Text(title)
            .font(.system(size: 10 * scale, weight: .semibold, design: .monospaced))
            .lineLimit(1).truncationMode(.tail)
            .foregroundStyle(Color(nsColor: emphasized ? palette.badgeInk : palette.secondary))
            .frame(width: width * scale, height: PickerMetrics.badgeHeight * scale, alignment: .center)
            .background(Color(nsColor: emphasized ? palette.accent : palette.text.withAlphaComponent(0.07)),
                        in: RoundedRectangle(cornerRadius: 4))
            .help(title)
    }
}

public extension View {
    /// The picker surface of `PickerSurfaceView` (fill, accent rule, border), drawn with SwiftUI
    /// shapes. A layer-backed NSView under SwiftUI content made macOS map its GPU renderer, about
    /// 100 MB per app (BobukKit #4); AppKit panels keep `PickerSurfaceView`. Only the anti-aliased
    /// edge of the corners differs. Window shadows stay with the app.
    func pickerPanel(palette: PickerPalette) -> some View {
        background(PickerSurfaceShape(palette: palette))
            .clipShape(RoundedRectangle(cornerRadius: PickerMetrics.panelRadius))
    }
}

/// `PickerSurfaceView`'s drawing in SwiftUI. Public so apps can test that a picker has one.
public struct PickerSurfaceShape: View {
    let palette: PickerPalette

    public init(palette: PickerPalette) {
        self.palette = palette
    }

    public var body: some View {
        // Circular corners, as the NSBezierPath of `PickerSurfaceView`.
        let shape = RoundedRectangle(cornerRadius: PickerMetrics.panelRadius, style: .circular)
        ZStack(alignment: .top) {
            shape.fill(Color(nsColor: palette.surface))
            Rectangle().fill(Color(nsColor: palette.accent)).frame(height: PickerMetrics.accentHeight)
            shape.inset(by: PickerMetrics.borderWidth / 2)
                .stroke(Color(nsColor: palette.border), lineWidth: PickerMetrics.borderWidth)
        }
        // As `PickerSurfaceView.hitTest`: the surface never takes clicks meant for the content.
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
