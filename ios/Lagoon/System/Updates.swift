import CryptoKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class Updater {
    nonisolated static let repository = "IGNGserver/Lagoon"
    private static let feedURL = URL(string: "https://raw.githubusercontent.com/\(repository)/updates/updates.json")!
    private static let cacheFilename = "lagoon-updates.json"
    private static let channelKey = "updates.channel"
    private static let etagKey = "updates.etag"
    private static let attemptKey = "updates.attempt"
    private static let nextKey = "updates.next"
    private static let retryKey = "updates.retry"
    private static let failuresKey = "updates.failures"

    struct Release: Codable, Sendable {
        let tag_name: String
        let version: String
        let prerelease: Bool
        let assets: [Asset]
    }

    struct Asset: Codable, Sendable {
        let name: String
        let size: Int
        let browser_download_url: String
        let digest: String?
    }

    struct Feed: Codable, Sendable {
        let schemaVersion: Int
        let repository: String
        let releases: [Release]
    }

    enum UpdateFailure: LocalizedError, Sendable {
        case invalid
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .invalid:
                String(localized: "Invalid update response.")
            case .http(let code):
                String(format: String(localized: "Update server returned HTTP %lld."), code)
            }
        }
    }

    private let prefs = UserDefaults.standard
    private var feed: Feed?
    var release: Release?
    var file: URL?
    var state = ""
    var loading = false
    var channel: String = UserDefaults.standard.string(forKey: "updates.channel") == "preview" ? "preview" : "stable" {
        didSet {
            prefs.set(channel, forKey: Self.channelKey)
            select()
        }
    }

    var current: String {
        Bundle.main.object(forInfoDictionaryKey: "LagoonVersion") as? String ?? "0.0.0"
    }

    nonisolated static func versionKey(_ version: String) -> [Int]? {
        let preSeparator: String
        let rank: Int
        if version.contains("-rc.") {
            preSeparator = "-rc."
            rank = 0
        } else if version.contains("-rev.") {
            preSeparator = "-rev."
            rank = 2
        } else {
            let fields = version.components(separatedBy: ".")
            guard fields.count == 3 else { return nil }
            var core: [Int] = []
            for field in fields {
                guard let n = Int(field), n >= 0, String(n) == field else { return nil }
                core.append(n)
            }
            return core + [1, 0]
        }

        let parts = version.components(separatedBy: preSeparator)
        guard parts.count == 2 else { return nil }
        let fields = parts[0].components(separatedBy: ".")
        guard fields.count == 3 else { return nil }
        var result: [Int] = []
        for field in fields {
            guard let n = Int(field), n >= 0, String(n) == field else { return nil }
            result.append(n)
        }
        guard let build = Int(parts[1]), build > 0, String(build) == parts[1] else { return nil }
        return result + [rank, build]
    }

    nonisolated static func asset(_ release: Release) -> Asset? {
        guard versionKey(release.version) != nil, release.tag_name == "v" + release.version else { return nil }
        let filename = "lagoon-ios-v\(release.version).ipa"
        let url = "https://github.com/\(repository)/releases/download/\(release.tag_name)/\(filename)"
        return release.assets.first { asset in
            guard asset.name == filename, asset.browser_download_url == url, asset.size > 0,
                  let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71 else { return false }
            return digest.dropFirst(7).allSatisfy { $0.isHexDigit && $0.isASCII }
        }
    }

    private func select() {
        file = nil
        release = nil
        guard let feed, let installed = Self.versionKey(current) else {
            state = ""
            return
        }
        var best = installed
        for item in feed.releases {
            guard !item.prerelease || channel == "preview",
                  let key = Self.versionKey(item.version), best.lexicographicallyPrecedes(key),
                  Self.asset(item) != nil else { continue }
            best = key
            release = item
        }
        state = release == nil ? String(localized: "Up to date") : String(localized: "Update available")
    }

    private func decode(_ data: Data) throws -> Feed {
        guard data.count <= 4 * 1024 * 1024 else { throw UpdateFailure.invalid }
        let doc = try JSONDecoder().decode(Feed.self, from: data)
        guard doc.schemaVersion == 1, doc.repository == Self.repository else { throw UpdateFailure.invalid }
        return doc
    }

    func check(manual: Bool) async {
        guard !loading else { return }
        let now = Date.now.timeIntervalSince1970
        let cache = URL.cachesDirectory.appendingPathComponent(Self.cacheFilename)
        let cached = try? Data(contentsOf: cache)
        if feed == nil, let cached, let parsed = try? decode(cached) {
            feed = parsed
            select()
        }
        if now < prefs.double(forKey: Self.retryKey) || now < prefs.double(forKey: Self.attemptKey) + 60 {
            if manual { state = String(localized: "Retry later") }
            return
        }
        if !manual, feed != nil, now < prefs.double(forKey: Self.nextKey) { return }
        loading = true
        defer { loading = false }
        prefs.set(now, forKey: Self.attemptKey)
        var retry: TimeInterval = 0
        do {
            var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            if let cached, (try? decode(cached)) != nil {
                request.setValue(prefs.string(forKey: Self.etagKey), forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateFailure.invalid }
            if http.statusCode == 304, let cached {
                feed = try decode(cached)
            } else if http.statusCode == 200 {
                let doc = try decode(data)
                try data.write(to: cache, options: .atomic)
                prefs.set(http.value(forHTTPHeaderField: "ETag"), forKey: Self.etagKey)
                feed = doc
            } else {
                let wait = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
                let reset = Double(http.value(forHTTPHeaderField: "X-RateLimit-Reset") ?? "") ?? 0
                retry = max(wait, reset - now)
                throw UpdateFailure.http(http.statusCode)
            }
            select()
            prefs.set(0, forKey: Self.failuresKey)
            prefs.set(now + 21600 + Double.random(in: 0...1800), forKey: Self.nextKey)
        } catch {
            if Task.isCancelled { return }
            let count = min(10, prefs.integer(forKey: Self.failuresKey) + 1)
            prefs.set(count, forKey: Self.failuresKey)
            prefs.set(now + max(retry, min(21600, 60 * pow(2.0, Double(count - 1)))), forKey: Self.retryKey)
            state = error.localizedDescription
        }
    }

    func download() async {
        guard !loading, let release, let asset = Self.asset(release),
              let url = URL(string: asset.browser_download_url) else { return }
        loading = true
        file = nil
        defer { loading = false }
        do {
            let (local, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.url?.scheme == "https",
                  try local.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.size else {
                throw UpdateFailure.invalid
            }
            let digest = try await Task.detached {
                let data = try Data(contentsOf: local, options: .mappedIfSafe)
                return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }.value
            guard self.release?.tag_name == release.tag_name,
                  asset.digest?.lowercased() == digest else {
                throw UpdateFailure.invalid
            }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent(asset.name)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: local, to: target)
            file = target
            state = String(localized: "Download verified")
        } catch {
            state = error.localizedDescription
        }
    }
}

struct UpdateCard: View {
    @Environment(Updater.self) private var updater

    var body: some View {
        @Bindable var model = updater
        Group {
            Picker("Channel", selection: $model.channel) {
                Text("Stable").tag("stable")
                Text("Preview").tag("preview")
            }
            LabeledContent("Installed", value: updater.current)
            HStack {
                Text(updater.state.isEmpty ? String(localized: "Not checked") : updater.state)
                Spacer()
                if updater.loading {
                    ProgressView()
                }
                Button("Check") {
                    Task { await updater.check(manual: true) }
                }
            }
            if let file = updater.file {
                ShareLink(item: file) {
                    Label("Share IPA", systemImage: "square.and.arrow.up")
                }
            } else if let release = updater.release {
                Button(String(format: String(localized: "Download %@"), release.version)) {
                    Task { await updater.download() }
                }
            }
        }
        .disabled(updater.loading)
    }
}
