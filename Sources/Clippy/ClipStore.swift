import AppKit
import Combine

/// Persists clips + tags as JSON in ~/Library/Application Support/Clippy,
/// with image and oversized-text payloads stored as files alongside.
@MainActor
final class ClipStore: ObservableObject {
    @Published private(set) var clips: [Clip] = []
    @Published private(set) var tags: [ClipTag] = []
    /// Bumped on every mutation — lets derived caches invalidate cheaply.
    private(set) var revision = 0

    static let defaultRetention: TimeInterval = 7 * 24 * 3600
    /// Text above this many UTF-8 bytes is kept on disk, not in memory.
    static let inlineTextLimit = 64 * 1024
    static let largeTextPreviewLength = 4000

    let rootURL: URL
    let imagesURL: URL
    let thumbsURL: URL
    let textsURL: URL
    private let storeURL: URL
    private let backupURL: URL
    private var saveWorkItem: DispatchWorkItem?
    private var recoveredFromBackup = false
    private var lastBackup = Date()
    private static let backupInterval: TimeInterval = 15 * 60
    private var pruneTimer: Timer?
    /// All disk writes of the index go through one serial queue, so a slow
    /// write can never be overtaken by a newer one.
    private let ioQueue = DispatchQueue(label: "clippy.store.io", qos: .utility)

