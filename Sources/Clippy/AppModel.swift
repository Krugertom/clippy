import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    let store: ClipStore
    var monitor: ClipboardMonitor!
    weak var panelController: PanelController?

    @Published var searchText = ""
    @Published var searchActive = false
    @Published var selectedTagID: UUID?
    @Published var selectedIndex = 0
    @Published var showSettings = false
    @Published var showTagCreator = false
    @Published var copiedClipID: UUID?
    @Published var multiSelection: [UUID] = []   // ordered by selection
    @Published var multiFlash = false
    /// True when paste-on-click is on but macOS hasn't granted Accessibility.
    @Published var pasteNeedsPermission = false
    @Published var capturePaused = false {
        didSet { monitor.isPaused = capturePaused }
    }
    /// Mirrors the system appearance. Injected into SwiftUI explicitly because
    /// NSGlassEffectView's content view doesn't propagate colorScheme reliably.
    @Published var isDarkMode = true
    /// Incremented on every open; cards use it to refresh relative timestamps.
    @Published private(set) var openTick = 0

    private var cancellables: Set<AnyCancellable> = []
    private var trustTimer: Timer?

    /// How long the "Copied" confirmation shows before the bar gets out of the way.
    private static let copyFlash: TimeInterval = 0.16

    init(pasteboard: NSPasteboard = .general) {
        store = ClipStore()
        monitor = ClipboardMonitor(store: store, pasteboard: pasteboard)
        // Only re-render while the bar is visible; background captures shouldn't
        // cost any UI work. panelWillShow() publishes on open, so the view
        // catches up with everything captured while hidden.
        store.objectWillChange.sink { [weak self] _ in
            guard let self, self.panelController?.isVisible ?? true else { return }
            self.objectWillChange.send()
        }.store(in: &cancellables)
    }

    // MARK: - Filtering

    private struct FilterKey: Equatable {
        var revision: Int
        var query: String
        var tagID: UUID?
    }
    private var filterKey: FilterKey?
    private var filterResult: [Clip] = []

    /// Clips matching the current tag + search. Memoized: many callers ask for
    /// this per render/keypress, the filter itself runs once per actual change.
    var filteredClips: [Clip] {
        let key = FilterKey(revision: store.revision,
                            query: searchText.trimmingCharacters(in: .whitespaces),
                            tagID: selectedTagID)
        if key == filterKey { return filterResult }
        var result = store.clips
        if let tagID = key.tagID {
            result = result.filter { $0.tagIDs.contains(tagID) }
        }
        if !key.query.isEmpty {
            // Every word must match somewhere in the clip.
            let terms = key.query.split(separator: " ").map { SearchTerm(String($0)) }
            result = result.filter { clip in
                terms.allSatisfy { term in
                    (clip.text.map(term.matches) ?? false)
                        || (clip.appName.map(term.matches) ?? false)
                        || term.matches(clip.kind.title)
                }
            }
        }
        filterKey = key
        filterResult = result
        return result
    }

    // MARK: - Actions

    /// Puts a clip's payload on the pasteboard. The payload is resolved *before*
    /// the pasteboard is cleared, so a clip whose file has gone missing can
    /// never wipe what the user currently has copied. Returns false if nothing
    /// was written.
    private func write(_ clip: Clip, to pb: NSPasteboard) -> Bool {
        switch clip.kind {
        case .text, .link:
            let text = store.fullText(of: clip)
            guard !text.isEmpty else { return false }
            pb.clearContents()
            return pb.setString(text, forType: .string)
        case .image:
            guard let file = clip.imageFile,
                  let data = try? Data(contentsOf: store.imagesURL.appendingPathComponent(file),
                                       options: .mappedIfSafe), !data.isEmpty else { return false }
            pb.clearContents()
            return pb.setData(data, forType: .png)
        case .file:
            let urls = (clip.filePaths ?? []).map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return false }
            pb.clearContents()
            return pb.writeObjects(urls)
        }
    }

    /// Copy → brief confirmation → hide → paste into the app the user was in.
    /// `keepInHistory: false` is used by cut, so the clip doesn't bump back in.
    /// Returns false (and does nothing else) if the clip could not be copied.
    @discardableResult
    func copyToPasteboard(_ clip: Clip, keepInHistory: Bool = true) -> Bool {
        // A copy→hide→paste cycle is already in flight (e.g. double-click) — don't start a second.
        guard copiedClipID == nil, !multiFlash else { return false }
        guard write(clip, to: monitor.pasteboard) else {
            NSSound.beep()   // payload is gone; the clipboard is left untouched
            return false
        }
        monitor.noteOwnWrite(clipID: keepInHistory ? clip.id : nil)
        copiedClipID = clip.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyFlash) { [weak self] in
            self?.copiedClipID = nil
            self?.hideThenPaste()
        }
        return true
    }

    /// Removes a clip everywhere, including from a pending multi-selection.
    func deleteClip(_ clip: Clip) {
        store.delete(clip)
        multiSelection.removeAll { $0 == clip.id }
    }

    private func hideThenPaste() {
        guard let panelController else { return }
        let shouldPaste = pasteOnClick
        panelController.hide {
            guard shouldPaste else { return }
            // The panel never activated Clippy, so the user's app still has
            // focus; one runloop beat lets its window become key again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                Paster.pasteToFrontmostApp()
            }
        }
    }

    // MARK: - Appearance override

    enum AppearanceMode: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }
    }

    var appearanceMode: AppearanceMode {
        get { AppearanceMode(rawValue: UserDefaults.standard.string(forKey: "appearanceMode") ?? "") ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "appearanceMode")
            Self.applyAppearance(newValue)
        }
    }

    /// Sets the app-wide appearance; the effectiveAppearance KVO then updates
    /// isDarkMode and every dynamic color follows.
    static func applyAppearance(_ mode: AppearanceMode) {
        switch mode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Paste into whichever app has focus after copying a clip.
    var pasteOnClick: Bool {
        get { UserDefaults.standard.object(forKey: "pasteOnClick") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "pasteOnClick")
            refreshPastePermission()
        }
    }

    // MARK: - Accessibility permission

    /// Re-reads the Accessibility grant. While it is missing and the bar is
    /// open, keeps checking once a second so the pill disappears the moment the
    /// user flips the switch in System Settings. No polling otherwise.
    func refreshPastePermission() {
        let trusted = Paster.isTrusted
        // Recorded so `defaults read com.tomkruger.clippy accessibilityGranted`
        // can confirm from outside that a rebuild kept the permission.
        if UserDefaults.standard.object(forKey: "accessibilityGranted") as? Bool != trusted {
            UserDefaults.standard.set(trusted, forKey: "accessibilityGranted")
        }
        let needs = pasteOnClick && !trusted
        if needs != pasteNeedsPermission { pasteNeedsPermission = needs }
        let shouldPoll = needs && (panelController?.isVisible ?? false)
        if shouldPoll, trustTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPastePermission() }
            }
            RunLoop.main.add(timer, forMode: .common)
            trustTimer = timer
        } else if !shouldPoll, let timer = trustTimer {
            timer.invalidate()
            trustTimer = nil
        }
    }

    func requestPastePermission() {
        Paster.requestAccess()
        panelController?.hide()
    }

    // MARK: - Global shortcut

    var hotKeyPreset: HotKeyPreset {
        get { HotKeyPreset.saved }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue.id, forKey: "hotKeyPreset")
            onHotKeyChange?(newValue)
        }
    }
    var onHotKeyChange: ((HotKeyPreset) -> Void)?

    func toggleMultiSelect(_ clip: Clip) {
        if let idx = multiSelection.firstIndex(of: clip.id) {
            multiSelection.remove(at: idx)
        } else {
            multiSelection.append(clip.id)
        }
    }

    /// Combines every multi-selected clip into a single pasteboard write.
    /// Memory-safe: image payloads are size-checked before loading, read one at a
    /// time inside autoreleasepool, memory-mapped, and capped at 150 MB total.
    /// Returns the ids of the clips whose content actually made it onto the
    /// pasteboard (a mixed selection carries text only, so its images do not).
    @discardableResult
    func copyMultiSelection(keepInHistory: Bool = true) -> Set<UUID> {
        guard !multiFlash, copiedClipID == nil else { return [] }
        let selected = multiSelection.compactMap { store.clip(withID: $0) }
        guard !selected.isEmpty else {
            multiSelection = []
            return []
        }
        let pb = monitor.pasteboard
        var written = Set<UUID>()
        var isNewContent = selected.count > 1

        if selected.allSatisfy({ $0.kind == .file }) {
            // All files → one multi-file paste (Finder pastes them all at once).
            let urls = selected.flatMap { $0.filePaths ?? [] }.map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return [] }
            pb.clearContents()
            if pb.writeObjects(urls) { written = Set(selected.map(\.id)) }
        } else if selected.allSatisfy({ $0.kind == .image }) {
            // All images → one pasteboard item per image, within a hard byte budget.
            let maxTotalBytes = 150 * 1024 * 1024
            var budget = maxTotalBytes
            var items: [NSPasteboardItem] = []
            var loaded: [UUID] = []
            for clip in selected {
                autoreleasepool {
                    guard let file = clip.imageFile else { return }
                    let url = store.imagesURL.appendingPathComponent(file)
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
                    guard let size, size <= budget else { return }
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
                    let item = NSPasteboardItem()
                    item.setData(data, forType: .png)
                    items.append(item)
                    loaded.append(clip.id)
                    budget -= size
                }
            }
            guard !items.isEmpty else {
                NSSound.beep()
                return []
            }
            pb.clearContents()
            if pb.writeObjects(items) { written = Set(loaded) }
            // The monitor only reads the first image of a multi-item pasteboard
            // and would re-file it as a "new" clip; these are all known already.
            isNewContent = false
        } else {
            // Mixed / textual → join text, links and file paths in selection order.
            var parts: [String] = []
            var textual: [UUID] = []
            for clip in selected {
                switch clip.kind {
                case .text, .link: parts.append(store.fullText(of: clip))
                case .file: parts.append((clip.filePaths ?? []).joined(separator: "\n"))
                case .image: continue
                }
                textual.append(clip.id)
            }
            guard !parts.isEmpty else { return [] }
            pb.clearContents()
            if pb.setString(parts.joined(separator: "\n"), forType: .string) { written = Set(textual) }
        }
        guard !written.isEmpty else { return [] }
        // A single clip is just that clip again (bump it); a combination of
        // texts/files is new content and is captured as its own history entry.
        if !isNewContent || !keepInHistory {
            monitor.noteOwnWrite(clipID: keepInHistory && selected.count == 1 ? selected[0].id : nil)
        }

        multiFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyFlash) { [weak self] in
            self?.multiFlash = false
            self?.multiSelection = []
            self?.hideThenPaste()
        }
        return written
    }

    // MARK: - Drag out

    private static let dragNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    static let dragTempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ClippyDrag", isDirectory: true)

    /// Item provider for dragging a card into another app. If the card is part
    /// of a multi-selection, the drag carries the combined content.
    func dragProvider(for clip: Clip) -> NSItemProvider {
        if multiSelection.count > 1, multiSelection.contains(clip.id) {
            let clips = multiSelection.compactMap { store.clip(withID: $0) }
            let parts = clips.compactMap { c -> String? in
                switch c.kind {
                case .text, .link: return store.fullText(of: c)
                case .file: return c.filePaths?.joined(separator: "\n")
                case .image: return nil
                }
            }
            if !parts.isEmpty {
                return NSItemProvider(object: parts.joined(separator: "\n") as NSString)
            }
            // All-image selections fall through and drag the grabbed card's image.
        }
        switch clip.kind {
        case .text:
            return NSItemProvider(object: store.fullText(of: clip) as NSString)
        case .link:
            if let url = URL(string: clip.text ?? "") {
                let provider = NSItemProvider(object: url as NSURL)
                provider.registerObject((clip.text ?? "") as NSString, visibility: .all)
                return provider
            }
            return NSItemProvider(object: (clip.text ?? "") as NSString)
        case .image:
            guard let file = clip.imageFile else { return NSItemProvider() }
            let source = store.imagesURL.appendingPathComponent(file)
            // Clone to a nicely named temp file so drops into Finder look good.
            // APFS clones are instant — no real copy happens.
            try? FileManager.default.createDirectory(at: Self.dragTempDir, withIntermediateDirectories: true)
            let dest = Self.dragTempDir
                .appendingPathComponent("Image \(Self.dragNameFormatter.string(from: clip.date)).png")
            if !FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.copyItem(at: source, to: dest)
            }
            // Register both representations: file URL (Finder, Slack, Mail…)
            // and raw PNG (image wells, editors). Data is loaded lazily on drop.
            let provider = NSItemProvider()
            provider.suggestedName = dest.lastPathComponent
            provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier,
                                                visibility: .all) { completion in
                completion(dest.dataRepresentation, nil)
                return nil
            }
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier,
                                                visibility: .all) { completion in
                let data = try? Data(contentsOf: source, options: .mappedIfSafe)
                completion(data, data == nil ? CocoaError(.fileReadNoSuchFile) : nil)
                return nil
            }
            return provider
        case .file:
            guard let path = clip.filePaths?.first else { return NSItemProvider() }
            return NSItemProvider(contentsOf: URL(fileURLWithPath: path)) ?? NSItemProvider()
        }
    }

    func handleEscape() {
        if showSettings { showSettings = false; return }
        if showTagCreator { showTagCreator = false; return }
        if !multiSelection.isEmpty { multiSelection = []; return }
        if searchActive || !searchText.isEmpty {
            searchText = ""
            searchActive = false
            return
        }
        panelController?.hide()
    }

    func moveSelection(by delta: Int) {
        let count = filteredClips.count
        guard count > 0 else { return }
        selectedIndex = min(max(0, selectedIndex + delta), count - 1)
    }

    func deleteSelected() {
        let clips = filteredClips
        guard clips.indices.contains(selectedIndex) else { return }
        deleteClip(clips[selectedIndex])
        selectedIndex = min(selectedIndex, max(0, filteredClips.count - 1))
    }

    func copySelected() {
        if !multiSelection.isEmpty {
            copyMultiSelection()
            return
        }
        let clips = filteredClips
        guard clips.indices.contains(selectedIndex) else { return }
        copyToPasteboard(clips[selectedIndex])
    }

    /// ⌘X — copy to clipboard, then remove from history (tags and all).
    func cutSelected() {
        guard copiedClipID == nil, !multiFlash else { return }
        if !multiSelection.isEmpty {
            // Only what actually reached the clipboard is removed from history.
            store.delete(ids: copyMultiSelection(keepInHistory: false))
            return
        }
        let clips = filteredClips
        guard clips.indices.contains(selectedIndex) else { return }
        let clip = clips[selectedIndex]
        guard copyToPasteboard(clip, keepInHistory: false) else { return }
        store.delete(clip)
        selectedIndex = min(selectedIndex, max(0, filteredClips.count - 1))
    }

    // MARK: - Clip extras

    func openLink(_ clip: Clip) {
        guard let text = clip.text, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        panelController?.hide()
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(_ clip: Clip) {
        let urls: [URL]
        switch clip.kind {
        case .file: urls = (clip.filePaths ?? []).map { URL(fileURLWithPath: $0) }
        case .image: urls = clip.imageFile.map { [store.imagesURL.appendingPathComponent($0)] } ?? []
        default: urls = []
        }
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return }
        panelController?.hide()
        NSWorkspace.shared.activateFileViewerSelecting(existing)
    }

    func openImage(_ clip: Clip) {
        guard let file = clip.imageFile else { return }
        panelController?.hide()
        NSWorkspace.shared.open(store.imagesURL.appendingPathComponent(file))
    }

    // MARK: - Panel lifecycle

    func panelWillShow() {
        // Every open starts from a clean slate: newest clips, nothing filtered.
        if !searchText.isEmpty { searchText = "" }
        searchActive = false
        selectedIndex = 0
        showSettings = false
        showTagCreator = false
        multiSelection = []
        refreshPastePermission()
        openTick &+= 1            // also publishes → picks up clips captured while hidden
    }

    func panelDidHide() {
        refreshPastePermission()   // stops the permission poll
    }
}
