import CryptoKit
import Foundation
import Security
import SQLite3

private enum LocalError: Error { case keychain, database, corrupt }

private enum PrivateKeychain {
    static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: id,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Lagoon") + ".local.v1",
         kSecAttrSynchronizable as String: false]
    }

    static func read(_ id: String) throws -> Data? {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw LocalError.keychain }
        return data
    }

    static func add(_ data: Data, id: String) throws {
        var attributes = query(id)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = data
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw LocalError.keychain }
    }

    static func delete(_ id: String) throws {
        let result = SecItemDelete(query(id) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw LocalError.keychain }
    }
}

/// A random Keychain key seals every record, with its kind and local scope
/// authenticated too. Opening a database without the key never resets it.
@MainActor
final class ProtectedLibrary: LibraryIO {
    private var db: OpaquePointer?
    private var key: SymmetricKey?
    private let root: URL
    private let keyID: String

    init(directory: URL? = nil, keyID: String = "library-key.v1") {
        self.root = directory ?? URL.applicationSupportDirectory.appending(path: "Lagoon", directoryHint: .isDirectory)
        self.keyID = keyID
    }

    private func open() throws {
        guard db == nil else { return }
        var folder = root
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        try fm.setAttributes(attributes, ofItemAtPath: folder.path)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        let file = folder.appending(path: "Library.sqlite")
        if let data = try PrivateKeychain.read(keyID) {
            guard data.count == 32 else { throw LocalError.corrupt }
            key = SymmetricKey(data: data)
        } else {
            guard !fm.fileExists(atPath: file.path) else { throw LocalError.keychain }
            let fresh = SymmetricKey(size: .bits256)
            try PrivateKeychain.add(fresh.withUnsafeBytes { Data($0) }, id: keyID)
            key = fresh
        }
        do {
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
            else { throw LocalError.database }
            try fm.setAttributes(attributes, ofItemAtPath: file.path)
            try execute("""
                PRAGMA journal_mode=DELETE;
                PRAGMA secure_delete=ON;
                CREATE TABLE IF NOT EXISTS records(
                  kind TEXT, source TEXT, item TEXT, payload BLOB NOT NULL,
                  PRIMARY KEY(kind, source, item)
                );
                """)
        } catch { lock(); throw error }
    }

    func lock() {
        if let db { sqlite3_close_v2(db) }
        db = nil
        key = nil
    }

    private func execute(_ sql: String) throws {
        guard let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw LocalError.database }
    }

    private func statement<T>(_ sql: String, values: [String] = [], blob: Data? = nil,
                              _ read: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK, let handle else { throw LocalError.database }
        defer { sqlite3_finalize(handle) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            guard !value.utf8.contains(0), sqlite3_bind_text(handle, Int32(i + 1), value, -1, transient) == SQLITE_OK
            else { throw LocalError.database }
        }
        if let blob {
            let result = blob.withUnsafeBytes { bytes in
                sqlite3_bind_blob64(handle, Int32(values.count + 1), bytes.baseAddress, UInt64(bytes.count), transient)
            }
            guard result == SQLITE_OK else { throw LocalError.database }
        }
        return try read(handle)
    }

    private func change(_ sql: String, _ values: [String], blob: Data? = nil) throws {
        try statement(sql, values: values, blob: blob) { stmt in
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LocalError.database }
        }
    }

    private func put<T: Encodable>(_ value: T, scope: [String]) throws {
        guard let key else { throw LocalError.keychain }
        let data = try JSONEncoder().encode(value)
        let sealed = try AES.GCM.seal(data, using: key, authenticating: JSONEncoder().encode(scope))
        guard let bytes = sealed.combined else { throw LocalError.corrupt }
        try change("INSERT OR REPLACE INTO records(kind,source,item,payload) VALUES (?,?,?,?)", scope, blob: bytes)
    }

    private func get<T: Decodable>(_ scope: [String]) throws -> T? {
        guard let key else { throw LocalError.keychain }
        return try statement("SELECT payload FROM records WHERE kind=? AND source=? AND item=?", values: scope) { stmt in
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW, let raw = sqlite3_column_blob(stmt, 0) else { throw LocalError.corrupt }
            let bytes = Data(bytes: raw, count: Int(sqlite3_column_bytes(stmt, 0)))
            let box = try AES.GCM.SealedBox(combined: bytes)
            let data = try AES.GCM.open(box, using: key, authenticating: JSONEncoder().encode(scope))
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    private func scope(_ kind: String, _ session: SessionKey) throws -> [String] {
        guard let key else { throw LocalError.keychain }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(session.sessionID.utf8), using: key)
        return [kind, session.harnessID, Data(mac).base64EncodedString()]
    }

    func load() throws -> Library {
        try open()
        return try get(["library.v1", "", ""]) ?? Library()
    }

    func save(_ library: Library, retiring ids: Set<String>) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try put(library, scope: ["library.v1", "", ""])
            for id in ids { try change("DELETE FROM records WHERE source=?", [id]) }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func secret(_ id: String) throws -> LoginSecret {
        guard let data = try PrivateKeychain.read("auth." + id) else { throw SSHTransportError.authentication }
        return try JSONDecoder().decode(LoginSecret.self, from: data)
    }

    func setSecret(_ value: LoginSecret?, id: String) throws {
        if let value { try PrivateKeychain.add(JSONEncoder().encode(value), id: "auth." + id) }
        else { try PrivateKeychain.delete("auth." + id) }
    }

    func draft(_ key: SessionKey) throws -> Prompt? { try get(scope("draft", key)) }

    func saveDraft(_ prompt: Prompt?, key: SessionKey) throws {
        let index = try scope("draft", key)
        if let prompt { try put(prompt, scope: index) }
        else { try change("DELETE FROM records WHERE kind=? AND source=? AND item=?", index) }
    }

    func cached(_ key: SessionKey) throws -> Timeline? { try get(scope("history", key)) }

    func cache(_ value: Timeline, key: SessionKey) throws {
        try put(value, scope: scope("history", key))
        try execute("""
            DELETE FROM records WHERE rowid IN (
              SELECT rowid FROM (
                SELECT rowid, SUM(length(payload)) OVER (ORDER BY rowid DESC) AS size
                FROM records WHERE kind='history'
              ) WHERE size > 67108864
            )
            """)
    }

    func cacheSize() throws -> Int {
        try statement("SELECT SUM(length(payload)) FROM records WHERE kind='history'") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw LocalError.database }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    func clearCache() throws { try execute("DELETE FROM records WHERE kind='history'") }
}
