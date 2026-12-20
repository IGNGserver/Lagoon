import Foundation

extension DSHGateway {
    /// Merge by authoritative path, preserving the native file index from the
    /// latest announcement. Binary/oversized/expired are real display states.
    func changes(sessionID: String, sequences: [Int64]) async throws -> [FileChange] {
        var files = [String: (sequence: Int64, index: Int, change: FileChange)]()
        for sequence in sequences.suffix(8) {
            let summary = try await change(session: sessionID, sequence: sequence)
            let rows = try summary["files"].objects(maximum: 5000)
            let total = try DSHTranscript.sequence(summary["total"])
            guard total == Int64(rows.count) else { throw ClientFailure.tooLarge }
            for (index, row) in rows.enumerated() {
                let path = try row["path"].requireID()
                let display = try row["display"].requireID()
                let value = FileChange(path: display, patch: "", additions: Int(try DSHTranscript.sequence(row["added"])),
                    deletions: Int(try DSHTranscript.sequence(row["deleted"])))
                files[path] = (sequence, index, value)
            }
            guard files.count <= 60 else { throw ClientFailure.tooLarge }
        }
        guard Set(files.values.map(\.change.path)).count == files.count else { throw AdapterError.malformed }
        var output = [FileChange]()
        var budget = 4 * 1024 * 1024
        for (path, file) in files.sorted(by: { $0.value.change.path < $1.value.change.path }) {
            var item = file.change
            let value: JSON
            do {
                value = try await change(session: sessionID, sequence: file.sequence, index: file.index)
            } catch ClientFailure.expired {
                item.expired = true
                output.append(item)
                continue
            }
            guard value["path"].string == path else { throw AdapterError.malformed }
            switch value["kind"] {
            case "binary": item.binary = true
            case "oversized": item.truncated = true
            case "text":
                item.patch = try Self.patch(value, path: item.path)
                item.truncated = value["coarse"] == true
                budget -= item.patch.utf8.count
                guard budget >= 0 else { throw ClientFailure.tooLarge }
            default: throw AdapterError.malformed
            }
            output.append(item)
        }
        return output
    }

    static func patch(_ value: JSON, path: String) throws -> String {
        let hunks = try value["hunks"].objects()
        guard value["before"].bool != nil, value["after"].bool != nil, value["coarse"].bool != nil else {
            throw AdapterError.malformed
        }
        var patch = hunks.isEmpty ? "" : "--- a/\(path)\n+++ b/\(path)\n"
        for hunk in hunks {
            let old = try DSHTranscript.sequence(hunk["oldStart"])
            let oldCount = try DSHTranscript.sequence(hunk["oldLines"])
            let new = try DSHTranscript.sequence(hunk["newStart"])
            let newCount = try DSHTranscript.sequence(hunk["newLines"])
            guard let lines = hunk["lines"].array else { throw AdapterError.malformed }
            patch += "@@ -\(old),\(oldCount) +\(new),\(newCount) @@\n"
            for row in lines {
                guard let text = row.string, let first = text.first, " +-".contains(first),
                      !text.contains("\n"), !text.contains("\r"), !text.contains("\0") else { throw AdapterError.malformed }
                patch += text + "\n"
                guard patch.utf8.count <= 1_048_576 else { throw ClientFailure.tooLarge }
            }
        }
        return patch
    }
}
