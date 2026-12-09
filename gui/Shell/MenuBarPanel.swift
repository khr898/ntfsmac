import AppKit
import Combine
import SwiftUI

// ntfsmac's own menu-bar shell: an NSStatusItem and a borderless panel that hangs below it.
// SwiftUI's MenuBarExtra(.window) gave us a window we could not shape or size: it kept a fixed
// corner radius, resized over several layout passes, and did not shrink when a page got shorter,
// which left the old frame floating behind the new page. Owning the panel lets every page share
// one width, the window follow its content's height exactly, and the corners be continuous
// ("squircle") at the system's radius, on macOS 13 through 26+.

public enum PanelMetrics {
    /// Every page of the panel is exactly this wide.
    public static let width: CGFloat = 320

    /// Continuous corner radius of the panel: Tahoe's rounder panels on 26+, menu-like before.
    public static var cornerRadius: CGFloat {
        if #available(macOS 26, *) { return 18 }
        return 12
    }
}

/// The window's own background: the rounded system material, with the page inside it. Being the
/// window's content (not a SwiftUI background inside a square window) is what makes the corners,
/// the translucency and the shadow all follow the rounded edge.
@MainActor
public enum PanelBackground {
    public static func make(around page: NSView) -> NSView {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = PanelMetrics.cornerRadius
            glass.tintColor = legibilityTint
            glass.contentView = page
            return clippedToRoundedCorners(glass)
        }
        return makeVisualEffect(around: page)
    }

    /// The glass looks rounded but fills its square bounds, and the window server shapes a
    /// borderless window's shadow from what the window draws: a square shadow showed at the
    /// corners. Clipping the window's content to the same rounded shape leaves the corners empty.
    private static func clippedToRoundedCorners(_ view: NSView) -> NSView {
        let clip = NSView()
        clip.wantsLayer = true
        clip.layer?.cornerRadius = PanelMetrics.cornerRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        view.frame = clip.bounds
        view.autoresizingMask = [.width, .height]
        clip.addSubview(view)
        return clip
    }

    /// A wash under the content that follows light/dark mode, so text keeps its contrast whatever
    /// wallpaper or window is behind the clear glass.
    static let legibilityTint = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.08, alpha: 0.45)
            : NSColor(white: 1.0, alpha: 0.5)
    }

    /// macOS 13–15: the popover material, cut to continuous rounded corners by a stretchable mask.
    public static func makeVisualEffect(around page: NSView) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = roundedMask(radius: PanelMetrics.cornerRadius)
        page.frame = effect.bounds
        page.autoresizingMask = [.width, .height]
        effect.addSubview(page)
        return effect
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            let path = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
            let context = NSGraphicsContext.current!.cgContext
            context.addPath(path)
            context.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Where the panel goes. Pure, so placement is unit-tested without a screen.
public enum PanelGeometry {
    /// Space between the menu bar item and the panel's top edge.
    public static let gap: CGFloat = 6
    /// The panel never comes closer than this to a screen edge.
    public static let screenMargin: CGFloat = 8

    /// Hangs `contentSize` just below `item` (screen coordinates), centred on it, kept on screen.
    public static func frame(contentSize: CGSize, below item: CGRect, visibleFrame: CGRect) -> CGRect {
        let top = min(item.minY, visibleFrame.maxY) - gap
        let height = min(contentSize.height, top - (visibleFrame.minY + screenMargin))
        var x = item.midX - contentSize.width / 2
        x = min(x, visibleFrame.maxX - screenMargin - contentSize.width)
        x = max(x, visibleFrame.minX + screenMargin)
        return CGRect(x: x, y: top - height, width: contentSize.width, height: height)
    }

    /// The same panel at a new content size, its top edge staying put.
    public static func resized(_ current: CGRect, to size: CGSize, visibleFrame: CGRect) -> CGRect {
        let height = min(size.height, current.maxY - (visibleFrame.minY + screenMargin))
        return CGRect(x: current.minX, y: current.maxY - height, width: size.width, height: height)
    }
}

