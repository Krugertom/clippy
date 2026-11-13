import AppKit
import SwiftUI

/// Borderless, non-activating panel that can still become key (so search typing works
/// without stealing focus from the frontmost app).
final class ClippyPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onArrow: ((Int) -> Void)?
    var onReturn: (() -> Void)?
    var onType: ((String) -> Void)?
    var onDelete: (() -> Void)?
    var onCopyKey: (() -> Void)?
    var onCutKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        let editingText = firstResponder is NSTextView
        switch event.keyCode {
        case 123 where !editingText: onArrow?(-1)   // left
        case 124 where !editingText: onArrow?(1)    // right
        case 36 where !editingText: onReturn?()     // return
        case 53: onEscape?()                        // esc (safety net)
        case 51 where !editingText && event.modifierFlags.contains(.command):
            onDelete?()                             // ⌘⌫ deletes selected clip
        case 8 where !editingText && event.modifierFlags.contains(.command):
            onCopyKey?()                            // ⌘C copies selected (like ↩)
        case 7 where !editingText && event.modifierFlags.contains(.command):
            onCutKey?()                             // ⌘X copies + deletes
        default:
            if !editingText,
               let chars = event.characters, !chars.isEmpty,
               let scalar = chars.unicodeScalars.first,
               !CharacterSet.controlCharacters.contains(scalar),
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                onType?(chars)                      // type anywhere to search
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

@MainActor
final class PanelController {
    /// The window, glass and SwiftUI tree are built on first use and torn down
    /// again once the bar has sat closed for a while — a Clippy that is only
    /// watching the clipboard owns no UI at all.
    private var loadedPanel: ClippyPanel?
    private var panel: ClippyPanel { loadedPanel ?? buildPanel() }
    private let model: AppModel
    private(set) var isVisible = false
    private var clickOutsideMonitor: Any?
    private var appearanceObservation: NSKeyValueObservation?

    private static let idleUnloadDelay: TimeInterval = 90
    private static let barHeight: CGFloat = 300
    private static let margin: CGFloat = 10

    init(model: AppModel) {
        self.model = model
        model.isDarkMode = NSApp.effectiveAppearance.isDark
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak model] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let dark = NSApp.effectiveAppearance.isDark
                    if model?.isDarkMode != dark { model?.isDarkMode = dark }
                }
            }
        }
        model.panelController = self
    }

    private func buildPanel() -> ClippyPanel {
        let panel = ClippyPanel(contentRect: .zero,
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered,
                                defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // No window shadow: it traces the square window frame and shows up as a
        // ghost border around the glass's rounded corners.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        // No pinned appearance: glass + content follow the system light/dark mode.

        let glass = NSGlassEffectView()
        glass.cornerRadius = 30
        glass.style = .regular
        let hosting = NSHostingView(rootView: BarView().environmentObject(model))
        // Never let SwiftUI content size drive the window — oversized overlays
        // must clip inside the bar, not grow the panel off-screen.
        hosting.sizingOptions = []
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = 30
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
        glass.contentView = hosting
        panel.contentView = glass
        hostingView = hosting

        let model = self.model
        panel.onEscape = { [weak model] in model?.handleEscape() }
        panel.onArrow = { [weak model] delta in model?.moveSelection(by: delta) }
        panel.onReturn = { [weak model] in model?.copySelected() }
        if !CommandLine.arguments.contains("--snapshot") {
            panel.onType = { [weak model] chars in
                model?.searchActive = true
                model?.searchText += chars
            }
        }
        panel.onDelete = { [weak model] in model?.deleteSelected() }
        panel.onCopyKey = { [weak model] in model?.copySelected() }
        panel.onCutKey = { [weak model] in model?.cutSelected() }
        loadedPanel = panel
        return panel
    }

    private(set) var hostingView: NSView?

    /// Releases the window, the glass and the whole SwiftUI tree. Only ever
    /// called while the bar is hidden; the next show() rebuilds it.
    func unloadContent() {
        guard !isVisible, let panel = loadedPanel else { return }
        loadedPanel = nil
        hostingView = nil
        pendingHideCompletions = []
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    var isContentLoaded: Bool { loadedPanel != nil }

    func flushDisplay() {
        panel.displayIfNeeded()
        CATransaction.flush()
    }

    var snapshotView: NSView? { hostingView }
    /// True while the window is actually ordered in (used by self-tests).
    var windowIsOnScreen: Bool { loadedPanel?.isVisible ?? false }

    /// Incremented on every show/hide so a stale animation completion can
    /// never order out a panel that has since been re-opened.
    private var transition = 0
    private var cacheTrim: DispatchWorkItem?
    private var pendingHideCompletions: [() -> Void] = []

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let screen else { return }
        let vf = screen.visibleFrame
        let width = vf.width - Self.margin * 2
        let frame = NSRect(x: vf.minX + Self.margin,
                           y: vf.minY + Self.margin,
                           width: width,
                           height: Self.barHeight)
        transition += 1
        cacheTrim?.cancel()
        pendingHideCompletions = []
        isVisible = true
        let panel = self.panel   // builds the UI on first use / after an idle unload
        model.panelWillShow()
        installClickOutsideMonitor()
        var slide = frame
        slide.origin.y -= 18
        panel.alphaValue = 0
        panel.setFrame(slide, display: true)
        if CommandLine.arguments.contains("--snapshot") || CommandLine.arguments.contains("--selftest") {
            panel.orderFrontRegardless()   // don't steal keystrokes during dev captures
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// Hides the bar. `completion` runs once the panel is off screen and the
    /// previously focused app owns the keyboard again.
    func hide(completion: (() -> Void)? = nil) {
        guard isVisible else {
            // Already dismissed (e.g. Esc during the "Copied" flash). If that
            // fade is still running the panel is still key — wait for it.
            if let completion {
                if loadedPanel?.isVisible == true { pendingHideCompletions.append(completion) } else { completion() }
            }
            return
        }
        isVisible = false
        transition += 1
        let token = transition
        removeClickOutsideMonitor()
        model.panelDidHide()
        let panel = self.panel
        var slide = panel.frame
        slide.origin.y -= 14
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.11
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(slide, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Re-opened mid-fade? Then this hide never finished: leave the
                // panel alone and skip the follow-up (it would paste into Clippy).
                guard self.transition == token else { return }
                self.loadedPanel?.orderOut(nil)
                completion?()
                let pending = self.pendingHideCompletions
                self.pendingHideCompletions = []
                pending.forEach { $0() }
            }
        })
        // UI memory is only useful while the bar is in use; once it has clearly
        // been put away, release decoded thumbnails and the view tree.
        let trim = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isVisible else { return }
                ThumbnailCache.removeAll()
                self.unloadContent()
            }
        }
        cacheTrim = trim
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleUnloadDelay, execute: trim)
    }

    /// Dismiss when the user clicks anywhere outside the bar (other apps, desktop, menu bar).
    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isVisible else { return }
                    if let frame = self.loadedPanel?.frame, !frame.contains(NSEvent.mouseLocation) {
                        self.hide()
                    }
                }
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }
}
