import AppKit

/// Development aid: `CLIPPY_DATA_DIR=<tmp> Clippy --selftest` drives the whole
/// capture → store → copy-back pipeline against a private pasteboard (the real
/// clipboard and history are never touched), prints PASS/FAIL lines and exits
/// non-zero on any failure.
@MainActor
enum SelfTest {
    static let pasteboard = NSPasteboard(name: .init("clippy.selftest.\(ProcessInfo.processInfo.processIdentifier)"))

    private static var failures = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if ok {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)  \(detail())")
        }
    }

    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func bitmap(width: Int, height: Int, seed: CGFloat) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(colors: [NSColor(hue: seed, saturation: 0.8, brightness: 0.9, alpha: 1),
                            NSColor(hue: 1 - seed, saturation: 0.6, brightness: 0.4, alpha: 1)])?
            .draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: 30)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func run(model: AppModel, panel: PanelController) {
        guard ProcessInfo.processInfo.environment["CLIPPY_DATA_DIR"] != nil else {
            print("refusing to self-test against the real history — set CLIPPY_DATA_DIR")
            exit(2)
        }
        Paster.isDisabled = true
        setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered even when piped to a file
        Task { @MainActor in
            await body(model: model, panel: panel)
            print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
    }

    /// Deterministic generator so a failing soak run can be replayed.
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    private static func soak(model: AppModel, panel: PanelController) async {
        let pb = pasteboard, store = model.store, fm = FileManager.default
        let steps = ProcessInfo.processInfo.environment["CLIPPY_SOAK_STEPS"].flatMap { Int($0) } ?? 400
        var rng = LCG(state: ProcessInfo.processInfo.environment["CLIPPY_SOAK_SEED"].flatMap { UInt64($0) } ?? 0xC11FF7)
        let images = (0..<6).map { bitmap(width: 400 + $0 * 90, height: 300, seed: CGFloat($0) / 7) }
        let pngs = images.map { $0.representation(using: .png, properties: [:])! }
        let tiffs = images.map { $0.tiffRepresentation! }
        let tag = store.addTag(name: "soak", colorHex: "#00CEC9")
        var midFootprint = 0.0

        for step in 0..<steps {
            switch Int.random(in: 0..<16, using: &rng) {
            case 0...3:   // fresh text
                pb.clearContents(); pb.setString("soak text \(step) \(rng.next())", forType: .string)
            case 4:       // repeated text → dedupe path
                pb.clearContents(); pb.setString("soak repeat \(Int.random(in: 0..<5, using: &rng))", forType: .string)
            case 5, 6:    // images, repeating, in both encodings
                let i = Int.random(in: 0..<6, using: &rng)
                pb.clearContents()
                if Bool.random(using: &rng) { pb.setData(pngs[i], forType: .png) } else { pb.setData(tiffs[i], forType: .tiff) }
            case 7:       // oversized text
                pb.clearContents()
                pb.setString(String(repeating: "soak-large-\(step % 3) ", count: 9000), forType: .string)
            case 8:
                panel.toggle()
            case 9:       // copy a random clip back (own-write path)
                if let clip = store.clips.randomElement(using: &rng) {
                    if !panel.isVisible { panel.show() }
                    model.copyToPasteboard(clip)
                }
            case 10:
                if let clip = store.clips.randomElement(using: &rng) { model.deleteClip(clip) }
            case 11:
                if let clip = store.clips.randomElement(using: &rng) { store.toggleTag(tag, on: clip) }
            case 12:
                model.searchText = ["soak", "repeat 3", "large", "zzz", ""].randomElement(using: &rng)!
                _ = model.filteredClips.count
            case 13:      // multi-select copy / cut
                let picks = Array(store.clips.shuffled(using: &rng).prefix(3)).map(\.id)
                if !panel.isVisible { panel.show() }
                model.multiSelection = picks
                if Bool.random(using: &rng) { model.copyMultiSelection() } else { model.cutSelected() }
            case 14:      // idle teardown, as after 90 s closed
                if !panel.isVisible { ThumbnailCache.removeAll(); panel.unloadContent() }
            default:      // selection keys while open
                model.moveSelection(by: Bool.random(using: &rng) ? 1 : -1)
            }
            // Mix of gaps shorter and longer than the 0.25 s poll.
            await pause([0.01, 0.03, 0.08, 0.3, 0.35].randomElement(using: &rng)!)
            if step == steps / 2 {
                panel.hide(); await pause(0.4)
                ThumbnailCache.removeAll(); panel.unloadContent(); await pause(0.6)
                midFootprint = footprintMB()
            }
        }
        model.searchText = ""
        model.multiSelection = []
        panel.hide()
        await pause(2.5)
        ThumbnailCache.removeAll(); panel.unloadContent(); await pause(0.6)
        let endFootprint = footprintMB()
        store.flush()

        let clips = store.clips
        check("soak: list stays newest-first", zip(clips, clips.dropFirst()).allSatisfy { $0.date >= $1.date })
        check("soak: no duplicate content", Set(clips.map(\.contentHash)).count == clips.count,
              "\(clips.count - Set(clips.map(\.contentHash)).count) dupes")
        check("soak: no duplicate ids", Set(clips.map(\.id)).count == clips.count)
        var missing = 0, referenced = Set<String>()
        for clip in clips {
            for (name, dir) in [(clip.imageFile, store.imagesURL), (clip.thumbFile, store.thumbsURL), (clip.textFile, store.textsURL)] {
                guard let name else { continue }
                referenced.insert(name)
                if !fm.fileExists(atPath: dir.appendingPathComponent(name).path) { missing += 1 }
            }
        }
        check("soak: every payload file exists", missing == 0, "\(missing) missing")
        let onDisk = [store.imagesURL, store.thumbsURL, store.textsURL]
            .flatMap { (try? fm.contentsOfDirectory(atPath: $0.path)) ?? [] }
        let orphans = onDisk.filter { !referenced.contains($0) }
        check("soak: no orphaned payload files", orphans.isEmpty, "\(orphans.count) orphans")
        check("soak: large texts intact", clips.filter { $0.textFile != nil }
            .allSatisfy { store.fullText(of: $0).count == $0.textLength })
        let reloaded = ClipStore()
        check("soak: disk matches memory", reloaded.clips.map(\.id) == clips.map(\.id)
              && reloaded.clips.map(\.tagIDs) == clips.map(\.tagIDs), "\(reloaded.clips.count) vs \(clips.count)")
        check("soak: panel state consistent", !panel.isVisible && !panel.windowIsOnScreen && !panel.isContentLoaded)
        print(String(format: "INFO  soak: %d steps · %d clips · idle footprint mid %.1f MB → end %.1f MB",
                     steps, clips.count, midFootprint, endFootprint))
        check("soak: no memory growth", endFootprint - midFootprint < 6, String(format: "+%.1f MB", endFootprint - midFootprint))
    }

    private static func body(model: AppModel, panel: PanelController) async {
        let pb = pasteboard
        let store = model.store
        let fm = FileManager.default
        store.clearHistory()
        let base = footprintMB()

        // 1. plain text
        pb.clearContents(); pb.setString("hello clippy", forType: .string)
        await pause(0.6)
        check("captures text", store.clips.count == 1 && store.clips.first?.kind == .text
              && store.clips.first?.textLength == 12, "\(store.clips.count)")

        // 2. link detection
        pb.clearContents(); pb.setString("https://example.com/a?b=1", forType: .string)
        await pause(0.6)
        check("detects link", store.clips.first?.kind == .link)

        // 3. duplicate bumps instead of duplicating
        pb.clearContents(); pb.setString("hello clippy", forType: .string)
        await pause(0.6)
        check("dedupes + bumps", store.clips.count == 2 && store.clips.first?.text == "hello clippy")

        // 4. whitespace-only ignored
        pb.clearContents(); pb.setString("  \n ", forType: .string)
        await pause(0.6)
        check("ignores blank text", store.clips.count == 2)

        // 5. PNG image, stored byte-for-byte with a thumbnail
        let png = bitmap(width: 2000, height: 1500, seed: 0.1).representation(using: .png, properties: [:])!
        pb.clearContents(); pb.setData(png, forType: .png)
        await pause(1.5)
        let pngClip = store.clips.first
        let pngPath = store.imagesURL.appendingPathComponent(pngClip?.imageFile ?? "x")
        check("captures PNG", pngClip?.kind == .image && pngClip?.pixelWidth == 2000 && pngClip?.pixelHeight == 1500)
        check("PNG stored verbatim", (try? Data(contentsOf: pngPath)) == png)
        check("thumbnail written", pngClip?.thumbFile.map {
            fm.fileExists(atPath: store.thumbsURL.appendingPathComponent($0).path) } ?? false)
        if let thumb = pngClip?.thumbFile,
           let image = ImagePipeline.loadThumbnail(at: store.thumbsURL.appendingPathComponent(thumb), maxPixels: 640) {
            check("thumbnail is small", max(image.width, image.height) <= 640, "\(image.width)x\(image.height)")
        } else {
            check("thumbnail decodes", false)
        }

        // 6. TIFF image → transcoded to PNG
        let tiff = bitmap(width: 1200, height: 800, seed: 0.6).tiffRepresentation!
        pb.clearContents(); pb.setData(tiff, forType: .tiff)
        await pause(1.5)
        let tiffClip = store.clips.first
        check("captures TIFF", store.clips.count == 4 && tiffClip?.kind == .image && tiffClip?.pixelWidth == 1200)

        // 7. same image again → no new files, no new clip
        let filesBefore = (try? fm.contentsOfDirectory(atPath: store.imagesURL.path))?.count ?? -1
        pb.clearContents(); pb.setString("between", forType: .string)
        await pause(0.6)
        pb.clearContents(); pb.setData(tiff, forType: .tiff)
        await pause(1.2)
        let filesAfter = (try? fm.contentsOfDirectory(atPath: store.imagesURL.path))?.count ?? -2
        check("image dedupe", store.clips.count == 5 && store.clips.first?.id == tiffClip?.id && filesBefore == filesAfter,
              "count=\(store.clips.count) files \(filesBefore)->\(filesAfter)")

        // 8. Clippy's own copy must not create a duplicate (TIFF-origin clip is
        //    re-copied as PNG, i.e. different bytes), just bump the original.
        panel.show()
        await pause(0.3)
        if let target = store.clips.first(where: { $0.id == pngClip?.id }) {
            model.copyToPasteboard(target)
        }
        await pause(1.2)
        check("own copy bumps, no duplicate", store.clips.count == 5 && store.clips.first?.id == pngClip?.id,
              "count=\(store.clips.count)")
        check("bar hid after copy", !panel.isVisible)
        check("pasteboard holds the image", pb.data(forType: .png) == png)

        // 9. rich text with an attached rendering is text, not an image
        pb.clearContents()
        pb.declareTypes([.rtf, .string, .tiff], owner: nil)
        pb.setData(Data("{\\rtf1 cell}".utf8), forType: .rtf)
        pb.setString("cell value", forType: .string)
        pb.setData(tiff, forType: .tiff)
        await pause(0.8)
        check("rich text beats attached image", store.clips.first?.kind == .text && store.clips.first?.text == "cell value")

        // 10. oversized text goes to disk, preview stays in memory
        let big = String(repeating: "0123456789abcdef", count: 40_000) + "TAIL"   // 640 KB
        pb.clearContents(); pb.setString(big, forType: .string)
        await pause(0.8)
        let bigClip = store.clips.first
        check("large text offloaded", bigClip?.textFile != nil
              && (bigClip?.text?.count ?? 0) == ClipStore.largeTextPreviewLength
              && bigClip?.textLength == big.count)
        check("large text round-trips", bigClip.map { store.fullText(of: $0) == big } ?? false)
        if let bigClip {
            pb.clearContents(); pb.setString("spacer", forType: .string)
            await pause(0.6)
            panel.show(); await pause(0.2)
            model.copyToPasteboard(bigClip)
            await pause(1.0)
            check("large text copies back in full", pb.string(forType: .string) == big)
        }

        // 11. concealed / transient content is never recorded
        let before = store.clips.count
        pb.clearContents()
        pb.declareTypes([.string, .init("org.nspasteboard.ConcealedType")], owner: nil)
        pb.setString("hunter2", forType: .string)
        await pause(0.6)
        check("skips concealed content", store.clips.count == before && !store.clips.contains { $0.text == "hunter2" })

        // 12. pause
        model.capturePaused = true
        pb.clearContents(); pb.setString("while paused", forType: .string)
        await pause(0.6)
        check("pause stops capture", store.clips.count == before)
        model.capturePaused = false
        pb.clearContents(); pb.setString("after resume", forType: .string)
        await pause(0.6)
        check("resume restarts capture", store.clips.first?.text == "after resume")

        // 13. cut removes and does not re-capture
        panel.show(); await pause(0.2)
        let countBeforeCut = store.clips.count
        model.selectedIndex = 0
        model.cutSelected()
        await pause(1.0)
        check("cut removes without re-capture", store.clips.count == countBeforeCut - 1
              && pb.string(forType: .string) == "after resume")

        // 13b. multi-cut of text + image only removes what reached the clipboard
        if let image = store.clips.first(where: { $0.kind == .image }),
           let text = store.clips.first(where: { $0.kind == .text }) {
            panel.show(); await pause(0.2)
            model.multiSelection = [text.id, image.id]
            model.cutSelected()
            await pause(1.0)
            check("mixed cut keeps the image", store.clip(withID: image.id) != nil && store.clip(withID: text.id) == nil)
        }

        // 13c. a clip whose payload vanished must not wipe the clipboard
        if let image = store.clips.first(where: { $0.kind == .image }), let file = image.imageFile {
            let url = store.imagesURL.appendingPathComponent(file)
            let parked = url.appendingPathExtension("parked")
            try? fm.moveItem(at: url, to: parked)
            pb.clearContents(); pb.setString("precious", forType: .string)
            await pause(0.6)
            panel.show(); await pause(0.2)
            let copied = model.copyToPasteboard(image)
            await pause(0.6)
            check("missing payload leaves clipboard intact", !copied && pb.string(forType: .string) == "precious")
            try? fm.moveItem(at: parked, to: url)
            panel.hide(); await pause(0.3)
        }

        // 13d. Esc during the "Copied" flash: paste hook still runs exactly once, after the fade
        if let clip = store.clips.first {
            panel.show(); await pause(0.3)
            model.copyToPasteboard(clip)
            await pause(0.05)
            panel.hide()
            await pause(0.8)
            check("dismiss during flash settles cleanly", !panel.isVisible && !panel.windowIsOnScreen && model.copiedClipID == nil)
        }

        // 13e. inline picture copied as rich text (placeholder string) is still an image
        let inline = bitmap(width: 300, height: 200, seed: 0.33).tiffRepresentation!
        pb.clearContents()
        pb.declareTypes([.rtfd, .string, .tiff], owner: nil)
        pb.setData(Data("rtfd".utf8), forType: .rtfd)
        pb.setString("\u{FFFC}", forType: .string)
        pb.setData(inline, forType: .tiff)
        await pause(1.2)
        check("inline picture is captured as image", store.clips.first?.kind == .image && store.clips.first?.pixelWidth == 300)

        // 14. rapid toggling never strands the panel
        for _ in 0..<12 { panel.toggle(); await pause(0.03) }
        await pause(0.5)
        check("rapid toggle is consistent", panel.isVisible == panel.windowIsOnScreen,
              "isVisible=\(panel.isVisible) onScreen=\(panel.windowIsOnScreen)")
        panel.hide(); await pause(0.3)

        // 15. persistence + backup recovery
        store.flush()
        let expected = store.clips.map(\.id)
        let reloaded = ClipStore()
        check("persists across launches", reloaded.clips.map(\.id) == expected, "\(reloaded.clips.count) vs \(expected.count)")
        let index = store.rootURL.appendingPathComponent("store.json")
        try? Data("{ this is not json".utf8).write(to: index)
        let recovered = ClipStore()
        check("recovers from a corrupt index", recovered.clips.map(\.id) == expected, "\(recovered.clips.count)")
        check("corrupt index preserved", ((try? fm.contentsOfDirectory(atPath: store.rootURL.path)) ?? [])
              .contains { $0.hasPrefix("store.corrupt-") })

        // 16. scale: a full history stays fast
        let t0 = CFAbsoluteTimeGetCurrent()
        for i in 0..<500 {
            let text = "synthetic clip number \(i) " + String(repeating: "lorem ipsum dolor sit amet ", count: 20)
            store.add(Clip(kind: .text, text: text, contentHash: ("text:" + text).sha256Hash, textLength: text.count))
        }
        let addMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        model.searchText = "number 499"
        let t1 = CFAbsoluteTimeGetCurrent()
        let hits = model.filteredClips.count
        let searchMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        let t2 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<1000 { _ = model.filteredClips.count }
        let cachedMs = (CFAbsoluteTimeGetCurrent() - t2) * 1000
        model.searchText = ""
        print(String(format: "INFO  500 adds: %.1f ms · cold search over %d clips: %.2f ms · 1000 cached lookups: %.2f ms",
                     addMs, store.clips.count, searchMs, cachedMs))
        check("search finds the needle", hits == 1, "\(hits)")
        check("search is fast", searchMs < 30, "\(searchMs) ms")

        // 16b. soak: a long randomized session must leave everything consistent
        await soak(model: model, panel: panel)

        // 17. memory: opening the bar on a full history, then closing it
        func timedShow() async -> Double {
            let t = CFAbsoluteTimeGetCurrent()
            panel.show()
            panel.flushDisplay()
            let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
            await pause(1.0)
            return ms
        }
        let first = await timedShow()
        let open = footprintMB()
        panel.hide(); await pause(1.5)
        let closedWarm = footprintMB()
        let warm = await timedShow()
        panel.hide(); await pause(0.5)
        ThumbnailCache.removeAll()
        panel.unloadContent()
        await pause(2.0)
        let closedCold = footprintMB()
        let cold = await timedShow()
        let reopened = footprintMB()
        panel.hide(); await pause(0.5)
        print(String(format: "INFO  show: first %.1f ms · warm %.1f ms · after unload %.1f ms", first, warm, cold))
        print(String(format: "INFO  footprint: baseline %.1f · open %.1f · closed(warm) %.1f · closed(unloaded) %.1f · reopened %.1f MB",
                     base, open, closedWarm, closedCold, reopened))
        store.flush()
        // Optional: stay alive (bar closed, content unloaded) so memory tools can attach.
        if let hold = ProcessInfo.processInfo.environment["CLIPPY_SELFTEST_HOLD"].flatMap({ Double($0) }) {
            ThumbnailCache.removeAll()
            panel.unloadContent()
            await pause(hold)
        }
    }
}
