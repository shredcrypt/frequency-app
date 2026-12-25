import Foundation

/// The extra browser profiles (Profile 2, 3 and 4). Each has its own store, cookies and sign-ins.
@MainActor
enum ProfileTabs {
    /// Choosing a profile's space jumps to one of its tabs, if there is one.
    static func showExisting(_ isOn: KeyPath<BrowserTab, Bool>) {
        let browser = BrowserModel.shared
        if case .webPage(let current) = AppModel.shared.filter,
           browser.tabs.first(where: { $0.id == current })?[keyPath: isOn] == true { return }
        guard let tab = browser.tabs.first(where: { $0[keyPath: isOn] }) else { return }
        browser.focus(tab.id)
        AppModel.shared.filter = .webPage(tab.id)
    }
}
