import AppKit
import BobukCore
import SwiftUI
import Testing
@testable import BobukUI

struct PickerSelectionTests {
    @Test func clampsWithoutWrapping() {
        #expect(PickerSelection.move(0, by: -1, count: 3) == 0)
        #expect(PickerSelection.move(2, by: 1, count: 3) == 2)
        #expect(PickerSelection.move(1, by: -1, count: 3) == 0)
        #expect(PickerSelection.move(1, by: 1, count: 3) == 2)
        #expect(PickerSelection.move(0, by: 1, count: 0) == nil)
    }

    @Test func optionalSelectionReturnsToTypedInput() {
        #expect(PickerSelection.move(nil, by: -1, count: 2, allowsEmpty: true) == nil)
        #expect(PickerSelection.move(nil, by: 1, count: 2, allowsEmpty: true) == 0)
        #expect(PickerSelection.move(0, by: -1, count: 2, allowsEmpty: true) == nil)
        #expect(PickerSelection.move(1, by: 1, count: 2, allowsEmpty: true) == 1)
        #expect(PickerSelection.move(20, by: 0, count: 2) == 1)
    }

    @Test func extremeInputDoesNotOverflow() {
        #expect(PickerSelection.move(Int.max, by: Int.max, count: 3) == 2)
        #expect(PickerSelection.move(Int.min, by: Int.min, count: 3) == 0)
    }
}

@MainActor struct PickerGeometryTests {
    @Test func badgeColumnUsesOneMeasuredWidthAndCapsLongAliases() {
        #expect(PickerMetrics.badgeWidth(for: []) == 44)
        #expect(PickerMetrics.badgeWidth(for: ["HA", "NOCLAWS"]) >= 54)
        #expect(PickerMetrics.badgeWidth(for: [String(repeating: "W", count: 200)]) == 96)
    }

    @Test func footerWrapsWholeGroupsWithoutOverlap() {
        let frames = HintPacking.frames(sizes: [.init(width: 120, height: 12), .init(width: 100, height: 12),
                                               .init(width: 90, height: 24)], width: 240)
        #expect(frames[0].minY == frames[1].minY)
        #expect(frames[2].minY >= frames[0].maxY + PickerMetrics.footerLineSpacing)
        #expect(frames[0].maxX + PickerMetrics.footerSpacing <= frames[1].minX)
        #expect(frames.allSatisfy { $0.maxX <= 240 })
        #expect(HintPacking.frames(sizes: [], width: 0).isEmpty)
    }

    @Test func hostingSizesAgreeForDifferentBadgeLengths() {
        _ = NSApplication.shared
        let palette = PickerPalette(surface: .white, text: .black, secondary: .gray,
                                    accent: .blue, border: .gray, badgeInk: .white)
        let width = PickerMetrics.badgeWidth(for: ["HA", "NOCLAWS"])
        for text in ["HA", "NOCLAWS", String(repeating: "long", count: 20)] {
            let badge = NSHostingView(rootView: PickerBadge(text, width: width, palette: palette))
            #expect(abs(badge.fittingSize.width - width) < 0.01)
            #expect(abs(badge.fittingSize.height - PickerMetrics.badgeHeight) < 0.01)
        }
        let row = NSHostingView(rootView: PickerRow(selected: true, palette: palette) {
            Text("A row").frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: 300))
        #expect(abs(row.fittingSize.height - PickerMetrics.rowHeight) < 0.01)

        let footerWithSettings = NSHostingView(rootView: ShortcutFooter([.init("esc", "close")],
                                                                        palette: palette, onSettings: {}).frame(width: 300))
        #expect(footerWithSettings.fittingSize.height >= 22)
    }

    @Test func pickerPartsFollowThePanelTextScale() {
        _ = NSApplication.shared
        let palette = PickerPalette(surface: .white, text: .black, secondary: .gray,
                                    accent: .blue, border: .gray, badgeInk: .white)
        func size<V: View>(_ view: V, scale: CGFloat) -> CGSize {
            NSHostingView(rootView: view.environment(\.panelTextScale, scale)).fittingSize
        }
        let width = PickerMetrics.badgeWidth(for: ["HA"])
        let badge = PickerBadge("HA", width: width, palette: palette)
        #expect(abs(size(badge, scale: 1.5).width - width * 1.5) < 0.01)
        #expect(abs(size(badge, scale: 1.5).height - PickerMetrics.badgeHeight * 1.5) < 0.01)
        let row = PickerRow(selected: false, palette: palette) { Text("A row") }.frame(width: 300)
        #expect(abs(size(row, scale: 2).height - PickerMetrics.rowHeight * 2) < 0.01)
        let search = PickerSearchField(text: .constant(""), placeholder: "Search", accessibilityLabel: "Search", palette: palette)
            .frame(width: 300)
        #expect(abs(size(search, scale: 1.5).height - PickerMetrics.searchFieldHeight * 1.5) < 0.01)
        // Text grows with the scale; 1 keeps the standard sizes.
        for view in [AnyView(ShortcutFooter([.init("esc", "close")], palette: palette)), AnyView(MonoLabel("Ting")),
                     AnyView(Text("Ting").scaledFont(size: 12)),
                     AnyView(GlyphButton(.settings, label: "Settings", palette: palette) {}),
                     AnyView(Button("Allow") {}.buttonStyle(QuietButtonStyle(palette: palette)))] {
            let standard = size(view, scale: 1), large = size(view, scale: 2)
            #expect(large.width > standard.width * 1.8 && large.height > standard.height * 1.6)
        }
        #expect(size(Text("Ting").scaledFont(size: 12), scale: 1) == size(Text("Ting").font(.system(size: 12)), scale: 1))
    }

