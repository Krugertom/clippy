import AppKit
import CryptoKit

enum ClipKind: String, Codable, CaseIterable {
    case text
    case link
    case image
    case file

    var title: String {
        switch self {
        case .text: return "Text"
        case .link: return "Link"
        case .image: return "Image"
        case .file: return "File"
        }
    }

    /// Header tint, matching the reference design's colored card headers.
    var headerColor: NSColor {
        switch self {
        case .text: return NSColor(srgbRed: 0.42, green: 0.43, blue: 0.46, alpha: 1)
        case .link: return NSColor(srgbRed: 0.10, green: 0.16, blue: 0.36, alpha: 1)
        case .image: return NSColor(srgbRed: 0.16, green: 0.38, blue: 0.94, alpha: 1)
        case .file: return NSColor(srgbRed: 0.08, green: 0.12, blue: 0.25, alpha: 1)
        }
    }
}

struct ClipTag: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var colorHex: String
}

struct Clip: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var kind: ClipKind
    var text: String?          // text content, link URL string
    var filePaths: [String]?   // for kind == .file
    var imageFile: String?     // original image file name inside images/
    var thumbFile: String?     // downscaled preview inside thumbs/
    var pixelWidth: Int?
    var pixelHeight: Int?
    var appName: String?
    var bundleID: String?
    var date: Date = Date()
    var tagIDs: [UUID] = []
    var contentHash: String
    /// Character count of the full text, computed once at capture.
    /// (`String.count` is O(n) — never recompute it per render.)
    var textLength: Int?
    /// Set when the text is too large to keep in memory: the full payload lives
    /// in texts/ and `text` only holds a preview used for display and search.
    var textFile: String?

    var charCount: Int { textLength ?? text?.count ?? 0 }

    static func == (lhs: Clip, rhs: Clip) -> Bool { lhs.id == rhs.id && lhs.date == rhs.date && lhs.tagIDs == rhs.tagIDs }
}

private let hexDigits = Array("0123456789abcdef".utf8)

private func hexString<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    var out = [UInt8]()
    out.reserveCapacity(64)
    for byte in digest {
        out.append(hexDigits[Int(byte >> 4)])
        out.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

extension String {
    var sha256Hash: String {
        var hasher = SHA256()
        var copy = self
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return hexString(hasher.finalize())
    }
}

extension Data {
    var sha256Hash: String { hexString(SHA256.hash(data: self)) }
}
