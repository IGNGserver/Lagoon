import BackgroundTasks
import Foundation
import Observation
import UIKit
@preconcurrency import UserNotifications

@MainActor @Observable
final class SystemCoordinator: NSObject, SystemSurfaces, UNUserNotificationCenterDelegate {
    let activity = ActivityPresenter()
    private let center = UNUserNotificationCenter.current()
    private(set) var permission: UNAuthorizationStatus = .notDetermined
    weak var store: SessionStore?
    private var refreshID: String?
    private var pendingAction: (UUID, String)?
    private var pendingDelivery: [UUID: Task<Void, Never>] = [:]
    private var refreshWork: Task<Void, Never>?

    func register(_ store: SessionStore) {
        self.store = store
        activity.onEnd = { [weak store] id in
            if store?.library.ledger.followed?.id == id { store?.follow(nil) }
        }
        center.delegate = self
        let remind = UNNotificationAction(identifier: "remind", title: String(localized: "Remind in 5 Minutes"),
                                          options: [.authenticationRequired], icon: .init(systemImageName: "clock"))
        let read = UNNotificationAction(identifier: "read", title: String(localized: "Mark as Read"),
                                        options: [.authenticationRequired], icon: .init(systemImageName: "checkmark"))
        func category(_ id: String, _ actions: [UNNotificationAction] = []) -> UNNotificationCategory {
            UNNotificationCategory(identifier: "LAGOON_" + id, actions: actions, intentIdentifiers: [], options: [])
        }
        center.setNotificationCategories([
            category("APPROVAL", [remind]), category("QUESTION", [remind]), category("ATTENTION"),
            category("FINISHED", [read]), category("FAILED", [read]), category("REMINDER")
        ])
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        if let id = ids?.first, id == (Bundle.main.bundleIdentifier ?? "") + ".refresh",
           BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
               MainActor.assumeIsolated {
                   guard let self else { task.setTaskCompleted(success: false); return }
                   self.perform(task)
               }
           }) { refreshID = id }
        Task { await checkPermission() }
    }

    var supportsRefresh: Bool { refreshID != nil }

    func checkPermission(request: Bool = false) async {
        if request && permission == .notDetermined { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
        permission = await withCheckedContinuation { continuation in
            center.getNotificationSettings { continuation.resume(returning: $0.authorizationStatus) }
        }
    }

    func authorizeStart(_ id: UUID) { activity.authorizeStart(id) }
    func update(_ follow: FollowedRun?, run: RunRecord?) { activity.update(follow, run: run) }

    func notify(_ notice: Notice) {
        guard permission == .authorized || permission == .provisional || permission == .ephemeral else { return }
        schedule(notice, reminder: false)
    }

    private func schedule(_ notice: Notice, reminder: Bool) {
        let content = UNMutableNotificationContent()
        content.threadIdentifier = notice.thread.uuidString
        content.title = "Lagoon"
        content.interruptionLevel = .active
        content.sound = .default
        if reminder {
            content.categoryIdentifier = "LAGOON_REMINDER"
            content.body = String(localized: "Check the latest task status.")
        } else {
            switch notice.phase {
            case .permission, .question:
                let permission = notice.phase == .permission
                content.categoryIdentifier = notice.remindable ? (permission ? "LAGOON_APPROVAL" : "LAGOON_QUESTION") : "LAGOON_ATTENTION"
                content.body = permission ? String(localized: "A task is waiting for permission.") : String(localized: "A task needs an answer.")
            case .completed:
                content.categoryIdentifier = "LAGOON_FINISHED"
                content.body = String(localized: "A task finished.")
                content.interruptionLevel = .passive
                content.sound = nil
            case .failed:
                content.categoryIdentifier = "LAGOON_FAILED"
                content.body = String(localized: "A task failed. Details are available.")
            default: return
            }
        }
        let id = notice.id
        let request = UNNotificationRequest(identifier: id.uuidString, content: content,
                                             trigger: reminder ? UNTimeIntervalNotificationTrigger(timeInterval: 300, repeats: false) : nil)
        pendingDelivery[id] = Task {
            defer { pendingDelivery[id] = nil }
            guard !Task.isCancelled else { return }
            try? await center.add(request)
            if Task.isCancelled { remove([id]) }
        }
    }

    func remove(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids { pendingDelivery.removeValue(forKey: id)?.cancel() }
        center.removePendingNotificationRequests(withIdentifiers: ids.map(\.uuidString))
        center.removeDeliveredNotifications(withIdentifiers: ids.map(\.uuidString))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = UUID(uuidString: response.notification.request.identifier) else { return }
        let action = response.actionIdentifier
        await handle(id, action)
    }

    private func handle(_ id: UUID, _ action: String) {
        guard let store, !store.locked else { pendingAction = (id, action); return }
        guard let notice = store.library.ledger.notices.first(where: { $0.id == id }), store.enabledAlerts(notice.session) else { return }
        switch action {
        case UNNotificationDefaultActionIdentifier: store.open(id)
        case "read": store.markRead(id)
        case "remind" where notice.remindable && notice.requestID != nil: schedule(notice, reminder: true)
        default: break
        }
    }

    func activated() {
        refreshWork?.cancel()
        if let (id, action) = pendingAction { pendingAction = nil; handle(id, action) }
        Task { await checkPermission() }
    }

    func scheduleRefresh() {
        guard let refreshID, let store else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshID)
        guard store.library.graph.refreshEnabled, store.library.ledger.runs.contains(where: {
            store.library.reconnect.contains($0.key.harnessID) && ($0.value.witnessed || !$0.value.requests.isEmpty || $0.value.pendingInput)
        }) else { return }
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func perform(_ task: BGTask) {
        guard UIApplication.shared.isProtectedDataAvailable, let store, refreshWork == nil else {
            task.setTaskCompleted(success: false)
            return
        }
        store.load()
        let completion = RefreshCompletion(task)
        let work = Task { [weak self] in
            let success = await store.backgroundRefresh()
            self?.scheduleRefresh()
            self?.refreshWork = nil
            completion.finish(success)
        }
        refreshWork = work
        task.expirationHandler = {
            work.cancel()
            Task { @MainActor in completion.finish(false) }
        }
        Task {
            try? await Task.sleep(for: .seconds(15))
            if !completion.finished { work.cancel(); completion.finish(false) }
        }
    }
}

@MainActor
private final class RefreshCompletion {
    private let task: BGTask
    private(set) var finished = false
    init(_ task: BGTask) { self.task = task }
    func finish(_ success: Bool) {
        guard !finished else { return }
        finished = true
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
    }
}
