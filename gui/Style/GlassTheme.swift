import SwiftUI
import AppKit

/// AppKit material host for macOS 13–15. macOS 26+ uses SwiftUI's `glassEffect` behind
/// `#available` instead, so the 13.0 deployment floor stays.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Retained for public source compatibility with earlier embeddings. The production Settings
/// page no longer uses this window-only treatment because it lives inside the popover.
struct WindowGlassBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(
            ZStack {
                VisualEffectView(material: .windowBackground)
                if colorScheme == .dark {
                    Color(red: 18.0 / 255, green: 18.0 / 255, blue: 24.0 / 255).opacity(0.72)
                }
            }
        )
    }
}

/// Settings row card — `ui/prototype.html`'s "Row:" comps: `rgba(255,255,255,0.05)` fill,
/// `rgba(255,255,255,0.08)` border, 10pt radius (dark only shown in the comp; light follows the
/// same white-alpha→black-alpha substitution the mounted-state dark/light pair already
/// establishes throughout the rest of the comp, not a new invented value).
struct GlassCard: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    /// Tahoe's rounder geometry on 26+; cards stay plain fills there (no glass stacked on glass).
    private var radius: CGFloat {
        if #available(macOS 26, *) { return 14 }
        return 10
    }

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
            )
    }
}

public extension View {
    /// Compatibility-only window treatment; ntfsmac itself no longer opens a Settings window.
    @available(*, deprecated, message: "Settings is now presented inside the popover")
    func windowGlassBackground() -> some View { modifier(WindowGlassBackground()) }
    /// One Settings row's card chrome.
    func glassCard() -> some View { modifier(GlassCard()) }
}
