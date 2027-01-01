import AppKit
import UniformTypeIdentifiers
import WebKit

/// A web view that keeps the Mac quiet about keys the page didn't use.
///
/// WebKit hands a key back to the responder chain when the page doesn't consume it. If nothing
/// above the page takes it, AppKit plays its "can't do that" sound. Safari drops those keys. This
/// view remembers the keys it handed to WebKit and ignores the same key when it comes back, so a
/// game, map, or editor that handles keys itself no longer beeps on every press.
/// (Not final: a mail page is a subclass — see `MailWebView` — so the wheel scrolls the thread.)
class FrequencyWebView: MediaLockWebView {
    private var handed: [NSEvent] = []
    private static let maxHanded = 32
    private static let handAge: TimeInterval = 2
    private var drawsPageBackground = true
    /// While energy is being saved (EnergyBudget), this page still has full speed until then.
    var hurryUntil: TimeInterval = 0
    enum Use { case yours, taskReads, taskActs }
    /// Whose page this is: yours, or a background task's that reads, or one that clicks, types, sends or waits for you.
    var use = Use.yours { didSet { EnergyBudget.shared.pagesChanged() } }
    /// A background task's page is still loading and its gentle start (QuietLoad) is over, or it had none.
    var loadsAtFullSpeed = false { didSet { if loadsAtFullSpeed != oldValue { EnergyBudget.shared.pagesChanged() } } }
    /// The page this tab was opened from: a sign-in step in a new tab belongs to the same "Your turn".
    weak var openedBy: FrequencyWebView?
    var isForTaskThatActs: Bool { use == .taskActs || openedBy?.isForTaskThatActs == true }

    /// You gave this page a file, so it may be sending it: until it goes to another site, or until then.
    private var sendsUntil: TimeInterval = 0
    private var sendsFrom: String?
    private var site: String? { url.flatMap { MailOTPLogic.registrableDomain(fromHostOrURL: $0.absoluteString) ?? $0.host } }
    func getsFile(bytes: Int) {
        sendsUntil = max(sendsUntil, ProcessInfo.processInfo.systemUptime + EnergyForecast.fileTime(bytes: bytes))
        sendsFrom = site
        EnergyBudget.shared.pagesChanged()
    }
    func sendsFile(at now: TimeInterval) -> Bool { sendsUntil > now && site == sendsFrom }

    /// Files or pictures that were dropped or pasted. Nothing else counts.
    func getsFile(from board: NSPasteboard) {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        if !files.isEmpty {
            getsFile(bytes: Self.size(of: files))
        } else if !promises.isEmpty {
            // Photos, Mail and others hand over the file itself only after the drop, so its size isn't known yet.
            let pictures = promises.allSatisfy { !$0.fileTypes.isEmpty && $0.fileTypes.allSatisfy(Self.isPicture) }
            getsFile(bytes: pictures ? promises.count * EnergyForecast.bigFile / 4 : EnergyForecast.bigFile)
        } else if board.canReadObject(forClasses: [NSImage.self]) {
            getsFile(bytes: 0)
        }
    }
    /// A promise names its type either way: "public.jpeg" or "jpg".
    private static func isPicture(_ type: String) -> Bool { (UTType(type) ?? UTType(filenameExtension: type))?.conforms(to: .image) == true }
    /// A folder has no size of its own: it counts as big.
    static func size(of files: [URL]) -> Int {
        files.reduce(0) { all, file in
            let it = try? file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            return all + (it?.isDirectory == true ? EnergyForecast.bigFile : it?.fileSize ?? EnergyForecast.bigFile)
        }
    }