    /// The SwiftUI surface of `pickerPanel` looks like the NSView one it replaced: only the
    /// anti-aliased edge of the rounded corners may differ (BobukKit #4).
    @Test func swiftUISurfaceMatchesTheAppKitSurface() throws {
        _ = NSApplication.shared
        let size = NSSize(width: 340, height: 220)
        func render(_ view: some View, _ appearance: NSAppearance?) throws -> NSBitmapImageRep {
            let hosting = NSHostingView(rootView: view)
            hosting.appearance = appearance
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            return rep
        }
        for dark in [true, false] {
            let palette = ThemePaletteConfig(preset: .amber).tokens(dark: dark).pickerPalette()
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let content = Color.clear.frame(width: size.width, height: size.height)
            // What `pickerPanel` did before.
            let old = try render(content.background(OldPickerSurface(palette: palette))
                .clipShape(RoundedRectangle(cornerRadius: PickerMetrics.panelRadius)), appearance)
            let new = try render(content.pickerPanel(palette: palette), appearance)
            #expect(new.pixelsWide == old.pixelsWide && new.pixelsHigh == old.pixelsHigh)

            var differing = 0
            let corner = Int(PickerMetrics.panelRadius * 1.6)
            for y in 0..<old.pixelsHigh {
                for x in 0..<old.pixelsWide {
                    guard let a = old.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          let b = new.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let delta = max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                                    abs(a.blueComponent - b.blueComponent), abs(a.alphaComponent - b.alphaComponent))
                    guard delta > 0.02 else { continue }
                    differing += 1
                    let nearX = x < corner || x >= old.pixelsWide - corner
                    let nearY = y < corner || y >= old.pixelsHigh - corner
                    #expect(nearX && nearY, "\(dark ? "dark" : "light"): pixel \(x),\(y) differs away from the corners")
                }
            }
            #expect(differing < 200, "\(differing) pixels differ")
        }
    }

    @Test func pickerSurfaceSkipsRedrawWhenPaletteIsUnchanged() throws {
        _ = NSApplication.shared
        let config = ThemePaletteConfig(preset: .amber)
        let paletteA = config.tokens(dark: true).pickerPalette()
        let paletteB = config.tokens(dark: true).pickerPalette()
        let paletteC = config.tokens(dark: false).pickerPalette()
        #expect(paletteA == paletteB)
        #expect(paletteA != paletteC)
        let surface = PickerSurfaceView(palette: paletteA)
        surface.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let layer = try #require(surface.layer)
        layer.displayIfNeeded()
        #expect(!layer.needsDisplay())
        surface.palette = paletteB
        #expect(!layer.needsDisplay())
        surface.accentProgress = nil
        #expect(!layer.needsDisplay())
        surface.palette = paletteC
        #expect(layer.needsDisplay())
    }
}

struct FuzzyHighlightTests {
    @Test func marksMatchedCharactersInRuns() {
        let text = AttributedString.highlighting("1Password", query: "1pwd", color: .orange)
        let runs = text.runs.map { (String(text[$0.range].characters), $0.inlinePresentationIntent == .stronglyEmphasized) }
        #expect(runs.map(\.0) == ["1P", "ass", "w", "or", "d"])
        #expect(runs.map(\.1) == [true, false, true, false, true])
        #expect(text.runs.first?.foregroundColor == .orange)
    }

    @Test func preparedQueryMatchesStringOverloadAndHandlesEmptyQuery() {
        let prepared = FuzzyQuery("1pwd")
        #expect(AttributedString.highlighting("1Password", query: prepared, color: .orange)
                == AttributedString.highlighting("1Password", query: "1pwd", color: .orange))
        let plain = AttributedString.highlighting("Safari", query: FuzzyQuery(""), color: .orange)
        #expect(plain == AttributedString("Safari"))
    }

    @Test func fallbackMatchIsHighlighted() {
        let text = AttributedString.highlighting("1Password", query: "1pv")
        #expect(text.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    }

    @Test func plainWithoutMatch() {
        let text = AttributedString.highlighting("Safari", query: "xyz")
        #expect(text.runs.count == 1)
        #expect(String(text.characters) == "Safari")
    }
}

/// `pickerPanel`'s surface before BobukKit 0.14: the AppKit view under the SwiftUI content.
private struct OldPickerSurface: NSViewRepresentable {
    let palette: PickerPalette
    func makeNSView(context: Context) -> PickerSurfaceView { PickerSurfaceView(palette: palette) }
    func updateNSView(_ nsView: PickerSurfaceView, context: Context) { nsView.palette = palette }
}
