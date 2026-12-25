import BackgroundTasks
import SwiftUI
import UserNotifications

@main
struct FrequencyPhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var store = PhoneStore.shared

    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environment(store)
                .onOpenURL { url in
                    if let p = Link.Pairing(qr: url.absoluteString) { store.pair(p) }
                }
        }
        .onChange(of: phase) { _, p in
            switch p {
            case .active: store.foreground()
            case .background: store.background(); AppDelegate.scheduleCheck(); FanslyWeb.shared.backgrounded()
            default: break
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let checkID = "local.frequency.phone.check"

    func application(_ app: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        // iOS wakes the app now and then (it decides when — usually every 15 min to a few hours) to check
        // for messages. Free Apple accounts can't get instant push notifications; this is the next best.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.checkID, using: nil) { task in
            Self.scheduleCheck()
            Task { @MainActor in
                task.expirationHandler = { task.setTaskCompleted(success: false) }
                PhoneStore.shared.backgroundCheck { task.setTaskCompleted(success: true) }
            }
        }
        return true
    }

    static func scheduleCheck() {
        let r = BGAppRefreshTaskRequest(identifier: checkID)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    // Show notifications while the app is open too, except for the chat on screen.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        let id = (n.request.content.userInfo["chat_id"] as? NSNumber)?.int64Value
        let open = await MainActor.run { PhoneStore.shared.openChat }
        return id != nil && id == open ? [] : [.banner, .list, .sound]
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard let id = (r.notification.request.content.userInfo["chat_id"] as? NSNumber)?.int64Value else { return }
        await MainActor.run { PhoneNav.shared.open(chatID: id) }
    }
}

/// Lets a notification tap open its chat.
@MainActor
@Observable
final class PhoneNav {
    static let shared = PhoneNav()
    var path: [Int64] = []
    var tab = ""
    func open(chatID: Int64) { path = [chatID] }
}
