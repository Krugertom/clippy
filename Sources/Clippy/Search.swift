import Foundation

/// One search word, matched case- and diacritic-insensitively.
///
/// Foundation's `range(of:options:)` costs ~100 ns per character, which adds up
/// to tens of milliseconds per keystroke on a full history. Almost all queries
/// and clips are ASCII, so those are matched with a byte scan over the string's
/// native UTF-8 storage (~1 ns per byte). Anything non-ASCII falls back to
/// Foundation, so "cafe" still finds "café".
struct SearchTerm {
    private let raw: String
    private let folded: [UInt8]?   // lowercased ASCII bytes, nil if the term isn't ASCII

    init(_ term: String) {
        raw = term
        var bytes: [UInt8] = []
        bytes.reserveCapacity(term.utf8.count)
        for byte in term.utf8 {
            guard byte < 0x80 else {
                folded = nil
                return
            }
            bytes.append(Self.fold(byte))
        }
        folded = bytes
    }

    @inline(__always)
    private static func fold(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
    }

    func matches(_ text: String) -> Bool {
        if let folded, !folded.isEmpty {
            let fast: Bool?? = text.utf8.withContiguousStorageIfAvailable { buffer -> Bool? in
                let n = buffer.count, m = folded.count
                var sawNonASCII = false
                if n >= m {
                    let first = folded[0]
                    var i = 0
                    let last = n - m
                    while i <= last {
                        let byte = buffer[i]
                        if byte >= 0x80 { sawNonASCII = true }
                        if Self.fold(byte) == first {
                            var j = 1
                            while j < m, Self.fold(buffer[i + j]) == folded[j] { j += 1 }
                            if j == m { return true }
                        }
                        i += 1
                    }
                    // The tail can't start a match but may still hold accents.
                    while !sawNonASCII, i < n {
                        if buffer[i] >= 0x80 { sawNonASCII = true }
                        i += 1
                    }
                } else {
                    sawNonASCII = buffer.contains { $0 >= 0x80 }
                }
                // Pure-ASCII text with no hit is a definite miss; accented text
                // gets a second opinion from Foundation.
                return sawNonASCII ? nil : false
            }
            if case .some(.some(let answer)) = fast { return answer }
        }
        return text.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
