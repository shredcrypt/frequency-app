import AppKit
import LocalAuthentication
import SwiftUI

/// Optional Touch ID lock: on launch and after you've been away for a while.
@MainActor
@Observable
final class AppLock {
    static let shared = AppLock()
    var locked = false {
        didSet {
            guard locked != oldValue else { return }
            if locked {
                AIOverlay.shared.appLocked()
                AppLog.write("lock: Frequency locked — hid all AI pop-up replies")
            } else {
                AppLog.write("lock: Frequency unlocked")
            }
        }
    }
    var enabled: Bool { UserDefaults.standard.bool(forKey: "lock.enabled") }
    var idleMinutes: Int { let v = UserDefaults.standard.integer(forKey: "lock.idleMinutes"); return v == 0 ? 15 : v }
    @ObservationIgnored private var lastActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var authenticating = false

    private init() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let isEnabled = self.enabled
                let isMonitoring = self.monitor != nil
                if isEnabled != isMonitoring {
                    self.refreshMonitoring()
                }
            }
        }
    }

    /// Touch ID only prompts while Frequency is active, locked, and not already prompting.
    nonisolated static func shouldPromptUnlock(isActive: Bool, locked: Bool, authenticating: Bool) -> Bool {
        isActive && locked && !authenticating
    }

    /// Floating AI reply pop-ups must never be visible or interactive while Frequency is locked.
    nonisolated static func canShowOverlay(locked: Bool) -> Bool {
        !locked
    }

    func startIfEnabled() {
        if enabled { locked = true }
        refreshMonitoring()
    }

    func refreshMonitoring() {
        if enabled {
            lastActivityUptime = ProcessInfo.processInfo.systemUptime
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .scrollWheel]) { [weak self] e in
                    if let self, !self.locked {
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - self.lastActivityUptime >= 1.5 {
                            self.lastActivityUptime = now
                        }
                    }
                    return e
                }
            }
            if idleTimer == nil {
                idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.checkIdle()
                    }
                }
            }
        } else {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            idleTimer?.invalidate()
            idleTimer = nil
        }
    }

    private func checkIdle() {
        guard enabled, !locked else { return }
        if ProcessInfo.processInfo.systemUptime - lastActivityUptime > Double(idleMinutes * 60) {
            locked = true
        }
    }

    func unlock() {
        guard Self.shouldPromptUnlock(isActive: NSApp?.isActive == true, locked: locked, authenticating: authenticating) else {
            return
        }
        authenticating = true
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Password"
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show your messages") { [weak self] ok, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.authenticating = false
                if ok {
                    self.locked = false
                    self.lastActivityUptime = ProcessInfo.processInfo.systemUptime
                }
            }
        }
    }

    /// Filling a saved password for a website must be confirmed first, even when the optional app
    /// lock is off. Touch ID (or the Mac password) is asked for at the moment of filling, so a
    /// borrowed open laptop cannot quietly use the logins Frequency has stored.
    enum ConfirmResult: Equatable { case confirmed, cancelled, unavailable }

    static func confirmSavedLogin(for site: String) async -> ConfirmResult {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Mac Password"
        var error: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            AppLog.write("browser passwords: this Mac can't ask for Touch ID — \(error?.localizedDescription ?? "no reason given")")
            return .unavailable
        }
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            ctx.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "Fill the saved login for \(site)") { ok, _ in
                cont.resume(returning: ok)
            }
        }
        return ok ? .confirmed : .cancelled
    }
}

struct LockOverlay: View {
    @State private var lock = AppLock.shared
    var body: some View {
        if lock.locked {
            ZStack {
                Rectangle().fill(.ultraThickMaterial)
                VStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                    Text("Frequency is locked").font(.app(17, weight: .semibold))
                    Button { lock.unlock() } label: { Label("Unlock with Touch ID", systemImage: "touchid") }
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}