    /// Retention window in seconds for untagged clips. 0 = forever.
    var retention: TimeInterval {
        get {
            if UserDefaults.standard.object(forKey: "retention") == nil { return Self.defaultRetention }
            return UserDefaults.standard.double(forKey: "retention")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "retention")
            prune()
        }
    }

    var maxItems: Int {
        get { max(50, UserDefaults.standard.object(forKey: "maxItems") as? Int ?? 500) }
        set { UserDefaults.standard.set(newValue, forKey: "maxItems"); prune() }
    }

    init() {
        if let override = ProcessInfo.processInfo.environment["CLIPPY_DATA_DIR"] {
            rootURL = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            rootURL = appSupport.appendingPathComponent("Clippy", isDirectory: true)
        }
        imagesURL = rootURL.appendingPathComponent("images", isDirectory: true)
        thumbsURL = rootURL.appendingPathComponent("thumbs", isDirectory: true)
        textsURL = rootURL.appendingPathComponent("texts", isDirectory: true)
        storeURL = rootURL.appendingPathComponent("store.json")
        backupURL = rootURL.appendingPathComponent("store.backup.json")
        for url in [rootURL, imagesURL, thumbsURL, textsURL] {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let trustworthy = load()
        prune()
        // Never garbage-collect payloads when the index itself was unreadable.
        if trustworthy { sweepOrphans() }
        let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.prune() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        pruneTimer = timer
    }

    // MARK: - Lookup

    func clip(withID id: UUID) -> Clip? {
        clips.first { $0.id == id }
    }

    func clip(withHash hash: String) -> Clip? {
        clips.first { $0.contentHash == hash }
    }

    /// The complete text of a clip — reads the side file for oversized clips.
    func fullText(of clip: Clip) -> String {
        if let file = clip.textFile,
           let data = try? Data(contentsOf: textsURL.appendingPathComponent(file), options: .mappedIfSafe) {
            return String(decoding: data, as: UTF8.self)
        }
        return clip.text ?? ""
    }

    // MARK: - Mutations

    /// Adds a clip; if identical content already exists, bumps it to the front (tags preserved).
    func add(_ clip: Clip) {
        if let idx = clips.firstIndex(where: { $0.contentHash == clip.contentHash }) {
            var existing = clips.remove(at: idx)
            existing.date = max(existing.date, clip.date)
            // Newest copy wins for source-app attribution.
            existing.appName = clip.appName ?? existing.appName
            existing.bundleID = clip.bundleID ?? existing.bundleID
            insertSorted(existing)
            // The fresh clip may have written duplicate payload files; discard them.
            if clip.id != existing.id { removePayloadFiles(of: clip, keeping: existing) }
        } else {
            insertSorted(clip)
        }
        didMutate()
        prune()
    }

    /// Moves an existing clip to the front (used when Clippy itself re-copies it).
    func bump(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        var clip = clips.remove(at: idx)
        // Never older than the current newest — keeps the list sorted even if
        // the system clock stepped backwards.
        clip.date = max(Date(), clips.first?.date ?? .distantPast)
        clips.insert(clip, at: 0)
        didMutate()
    }

    func delete(_ clip: Clip) {
        delete(ids: [clip.id])
    }

    func delete(ids: Set<UUID>) {
        let doomed = clips.filter { ids.contains($0.id) }
        guard !doomed.isEmpty else { return }
        clips.removeAll { ids.contains($0.id) }
        for clip in doomed { removePayloadFiles(of: clip) }
        didMutate()
    }

    func toggleTag(_ tag: ClipTag, on clip: Clip) {
        guard let idx = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        if let t = clips[idx].tagIDs.firstIndex(of: tag.id) {
            clips[idx].tagIDs.remove(at: t)
        } else {
            clips[idx].tagIDs.append(tag.id)
        }
        didMutate()
    }

    func addTag(name: String, colorHex: String) -> ClipTag {
        let tag = ClipTag(name: name, colorHex: colorHex)
        tags.append(tag)
        didMutate()
        return tag
    }

    func deleteTag(_ tag: ClipTag) {
        tags.removeAll { $0.id == tag.id }
        for i in clips.indices where clips[i].tagIDs.contains(tag.id) {
            clips[i].tagIDs.removeAll { $0 == tag.id }
        }
        didMutate()
    }

    /// Wipes untagged history. Tagged clips survive — that's the "saved clipboard".
    func clearHistory() {
        delete(ids: Set(clips.lazy.filter { $0.tagIDs.isEmpty }.map(\.id)))
    }

    func prune() {
        var doomed = Set<UUID>()
        let cutoff = retention > 0 ? Date().addingTimeInterval(-retention) : nil
        let limit = maxItems
        var kept = 0
        // Clips are sorted newest-first, so the first `limit` untagged survivors stay.
        for clip in clips where clip.tagIDs.isEmpty {
            if let cutoff, clip.date < cutoff {
                doomed.insert(clip.id)
            } else if kept >= limit {
                doomed.insert(clip.id)
            } else {
                kept += 1
            }
        }
        if !doomed.isEmpty { delete(ids: doomed) }
    }

    private func insertSorted(_ clip: Clip) {
        // Almost always the newest → index 0. Late arrivals (async image
        // processing) are slotted into place so the list stays date-sorted.
        let idx = clips.firstIndex { $0.date <= clip.date } ?? clips.count
        clips.insert(clip, at: idx)
    }

    private func didMutate() {
        revision &+= 1
        scheduleSave()
    }

    // MARK: - Persistence

    private struct StoreFile: Codable {
        var clips: [Clip]
        var tags: [ClipTag]
    }

    private static func decode(_ url: URL) -> StoreFile? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(StoreFile.self, from: data)
    }

    /// Returns false when an index existed but could not be read.
    @discardableResult
    private func load() -> Bool {
        let fm = FileManager.default
        var file = Self.decode(storeURL)
        let hadIndex = fm.fileExists(atPath: storeURL.path) || fm.fileExists(atPath: backupURL.path)
        if file != nil {
            // Known-good index → refresh the backup copy (APFS clone, effectively free).
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: storeURL, to: backupURL)
        } else if fm.fileExists(atPath: storeURL.path) {
            // Unreadable index: keep it for forensics instead of overwriting it,
            // and fall back to the last known-good backup.
            let stamp = Int(Date().timeIntervalSince1970)
            try? fm.moveItem(at: storeURL, to: rootURL.appendingPathComponent("store.corrupt-\(stamp).json"))
            file = Self.decode(backupURL)
            recoveredFromBackup = true
        } else {
            file = Self.decode(backupURL)
            recoveredFromBackup = file != nil
        }
        guard let file else { return !hadIndex }
        var loaded = file.clips.sorted { $0.date > $1.date }
        // One-time migration: cache text lengths so cards never count characters.
        for i in loaded.indices where loaded[i].textLength == nil {
            if let text = loaded[i].text { loaded[i].textLength = text.count }
        }
        clips = loaded
        tags = file.tags
        // After a fallback the backup may be older than the payload files on
        // disk — keep every file so nothing recoverable is destroyed.
        return !recoveredFromBackup
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow(synchronously: false) }
        }
        saveWorkItem = item
        // Debounce on main, then snapshot + encode off-main: bursts of mutations
        // cost one snapshot, not one per mutation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    /// Writes any pending changes immediately (called on quit).
    func flush() {
        if saveWorkItem != nil {
            saveNow(synchronously: true)
        } else {
            ioQueue.sync {}   // let an in-flight write finish
        }
    }

    private func saveNow(synchronously: Bool) {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let snapshot = StoreFile(clips: clips, tags: tags)
        let url = storeURL, backup = backupURL
        // Roll the backup forward regularly (not just at launch), so a recovery
        // never rewinds further than a few minutes. The previous index is
        // known-good — it was written atomically by us — and cloning is free.
        let refreshBackup = Date().timeIntervalSince(lastBackup) > Self.backupInterval
        if refreshBackup { lastBackup = Date() }
        let work: @Sendable () -> Void = {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            let fm = FileManager.default
            if refreshBackup, fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: backup)
                try? fm.copyItem(at: url, to: backup)
            }
            try? data.write(to: url, options: .atomic)
        }
        if synchronously { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    private func removePayloadFiles(of clip: Clip, keeping other: Clip? = nil) {
        let fm = FileManager.default
        if let f = clip.imageFile, f != other?.imageFile { try? fm.removeItem(at: imagesURL.appendingPathComponent(f)) }
        if let f = clip.thumbFile, f != other?.thumbFile { try? fm.removeItem(at: thumbsURL.appendingPathComponent(f)) }
        if let f = clip.textFile, f != other?.textFile { try? fm.removeItem(at: textsURL.appendingPathComponent(f)) }
        ThumbnailCache.remove(clip.id)
    }

    /// Deletes payload files no clip references (left behind by a crash or a
    /// lost index). Runs once at launch, off the main thread.
    private func sweepOrphans() {
        var referenced = Set<String>()
        for clip in clips {
            if let f = clip.imageFile { referenced.insert(f) }
            if let f = clip.thumbFile { referenced.insert(f) }
            if let f = clip.textFile { referenced.insert(f) }
        }
        let dirs = [imagesURL, thumbsURL, textsURL]
        ioQueue.async {
            let fm = FileManager.default
            // Leave very recent files alone — a capture may be mid-flight.
            let cutoff = Date().addingTimeInterval(-600)
            for dir in dirs {
                guard let files = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                for file in files where !referenced.contains(file.lastPathComponent) {
                    let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                    if modified < cutoff { try? fm.removeItem(at: file) }
                }
            }
        }
    }
}
