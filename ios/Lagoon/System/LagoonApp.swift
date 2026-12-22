import SwiftUI
import UIKit

@main
struct LagoonApp: App {
    @UIApplicationDelegateAdaptor(LagoonDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup(for: SessionKey.self) { $key in
            RootView(initial: key)
                .environment(delegate.store)
                .environment(delegate.system)
                .environment(delegate.connection)
                .environment(delegate.updater)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                Task { await delegate.updater.check(manual: false) }
            }
        }
    }
}

@MainActor
final class LagoonDelegate: NSObject, UIApplicationDelegate {
    let system = SystemCoordinator()
    let connection = ConnectionController()
    let updater = Updater()
    let store: SessionStore

    override init() {
        let pool = connection.pool
        store = SessionStore(io: ProtectedLibrary(), surfaces: system, lease: { device, auth, challenge in
            guard let pin = device.pin, device.enabled else { throw ClientFailure.stale }
            return try await pool.lease(deviceID: device.id, host: device.address.host, port: device.address.port,
                                        username: device.address.username, hostKey: pin, credentialID: device.credentialID,
                                        authentication: auth, challenge: challenge)
        }, attach: { harness, lease in
            if harness.protocolKind == .native {
                return OpenCodeClient(try await lease.openCode(registrationPath: harness.registrationPath))
            }
            return try await AdditionalHarnesses.connect(harness, lease: lease)
        })
        super.init()
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The SwiftUI root can have a sheet or an inspector above it. Cover
        // the entire scene for the app switcher, including presented forms.
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(hideContent(_:)),
                                  name: UIScene.willDeactivateNotification, object: nil)
        notifications.addObserver(self, selector: #selector(showContent(_:)),
                                  name: UIScene.didActivateNotification, object: nil)
        system.register(store)
        if application.isProtectedDataAvailable { store.load() }
        return true
    }

    private final class PrivacyCover: UIView {}

    @objc private func hideContent(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        for window in scene.windows where window.windowLevel == .normal && !window.isHidden {
            guard !window.subviews.contains(where: { $0 is PrivacyCover }) else { continue }
            let cover = PrivacyCover(frame: window.bounds)
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.backgroundColor = .systemBackground
            cover.isUserInteractionEnabled = false
            window.addSubview(cover)
        }
    }

    @objc private func showContent(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        for window in scene.windows {
            for cover in window.subviews where cover is PrivacyCover { cover.removeFromSuperview() }
        }
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        connection.cancel()
        store.lock()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        store.load()
        if !store.activeWindows.isEmpty { store.resume() }
        system.activated()
    }
}
