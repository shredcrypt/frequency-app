import AppKit
import SwiftUI

/// Notification preferences, set in Settings → Notifications.
enum NotifPrefs {
    /// Settings rows: key, name, the networks it covers.
    static let apps: [(key: String, name: String, networks: [String])] = [
        ("mail", "Email", ["gmail", "imap"]),
        ("whatsapp", "WhatsApp", ["whatsapp"]),
        ("signal", "Signal", ["signal"]),
        ("telegram", "Telegram", ["telegram"]),
        ("imessage", "iMessage", ["imessage"]),
        ("fanvue", "Fanvue", ["fanvue"]),
        ("messenger", "Messenger", ["messenger"]),
        ("linkedin", "LinkedIn", ["linkedin"]),
        ("instagram", "Instagram", ["instagram"]),
        ("fansly", "Fansly", ["fansly"]),
        ("wechat", "WeChat", ["wechat"]),
    ]

    static func key(for network: String) -> String {
        apps.first { $0.networks.contains(network) }?.key ?? network
    }

    /// Every app stays on screen until you close it or read the chat.
    static func sticky(_ network: String) -> Bool {
        true
    }

    /// One-time migration: ensure every app's notifications stay persistent on screen.
    static func ensureAllPersistent() {
        let migratedKey = "notif.migration.allPersistent.v1"
        guard !UserDefaults.standard.bool(forKey: migratedKey) else { return }
        for app in apps {
            UserDefaults.standard.set(true, forKey: "notif.sticky.\(app.key)")
        }
        UserDefaults.standard.set(true, forKey: "notif.migration.whatsappPersistent.v1")
        UserDefaults.standard.set(true, forKey: migratedKey)
        AppLog.write("notify: set all notifications to persistent")
    }

    static func ensureWhatsAppPersistent() {
        ensureAllPersistent()
    }

    /// "conversation" (one stack per person/chat; email: per sender) or "app" (one stack per app/inbox).
    static func grouping(_ network: String) -> String {
        UserDefaults.standard.string(forKey: "notif.group.\(key(for: network))") ?? "conversation"
    }

    /// How long a "Disappears" notification stays up (Frequency removes it; macOS keeps Alerts up).
    static let fadeAfter: TimeInterval = 6
}

/// Bring up the main window on a chat: one click from a notification, wherever the app was.
@MainActor
enum MainWindow {
    static var openAction: OpenWindowAction?
    /// How many times the main window's contents were built. More than once while the window
    /// stays open means macOS threw the whole view away and rebuilt it (a visible blink).
    private(set) static var builds = 0

    /// Kept from the menu bar, which exists before any window does.
    @discardableResult
    static func rememberOpener(_ action: OpenWindowAction) -> Bool {
        if openAction == nil { openAction = action }
        return true
    }

    /// Frequency was started by a link: open the main window, once. (After that, a closed window
    /// stays closed for a link that arrives in the background, and opens for a real click.)
    static func openIfNeverOpened() {
        guard builds == 0, !askedToOpen else { return }
        let exists = NSApp.windows.contains { isMain($0) }
        guard !exists else { return }
        askedToOpen = true
        if let openAction {
            openAction(id: "main")
            AppLog.write("window: opened the main window for a link that started Frequency")
        } else {
            AppLog.write("window: a link started Frequency but the main window could not be opened; click Frequency's Dock icon")
        }
    }
    private static var askedToOpen = false

    static func viewAppeared() {
        builds += 1
        LaunchClock.mark("main view built")
        AppLog.write("window: main view built (\(builds))")
    }

    static func viewDisappeared() {
        AppLog.write("window: main view removed")
    }

    /// One line about every window, for the log: how many, which is the main one, is it showing.
    static var summary: String {
        let all = NSApp.windows.filter { !($0 is NSPanel) && $0.canBecomeMain }
        let main = all.filter { isMain($0) }
        return "windows=\(all.count) main=\(main.count) mainVisible=\(main.contains { $0.isVisible && !$0.isMiniaturized }) builds=\(builds)"
    }

    /// True for Frequency's main window, not a sign-in pop-up that happens to be named Frequency.
    /// SwiftUI gives the main window an identifier that starts with "main"; the title is only a
    /// fallback because pages change it (`.navigationTitle`) all the time.
    static func isMain(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if let id = window.identifier?.rawValue, !id.isEmpty { return id.hasPrefix("main") }
        return window === NSApp.mainWindow && window.title == "Frequency"
    }

    static func show(chat id: Int64? = nil, instagram: UUID? = nil) {
        let model = AppModel.shared
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if let instagram {
            model.filter = .instagram(instagram)
        } else if let id {
            if !model.chats.contains(where: { $0.id == id }) {
                // Tabs layout: go to that chat's app tab (there is no "All" tab there).
                if model.tabsMode, let net = model.db?.chat(id)?.network, net != "gmail", net != "imap" { model.filter = .network(net) }
                else if model.tabsMode, model.db?.chat(id) != nil { model.filter = .mail }
                else { model.filter = .all }
            }
            model.selectedChatID = id
        }
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true })
            ?? (NSApp.mainWindow.flatMap { ($0.canBecomeMain && !($0 is NSPanel)) ? $0 : nil })
            ?? NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) && $0.title == "Frequency" }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            if !w.isVisible || !w.isKeyWindow {
                w.makeKeyAndOrderFront(nil)
            }
        } else {
            openAction?(id: "main")
        }
    }
}

/// Hosting view that takes the first click, so a card in a background panel works with one click.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

