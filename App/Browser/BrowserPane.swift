import AppKit
import SwiftUI
import WebKit

/// Whether the old page strip is shown inside a browser tab. Top-level Frequency tabs are always
/// the primary row; this is only an extra way to see pages, and the choice is remembered.
enum BrowserStripMode: String, CaseIterable, Identifiable {
    case none
    case pinned
    case all

    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "No extra strip"
        case .pinned: return "Kept-open pages only"
        case .all: return "All pages"
        }
    }
}

/// One browser page: a calm toolbar, the page itself, and at most one card when something is wrong.
/// A page is always a real Frequency tab, so a page ID is required.
struct BrowserPane: View {
    @Environment(AppModel.self) private var appModel
    @State private var model = BrowserModel.shared
    @AppStorage("browser.stripMode") private var stripModeRaw = BrowserStripMode.none.rawValue
    @AppStorage(TabWidth.storageKey) private var tabWidthRaw = TabWidth.medium.rawValue
    @State private var flow = FlowMode.shared
    @State private var favorites = BrowserFavorites.shared
    @State private var history = BrowserHistory.shared
    @State private var downloads = BrowserDownloads.shared
    @State private var focus = PageFocus.shared
    @State private var text = ""
    @State private var showClearSites = false
    @State private var showMemory = false
    @State private var memory: [String: Int] = [:]
    @State private var addressFocused = false
    @State private var selectAllTrigger = 0
    @State private var videoDownload: BrowserVideoDownload?
    /// Suggestions from pages already visited. Enter opens the highlighted one.
    @State private var suggestions = BrowserSuggestions.none
    @State private var highlight = -1
    @State private var fieldFrame: CGRect = .zero

    let tabID: String

    init(tabID: String) { self.tabID = tabID }

    private var tab: BrowserTab? { model.tab(for: tabID) }
    private var stripMode: BrowserStripMode { BrowserStripMode(rawValue: stripModeRaw) ?? .none }
    /// Only one card at a time. The login popup waits until no card is showing.
    private func hasCard(for tab: BrowserTab?) -> Bool {
        model.failure(for: tabID) != nil || model.message != nil || favorites.message != nil ||
        history.message != nil || model.saveOffer?.tabID == tabID ||
        model.appLinkOffer?.tabID == tabID ||
        (tab?.unloaded == true && !(tab?.address.isEmpty ?? true))
    }

    var body: some View {
        let currentTab = tab
        if currentTab?.leanTube == true {
            leanBody(for: currentTab)
        } else {
            browserBody(for: currentTab)
        }
    }

