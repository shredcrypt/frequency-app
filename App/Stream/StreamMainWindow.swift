import AppKit

/// One screen at a time. Going Back rebuilds the previous screen from small caches, so hidden
/// screens cost no memory. This is a plain NSViewController: Frequency owns the NSWindow,
/// the menu bar and app activation. Stream only owns the view inside its tab.
@MainActor
protocol StreamScreen: NSViewController {
    /// The Stream pane that owns this screen. A tab can also be open in a separate window, so
    /// screens must talk to their own pane instead of one global window.
    var owner: StreamMainWindow? { get set }
    var main: StreamMainWindow? { get }
    func didShow()
    /// Release everything heavy. Called before the screen is removed.
    func willHide()
    func save(into entry: StreamMainWindow.StreamEntry)
    var firstResponderView: NSView? { get }
    var isPlayer: Bool { get }
}

extension StreamScreen {
    func didShow() {}
    func willHide() {}
    func save(into entry: StreamMainWindow.StreamEntry) {}
    var firstResponderView: NSView? { nil }
    var isPlayer: Bool { false }
}

@MainActor
final class StreamMainWindow: NSViewController, NSSearchFieldDelegate, NSMenuItemValidation, NSMenuDelegate {

    enum StreamRoute {
        case login, home, library
        case search(String)
        case catalog(StreamCatalog)
        case detail(StreamMetaRef, focus: String?, openStreams: Bool)
        case player(StreamPlayRequest)
    }

    final class StreamEntry {
        let route: StreamRoute
        var state: [String: Any] = [:]
        init(_ r: StreamRoute) { route = r }
    }

    private(set) var stack: [StreamEntry] = []
    private(set) var current: StreamScreen?
    private let host = NSView()
    private let header = NSVisualEffectView()
    private let banner = StreamTheme.label("", size: 12, color: .white)
    private let bannerBox = StreamColorView(NSColor(srgbRed: 0.45, green: 0.3, blue: 0.05, alpha: 1))
    private var searchField: NSSearchField!
    private var navControl: NSSegmentedControl!
    private var backButton: NSButton!
    private var accountButton: NSButton!
    private var accountMenu = NSMenu()
    private var suspended = false
    private var inBackground = false
    private var started = false
    private var headerHeight: NSLayoutConstraint!
    private var bannerHeight: NSLayoutConstraint!
    private var pressure: DispatchSourceMemoryPressure?
    private var probe: StreamProbe?
    private var observers: [NSObjectProtocol] = []

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = StreamTheme.bg.cgColor
        view = root

        header.material = .titlebar
        header.blendingMode = .withinWindow
        header.state = .active
        header.wantsLayer = true
        header.clipsToBounds = true
        header.translatesAutoresizingMaskIntoConstraints = false

