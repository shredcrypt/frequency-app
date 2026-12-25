import SwiftUI

/// The toolbar's last group (Utilities): All inboxes, memory, separate window, settings.
/// Studio is always on, so there is no Classic toolbar any more. The other three groups (Status,
/// Contextual, Navigate) are separate `ToolbarItemGroup`s in `RootView`; see `StudioChrome.swift`.
struct MainToolbarButtons: View {
    let popOut: (InboxFilter) -> Void

    var body: some View {
        StudioToolbarUtilities(popOut: popOut)
    }
}
