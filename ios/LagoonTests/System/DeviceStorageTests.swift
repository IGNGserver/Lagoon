import ActivityKit
import Foundation
import XCTest
@testable import Lagoon

final class DeviceStorageTests: XCTestCase {
    func testRedactedActivitySchemaFitsBudget() throws {
        let value = TaskAttributes(reference: UUID())
        let state = TaskAttributes.ContentState(phase: .permission, since: Date(), verified: Date())
        let encoded = try JSONEncoder().encode(value) + JSONEncoder().encode(state)
        XCTAssertLessThan(encoded.count, 1024)
        XCTAssertEqual(value.url.flatMap(TaskLedger.reference(from:)), value.reference)
        let text = String(decoding: encoded, as: UTF8.self)
        for field in ["sessionID", "title", "command", "password", "directory", "host", "question", "detail"] {
            XCTAssertFalse(text.contains(field))
        }
    }

    @MainActor func testSealedDraftSurvivesRelaunchAndCacheEviction() async throws {
        let folder = URL.applicationSupportDirectory.appendingPathComponent(UUID().uuidString)
        let local = ProtectedLibrary(directory: folder, keyID: UUID().uuidString)
        let key = SessionKey(harnessID: "test", sessionID: UUID().uuidString)
        var library = try local.load()
        library.sessions[key] = RemoteSession(id: key.sessionID, title: "private-title", directory: "/work")
        try local.save(library, retiring: [])
        let prompt = Prompt(id: "id", text: "unique-test-message")
        try local.saveDraft(prompt, key: key)
        try local.cache(Timeline(), key: key)
        local.lock()
        let bytes = try Data(contentsOf: folder.appendingPathComponent("Library.sqlite"))
        for field in ["unique-test-message", "private-title", key.sessionID] {
            XCTAssertNil(bytes.range(of: Data(field.utf8)))
        }
        let loaded = try local.load()
        XCTAssertEqual(loaded.sessions[key]?.title, "private-title")
        try local.clearCache()
        XCTAssertEqual(try local.draft(key), prompt)
        XCTAssertEqual(try local.cacheSize(), 0)
        try local.save(Library(), retiring: [key.harnessID])
        XCTAssertNil(try local.draft(key))
        local.lock()
        try FileManager.default.removeItem(at: folder)
    }
}
