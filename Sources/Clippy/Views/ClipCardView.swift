import SwiftUI

/// One clip card. Deliberately does NOT observe AppModel: everything it shows
/// arrives as plain values, and it is Equatable, so SwiftUI skips its body
/// entirely unless something this specific card displays has changed.
struct ClipCardView: View, Equatable {
    let model: AppModel          // actions only — never read for rendering
    let clip: Clip
    let isSelected: Bool
    let multiSelectionOrder: Int?
    let showCopied: Bool
    let tags: [ClipTag]
    let isDark: Bool
    /// Changes each time the bar opens, refreshing the relative timestamps.
    let openTick: Int

    @State private var hovering = false

    nonisolated static func == (lhs: ClipCardView, rhs: ClipCardView) -> Bool {
        lhs.clip == rhs.clip
            && lhs.isSelected == rhs.isSelected
            && lhs.multiSelectionOrder == rhs.multiSelectionOrder
            && lhs.showCopied == rhs.showCopied
            && lhs.tags == rhs.tags
            && lhs.isDark == rhs.isDark
            && lhs.openTick == rhs.openTick
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.cardBody)
            footer
        }
        .frame(width: Theme.cardWidth, height: Theme.cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isSelected ? 2.5 : 1)
        )
        .overlay(alignment: .topLeading) { multiSelectBadge }
        .overlay(copiedOverlay)
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 7, y: 4)
        .scaleEffect(hovering ? 1.025 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hovering)
        .onHover { hovering = $0 }
        .contextMenu { contextMenuItems }
    }

    private var borderColor: Color {
        if multiSelectionOrder != nil { return Theme.accent }
        if isSelected { return Theme.accent }
        if hovering { return .primary.opacity(0.35) }
        return .primary.opacity(0.12)
    }

    @ViewBuilder
    private var multiSelectBadge: some View {
        if let order = multiSelectionOrder {
            Text("\(order)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Theme.accent))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: 1.5))
                .offset(x: -6, y: -6)
                .transition(.scale.combined(with: .opacity))
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(clip.kind.title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                Text(Theme.relativeTime(clip.date))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 4)
            if !clip.tagIDs.isEmpty {
                HStack(spacing: 3) {
                    ForEach(taggedColors, id: \.self) { hex in
                        Circle().fill(Color(hex: hex)).frame(width: 7, height: 7)
                    }
                }
            }
            if let icon = AppIconCache.shared.icon(forBundleID: clip.bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 30, height: 30)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .help(clip.appName ?? "")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(
            LinearGradient(colors: [Color(nsColor: clip.kind.headerColor).opacity(0.96),
                                    Color(nsColor: clip.kind.headerColor).opacity(0.82)],
                           startPoint: .top, endPoint: .bottom)
        )
    }

    private var taggedColors: [String] {
        clip.tagIDs.compactMap { id in tags.first(where: { $0.id == id })?.colorHex }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch clip.kind {
        case .text:
            Text(textPreview)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textPrimary.opacity(0.95))
                .lineLimit(8)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(10)
        case .link:
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(clip.text ?? "")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textPrimary.opacity(0.95))
                    .lineLimit(5)
                if let host = URL(string: clip.text ?? "")?.host {
                    Text(host)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
        case .image:
            ThumbView(clip: clip,
                      url: (clip.thumbFile != nil ? model.store.thumbsURL : model.store.imagesURL)
                          .appendingPathComponent(clip.thumbFile ?? clip.imageFile ?? ""))
        case .file:
            FileContentView(clip: clip)
        }
    }

    private var textPreview: String {
        // prefix() is O(preview), never O(text) — safe for megabyte clips.
        String((clip.text ?? "").prefix(600))
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            Text(footerText)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Theme.cardBody)
    }

    private var footerText: String {
        switch clip.kind {
        case .text, .link:
            let count = clip.charCount
            let formatted = Theme.numberFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
            return "\(formatted) character\(count == 1 ? "" : "s")"
        case .image:
            if let w = clip.pixelWidth, let h = clip.pixelHeight { return "\(w) × \(h)" }
            return "Image"
        case .file:
            let count = clip.filePaths?.count ?? 0
            return "\(count) file\(count == 1 ? "" : "s")"
        }
    }

    // MARK: - Overlays & menu

    @ViewBuilder
    private var copiedOverlay: some View {
        if showCopied {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
                    .fill(Color.black.opacity(0.55))
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                    Text("Copied")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button {
            model.copyToPasteboard(clip)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        switch clip.kind {
        case .link:
            Button { model.openLink(clip) } label: { Label("Open Link", systemImage: "safari") }
        case .file:
            Button { model.revealInFinder(clip) } label: { Label("Show in Finder", systemImage: "folder") }
        case .image:
            Button { model.openImage(clip) } label: { Label("Open Image", systemImage: "photo") }
            Button { model.revealInFinder(clip) } label: { Label("Show in Finder", systemImage: "folder") }
        case .text:
            EmptyView()
        }
        Divider()
        if tags.isEmpty {
            Button {
                model.showTagCreator = true
            } label: {
                Label("New Tag…", systemImage: "plus")
            }
        } else {
            ForEach(tags) { tag in
                Button {
                    model.store.toggleTag(tag, on: clip)
                } label: {
                    if clip.tagIDs.contains(tag.id) {
                        Label("Remove from \"\(tag.name)\"", systemImage: "checkmark.circle.fill")
                    } else {
                        Label("Save to \"\(tag.name)\"", systemImage: "circle")
                    }
                }
            }
            Button {
                model.showTagCreator = true
            } label: {
                Label("New Tag…", systemImage: "plus")
            }
        }
        Divider()
        Button(role: .destructive) {
            model.deleteClip(clip)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }
}

// MARK: - Image thumbnail

/// Fixed-frame, aspect-fill thumbnail — odd aspect ratios never distort the card.
/// Decodes off-main straight to display size; decoded pixels live in a
/// byte-bounded cache that is emptied after the bar closes.
private struct ThumbView: View {
    let clip: Clip
    let url: URL
    @State private var image: CGImage?

    init(clip: Clip, url: URL) {
        self.clip = clip
        self.url = url
        // Cache hit → first frame already has the picture (no placeholder flash).
        _image = State(initialValue: ThumbnailCache.image(for: clip.id))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.tone.opacity(0.12)
                if let image {
                    Image(decorative: image, scale: 2)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 22))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .task(id: clip.id) { await load() }
    }

    /// Smallest decode that still fills the card's image area crisply on this
    /// display — decoded pixels are the bar's biggest memory cost, so no card
    /// ever holds more of them than it can show.
    static func decodeSize(pixelWidth: Int?, pixelHeight: Int?) -> Int {
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let areaW = Theme.cardWidth * scale
        let areaH = (Theme.cardHeight - 70) * scale   // card minus header and footer
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else {
            return ImagePipeline.thumbMaxPixels
        }
        let cover = max(areaW / CGFloat(w), areaH / CGFloat(h))   // aspect-fill factor
        let needed = Int((CGFloat(max(w, h)) * cover).rounded(.up))
        return min(ImagePipeline.thumbMaxPixels, max(64, needed))
    }

    private func load() async {
        if let hit = ThumbnailCache.image(for: clip.id) {
            image = hit
            return
        }
        let url = url
        let maxPixels = Self.decodeSize(pixelWidth: clip.pixelWidth, pixelHeight: clip.pixelHeight)
        let loaded = await Task.detached(priority: .userInitiated) {
            ImagePipeline.loadThumbnail(at: url, maxPixels: maxPixels)
        }.value
        guard let loaded, !Task.isCancelled else { return }
        ThumbnailCache.insert(loaded, for: clip.id)
        image = loaded
    }
}

// MARK: - File preview

private struct FileContentView: View {
    let clip: Clip

    // NSWorkspace icon lookups hit the disk — cache per path.
    private static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private func icon(for path: String) -> NSImage {
        if let hit = Self.iconCache.object(forKey: path as NSString) { return hit }
        let icon = NSWorkspace.shared.icon(forFile: path)
        Self.iconCache.setObject(icon, forKey: path as NSString)
        return icon
    }

    var body: some View {
        VStack(spacing: 6) {
            if let path = clip.filePaths?.first {
                Image(nsImage: icon(for: path))
                    .resizable()
                    .frame(width: 44, height: 44)
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textPrimary.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text((path as NSString).deletingLastPathComponent)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.head)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