    private func browserBody(for tab: BrowserTab?) -> some View {
        let currentAddress = tab?.address ?? ""
        let cardShowing = hasCard(for: tab)
        return VStack(spacing: 0) {
            if stripMode != .none {
                tabStrip
                Divider()
            }
            studioToolbar(for: tab)
            Divider()
            if let h = AgentActivity.shared.handoff(inTab: tabID) {
                AgentHandoffBar(handoff: h)
                Divider()
            }
            ZStack {
                if currentAddress.isEmpty {
                    NewTabBookmarksView(
                        onOpen: { url in
                            addressFocused = false
                            model.go(tabID, url)
                            showTabAddress(fallback: url)
                        },
                        onOpenNewTab: { url in
                            let newID = model.newTab(address: url, profile2: tab?.profile2 ?? false,
                                                     profile3: tab?.profile3 ?? false,
                                                     profile4: tab?.profile4 ?? false)
                            if !newID.isEmpty {
                                model.focus(newID)
                                appModel.filter = .webPage(newID)
                            }
                        },
                        onPick: { favorite, newTab in
                            if newTab {
                                model.openInNewTab(favorite, tabProfile: model.profile(for: tabID))
                            } else {
                                addressFocused = false
                                model.open(favorite, in: tabID)
                                showTabAddress(fallback: favorite.url)
                            }
                        }
                    )
                } else {
                    BrowserHost(tabID: tabID, revision: tab?.unloaded ?? false,
                                generation: model.renderGeneration[tabID] ?? 0,
                                focusToken: focus.token)
                }
                if let failure = model.failure(for: tabID) {
                    card(symbol: "exclamationmark.triangle", text: failure) {
                        // Loading a finished sign-in again can never work.
                        if failure == BrowserSitePolicy.signInEnded {
                            Button("Close Tab") { model.close(tabID) }.buttonStyle(.borderedProminent)
                        } else {
                            Button("Reload") { model.reload(tabID) }.buttonStyle(.borderedProminent)
                        }
                    }
                } else if tab?.unloaded == true, !currentAddress.isEmpty {
                    let _ = TabSnapshotCache.shared.version(for: tabID)
                    if tab?.privatePage != true, let snap = TabSnapshotCache.shared.image(for: tabID) {
                        ZStack {
                            Color.clear
                                .overlay {
                                    Image(nsImage: snap)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .opacity(0.55)
                                }
                                .clipped()
                                .contentShape(Rectangle())
                                .onTapGesture { model.wake(tabID) }
                            Button { model.wake(tabID) } label: {
                                Label("Sleeping · Click to wake", systemImage: "leaf")
                                    .font(.app(12, weight: .medium))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(.regularMaterial, in: Capsule())
                                    .overlay(Capsule().stroke(.separator, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        card(symbol: "leaf", text: "Memory freed — click to reload") {
                            Button("Reload") { model.wake(tabID) }.buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    // Notices sit at the top and leave the page usable. A sign-in can have more
                    // steps after the first submit, so nothing here may cover the whole page.
                    VStack(spacing: 8) {
                        if let link = model.appLinkOffer, link.tabID == tabID {
                            banner(symbol: "arrow.up.forward.app", text: "\(link.name) can open this link.") {
                                HStack(spacing: 8) {
                                    Button("Not Now") { model.dismissAppLink(link.id) }
                                        .buttonStyle(.borderless)
                                    Button("Open") { model.openAppLink(link.id) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }
                        } else if let note = model.message ?? favorites.message ?? history.message {
                            banner(symbol: "info.circle", text: note) {
                                Button("OK") {
                                    model.message = nil
                                    favorites.dismissMessage()
                                    history.dismissMessage()
                                }
                                .buttonStyle(.borderless)
                            }
                        } else if let offer = model.saveOffer, offer.tabID == tabID {
                            banner(symbol: "key", text: "Save this login for \(BrowserPasswordStore.normalize(offer.site))?\nEmail: \(offer.username)") {
                                HStack(spacing: 8) {
                                    Button("Not Now") { model.answerSaveOffer(offer.id, save: false) }
                                        .buttonStyle(.borderless)
                                    Button("Never for This Site") {
                                        model.neverSaveLogin(for: offer.site)
                                    }
                                    .buttonStyle(.borderless)
                                    Button("Save") { model.answerSaveOffer(offer.id, save: true) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }
                        } else if let bad = downloads.items.first, bad.state == .failed {
                            banner(symbol: "exclamationmark.triangle", text: bad.text) {
                                Button("OK") { downloads.dismiss(bad.id) }.buttonStyle(.borderless)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                suggestionOverlay
                if !cardShowing, tab?.privatePage != true,
                   let otp = model.otpOffer, otp.tabID == tabID, !otp.candidates.isEmpty {
                    BrowserOTPPopup(
                        offer: otp,
                        scale: model.pageScale(for: tabID),
                        choose: { candidate in model.useMailOTP(candidate, for: otp) },
                        useSystem: otp.canFallbackToSystem ? { model.useSystemOTP(for: otp) } : nil
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !cardShowing, BrowserPasswordStore.enabled, tab?.privatePage != true,
                   let offer = model.loginOffer, offer.tabID == tabID {
                    let saved = offer.logins.isEmpty ? BrowserPasswordStore.matches(offer.site, profile: model.profile(for: tabID)) : offer.logins
                    if !saved.isEmpty {
                        BrowserLoginPopup(offer: offer, logins: saved,
                                          scale: model.pageScale(for: tabID)) { login in
                            model.usePassword(login, for: offer)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
        }
        .coordinateSpace(name: "browserPane")
        .onPreferenceChange(AddressFieldFrameKey.self) { fieldFrame = $0 }
        .navigationTitle(Snooper.windowTitle(tab.map { $0.title.isEmpty ? "Browser" : $0.title } ?? "Browser"))
        .onAppear {
            text = currentAddress
            // Ask for the keyboard before the page loads: the first thing typed is a search.
            if model.takeAddressFocus(for: tabID) {
                addressFocused = true
                selectAllTrigger &+= 1
            }
            model.focus(tabID)
        }
        .onChange(of: model.addressFocusToken) { _, _ in
            if model.takeAddressFocus(for: tabID) {
                addressFocused = true
                selectAllTrigger &+= 1
            }
        }
        .onDisappear { leftView() }
        .onChange(of: currentAddress) { _, newValue in
            if !addressFocused { text = newValue }
        }
    }

    /// The same toolbar as the permanent YouTube tab. This page stays selected.
    private func leanBody(for tab: BrowserTab?) -> some View {
        let player = YouTubeBrowser.existing(tabID)
        let currentAddress = tab?.address ?? ""
        return VStack(spacing: 0) {
            studioLeanToolbar(for: tab, player: player)
            Divider()
            // A handed-over tab on a YouTube address uses this toolbar: it needs the message and Done too.
            if let h = AgentActivity.shared.handoff(inTab: tabID) {
                AgentHandoffBar(handoff: h)
                Divider()
            }
            ZStack {
                if let player {
                    YouTubeHost(browser: player, focusToken: focus.token,
                                focusKey: PageFocus.key(for: .webPage(tabID)))
                    YouTubeHistoryCard(browser: player)
                    if let failure = player.failure {
                        card(symbol: "exclamationmark.triangle", text: failure) {
                            Button("Reload") { player.reload() }.buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    // The player is made when the page is shown; this only flashes for a moment.
                    ProgressView().controlSize(.small)
                }
                suggestionOverlay
            }
            .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
        }
        .coordinateSpace(name: "browserPane")
        .onPreferenceChange(AddressFieldFrameKey.self) { fieldFrame = $0 }
        .navigationTitle(Snooper.windowTitle(tab.map { $0.title.isEmpty ? "YouTube" : $0.title } ?? "YouTube"))
        .onAppear {
            text = currentAddress
            if model.takeAddressFocus(for: tabID) {
                addressFocused = true
                selectAllTrigger &+= 1
            }
            model.focus(tabID)
        }
        .onChange(of: model.addressFocusToken) { _, _ in
            if model.takeAddressFocus(for: tabID) {
                addressFocused = true
                selectAllTrigger &+= 1
            }
        }
        .onDisappear { leftView() }
        .onChange(of: currentAddress) { _, newValue in
            if !addressFocused { text = newValue }
        }
        .sheet(item: $videoDownload) { item in
            YouTubeDownloadSheet(initialURL: item.url).environment(AppModel.shared)
        }
    }

    /// Classic YouTube-page toolbar (Studio Mode off).
    private func leanToolbar(for tab: BrowserTab?, player: YouTubeBrowser?) -> some View {
        let currentAddress = tab?.address ?? ""
        return HStack(spacing: 8) {
            Button { player?.view?.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!(player?.canBack ?? false)).help("Back")
            Button { player?.view?.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!(player?.canForward ?? false)).help("Forward")
            Button { player?.reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("Reload (⌘R)")
            Button { player?.go("https://www.youtube.com/") } label: { Image(systemName: "house") }
                .help("YouTube home")
            addressField
            BrowserFavoritesMenu(address: currentAddress, title: tab?.title ?? "",
                                 profile: model.profile(for: tabID)) { favorite in
                model.open(favorite, in: tabID)
            }
            Toggle(isOn: Binding(get: { tab?.profile2 == true },
                                 set: { model.setProfile2($0, for: tabID) })) {
                Text("Profile 2").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 2 YouTube account for this tab (leaves your main YouTube untouched).")
            Toggle(isOn: Binding(get: { tab?.profile3 == true },
                                 set: { model.setProfile3($0, for: tabID) })) {
                Text("Profile 3").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 3 account for this tab (keeps your own accounts untouched).")
            Toggle(isOn: Binding(get: { tab?.profile4 == true },
                                 set: { model.setProfile4($0, for: tabID) })) {
                Text("Profile 4").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 4 for this tab (its own cookies and sign-ins).")
            Toggle(isOn: Binding(get: { tab?.privatePage == true },
                                 set: { model.setPrivatePage($0, for: tabID) })) {
                Text("Private").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("This page alone is private: no history, no saved sign-ins. Other tabs are unchanged.")
            Button { player?.pausePlayback() } label: { Image(systemName: "speaker.slash") }
                .help("Stop the sound")
            Button {
                videoDownload = BrowserVideoDownload(url: player?.address ?? "")
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .disabled((player?.address ?? "").isEmpty)
            .help("Download this video or its audio with yt-dlp")
            BrowserDownloadsMenu(titled: true)
            Button { model.close(tabID) } label: { Image(systemName: "xmark.circle") }
                .help("Close this YouTube tab")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: pieces

    /// An optional second row. The top Frequency tabs are the real tab bar; this is only a view of
    /// the same pages, in case you like seeing them grouped (or only the kept-open ones).
    @ViewBuilder private var tabStrip: some View {
        let pages = stripMode == .pinned ? model.tabs.filter(\.pinned) : model.tabs
        if !pages.isEmpty {
            // Same rule as the top tab strip: every tab shrinks to its share of the row, so
            // nothing scrolls sideways out of sight.
            GeometryReader { geo in
                let width = TabLayout.width(available: max(0, geo.size.width - 20),
                                            count: pages.count,
                                            preferred: TabWidth.width(tabWidthRaw),
                                            gap: 6)
                HStack(spacing: 6) {
                    ForEach(pages) { page in
                        let showTitle = width >= 72
                        HStack(spacing: 2) {
                            Button {
                                appModel.filter = .webPage(page.id)
                                model.focus(page.id)
                                PageFocus.shared.request(.webPage(page.id))
                            } label: {
                                HStack(spacing: 4) {
                                    if let host = BrowserModel.faviconHost(for: page.address) {
                                        FaviconBadge(host: host, size: 13)
                                    }
                                    if page.pinned {
                                        Image(systemName: "pin.fill").font(.caption2)
                                    }
                                    if page.unloaded {
                                        Image(systemName: "leaf").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if showTitle {
                                        Text(page.title.isEmpty ? "New page" : page.title)
                                            .font(.tab(12))
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: showTitle ? .leading : .center)
                            }
                            .buttonStyle(.plain)
                            .help(page.unloaded ? "Open this page again" : "Show this page")

                            if showTitle {
                                Button { model.close(page.id) } label: {
                                    Image(systemName: "xmark").font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .help("Close this page")
                            }
                        }
                        .padding(.horizontal, showTitle ? 8 : 4).padding(.vertical, 5)
                        .frame(width: width)
                        .background(page.id == model.activeID
                                    ? Color.accentColor.opacity(0.16)
                                    : Color.gray.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .contextMenu {
                            if !page.address.isEmpty {
                                let bookmarked = BrowserFavorites.shared.has(url: page.address, profile: model.profile(for: page.id))
                                Button {
                                    if bookmarked {
                                        BrowserFavorites.shared.remove(url: page.address, profile: model.profile(for: page.id))
                                    } else {
                                        BrowserFavorites.shared.add(title: page.title, url: page.address,
                                                                    profile: model.profile(for: page.id))
                                    }
                                } label: {
                                    Label(bookmarked ? "Remove Bookmark" : "Bookmark Tab",
                                          systemImage: bookmarked ? "bookmark.slash" : "bookmark")
                                }
                                Divider()
                            }
                            Button("Close this page") { model.close(page.id) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.88), value: pages.map(\.id))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .frame(width: geo.size.width, alignment: .leading)
            }
            .frame(height: 34)
        }
    }

    private func toolbar(for tab: BrowserTab?) -> some View {
        let currentAddress = tab?.address ?? ""
        let kept = model.isKept(currentAddress)
        return HStack(spacing: 8) {
            Button { appModel.newBrowserTab() } label: {
                Image(systemName: "plus")
            }.help("New page (⌘T)")

            Button { model.back(tabID) } label: { Image(systemName: "chevron.left") }
                .disabled(!(model.canBack[tabID] ?? false)).help("Back")

            Button { model.forward(tabID) } label: { Image(systemName: "chevron.right") }
                .disabled(!(model.canForward[tabID] ?? false)).help("Forward")

            Button { model.reload(tabID) } label: {
                Image(systemName: model.loading[tabID] == true ? "xmark" : "arrow.clockwise")
            }.help(model.loading[tabID] == true ? "Stop" : "Reload")

            addressField

            BrowserFavoritesMenu(address: currentAddress, title: tab?.title ?? "",
                                 profile: model.profile(for: tabID)) { favorite in
                model.open(favorite, in: tabID)
            }

            Button { model.setPinned(tabID, !(tab?.pinned ?? false)) } label: {
                Label(tab?.pinned == true ? "Kept open" : "Keep open",
                      systemImage: tab?.pinned == true ? "pin.fill" : "pin")
                    .font(.caption)
            }
            .help(tab?.pinned == true
                  ? "Unpin this page (its memory will be freed after 5 min away)"
                  : "Keep this page open (its memory is freed after 10 min away)")

            Button { appModel.showBrowserHistory() } label: { Image(systemName: "clock.arrow.circlepath") }
                .help("Recently visited (⌘Y)")

            Toggle(isOn: Binding(get: { tab?.profile2 == true },
                                 set: { model.setProfile2($0, for: tabID) })) {
                Text("Profile 2").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 2 account for this tab (keeps your main YouTube and other tabs untouched).")
            Toggle(isOn: Binding(get: { tab?.profile3 == true },
                                 set: { model.setProfile3($0, for: tabID) })) {
                Text("Profile 3").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 3 account for this tab (keeps your own accounts untouched).")
            Toggle(isOn: Binding(get: { tab?.profile4 == true },
                                 set: { model.setProfile4($0, for: tabID) })) {
                Text("Profile 4").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("Use the separate Profile 4 for this tab (its own cookies and sign-ins).")

            Toggle(isOn: Binding(get: { tab?.privatePage == true },
                                 set: { model.setPrivatePage($0, for: tabID) })) {
                Text("Private").font(.caption)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(tab == nil)
            .help("This page alone is private: no history, no saved sign-ins. Other tabs are unchanged.")

            Menu {
                Button {
                    model.setDataStore(separate: false, for: tabID)
                } label: {
                    Label("Shared with other tabs", systemImage: tab?.separateData == true ? "" : "checkmark")
                }
                Button {
                    model.setDataStore(separate: true, for: tabID)
                } label: {
                    Label("Separate for this tab", systemImage: tab?.separateData == true ? "checkmark" : "")
                }
                Divider()
                Text("Shared is the default: sign-ins already saved in Frequency work here. Separate gives this one page its own history and sign-ins.")
                    .font(.caption)
                Divider()
                Button {
                    model.setKept(!kept, for: currentAddress)
                } label: {
                    Label(kept ? "Stop keeping this site loaded"
                               : "Keep this site loaded",
                          systemImage: kept ? "pin.slash" : "tray.and.arrow.down")
                }
                .disabled(currentAddress.isEmpty)
                if BrowserSitePolicy.neverSaveMatches(address: currentAddress,
                                                      list: model.neverSaveHosts) {
                    Button {
                        model.allowSavingLogin(for: currentAddress)
                    } label: {
                        Label("Offer to save logins here again", systemImage: "key")
                    }
                    .disabled(currentAddress.isEmpty)
                } else {
                    Button {
                        model.neverSaveLogin(for: currentAddress)
                    } label: {
                        Label("Never save a login for this site", systemImage: "key.slash")
                    }
                    .disabled(currentAddress.isEmpty)
                }
            } label: {
                Image(systemName: tab?.separateData == true ? "person.fill" : "person.2.fill")
            }
            .help(tab?.separateData == true ? "This page has its own saved sign-ins" : "This page shares saved sign-ins with other tabs")

            Button {
                Task { memory = await BrowserMemory.probe(); showMemory = true }
            } label: { Image(systemName: "memorychip") }
            .help("Check memory used by pages")
            .popover(isPresented: $showMemory) { memoryPanel }

            Button { showClearSites = true } label: { Image(systemName: "trash") }
                .help("Clear saved site data")
                .confirmationDialog("Clear saved site data?", isPresented: $showClearSites) {
                    Button("Clear", role: .destructive) { Task { await model.clearSiteData() } }
                } message: {
                    Text("This forgets sign-ins and cookies saved by Frequency's browser. Safari is not touched.")
                }

            BrowserDownloadsMenu(titled: true)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: Studio Mode toolbar

    /// Studio Mode: back / forward / reload, one wide address capsule, and four calm controls.
    /// Everything else from the classic toolbar lives in the page menu (…).
    private func studioToolbar(for tab: BrowserTab?) -> some View {
        let currentAddress = tab?.address ?? ""
        let loading = model.loading[tabID] == true
        return HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button { model.back(tabID) } label: { Image(systemName: "chevron.left") }
                    .disabled(!(model.canBack[tabID] ?? false)).help("Back")
                Button { model.forward(tabID) } label: { Image(systemName: "chevron.right") }
                    .disabled(!(model.canForward[tabID] ?? false)).help("Forward")
                Button { model.reload(tabID) } label: {
                    Image(systemName: loading ? "xmark" : "arrow.clockwise")
                }
                .help(loading ? "Stop" : "Reload (⌘R)")
            }
            .buttonStyle(StudioNavButtonStyle())
            .fixedSize()

            studioAddressCapsule(address: currentAddress, privatePage: tab?.privatePage == true, loading: loading)

            HStack(spacing: 4) {
                BrowserFavoritesMenu(address: currentAddress, title: tab?.title ?? "",
                                 profile: model.profile(for: tabID)) { favorite in
                    model.open(favorite, in: tabID)
                }
                .padding(.horizontal, 4)
                .fixedSize()
                studioProfile2Pill(for: tab, compactable: true)
                studioProfile3Pill(for: tab)
                studioProfile4Pill(for: tab)
                BrowserDownloadsMenu()
                studioPageMenu(for: tab)
            }
            .buttonStyle(.borderless)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    /// Studio Mode on a YouTube page: strictly single-row (~38px) down to 340px pane width.
    private func studioLeanToolbar(for tab: BrowserTab?, player: YouTubeBrowser?) -> some View {
        let currentAddress = tab?.address ?? ""
        let isPrivate = tab?.privatePage == true
        return HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button { player?.view?.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!(player?.canBack ?? false)).help("Back")
                Button { player?.view?.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!(player?.canForward ?? false)).help("Forward")
                Button { player?.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload (⌘R)")
            }
            .buttonStyle(StudioNavButtonStyle())
            .fixedSize()

            studioAddressCapsule(address: currentAddress, privatePage: isPrivate, loading: player?.loading == true)

            HStack(spacing: 4) {
                studioProfile2Pill(for: tab, compactable: true)
                studioProfile3Pill(for: tab)
                studioProfile4Pill(for: tab)
                Button {
                    videoDownload = BrowserVideoDownload(url: player?.address ?? "")
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .fixedSize()
                }
                .buttonStyle(StudioNavButtonStyle())
                .fixedSize()
                .disabled((player?.address ?? "").isEmpty)
                .help("Download this video or its audio with yt-dlp")
                BrowserDownloadsMenu()
                studioLeanPageMenu(for: tab, player: player)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    private func studioLeanPageMenu(for tab: BrowserTab?, player: YouTubeBrowser?) -> some View {
        let currentAddress = tab?.address ?? ""
        let isBookmarked = !currentAddress.isEmpty && favorites.has(url: currentAddress, profile: model.profile(for: tabID))
        return Menu {
            if isBookmarked {
                Button { favorites.remove(url: currentAddress, profile: model.profile(for: tabID)) } label: {
                    Label("Remove Bookmark", systemImage: "star.slash")
                }
            } else {
                Button { favorites.add(title: tab?.title ?? "", url: currentAddress, profile: model.profile(for: tabID)) } label: {
                    Label("Bookmark This Page", systemImage: "star")
                }
                .disabled(currentAddress.isEmpty)
            }
            if !favorites.items.isEmpty {
                Menu("Bookmarks") {
                    BookmarkMenuItems { model.open($0, in: tabID) }
                }
            }
            Button { player?.go("https://www.youtube.com/") } label: {
                Label("YouTube Home", systemImage: "house")
            }
            Divider()
            Toggle("Keep Everything Loaded (all tabs)", isOn: Binding(
                get: { FlowMode.shared.on },
                set: { FlowMode.shared.on = $0 }
            ))
            Toggle("Private Tab", isOn: Binding(
                get: { tab?.privatePage == true },
                set: { model.setPrivatePage($0, for: tabID) }
            ))
            .disabled(tab == nil)
            Divider()
            Button("Stop Sound") { player?.pausePlayback() }
            Button("Free Memory Now") { player?.unloadNow() }
            Button("Close Tab") { model.close(tabID) }
        } label: {
            Image(systemName: "ellipsis.circle")
                .fixedSize()
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("YouTube options")
    }

    /// The rounded glass address field: site icon, the real address field, and a thin loading line.
    private func studioAddressCapsule(address: String, privatePage: Bool, loading: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let icon: String
        if privatePage {
            icon = "eye.slash"
        } else if address.isEmpty || addressFocused {
            icon = "magnifyingglass"
        } else if address.lowercased().hasPrefix("https://") {
            icon = "lock.fill"
        } else {
            icon = "globe"
        }
        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            makeAddressField(plain: true)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .frame(minWidth: 100, maxWidth: .infinity)
        .background(shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.85)))
        .overlay(alignment: .bottom) {
            if loading {
                StudioLoadingLine()
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(addressFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.10),
                               lineWidth: addressFocused ? 1.5 : 0.75)
        )
        .animation(.easeOut(duration: 0.15), value: addressFocused)
    }

    @ViewBuilder
    private func studioProfile2Pill(for tab: BrowserTab?, compactable: Bool = true) -> some View {
        let on = tab?.profile2 == true
        let helpText = on
            ? "Profile 2 account is on for this tab — click to use your main account"
            : "Use the separate Profile 2 account for this tab (keeps your main YouTube and other tabs untouched)."
        if compactable {
            ViewThatFits(in: .horizontal) {
                Button { model.setProfile2(!on, for: tabID) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill").font(.system(size: 10, weight: .semibold))
                        Text("Profile 2").font(.system(size: 11, weight: .medium)).lineLimit(1)
                    }
                    .fixedSize()
                }
                .buttonStyle(StudioHoverPillStyle(active: on, tint: .purple))
                .fixedSize()
                .shadow(color: on ? Color.purple.opacity(0.45) : .clear, radius: 6)
                .disabled(tab == nil)
                .help(helpText)

                Button { model.setProfile2(!on, for: tabID) } label: {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .fixedSize()
                }
                .buttonStyle(StudioHoverPillStyle(active: on, tint: .purple))
                .fixedSize()
                .shadow(color: on ? Color.purple.opacity(0.45) : .clear, radius: 6)
                .disabled(tab == nil)
                .help(helpText)
            }
        } else {
            Button { model.setProfile2(!on, for: tabID) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.fill").font(.system(size: 10, weight: .semibold))
                    Text("Profile 2").font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .fixedSize()
            }
            .buttonStyle(StudioHoverPillStyle(active: on, tint: .purple))
            .fixedSize()
            .shadow(color: on ? Color.purple.opacity(0.45) : .clear, radius: 6)
            .disabled(tab == nil)
            .help(helpText)
        }
    }

    /// "Profile 3" profile: this tab uses its own sign-ins, kept apart
    /// from every other account. Sits right next to Profile 2.
    private func studioProfile3Pill(for tab: BrowserTab?) -> some View {
        let on = tab?.profile3 == true
        return Button { model.setProfile3(!on, for: tabID) } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu").font(.system(size: 10, weight: .semibold))
                Text("Profile 3").font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .fixedSize()
        }
        .buttonStyle(StudioHoverPillStyle(active: on, tint: .teal))
        .fixedSize()
        .shadow(color: on ? Color.teal.opacity(0.45) : .clear, radius: 6)
        .disabled(tab == nil)
        .help(on ? "Profile 3 is on for this tab — click to use your main account"
                 : "Use the separate Profile 3 account for this tab (keeps your own accounts untouched).")
    }

    /// "Profile 4" profile: this tab uses its own sign-ins,
    /// kept apart from every other account. Sits right next to Profile 3.
    @ViewBuilder
    private func studioProfile4Pill(for tab: BrowserTab?) -> some View {
        let on = tab?.profile4 == true
        let helpText = on
            ? "Profile 4 is on for this tab — click to use your main account"
            : "Use the separate Profile 4 for this tab (its own cookies and sign-ins)."
        ViewThatFits(in: .horizontal) {
            Button { model.setProfile4(!on, for: tabID) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.shield.fill").font(.system(size: 10, weight: .semibold))
                    Text("Profile 4").font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .fixedSize()
            }
            .buttonStyle(StudioHoverPillStyle(active: on, tint: .green))
            .fixedSize()
            .shadow(color: on ? Color.green.opacity(0.45) : .clear, radius: 6)
            .disabled(tab == nil)
            .help(helpText)

            Button { model.setProfile4(!on, for: tabID) } label: {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .fixedSize()
            }
            .buttonStyle(StudioHoverPillStyle(active: on, tint: .green))
            .fixedSize()
            .shadow(color: on ? Color.green.opacity(0.45) : .clear, radius: 6)
            .disabled(tab == nil)
            .help(helpText)
        }
    }

    /// A background task is waiting on you in this tab: what to do, a note back, and Done.
    /// Every less-used page control from the classic toolbar, in one menu.
    private func studioPageMenu(for tab: BrowserTab?) -> some View {
        let currentAddress = tab?.address ?? ""
        let kept = model.isKept(currentAddress)
        let neverSave = BrowserSitePolicy.neverSaveMatches(address: currentAddress, list: model.neverSaveHosts)
        let status = statusText(for: tab)
        return Menu {
            if !status.isEmpty {
                Text(status)
                Divider()
            }
            Toggle("Keep Everything Loaded (all tabs)", isOn: Binding(
                get: { FlowMode.shared.on },
                set: { FlowMode.shared.on = $0 }
            ))
            Toggle("Keep Site Loaded", isOn: Binding(get: { kept },
                                                     set: { model.setKept($0, for: currentAddress) }))
                .disabled(currentAddress.isEmpty)
            Toggle("Keep Open", isOn: Binding(get: { tab?.pinned == true },
                                              set: { model.setPinned(tabID, $0) }))
                .disabled(tab == nil)
            Toggle("Profile 3", isOn: Binding(get: { tab?.profile3 == true },
                                                  set: { model.setProfile3($0, for: tabID) }))
                .disabled(tab == nil)
            Toggle("Profile 4", isOn: Binding(get: { tab?.profile4 == true },
                                               set: { model.setProfile4($0, for: tabID) }))
                .disabled(tab == nil)
            Toggle("Private Tab", isOn: Binding(get: { tab?.privatePage == true },
                                                set: { model.setPrivatePage($0, for: tabID) }))
                .disabled(tab == nil)
            Menu("Saved Sign-ins") {
                Button {
                    model.setDataStore(separate: false, for: tabID)
                } label: {
                    Label("Shared with other tabs", systemImage: tab?.separateData == true ? "" : "checkmark")
                }
                Button {
                    model.setDataStore(separate: true, for: tabID)
                } label: {
                    Label("Separate for this tab", systemImage: tab?.separateData == true ? "checkmark" : "")
                }
            }
            Toggle("Never Save Logins Here", isOn: Binding(get: { neverSave }, set: { on in
                if on { model.neverSaveLogin(for: currentAddress) } else { model.allowSavingLogin(for: currentAddress) }
            }))
            .disabled(currentAddress.isEmpty)
            Divider()
            Button("Recently Visited  ⌘Y") { appModel.showBrowserHistory() }
            Button("Memory Usage…") {
                Task { memory = await BrowserMemory.probe(); showMemory = true }
            }
            Button("Clear Saved Site Data…") { showClearSites = true }
            Divider()
            Button("Open in Split View") { StudioMode.shared.openSplit(.webPage(tabID)) }
                .disabled(!StudioMode.shared.allowSplit)
            Button("New Tab  ⌘T") { appModel.newBrowserTab() }
        } label: {
            Image(systemName: "ellipsis.circle")
                .fixedSize()
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Page options")
        .popover(isPresented: $showMemory) { memoryPanel }
        .confirmationDialog("Clear saved site data?", isPresented: $showClearSites) {
            Button("Clear", role: .destructive) { Task { await model.clearSiteData() } }
        } message: {
            Text("This forgets sign-ins and cookies saved by Frequency's browser. Safari is not touched.")
        }
    }

    private var memoryPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Memory used").font(.headline)
            ForEach(memory.sorted { $0.value > $1.value }, id: \.key) { entry in
                HStack {
                    Text(memoryLabel(entry.key)).lineLimit(1)
                    Spacer()
                    Text("\(entry.value) MB").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if memory.isEmpty {
                Text("No browser pages are using memory right now.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Check again") { Task { memory = await BrowserMemory.probe() } }
        }
        .padding(14).frame(width: 290)
    }

    private func statusBar(for tab: BrowserTab?) -> some View {
        HStack(spacing: 12) {
            Text(statusText(for: tab)).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text("Sites you visit are stored only on this Mac. Nothing is sent to us.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    private func statusText(for tab: BrowserTab?) -> String {
        guard let tab else { return "" }
        if tab.unloaded, !tab.address.isEmpty { return "Memory freed — click to reload" }
        if tab.privatePage { return "Private — nothing is saved when you close this page" }
        if tab.profile4 { return "Profile 4 — separate sign-in and cookies for this tab (your other accounts stay untouched)" }
        if tab.profile3 { return "Profile 3 — separate sign-in and cookies for this tab (your own accounts stay untouched)" }
        if tab.profile2 { return "Profile 2 — separate sign-in and cookies for this tab (your main YouTube stays untouched)" }
        if flow.on { return "Kept open" }
        if model.isKept(tab.address) { return "Kept loaded — this site is never freed while away" }
        if tab.pinned { return "Kept open — freed after 10 min away" }
        return "Freeing memory after 5 min"
    }

    private func card(symbol: String, text: String, @ViewBuilder action: () -> some View) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.app(30)).foregroundStyle(.orange)
            Text(text).multilineTextAlignment(.center).frame(maxWidth: 460).textSelection(.enabled)
            action()
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: FrequencyWebView.surfaceNSColor))
    }

    /// A small notice that does not cover the page. Used for "save login?" and non-blocking messages.
    private func banner(symbol: String, text: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).font(.app(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: 560, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 1))
        .shadow(radius: 4, y: 2)
        .padding(.horizontal, 10).padding(.top, 8)
        .allowsHitTesting(true)
    }

    private func memoryLabel(_ key: String) -> String {
        if key == BrowserMemory.otherKey { return "Other WebKit" }
        return model.tab(for: key)?.title ?? "A closed page"
    }

    /// The address field, the same on ordinary pages and YouTube pages. Clicking it when unfocused
    /// selects the whole address (like Safari); clicking again places the caret normally.
    /// Typing shows sites you've visited; ↑/↓ move, Enter opens the highlighted row, Esc closes the list.
    private var addressField: some View { makeAddressField(plain: false) }

    /// `plain` drops the field's own bezel so it sits inside the Studio glass capsule. Focus,
    /// selection, suggestions and the `frequency.addressBar` identifier are identical either way.
    private func makeAddressField(plain: Bool) -> some View {
        AddressBarField(
            text: $text,
            isFocused: $addressFocused,
            selectAllTrigger: selectAllTrigger,
            tabID: tabID,
            plain: plain,
            onSubmit: { submit() },
            onArrowDown: {
                guard !suggestions.items.isEmpty else { return false }
                highlight = min(highlight + 1, suggestions.items.count - 1)
                return true
            },
            onArrowUp: {
                guard !suggestions.items.isEmpty else { return false }
                highlight = max(highlight - 1, -1)
                return true
            },
            onEscape: {
                guard !suggestions.items.isEmpty else { return false }
                clearSuggestions()
                return true
            }
        )
        .onChange(of: text) { _, value in
            guard addressFocused, value != (tab?.address ?? "") else { return }
            refreshSuggestions(value)
        }
        .onChange(of: addressFocused) { _, focused in
            if !focused {
                // Leave a moment for a click on a row to land before the list goes.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    if !addressFocused { clearSuggestions() }
                }
            }
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: AddressFieldFrameKey.self,
                                   value: geo.frame(in: .named("browserPane")))
        })
    }

    /// The list sits at the top of the page area, lined up under the address field.
    @ViewBuilder private var suggestionOverlay: some View {
        if !suggestions.items.isEmpty {
            BrowserSuggestionList(suggestions: suggestions, highlight: highlight) { item in
                open(item)
            }
            .frame(width: max(320, fieldFrame.width))
            .offset(x: max(8, fieldFrame.minX), y: 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func refreshSuggestions(_ value: String) {
        // Suggestions come only from this tab's own profile history.
        let next = BrowserHistory.forProfile(model.profile(for: tabID)).suggestions(for: value)
        suggestions = next
        highlight = next.enterOpensFirst ? 0 : -1
    }

    private func clearSuggestions() {
        suggestions = .none
        highlight = -1
    }

    private func open(_ item: BrowserSuggestion) {
        AppLog.write("browser: opened a suggested \(item.kind == .site ? "site" : "page") from history")
        clearSuggestions()
        addressFocused = false
        model.go(tabID, item.address)
        showTabAddress(fallback: item.address)
    }

    /// This pane went away. When the same page is still the one in front, only its look changed
    /// (an ordinary page just became a YouTube tab, or back): leaving it would start the timer
    /// that frees the page you are looking at.
    private func leftView() {
        clearSuggestions()
        if StudioMode.shared.isVisibleOnScreen(.webPage(tabID)) {
            if appModel.filter == .webPage(tabID), model.activeID == tabID {
                AppLog.write("browser: page changed its look in place (not left)")
            }
            return
        }
        model.hidden(tabID)
    }

    /// After Enter the field shows where the page really went ("youtu.be/x" → the full address).
    private func showTabAddress(fallback: String) {
        let address = tab?.address ?? ""
        // The old Image Studio link opened Image Studio itself: this tab went nowhere.
        text = address.isEmpty ? (BrowserSitePolicy.isOldImageStudioPage(fallback) ? "" : fallback) : address
    }

    private func submit() {
        if suggestions.items.indices.contains(highlight) {
            open(suggestions.items[highlight])
            return
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        clearSuggestions()
        guard !value.isEmpty else { return }
        addressFocused = false
        model.go(tabID, value)
        showTabAddress(fallback: value)
    }
}

private struct BrowserVideoDownload: Identifiable {
    let id = UUID()
    let url: String
}

/// A plain container; the real WKWebView is made and owned by BrowserModel.
private struct BrowserHost: NSViewRepresentable {
    let tabID: String
    /// Changes when a freed page is loaded again, so SwiftUI re-attaches its web view.
    let revision: Bool
    /// Changes when the web view is built or thrown away. Without this, a search typed into a new
    /// tab showed white until you left the tab and came back.
    let generation: Int
    /// Changes when this tab was clicked, so the page can take the keyboard once it is attached.
    let focusToken: Int

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityLabel("Browser page")
        PageMount.applyDarkSafeBackground(to: view)
        return view
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard let web = MainActor.assumeIsolated({ BrowserModel.shared.view(for: tabID) }) else { return }
        PageMount.place(web, in: container)
        if PageFocus.shared.isCurrent(PageFocus.key(for: .webPage(tabID)), token: focusToken) {
            (web as? FrequencyWebView)?.focusInWindow()
        }
    }
}

/// AppKit-backed address bar so clicking while unfocused selects all text (after mouseUp, without
/// fighting AppKit's caret placement), while clicking again while focused places the caret normally.
private struct AddressBarField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let selectAllTrigger: Int
    let tabID: String
    /// No bezel or focus ring (the Studio capsule draws both). Behaviour is unchanged.
    var plain: Bool = false
    let onSubmit: () -> Void
    let onArrowDown: () -> Bool
    let onArrowUp: () -> Bool
    let onEscape: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> SelectAllTextField {
        let field = SelectAllTextField()
        field.placeholderString = "Search Google or type a web address"
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.isBordered = true
        field.isEditable = true
        field.isSelectable = true
        field.font = .systemFont(ofSize: 12)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.focusRingType = .default
        if plain { Self.applyLook(plain: true, to: field) }
        field.setAccessibilityIdentifier("frequency.addressBar")
        field.setAccessibilityLabel("Address and search")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        field.stringValue = text
        field.delegate = context.coordinator
        field.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.handleFocusChange(focused)
        }
        return field
    }

    func updateNSView(_ field: SelectAllTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.updatingFromSwiftUI = true
        defer { coordinator.updatingFromSwiftUI = false }

        if field.isBezeled == plain {
            Self.applyLook(plain: plain, to: field)
        }
        if !isFocused, field.isFocusedInWindow {
            field.cancelPendingFocus()
            field.window?.makeFirstResponder(nil)
            if let web = MainActor.assumeIsolated({ BrowserModel.shared.view(for: tabID) }) as? FrequencyWebView {
                web.focusInWindow()
            }
        }
        if field.stringValue != text, !field.isFocusedInWindow {
            field.stringValue = text
        }
        let triggerChanged = selectAllTrigger != coordinator.lastSelectAllTrigger
        if triggerChanged {
            coordinator.lastSelectAllTrigger = selectAllTrigger
        }
        if isFocused && (!field.isFocusedInWindow || triggerChanged) {
            field.focusAndSelectAll()
        }
    }

    /// Classic: the standard rounded bezel. Plain: borderless and transparent, for the Studio capsule.
    static func applyLook(plain: Bool, to field: NSTextField) {
        field.isBezeled = !plain
        field.isBordered = !plain
        field.drawsBackground = !plain
        if !plain { field.bezelStyle = .roundedBezel }
        field.backgroundColor = plain ? .clear : .textBackgroundColor
        field.focusRingType = plain ? .none : .default
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectAllTextField, context: Context) -> CGSize? {
        let height = nsView.intrinsicContentSize.height
        let width = proposal.width ?? 240
        return CGSize(width: max(60, width), height: height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressBarField
        var updatingFromSwiftUI = false
        var lastSelectAllTrigger = 0

        init(_ parent: AddressBarField) {
            self.parent = parent
            self.lastSelectAllTrigger = parent.selectAllTrigger
        }

        func handleFocusChange(_ focused: Bool) {
            guard !updatingFromSwiftUI, parent.isFocused != focused else { return }
            parent.isFocused = focused
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !updatingFromSwiftUI, let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.moveDown(_:)):
                return parent.onArrowDown()
            case #selector(NSResponder.moveUp(_:)):
                return parent.onArrowUp()
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onEscape()
            default:
                return false
            }
        }
    }
}

/// Custom `NSTextField` whose first click selects all text after mouseUp (matching Safari), while
/// subsequent clicks while already focused place the caret normally for editing.
final class SelectAllTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?
    private var needsSelectAllOnMouseUp = false
    private var sawMouseDownInFocusTurn = false
    private var pendingProgrammaticFocus = false
    private var focusGeneration = 0

    var isFocusedInWindow: Bool {
        guard let window else { return false }
        if window.firstResponder === self { return true }
        if let editor = currentEditor(), window.firstResponder === editor { return true }
        return false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func cancelPendingFocus() {
        pendingProgrammaticFocus = false
        focusGeneration &+= 1
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard pendingProgrammaticFocus, window != nil else { return }
        let gen = focusGeneration
        DispatchQueue.main.async { [weak self] in
            self?.attemptPendingFocus(generation: gen, keepPending: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.attemptPendingFocus(generation: gen, keepPending: false)
        }
    }

    func focusAndSelectAll() {
        pendingProgrammaticFocus = true
        focusGeneration &+= 1
        let gen = focusGeneration
        if window != nil {
            attemptPendingFocus(generation: gen, keepPending: true)
        }
        // Re-check after SwiftUI's hosting pass and after toolbar/menu dismissal so focus is never
        // dropped when opening a brand-new tab or pressing ⌘L.
        DispatchQueue.main.async { [weak self] in
            self?.attemptPendingFocus(generation: gen, keepPending: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.attemptPendingFocus(generation: gen, keepPending: false)
        }
    }

    private func attemptPendingFocus(generation: Int, keepPending: Bool) {
        guard pendingProgrammaticFocus, focusGeneration == generation else { return }
        guard let window else {
            // Still waiting to be added to a window; `viewDidMoveToWindow` will complete focus.
            return
        }
        performFocusAndSelectAll(in: window)
        if !keepPending && isFocusedInWindow {
            pendingProgrammaticFocus = false
        }
    }

    private func performFocusAndSelectAll(in window: NSWindow) {
        if !isFocusedInWindow {
            window.makeFirstResponder(self)
        }
        currentEditor()?.selectAll(nil)
    }

    override func becomeFirstResponder() -> Bool {
        // Check before super attaches the field editor so we know whether this field was unfocused.
        let wasAlreadyEditing = currentEditor() != nil
        let accepted = super.becomeFirstResponder()
        guard accepted else { return false }
        if !wasAlreadyEditing {
            needsSelectAllOnMouseUp = true
            sawMouseDownInFocusTurn = false
            // If no mouseDown follows in this event turn, focus came programmatically (⌘T/⌘L/Tab).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.sawMouseDownInFocusTurn, self.needsSelectAllOnMouseUp {
                    self.needsSelectAllOnMouseUp = false
                    self.currentEditor()?.selectAll(nil)
                }
            }
        }
        onFocusChange?(true)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let shouldSelectAll = needsSelectAllOnMouseUp || currentEditor() == nil
        sawMouseDownInFocusTurn = true
        needsSelectAllOnMouseUp = false
        let startLocation = event.locationInWindow

        super.mouseDown(with: event)

        sawMouseDownInFocusTurn = true
        needsSelectAllOnMouseUp = false
        if shouldSelectAll, let editor = currentEditor() {
            let endLocation = NSApp.currentEvent?.locationInWindow ?? startLocation
            let moved = hypot(endLocation.x - startLocation.x, endLocation.y - startLocation.y)
            // Keep a drag selection if the user dragged across text; select all on a single click.
            if editor.selectedRange.length == 0 || moved < 3 {
                editor.selectAll(nil)
            }
        }
    }

    override func textDidEndEditing(_ notification: Notification) {
        needsSelectAllOnMouseUp = false
        sawMouseDownInFocusTurn = false
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}

/// Studio Mode back / forward / reload: a quiet round hover target that dims when unavailable.
private struct StudioNavButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StudioNavButtonBody(configuration: configuration)
    }
}

private struct StudioNavButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .frame(width: 26, height: 26)
            .background(
                Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : (hovering && isEnabled ? 0.08 : 0)))
            )
            .foregroundStyle(isEnabled ? Color.primary.opacity(0.85) : Color.primary.opacity(0.28))
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// A thin accent line sliding along the bottom of the address capsule while a page loads.
/// Only exists while loading, so it costs nothing when the page is idle.
private struct StudioLoadingLine: View {
    @State private var phase: CGFloat = -0.4

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: geo.size.width * 0.4)
                .offset(x: geo.size.width * phase)
        }
        .clipped()
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: false)) {
                phase = 1.0
            }
        }
        .allowsHitTesting(false)
    }
}
