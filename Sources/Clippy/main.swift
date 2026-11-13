import AppKit
import SwiftUI
import ServiceManagement
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel!
    var panelController: PanelController!
    var statusItem: NSStatusItem!
    private var showItem: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var pauseObservation: AnyCancellable?
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UserDefaults.standard.set(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, forKey: "lastLaunchedBuild")
        // Two instances would fight over the same history file and hotkey.
        if ProcessInfo.processInfo.environment["CLIPPY_DATA_DIR"] == nil,
           let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            // Launching Clippy while it is already running just opens the bar
            // (`Clippy --toggle` toggles it — handy for scripts and launchers).
            let name = CommandLine.arguments.contains("--toggle") ? Self.toggleNote : Self.showNote
            DistributedNotificationCenter.default().postNotificationName(
                name, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        let savedMode = AppModel.AppearanceMode(
            rawValue: UserDefaults.standard.string(forKey: "appearanceMode") ?? "") ?? .system
        AppModel.applyAppearance(savedMode)
        if CommandLine.arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        try? FileManager.default.removeItem(at: AppModel.dragTempDir)
        let selfTest = CommandLine.arguments.contains("--selftest")
        model = AppModel(pasteboard: selfTest ? SelfTest.pasteboard : .general)
        panelController = PanelController(model: model)
        if selfTest {
            SelfTest.run(model: model, panel: panelController)
            return
        }

        // First run from /Applications: enable start-at-login (toggle in settings).
        if Bundle.main.bundlePath.hasPrefix("/Applications"),
           !UserDefaults.standard.bool(forKey: "didAutoRegisterLogin") {
            UserDefaults.standard.set(true, forKey: "didAutoRegisterLogin")
            try? SMAppService.mainApp.register()
        }

        // `pkill Clippy` (build.sh) sends SIGTERM, which would otherwise skip
        // applicationWillTerminate and drop the last debounced save.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSource = source

        model.refreshPastePermission()
        let remote = DistributedNotificationCenter.default()
        remote.addObserver(self, selector: #selector(remoteShow), name: Self.showNote, object: nil)
        remote.addObserver(self, selector: #selector(togglePanel), name: Self.toggleNote, object: nil)
        // Verification only (never active in a normal launch): lets a test
        // harness ask this exact binary to do a real copy → paste of the newest clip.
        if CommandLine.arguments.contains("--test-hooks") {
            remote.addObserver(self, selector: #selector(testPasteNewest),
                               name: .init("com.tomkruger.clippy.test.pasteNewest"), object: nil)
        }

        registerHotKey(model.hotKeyPreset)
        model.onHotKeyChange = { [weak self] preset in self?.registerHotKey(preset) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Clippy")
        }
        let menu = NSMenu()
        showItem = NSMenuItem(title: "Show Clippy", action: #selector(togglePanel), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        pauseItem = NSMenuItem(title: "Pause Capturing", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Clippy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        statusItem.menu = menu
        updateShortcutDisplay(model.hotKeyPreset)
        pauseObservation = model.$capturePaused.sink { [weak self] paused in
            self?.pauseItem.title = paused ? "Resume Capturing" : "Pause Capturing"
            self?.statusItem.button?.appearsDisabled = paused
        }

        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"),
           CommandLine.arguments.count > idx + 1 {
            let path = CommandLine.arguments[idx + 1]
            Snapshot.seed(model.store)
            panelController.show()
            if CommandLine.arguments.contains("--settings") { model.showSettings = true }
            if CommandLine.arguments.contains("--multiselect") {
                model.multiSelection = model.store.clips.prefix(3).map(\.id)
            }
            if CommandLine.arguments.contains("--tagcreator") { model.showTagCreator = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if let view = self?.panelController.snapshotView {
                    Snapshot.capture(panelView: view, to: path)
                }
                NSApp.terminate(nil)
            }
        }

        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.panelController.show()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.store.flush()   // don't lose the last debounced save
    }

    private func registerHotKey(_ preset: HotKeyPreset) {
        let toggle: () -> Void = { [weak self] in self?.panelController.toggle() }
        var active = preset
        if !HotKeyCenter.shared.register(preset, handler: toggle), preset != HotKeyPreset.all[0] {
            // The system refused this combination (another app owns it) — never
            // leave Clippy without a shortcut: fall back to the default.
            active = HotKeyPreset.all[0]
            UserDefaults.standard.set(active.id, forKey: "hotKeyPreset")
            HotKeyCenter.shared.register(active, handler: toggle)
        }
        updateShortcutDisplay(active)
    }

    private func updateShortcutDisplay(_ preset: HotKeyPreset) {
        showItem?.keyEquivalent = preset.menuKey
        showItem?.keyEquivalentModifierMask = preset.menuModifiers
    }

    static let showNote = Notification.Name("com.tomkruger.clippy.show")
    static let toggleNote = Notification.Name("com.tomkruger.clippy.toggle")

    @objc func testPasteNewest() {
        if let clip = model.store.clips.first { model.copyToPasteboard(clip) }
    }

    @objc func remoteShow() {
        if !panelController.isVisible { panelController.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        remoteShow()
        return false
    }

    @objc func togglePanel() {
        panelController.toggle()
    }

    @objc func togglePause() {
        model.capturePaused.toggle()
    }
}

let delegate = MainActor.assumeIsolated { AppDelegate() }
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.delegate = delegate
    app.run()
}
