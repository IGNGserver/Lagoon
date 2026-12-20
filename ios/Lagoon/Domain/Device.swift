import Foundation

struct SSHAddress: Codable, Equatable, Sendable {
    var host = ""
    var port = 22
    var username = ""

    static func parse(_ input: String, username: String, port: String) throws -> Self {
        let parts = input.split(whereSeparator: \.isWhitespace).map(String.init)
        var raw: String
        var portText = port.isEmpty ? "22" : port
        switch parts.count {
        case 1: raw = parts[0]
        case 2 where parts[0] == "ssh": raw = parts[1]
        case 4 where parts[0] == "ssh" && parts[1] == "-p":
            raw = parts[3]
            portText = parts[2]
        default: throw SSHTransportError.invalidEndpoint
        }
        var user = username
        if let at = raw.lastIndex(of: "@") {
            user = String(raw[..<at])
            raw = String(raw[raw.index(after: at)...])
        }
        if raw.hasPrefix("["), let end = raw.firstIndex(of: "]") {
            let suffix = raw[raw.index(after: end)...]
            if !suffix.isEmpty {
                guard suffix.hasPrefix(":"), parts.count < 4 else { throw SSHTransportError.invalidEndpoint }
                portText = String(suffix.dropFirst())
            }
            raw = String(raw[raw.index(after: raw.startIndex)..<end])
        } else if raw.filter({ $0 == ":" }).count == 1, let colon = raw.firstIndex(of: ":") {
            guard parts.count < 4 else { throw SSHTransportError.invalidEndpoint }
            portText = String(raw[raw.index(after: colon)...])
            raw = String(raw[..<colon])
        }
        guard let number = Int(portText), (1...65535).contains(number),
              !raw.isEmpty, !user.isEmpty, !raw.hasPrefix("-"), !user.hasPrefix("-"),
              raw.utf8.count <= 255, user.utf8.count <= 255,
              raw.allSatisfy({ $0.isLetter || $0.isNumber || "-_.:%".contains($0) }),
              user.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) })
        else { throw SSHTransportError.invalidEndpoint }
        return SSHAddress(host: raw, port: number, username: user)
    }
}

enum LoginMethod: String, Codable, Sendable, CaseIterable { case password, key, keyFirst, interactive }

struct LoginSecret: Codable, Sendable {
    var password = ""
    var privateKey = ""
    var passphrase = ""

    func authentication(_ method: LoginMethod) throws -> SSHAuthentication {
        let phrase = passphrase.isEmpty ? nil : passphrase
        switch method {
        case .interactive: return .interactive
        case .password where !password.isEmpty: return .password(password)
        case .key where !privateKey.isEmpty: return .key(privateKey: privateKey, passphrase: phrase)
        case .keyFirst where !privateKey.isEmpty && !password.isEmpty:
            return .keyFirst(privateKey: privateKey, passphrase: phrase, password: password)
        default: throw SSHTransportError.authentication
        }
    }
}

struct SshDevice: Identifiable, Codable, Equatable, Sendable {
    var id = "ssh-" + UUID().uuidString.lowercased()
    var name: String
    var address: SSHAddress
    var method: LoginMethod = .password
    var credentialID = UUID().uuidString
    var pin: SSHHostKey?
    var enabled = true
    var harnesses: [DeviceHarness] = []
    var discovery: SSHDiscovery?
    var discoveredAt: Date?

    mutating func insert(_ candidate: DeviceHarness) -> String {
        if let existing = harnesses.first(where: { $0.protocolKind == candidate.protocolKind &&
            $0.registrationPath == candidate.registrationPath }) { return existing.id }
        harnesses.append(candidate)
        return candidate.id
    }
}

struct DeviceGroup: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var members: Set<String>
}

struct DeviceGraph: Codable, Equatable, Sendable {
    var devices: [SshDevice] = []
    var groups: [DeviceGroup] = []
    var refreshEnabled = false

    func route(_ id: String) -> (SshDevice, DeviceHarness)? {
        for device in devices where device.enabled {
            if let h = device.harnesses.first(where: { $0.id == id && $0.enabled }) { return (device, h) }
        }
        return nil
    }

    mutating func replace(_ device: SshDevice) throws {
        let ids = device.harnesses.map(\.id)
        guard Set(ids).count == ids.count, !device.name.isEmpty,
              !devices.contains(where: { $0.id != device.id && !$0.harnesses.filter { ids.contains($0.id) }.isEmpty })
        else { throw ClientFailure.invalidInput }
        var slots = Set<[String]>()
        for h in device.harnesses {
            guard h.protocolKind == .native || h.registrationPath == nil,
                  slots.insert([h.protocolKind.rawValue, h.registrationPath ?? ""]).inserted
            else { throw ClientFailure.invalidInput }
        }
        if let i = devices.firstIndex(where: { $0.id == device.id }) {
            var updated = device
            if updated.address != devices[i].address {
                updated.pin = nil
                updated.discovery = nil
                updated.discoveredAt = nil
            }
            devices[i] = updated
        } else { devices.append(device) }
    }

    mutating func remove(_ id: String) {
        devices.removeAll { $0.id == id }
        for i in groups.indices { groups[i].members.remove(id) }
    }
}

enum InputPolicy {
    static let byteLimit = 20 * 1_024 * 1_024

    static func relativePath(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { throw SSHTransportError.invalidPath }
        return path
    }

    static func validate(_ items: [PromptAttachment]) throws {
        var size = 0
        for item in items {
            guard !item.name.isEmpty, !item.data.isEmpty,
                  ["image/jpeg", "image/png", "image/gif", "image/webp", "text/plain"].contains(item.mime),
                  item.mime != "text/plain" || String(data: item.data, encoding: .utf8) != nil
            else { throw ClientFailure.invalidInput }
            size += item.data.count
            guard size <= byteLimit else { throw ClientFailure.tooLarge }
        }
    }
}

extension Prompt {
    static func draft() -> Self {
        let time = UInt64(Date().timeIntervalSince1970 * 1000)
        let prefix = String(format: "%012llx", (time << 12) & 0xffff_ffff_ffff)
        let tail = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)
        return Prompt(id: "msg_" + prefix + tail, text: "")
    }

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            attachments.isEmpty && references.isEmpty && command == nil
    }
}