/// Whether the panel is on screen. Views use it where MenuBarExtra used appear/disappear.
@MainActor
public final class PanelPresence: ObservableObject {
    @Published public internal(set) var isOpen: Bool

    public init(isOpen: Bool = false) {
        self.isOpen = isOpen
    }
}

/// Borderless and non-activating, like a menu: it takes keyboard focus (text fields, Escape)
/// without pulling ntfsmac in front of the app the user is working in.
final class MenuBarPanel: NSPanel {
    var onEscape: (() -> Void)?

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Reports every change of the SwiftUI content's natural size, coalesced to one per run loop.
final class PanelHostingView: NSHostingView<AnyView> {
    var onContentSizeChange: ((CGSize) -> Void)?
    private var sizeChangePending = false

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = [.intrinsicContentSize]
        // A click makes the page the first responder; its focus ring would be a square frame at
        // the window's edge, outside the rounded glass. The controls inside keep their own focus.
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        guard !sizeChangePending else { return }
        sizeChangePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            sizeChangePending = false
            onContentSizeChange?(fittingSize)
        }
    }
}

@MainActor
public final class MenuBarPanelController: NSObject {
    public let presence: PanelPresence
    private let statusItem: NSStatusItem
    private let panel = MenuBarPanel()
    private let hostingView: PanelHostingView
    private var outsideClickMonitor: Any?
    private var iconSubscription: AnyCancellable?
    private var pulseTimer: Timer?

    /// `content` is the whole panel page, background included. `iconState` drives the menu-bar
    /// glyph (template when idle, the status colour otherwise, pulsing while busy).
    public init<Content: View>(
        presence: PanelPresence,
        iconState: AnyPublisher<MountState, Never>,
        @ViewBuilder content: () -> Content
    ) {
        self.presence = presence
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        hostingView = PanelHostingView(rootView: AnyView(content()))
        super.init()

        panel.contentView = PanelBackground.make(around: hostingView)
        panel.onEscape = { [weak self] in self?.close() }
        hostingView.onContentSizeChange = { [weak self] size in self?.contentSizeChanged(size) }

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.setAccessibilityLabel("ntfsmac")
        }
        iconSubscription = iconState
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.applyIcon(state) }
    }

    @objc private func togglePanel() {
        panel.isVisible ? close() : open()
    }

    public func open() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let itemFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visibleFrame = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? itemFrame
        hostingView.layoutSubtreeIfNeeded()
        panel.setFrame(
            PanelGeometry.frame(contentSize: hostingView.fittingSize, below: itemFrame, visibleFrame: visibleFrame),
            display: true
        )
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        // Shown while still transparent, the shadow has nothing to take its shape from yet.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            Task { @MainActor in self?.panel.invalidateShadow() }
        })
        button.highlight(true)
        presence.isOpen = true

        // Like a menu: a click anywhere outside ntfsmac closes it.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
    }

    public func close() {
        guard panel.isVisible else { return }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        statusItem.button?.highlight(false)
        presence.isOpen = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.1
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.presence.isOpen else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    private func contentSizeChanged(_ size: CGSize) {
        guard panel.isVisible, size.height > 0 else { return }
        let visibleFrame = panel.screen?.visibleFrame ?? panel.frame
        let frame = PanelGeometry.resized(panel.frame, to: size, visibleFrame: visibleFrame)
        guard frame != panel.frame else { return }
        // Glide to the new page's height, top edge fixed, in step with the page's own animation.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor in self?.panel.invalidateShadow() }
        })
    }

    private func applyIcon(_ state: MountState) {
        guard let button = statusItem.button else { return }
        let style = StatusIcon.style(for: state)
        button.image = StatusIconView.renderedGlyph(for: style)
        pulseTimer?.invalidate()
        pulseTimer = nil
        button.alphaValue = 1
        guard style.isPulsing else { return }
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak button] _ in
            Task { @MainActor in
                guard let button else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.8
                    button.animator().alphaValue = button.alphaValue < 1 ? 1 : 0.4
                }
            }
        }
    }
}
