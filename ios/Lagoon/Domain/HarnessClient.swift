import Foundation

// The client is bound to one authenticated Harness generation. Remote IDs in
// this interface are local to that generation. Only SessionKey crosses sources.
enum HarnessProtocol: String, Codable, CaseIterable, Sendable {
    case native = "OPENCODE_NATIVE", dsh = "DSH", codex = "CODEX"
    case openCodeACP = "OPENCODE_ACP", antigravity = "ANTIGRAVITY_ACP"

    var name: String {
        switch self {
        case .native: "OpenCode 2.x Native"
        case .dsh: "DeepSeek Harness"
        case .codex: "Codex"
        case .openCodeACP: "OpenCode ACP"
        case .antigravity: "Antigravity ACP"
        }
    }

    var channelBound: Bool { self == .codex || self == .openCodeACP || self == .antigravity }
}

struct DeviceHarness: Identifiable, Codable, Hashable, Sendable {
    var id = UUID().uuidString
    var protocolKind: HarnessProtocol
    var enabled = true
    var notifications = false
    var registrationPath: String?
    var launchCommand = "dsh"
    var workingDirectory = ""

    var name: String {
        if let path = registrationPath, protocolKind == .native {
            return "\(protocolKind.name) · \(path)"
        }
        return protocolKind.name
    }
}

struct SessionKey: Codable, Hashable, Sendable, Identifiable {
    let harnessID: String
    let sessionID: String
    var id: Self { self }
}

struct Workspace: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var directory: String
    var name: String
}

struct RemoteSession: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var title: String
    var directory: String
    var workspaceID: String?
    var parentID: String?
    var updated = Date()
    var archived = false
    var revertedAt: String?
    var lastOutcome: RunPhase?
    var outcomeTime: Date?
    var turnID: String?
}

struct SessionPage: Sendable {
    var sessions: [RemoteSession]
    var cursor: String?
}

enum RunPhase: String, Codable, Hashable, Sendable {
    case idle, queued, running, tool, testing, subagent, permission, question, stopping
    case completed, failed, stopped, unknown

    var active: Bool {
        switch self {
        case .running, .tool, .testing, .subagent, .permission, .question, .stopping: true
        default: false
        }
    }

    var terminal: Bool { self == .completed || self == .failed || self == .stopped }
}

struct RunEvidence: Sendable {
    var sessionID: String
    var phase: RunPhase
    var turnID: String?
    var time = Date()
    var eventID: String?
    var started = false
}

struct RunInventory: Sendable {
    enum Coverage: Sendable { case complete, observed, unavailable }
    var coverage: Coverage
    var runs: [RunEvidence]
}

struct TimelinePart: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case user, assistant, reasoning, tool, code, file, notice, error, patch
    }
    var id: String
    var messageID: String
    var kind: Kind
    var text: String
    var title: String?
    var input: String?
    var status: String?
    var childID: String?
    var time: Date?
    var truncated = false
}

struct HistoryPage: Sendable {
    var parts: [TimelinePart]
    var cursor: String?
}

struct QueueItem: Identifiable, Sendable, Equatable {
    var id: String
    var text: String
    var delivery: Delivery
    var hasAttachments = false
}

struct ReviewChoice: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var label: String
    var destructive = false
    var persistent = false
}

struct ReviewField: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var prompt: String
    var choices: [ReviewChoice] = []
    var multiple = false
    var allowText = false
    var required = true
}

struct ReviewRequest: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case permission, question, hostOnly }
    var id: String
    var sessionID: String
    var kind: Kind
    var title: String
    var detail: String
    var directory: String
    var choices: [ReviewChoice] = []
    var fields: [ReviewField] = []
    var scope: [String] = []
    var turnID: String?
    var deadline: Date?
    var durable = false
    var canDismiss = false
    // Only compare this in memory. It must never be treated as authorization.
    var revision: String?
}

enum ReviewAnswer: Sendable, Equatable {
    case decision(String)
    case answers([[String]])
    case reject
}

struct FileChange: Identifiable, Sendable {
    var path: String
    var patch: String
    var additions = 0
    var deletions = 0
    var binary = false
    var truncated = false
    var expired = false
    var id: String { path }
}

struct ModelChoice: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var provider: String?
    var variant: String?
}

struct ComposerOptions: Sendable {
    var models: [ModelChoice] = []
    var agents: [String] = []
    var commands: [String] = []
}

enum Delivery: String, Sendable, Codable { case queue, steer }

struct PromptAttachment: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var mime: String
    var data: Data
}

struct Prompt: Codable, Equatable, Sendable {
    var id: String
    var text: String
    var delivery: Delivery = .queue
    var agent: String?
    var model: ModelChoice?
    var command: String?
    var references: [String] = []
    var attachments: [PromptAttachment] = []
    var expectedTurnID: String?
}

struct Admission: Sendable {
    var turnID: String?
    var phase: RunPhase = .queued
}

enum SessionMutation: Sendable {
    case rename(String)
    case archive(Bool)
    case fork
    case revert(String)
    case unrevert
}

enum HarnessFeature: Hashable, Sendable {
    case list, create, history, send, interrupt, queue, steer, changes, files, references
    case images, textFiles, models, agents, commands, rename, archive, restore, fork, revert, unrevert
}

enum HarnessEvent: Sendable {
    case run(RunEvidence)
    case part(sessionID: String, part: TimelinePart, append: Bool)
    case review(ReviewRequest)
    case resolved(sessionID: String, requestID: String)
    case refresh(sessionID: String?)
}

enum ClientFailure: Error, Equatable, Sendable {
    case unsupported, invalidResponse, deliveryUnknown, stale, expired, disconnected, unauthorized
    case invalidInput, tooLarge, unavailable, rejected(Int)
}

protocol HarnessClient: Sendable {
    func capabilities() async -> Set<HarnessFeature>
    func events() async throws -> AsyncThrowingStream<HarnessEvent, Error>
    func workspaces() async throws -> [Workspace]
    func sessions(cursor: String?) async throws -> SessionPage
    func session(_ id: String) async throws -> RemoteSession
    func inventory(tracking: [String: String]) async throws -> RunInventory
    func history(_ session: RemoteSession, cursor: String?) async throws -> HistoryPage
    func inbox(_ session: RemoteSession) async throws -> [QueueItem]
    func reviews(_ session: RemoteSession) async throws -> [ReviewRequest]
    func reviewPresentation(_ request: ReviewRequest, visible: Bool) async throws -> Date?
    func reply(_ request: ReviewRequest, answer: ReviewAnswer) async throws
    func create(directory: String, workspaceID: String?, title: String) async throws -> RemoteSession
    func options(_ session: RemoteSession) async throws -> ComposerOptions
    func send(_ prompt: Prompt, to session: RemoteSession) async throws -> Admission
    func interrupt(_ session: RemoteSession, turnID: String?) async throws
    func changes(_ session: RemoteSession) async throws -> [FileChange]
    func mutate(_ action: SessionMutation, session: RemoteSession) async throws -> RemoteSession?
    func close() async
}

extension HarnessClient {
    func options(_ session: RemoteSession) async throws -> ComposerOptions { ComposerOptions() }
    func changes(_ session: RemoteSession) async throws -> [FileChange] { throw ClientFailure.unsupported }
    func mutate(_ action: SessionMutation, session: RemoteSession) async throws -> RemoteSession? {
        throw ClientFailure.unsupported
    }
    func inbox(_ session: RemoteSession) async throws -> [QueueItem] { throw ClientFailure.unsupported }
    func reviewPresentation(_ request: ReviewRequest, visible: Bool) async throws -> Date? { request.deadline }
}
