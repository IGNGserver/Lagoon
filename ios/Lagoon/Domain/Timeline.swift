import Foundation

/// The server returns history in pages with an opaque cursor. Keep only a
/// known-contiguous window. A missing or changed overlap invalidates old rows.
struct Timeline: Codable, Sendable {
    private(set) var parts: [TimelinePart] = []
    private(set) var cursor: String?
    private(set) var revision = 0
    private(set) var clipped = false
    private var positions: [String: Int] = [:]
    private var boundary: String?
    private static let maximum = 10_000

    mutating func merge(_ page: HistoryPage, earlier: Bool, revertedAt: String?) {
        var seen = Set<String>()
        let incoming = page.parts.filter { seen.insert($0.id).inserted }
        if earlier, boundary == revertedAt {
            let prefix = incoming.prefix { positions[$0.id] == nil }
            // A changed overlap means the server revised the page while it was
            // being fetched. Never splice an older page into a different tail.
            let overlap = incoming.dropFirst(prefix.count)
            guard parts.prefix(overlap.count).elementsEqual(overlap) else {
                cursor = nil
                clipped = true
                revision += 1
                return
            }
            parts = Array(prefix) + parts
            cursor = page.cursor
        } else if boundary == revertedAt, let first = incoming.first, let offset = positions[first.id],
                  offset > 0, page.cursor != nil, !clipped,
                  incoming.starts(with: parts.dropFirst(offset)) {
            parts = Array(parts.prefix(offset)) + incoming
        } else {
            parts = incoming
            cursor = page.cursor
            clipped = false
        }
        boundary = revertedAt
        trim(earlier: earlier)
        revision += 1
        index()
    }

    mutating func apply(_ part: TimelinePart, append: Bool) {
        if let i = positions[part.id], parts[i].messageID == part.messageID {
            if append {
                if parts[i].text.utf8.count + part.text.utf8.count <= 1_048_576 { parts[i].text += part.text }
                else { parts[i].truncated = true }
            } else {
                var updated = part
                updated.input = part.input ?? parts[i].input
                updated.title = part.title ?? parts[i].title
                updated.childID = part.childID ?? parts[i].childID
                parts[i] = updated
            }
        } else if positions[part.id] == nil {
            positions[part.id] = parts.count
            parts.append(part)
            if parts.count > Self.maximum { trim(earlier: false); index() }
        }
        revision += 1
    }

    private mutating func trim(earlier: Bool) {
        if parts.count > Self.maximum {
            parts = earlier ? Array(parts.prefix(Self.maximum)) : Array(parts.suffix(Self.maximum))
            if !earlier { cursor = nil }
            clipped = true
        }
    }

    private mutating func index() {
        positions = Dictionary(parts.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { _, last in last })
    }
}