    /// ⌘V, Edit ▸ Paste and Paste in a page's own menu all go through a menu, just before the page gets the clipboard.
    private static let pasteWatch: Any = NotificationCenter.default.addObserver(
        forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let item = note.userInfo?["MenuItem"] as? NSMenuItem else { return }
                pasted(item, into: NSApp.keyWindow?.firstResponder as? FrequencyWebView, from: .general)
            }
        }
    static func pasted(_ item: NSMenuItem, into page: FrequencyWebView?, from board: NSPasteboard) {
        guard let page, item.action == #selector(NSText.paste(_:)) || item.identifier?.rawValue == "WKMenuItemIdentifierPaste" else { return }
        page.getsFile(from: board)
        EnergyBudget.shared.hurry(page)
    }

    /// Never slowed: calls (it would be heard and seen), a page you gave a file, a background task's page that clicks, types, sends
    /// or waits for you, and every Instagram page (they also send what you queued). A text you send yourself in one of your own
    /// tabs isn't here: it gets the second at full speed that every click and key gets.
    var needsFullSpeed: Bool {
        cameraCaptureState != .none || microphoneCaptureState != .none || isForTaskThatActs || loadsAtFullSpeed
            || sendsFile(at: ProcessInfo.processInfo.systemUptime) || AgentJob.isInstagram(url?.absoluteString ?? "")
    }

    /// Sound comes out of it right now, as WebKit sees it. Its own name for that, so without it the answer is no.
    var playsSound: Bool {
        responds(to: NSSelectorFromString("_isPlayingAudio")) && value(forKey: "_isPlayingAudio") as? Bool == true
    }

    /// `#212121` in dark mode so waking a RAM-freed tab or loading a new page never flashes white.
    static let darkSurfaceNSColor = NSColor(srgbRed: 0x21 / 255.0, green: 0x21 / 255.0, blue: 0x21 / 255.0, alpha: 1.0)
    static let surfaceNSColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? darkSurfaceNSColor : .windowBackgroundColor
    }

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        TypingQuiet.quietWebPages()
        _ = Self.pasteWatch
        TypingQuiet.silence(configuration) // WebKit copies the settings here: change them first
        super.init(frame: frame, configuration: configuration)
        TypingQuiet.silence(self)
        // macOS draws the preview of a force-clicked link itself, on the Mac's own connection. A page that goes through
        // its own tunnel must not have that way around it.
        if !configuration.websiteDataStore.proxyConfigurations.isEmpty { allowsLinkPreview = false }
        configureDarkSafeSurface()
        EnergyBudget.shared.add(self)
        watchLoads()
    }

    required init?(coder: NSCoder) {
        TypingQuiet.quietWebPages()
        super.init(coder: coder)
        TypingQuiet.silence(self)
        configureDarkSafeSurface()
        EnergyBudget.shared.add(self)
        watchLoads()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurfaceLayerColor()
    }

    /// Prevent WebKit's bright-white initial canvas from flashing while a woken page is booting.
    private func configureDarkSafeSurface() {
        wantsLayer = true
        underPageBackgroundColor = Self.surfaceNSColor
        setDrawsPageBackground(false)
        applySurfaceLayerColor()
    }

    private func applySurfaceLayerColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Self.surfaceNSColor.cgColor
        }
    }

    func setDrawsPageBackground(_ draws: Bool) {
        guard draws != drawsPageBackground else { return }
        drawsPageBackground = draws
        setValue(draws, forKey: "drawsBackground")
    }

    /// Keep the canvas dark (`#212121`) while a woken or navigating page is fetching its first paint.
    func prepareForNavigation() {
        setDrawsPageBackground(false)
        applySurfaceLayerColor()
    }

    private static let appearanceCheckJS = """
    (() => {
      const isClear = el => {
        if (!el) return true;
        const bg = getComputedStyle(el).backgroundColor || '';
        return !bg || bg === 'transparent' || bg === 'rgba(0, 0, 0, 0)';
      };
      return isClear(document.documentElement) && isClear(document.body);
    })()
    """

    /// After a page finishes loading, restore WebKit's default white canvas ONLY if the page itself
    /// omitted any background color on both `html` and `body` (rare unstyled black-on-transparent HTML).
    func finishNavigationAppearance() {
        guard let url, url.absoluteString != "about:blank" else { return }
        evaluateJavaScript(Self.appearanceCheckJS) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let transparentPage = (result as? Bool) == true
                self.setDrawsPageBackground(transparentPage)
            }
        }
    }

    // MARK: Video and sound lock

    /// The lock itself is in `MediaLockWebView`. This view decides when: only a page that has really
    /// left the screen is locked, and a click, a key, or the page showing again always lifts it.
    private var lockCheck: Task<Void, Never>?

    /// In a window that is showing, and not hidden inside it.
    var isOnScreen: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return !isHiddenOrHasHiddenAncestor
    }

    /// Lock this page's video and sound now. Only for a page that is off screen or being thrown away.
    func lockMedia() {
        lockCheck?.cancel()
        lockCheck = nil
        setAllMediaPlaybackSuspended(true)
    }

    /// Lock the page only if it is really off screen a moment from now, after SwiftUI has finished
    /// moving pages between panes and windows. A page still on screen is left playable.
    func lockMediaWhenOffScreen(_ then: (@MainActor (FrequencyWebView) -> Void)? = nil) {
        lockCheck?.cancel()
        lockCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.lockCheck = nil
            guard !self.isOnScreen else { return }
            then?(self)
            self.lockMedia()
        }
    }

    func unlockMedia(_ why: String? = nil) {
        lockCheck?.cancel()
        lockCheck = nil
        guard mediaLocked else { return }
        setAllMediaPlaybackSuspended(false)
        if let why { AppLog.write("web: a page's video and sound were unlocked (\(why))") }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { EnergyBudget.shared.hurry(self) }
        if window != nil, mediaLocked || lockCheck != nil { unlockMedia("page shown") }
    }

    /// Shown again without changing windows (its pane was only hidden).
    override func viewDidUnhide() {
        super.viewDidUnhide()
        EnergyBudget.shared.hurry(self)
        if window != nil, mediaLocked || lockCheck != nil { unlockMedia("page shown") }
    }

    @discardableResult
    override func reload() -> WKNavigation? {
        EnergyBudget.shared.hurry(self)
        return super.reload()
    }

    @discardableResult
    override func goBack() -> WKNavigation? {
        EnergyBudget.shared.hurry(self)
        return super.goBack()
    }

    @discardableResult
    override func goForward() -> WKNavigation? {
        EnergyBudget.shared.hurry(self)
        return super.goForward()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropped(sender.draggingPasteboard, from: sender.draggingSource)
        return super.performDragOperation(sender)
    }

    /// Something moved around inside the page (a card on a board, a picture in a list) is no new file.
    func dropped(_ board: NSPasteboard, from source: Any?) {
        if let view = source as? NSView, view.isDescendant(of: self) { return }
        getsFile(from: board)
    }

    /// Every way a page starts to load, also the ones only WebKit sees: a swipe back, Reload in the page's own menu.
    private var loadWatch: NSKeyValueObservation?
    private func watchLoads() {
        loadWatch = observe(\.isLoading, options: [.new]) { page, change in
            guard change.newValue == true else { return }
            MainActor.assumeIsolated { EnergyBudget.shared.hurry(page) }
        }
    }

    @discardableResult
    override func load(_ request: URLRequest) -> WKNavigation? {
        EnergyBudget.shared.hurry(self)
        return super.load(request)
    }

    override func mouseDown(with event: NSEvent) {
        if mediaLocked { unlockMedia("click") }
        EnergyBudget.shared.hurry(self)
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if mediaLocked { unlockMedia("click") }
        super.rightMouseDown(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    /// The page must not tell the window to grow to the full scroll height. That stretched a tab
    /// to thousands of points, and the site behind it showed through.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func keyDown(with event: NSEvent) {
        if mediaLocked { unlockMedia("key") }
        EnergyBudget.shared.hurry(self)
        if let index = handed.firstIndex(where: { Self.same($0, event) }) {
            handed.remove(at: index)
            return
        }
        handed.append(event)
        let now = event.timestamp
        handed.removeAll { now - $0.timestamp > Self.handAge }
        if handed.count > Self.maxHanded { handed.removeFirst(handed.count - Self.maxHanded) }
        super.keyDown(with: event)
    }

    /// Put the keyboard on this page. Views are rebuilt when memory is freed, so callers use this
    /// instead of holding on to a first-responder target.
    func focusInWindow() {
        if let window { takeKeys(in: window); return }
        // A pane can be selected before SwiftUI has put its view in the window yet.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.takeKeys(in: window)
        }
    }

    private func takeKeys(in window: NSWindow) {
        guard window.firstResponder !== self else { return }
        if !window.makeFirstResponder(self) {
            AppLog.write("browser: a page couldn't take the keyboard after its tab was clicked")
        }
    }

    /// WebKit sends the very same event back, and rapid keys can come back out of order. Timestamp
    /// and key code identify a press without confusing two presses of the same key.
    private static func same(_ one: NSEvent, _ other: NSEvent) -> Bool {
        one === other || (one.timestamp == other.timestamp && one.keyCode == other.keyCode && one.type == other.type)
    }

    // MARK: Download page as PDF

    /// Every page Frequency shows in a web view gets this item: browser pages, Fansly/Instagram,
    /// YouTube, mail previews and windows a page opened.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        Self.addPDFItem(to: menu, target: self)
        addSaveVideoItem(to: menu, event)
        return menu
    }

    /// WebKit sometimes builds and opens its own menu instead of asking `menu(for:)`. Adding the
    /// item here as well means right-click works on every page either way.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        Self.addPDFItem(to: menu, target: self)
        addSaveVideoItem(to: menu, event)
    }

    // MARK: Save Instagram Video

    private static let saveVideoItemID = "frequency.saveInstagramVideo"

    /// Instagram pages only, at the top: saves the video under the pointer.
    private func addSaveVideoItem(to menu: NSMenu, _ event: NSEvent) {
        guard InstagramSave.isInstagram(url), bounds.width > 0, bounds.height > 0,
              !menu.items.contains(where: { $0.identifier?.rawValue == Self.saveVideoItemID }) else { return }
        let p = convert(event.locationInWindow, from: nil)
        let item = NSMenuItem(title: "Save Instagram Video", action: #selector(saveInstagramVideo(_:)), keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(Self.saveVideoItemID)
        item.target = self
        item.representedObject = NSValue(point: NSPoint(x: p.x / bounds.width, y: (isFlipped ? p.y : bounds.height - p.y) / bounds.height))
        menu.insertItem(item, at: 0)
    }

    @objc private func saveInstagramVideo(_ sender: NSMenuItem) {
        InstagramSave.shared.save(from: self, at: (sender.representedObject as? NSValue)?.pointValue)
    }

    private static func addPDFItem(to menu: NSMenu, target: FrequencyWebView) {
        guard !menu.items.contains(where: { $0.identifier?.rawValue == Self.pdfItemID }) else { return }
        let item = NSMenuItem(title: "Download Page as PDF…",
                              action: #selector(downloadPageAsPDF), keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(Self.pdfItemID)
        item.target = target
        if menu.items.isEmpty {
            menu.addItem(item)
        } else {
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
    }

    private static let pdfItemID = "frequency.downloadPageAsPDF"

    @objc private func downloadPageAsPDF() {
        WebPagePDF.save(from: self)
    }
}

extension WKWebView {
    /// Every Frequency page stops and frees its media through these two, never by calling
    /// `setAllMediaPlaybackSuspended` itself (see the media lock in `FrequencyWebView`).
    func lockMediaIfOffScreen() {
        if let page = self as? FrequencyWebView { page.lockMediaWhenOffScreen() } else { setAllMediaPlaybackSuspended(true) }
    }

    func unlockPageMedia() {
        if let page = self as? FrequencyWebView { page.unlockMedia() } else { setAllMediaPlaybackSuspended(false) }
    }
}