        backButton = NSButton(image: StreamTheme.symbol("chevron.left", size: 14, weight: .semibold)!,
                              target: self, action: #selector(goBack(_:)))
        backButton.bezelStyle = .texturedRounded
        backButton.toolTip = "Back (⌘[)"
        navControl = NSSegmentedControl(labels: ["Home", "Library"], trackingMode: .selectOne,
                                        target: self, action: #selector(navChanged(_:)))
        navControl.segmentStyle = .texturedRounded
        searchField = NSSearchField()
        searchField.placeholderString = "Search movies & series"
        searchField.sendsWholeSearchString = true
        searchField.target = self
        searchField.action = #selector(searchSubmitted(_:))
        searchField.delegate = self
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        accountButton = NSButton(image: StreamTheme.symbol("person.crop.circle", size: 16)!,
                                 target: self, action: #selector(showAccountMenu(_:)))
        accountButton.bezelStyle = .texturedRounded
        accountButton.imagePosition = .imageOnly
        accountButton.toolTip = "Account"
        accountMenu.delegate = self

        let bar = NSStackView(views: [backButton, navControl, searchField, accountButton])
        bar.orientation = .horizontal
        bar.spacing = 10
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        bar.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(bar)
        header.streamPin(bar)

        bannerBox.translatesAutoresizingMaskIntoConstraints = false
        bannerBox.addSubview(banner)
        host.translatesAutoresizingMaskIntoConstraints = false
        for v in [header, bannerBox, host] { root.addSubview(v) }

        headerHeight = header.heightAnchor.constraint(equalToConstant: 52)
        bannerHeight = bannerBox.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerHeight,
            bannerBox.topAnchor.constraint(equalTo: header.bottomAnchor),
            bannerBox.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bannerBox.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bannerHeight,
            banner.leadingAnchor.constraint(equalTo: bannerBox.leadingAnchor, constant: 16),
            banner.trailingAnchor.constraint(lessThanOrEqualTo: bannerBox.trailingAnchor, constant: -16),
            banner.centerYAnchor.constraint(equalTo: bannerBox.centerYAnchor),
            host.topAnchor.constraint(equalTo: bannerBox.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        bannerBox.isHidden = true
        stack = [StreamEntry(StreamAccount.shared.mode == .signedOut ? .login : .home)]
    }

    /// Called by StreamPane when the tab first appears. Frequency's AppDelegate already set up
    /// the app, so nothing here touches NSApp's delegate, menu, activation or windows.
    func start() {
        guard !started else { return }
        started = true
        // loadView chooses the first screen from the account state. It may already have run
        // before we get here, so read the saved sign-in first and then correct the screen.
        StreamAccount.shared.restore()
        _ = view
        installLifecycle()
        _ = syncScreenWithAccount()
        present()
        if StreamDefaults.shared.bool(forKey: "debugProbe") { probe = StreamProbe(main: self) }
        AppLog.write("stream: tab opened")
    }

    private func installLifecycle() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: StreamAccount.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountChanged() }
        })
        observers.append(nc.addObserver(forName: StreamAccount.libraryDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.libraryChanged() }
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { StreamAccount.shared.refreshIfStale() }
        })
        observers.append(nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForQuit() }
        })
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.memoryPressure() } }
        src.resume()
        pressure = src
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        pressure?.cancel()
    }

    /// The Stream tab is visible again. If it was left while playing, playback continued untouched.
    func shown() {
        if !started { start(); return }
        inBackground = false
        if suspended {
            suspended = false
            _ = syncScreenWithAccount()
            present()
        } else if syncScreenWithAccount() {
            present()
        } else {
            (current as? StreamPlayerVC)?.didReturnFromBackground()
            updateBanner()
        }
        StreamAccount.shared.refreshIfStale()
    }

    /// Leaving the tab: keep the engine alive when video is actively playing or popped into the
    /// mini player; otherwise stop it and free memory immediately. Artwork/HTTP caches are always
    /// purged on leave to keep RAM lean.
    func hidden() {
        guard started, !suspended else { return }
        let action = (current as? StreamPlayerVC)?.leaveTabAction ?? .suspend
        switch action {
        case .keepPlayingInBackground, .keepInMiniPlayer:
            (current as? StreamPlayerVC)?.didMoveToBackground()
            purgeCaches()
            if !inBackground {
                inBackground = true
                let why = action == .keepInMiniPlayer ? "mini player open" : "playing in background"
                AppLog.write("stream: tab left (\(why))")
            }
        case .suspend:
            inBackground = false
            suspend()
            AppLog.write("stream: tab left (player asleep, caches cleared)")
        }
    }

    private func purgeCaches() {
        StreamImages.shared.purge()
        StreamAddonClient.purge()
        StreamNet.cache.removeAllCachedResponses() // the in-memory part; disk copies stay usable
        StreamMem.relieve()
    }

    private func suspend() {
        if let c = current {
            c.save(into: top)
            c.willHide()
            c.view.removeFromSuperview()
            current = nil
        }
        suspended = true
        purgeCaches()
    }

    func memoryPressure() {
        guard started else { return }
        StreamImages.shared.purge()
        StreamAddonClient.purge()
        (current as? StreamPlayerVC)?.memoryPressure()
        StreamMem.relieve()
        AppLog.write("stream: memory pressure, artwork and caches cleared")
    }

    /// Called on app termination. Save the position and give pending progress a moment to reach
    /// the account. Frequency's AppDelegate owns the actual terminate reply.
    func prepareForQuit() {
        if let p = current as? StreamPlayerVC { p.saveForQuit() }
        StreamAccount.shared.saveNow()
        var done = false
        StreamAccount.shared.flushPending(timeout: 1.5) { done = true }
        let until = Date().addingTimeInterval(1.6)
        while !done, Date() < until { RunLoop.current.run(mode: .default, before: until) }
        AppLog.write("stream: quitting, playback position saved")
    }

    var player: StreamPlayerVC? { current as? StreamPlayerVC }

    // MARK: navigation

    var top: StreamEntry { stack[stack.count - 1] }

    func push(_ r: StreamRoute) {
        if let c = current { c.save(into: top) }
        stack.append(StreamEntry(r))
        present()
    }

    func replaceTop(_ r: StreamRoute) {
        stack[stack.count - 1] = StreamEntry(r)
        present()
    }

    func goRoot(_ r: StreamRoute) {
        stack = [StreamEntry(r)]
        present()
    }

    @objc func goBack(_ sender: Any?) {
        guard stack.count > 1 else { return }
        if let c = current { c.save(into: top) }
        stack.removeLast()
        present()
    }

    @objc func goHome(_ sender: Any?) { if StreamAccount.shared.mode != .signedOut { goRoot(.home) } }
    @objc func goLibrary(_ sender: Any?) { if StreamAccount.shared.mode != .signedOut { goRoot(.library) } }
    @objc func focusSearch(_ sender: Any?) {
        guard let f = searchField, !header.isHidden else { return }
        view.window?.makeFirstResponder(f)
    }

    /// Give the keyboard back to the current Stream screen after a tab click. The view can arrive
    /// before its window, so retry once on the next turn.
    func focus() {
        guard let responder = current?.firstResponderView else { return }
        if let window = view.window {
            if window.firstResponder !== responder { window.makeFirstResponder(responder) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.view.window,
                  let responder = self.current?.firstResponderView else { return }
            if window.firstResponder !== responder { window.makeFirstResponder(responder) }
        }
    }

    private func makeScreen(_ e: StreamEntry) -> StreamScreen {
        let screen: StreamScreen
        switch e.route {
        case .login: screen = StreamLoginVC()
        case .home: screen = StreamRowsVC(mode: .home, entry: e)
        case .search(let q): screen = StreamRowsVC(mode: .search(q), entry: e)
        case .library: screen = StreamGridVC(mode: .library, entry: e)
        case .catalog(let c): screen = StreamGridVC(mode: .catalog(c), entry: e)
        case .detail(let ref, let focus, let open):
            screen = StreamDetailVC(ref: ref, focus: focus, openStreams: open, entry: e)
        case .player(let req): screen = StreamPlayerVC(req, entry: e)
        }
        screen.owner = self
        return screen
    }

    private func present() {
        suspended = false
        if let old = current {
            old.willHide()
            old.view.removeFromSuperview()
            current = nil
        }
        let screen = makeScreen(top)
        current = screen
        host.streamPin(screen.view)
        applyChrome()
        updateToolbar()
        updateBanner()
        screen.didShow()
        if let r = screen.firstResponderView { view.window?.makeFirstResponder(r) }
        else { view.window?.makeFirstResponder(nil) }
        StreamMem.relieve()
    }

    /// The player uses the whole pane: no Stream header and no banner.
    private func applyChrome() {
        let player = current?.isPlayer == true 
        headerHeight.constant = player ? 0 : 52
        header.isHidden = player
        view.layer?.backgroundColor = (current?.isPlayer == true ? NSColor.black : StreamTheme.bg).cgColor
        updateBanner()
    }

    // MARK: account

    private func isLoginRoute(_ r: StreamRoute) -> Bool {
        if case .login = r { return true }
        return false
    }

    /// The first screen is picked before the saved sign-in is read. Make the screen match the
    /// account menu every time, so we never show "Sign in" while the menu says "Signed in as…".
    /// Returns true when the stack had to be corrected; the caller presents the new screen.
    @discardableResult
    private func syncScreenWithAccount() -> Bool {
        switch StreamAccount.shared.mode {
        case .signedOut:
            guard !isLoginRoute(top.route) else { return false }
            stack = [StreamEntry(.login)]
        case .guest, .user:
            guard isLoginRoute(top.route) else { return false }
            stack = [StreamEntry(.home)]
        }
        AppLog.write("stream: account screen corrected")
        return true
    }

    @objc private func accountChanged() {
        if syncScreenWithAccount() {
            present()
            return
        }
        updateToolbar()
        updateBanner()
        (current as? StreamRowsVC)?.addonsChanged()
    }

    @objc private func libraryChanged() { updateBanner() }

    private func updateBanner() {
        let hidden = StreamAccount.shared.mode == .signedOut || current?.isPlayer == true 
        let text = hidden ? nil : StreamAccount.shared.status
        bannerBox.isHidden = text == nil
        bannerHeight.constant = text == nil ? 0 : 28
        banner.stringValue = text ?? ""
    }

    @objc private func signOut(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = StreamAccount.shared.mode == .guest ? "Leave guest mode?" : "Sign out of Stremio on this Mac?"
        a.informativeText = StreamAccount.shared.mode == .guest
            ? "Your guest progress stays on this Mac."
            : "Your library and progress stay in your Stremio account. You can sign in again any time."
        a.addButton(withTitle: StreamAccount.shared.mode == .guest ? "Leave" : "Sign Out")
        a.addButton(withTitle: "Cancel")
        let done: (NSApplication.ModalResponse) -> Void = { r in
            if r == .alertFirstButtonReturn { StreamAccount.shared.signOut() }
        }
        if let w = view.window { a.beginSheetModal(for: w, completionHandler: done) }
        else { done(a.runModal()) }
    }

    @objc private func leaveGuest(_ sender: Any?) { StreamAccount.shared.signOut() }

    @objc private func refreshAccount(_ sender: Any?) {
        Task { await StreamAccount.shared.refresh(force: true) }
    }

    @objc private func openStremioAddons(_ sender: Any?) {
        AppModel.shared.openLink(URL(string: "https://web.stremio.com/#/addons")!)
    }

    // MARK: header

    @objc private func navChanged(_ seg: NSSegmentedControl) {
        seg.selectedSegment == 0 ? goHome(nil) : goLibrary(nil)
    }

    @objc private func searchSubmitted(_ field: NSSearchField) {
        let q = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if case .search = top.route { replaceTop(.search(q)) } else { push(.search(q)) }
    }

    @objc private func showAccountMenu(_ sender: NSButton) {
        accountMenu.removeAllItems()
        accountChangedMenu()
        accountMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    private func accountChangedMenu() {
        let a = StreamAccount.shared
        let who: String
        switch a.mode {
        case .user: who = "Signed in as \(a.email ?? "your account")"
        case .guest: who = "Guest (progress stays on this Mac)"
        case .signedOut: who = "Not signed in"
        }
        let header = NSMenuItem(title: who, action: nil, keyEquivalent: "")
        header.isEnabled = false
        accountMenu.addItem(header)
        let info = NSMenuItem(title: "\(a.addons.count) add-ons · \(a.libraryCount) in library", action: nil, keyEquivalent: "")
        info.isEnabled = false
        accountMenu.addItem(info)
        accountMenu.addItem(.separator())
        if a.mode == .user {
            accountMenu.addItem(withTitle: "Refresh Library & Add-ons", action: #selector(refreshAccount(_:)), keyEquivalent: "").target = self
            accountMenu.addItem(withTitle: "Manage Add-ons on stremio.com…", action: #selector(openStremioAddons(_:)), keyEquivalent: "").target = self
            accountMenu.addItem(.separator())
            accountMenu.addItem(withTitle: "Sign Out…", action: #selector(signOut(_:)), keyEquivalent: "").target = self
        } else {
            accountMenu.addItem(withTitle: "Sign In with Stremio…", action: #selector(leaveGuest(_:)), keyEquivalent: "").target = self
        }
    }

    private func updateToolbar() {
        backButton?.isEnabled = stack.count > 1
        switch top.route {
        case .home: navControl?.selectedSegment = 0
        case .library: navControl?.selectedSegment = 1
        default: navControl?.selectedSegment = -1
        }
        if case .search(let q) = top.route { searchField?.stringValue = q }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let signedIn = StreamAccount.shared.mode != .signedOut
        switch item.action {
        case #selector(goBack(_:)): return stack.count > 1
        case #selector(goHome(_:)), #selector(goLibrary(_:)), #selector(focusSearch(_:)):
            return signedIn && current?.isPlayer != true
        case #selector(signOut(_:)), #selector(refreshAccount(_:)): return signedIn
        default: return true
        }
    }
}
