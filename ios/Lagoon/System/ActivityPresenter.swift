import Foundation
import Observation
#if LAGOON_LIVE
import ActivityKit
#endif

@Observable @MainActor
final class ActivityPresenter {
    private(set) var available = false
    private(set) var failed = false
    var installed: Bool {
        #if LAGOON_LIVE
        if let folder = Bundle.main.builtInPlugInsURL {
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent("LagoonActivity.appex").path)
        }
        return false
        #else
        false
        #endif
    }
    #if LAGOON_LIVE
    private var ownerID: String?
    private var observer: Task<Void, Never>?
    private var last: TaskAttributes.ContentState?
    private var updates: Task<Void, Never>?
    private let authorization = ActivityAuthorizationInfo()
    private var authorizedStart: UUID?
    var onEnd: ((UUID) -> Void)?

    init() {
        available = installed && authorization.areActivitiesEnabled
        Task { [weak self, authorization] in
            for await value in authorization.activityEnablementUpdates {
                self?.available = self?.installed == true && value
            }
        }
    }

    func authorizeStart(_ reference: UUID) { authorizedStart = reference }

    private func observe(_ activity: Activity<TaskAttributes>) {
        observer?.cancel()
        observer = Task {
            for await state in activity.activityStateUpdates {
                if state == .dismissed || state == .ended {
                    if ownerID == activity.id {
                        ownerID = nil
                        onEnd?(activity.attributes.reference)
                    }
                    return
                }
            }
        }
    }

    func update(_ follow: FollowedRun?, run: RunRecord?) {
        let previous = updates
        let start = authorizedStart
        authorizedStart = nil
        updates = Task {
            await previous?.value
            await publish(follow, run: run, canStart: start != nil && start == follow?.id)
        }
    }

    // Activity handles are not Sendable. Reacquire the current handle on
    // ActivityKit's executor and let a concurrent user dismissal win.
    @concurrent private static func deliver(id: String, state: TaskAttributes.ContentState?,
                                            staleDate: Date?, ending: Bool) async {
        guard let activity = Activity<TaskAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let state {
            let content = ActivityContent(state: state, staleDate: staleDate)
            if ending {
                await activity.end(content, dismissalPolicy: .after(Date().addingTimeInterval(900)))
            } else {
                await activity.update(content)
            }
        } else {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func publish(_ follow: FollowedRun?, run: RunRecord?, canStart: Bool) async {
        let active = Activity<TaskAttributes>.activities
        for item in active where item.attributes.reference != follow?.id {
            if ownerID == item.id { ownerID = nil; last = nil }
            await Self.deliver(id: item.id, state: nil, staleDate: nil, ending: true)
        }
        guard let follow, let run else { return }
        let observed = run.phase.terminal && !run.stale ? run.phase : run.display
        let phase: TaskAttributes.Phase = switch observed {
        case .unknown: .stale
        case .running: .working
        default: TaskAttributes.Phase(rawValue: observed.rawValue) ?? .stale
        }
        let value = TaskAttributes.ContentState(phase: phase, since: follow.since, verified: run.verified)
        let ending = observed.terminal || observed == .idle || observed == .queued
        let staleDate = ending ? nil : (run.stale ? Date() : run.verified.addingTimeInterval(90))
        defer { if ending { onEnd?(follow.id) } }
        if let item = active.first(where: { $0.attributes.reference == follow.id }) {
            if ending {
                ownerID = nil
                last = nil
                await Self.deliver(id: item.id, state: value, staleDate: nil, ending: true)
            } else {
                if ownerID != item.id { ownerID = item.id; observe(item) }
                if last?.phase == phase, let date = last?.verified, value.verified.timeIntervalSince(date) < 20 { return }
                last = value
                await Self.deliver(id: item.id, state: value, staleDate: staleDate, ending: false)
            }
        } else if canStart, available, !ending, !run.stale {
            do {
                let content = ActivityContent(state: value, staleDate: staleDate)
                let item = try Activity.request(attributes: TaskAttributes(reference: follow.id), content: content, pushType: nil)
                ownerID = item.id
                last = value
                failed = false
                observe(item)
            } catch {
                failed = true
                onEnd?(follow.id)
            }
        } else if !ending {
            onEnd?(follow.id)
        }
    }
    #else
    var onEnd: ((UUID) -> Void)?
    func authorizeStart(_ reference: UUID) {}
    func update(_ follow: FollowedRun?, run: RunRecord?) {}
    #endif
}
