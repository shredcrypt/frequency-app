import AppKit
import WebKit

/// One web box a native field stands in for. Coordinates are CSS points from the page relay.
struct SystemAutoFillTarget {
    let fieldID: String
    let kind: AutoFillFieldKind
    let cssX: Double
    let cssY: Double
    let cssWidth: Double
    let cssHeight: Double
    /// Every box of a split code input, in page order. Empty for a normal box.
    let splitIDs: [String]
    /// What the web box holds now, so the native field starts with the same text. Never logged.
    let value: String
}

/// Apple Passwords and one-time codes inside Frequency's browser.
///
/// Why this exists: WKWebView in an app like Frequency does not show the Passwords AutoFill menu
/// or "From Messages" codes (Safari gets those through private WebKit hooks). AppKit text fields
/// do, when their `contentType` says what they are for. So when a page focuses an email, password,
/// or code box, a real `NSTextField` is placed exactly over it and takes the keyboard. macOS shows
/// its own AutoFill menu there (Touch ID is asked by macOS itself). Whatever lands in the native
/// field — typed, pasted, or AutoFilled — is written into the web box straight away. Enter, Tab,
/// Escape, or a scroll hands the keyboard back to the page. A click anywhere else in the window
/// closes the native field, and it stays closed until that box is clicked again.
///
/// It never submits a form by itself. Return submits only because the person pressed Return.
/// Logs say what kind of box and what happened, never a value, a code, or an address.
@MainActor
final class SystemAutoFill: NSObject, NSTextFieldDelegate {
    static let shared = SystemAutoFill()

    private static let enabledKey = "browser.systemAutofill"
    /// On by default. `defaults write <bundle id> browser.systemAutofill -bool NO` turns the bridge off.
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    private weak var webView: WKWebView?
    private var targets: [SystemAutoFillTarget] = []
    private var fields: [String: NSTextField] = [:]
    private var order: [String] = []
    private var lastValues: [String: String] = [:]
    private var systemFilled: Set<String> = []
    private var finishing = false
    private var onProblem: ((String) -> Void)?
    private var lastLoggedCodeField: String?
    /// The web box each native field stands for, in the web view's own points (the native field
    /// is one line high and sits inside it). A click inside the box is not "a click elsewhere".
    private var boxFrames: [String: NSRect] = [:]
    /// Exists only while a native field is showing.
    private var mouseMonitor: Any?
    /// The native field the person last closed by clicking somewhere else, and on which page.
    private weak var dismissedWeb: WKWebView?
    private var dismissal: AutoFillDismissal?
    private var lastRefusalLog: Double = 0
    /// When the native fields were put up (steady clock).
    private var openedAt: Double = 0
    private var retakes = 0
    /// A field that loses the keyboard this soon after opening lost it to the page, not the person.
    private static let settleTime: Double = 0.6

    var isShowing: Bool { !fields.isEmpty }

    /// Is this web view the one with a native field over it right now?
    func isShowing(on web: WKWebView) -> Bool { isShowing && webView === web }

    // MARK: show

    /// Put native fields over `targets` and give the keyboard to the one for `activeID`.
    /// Shown only while the person is working in this page (the web view has the keyboard), so a
    /// page that focuses a box on load never steals typing from the address bar.
    /// requireKeyboard: false only when the person asked for it (the "Apple Passwords…" row).
    func show(on web: WKWebView, targets newTargets: [SystemAutoFillTarget], activeID: String,
              requireKeyboard: Bool = true, trigger: String = "asked", onProblem: @escaping (String) -> Void) {
        guard Self.enabled, !newTargets.isEmpty else { return }
        guard let window = web.window else {
            AppLog.write("browser autofill: page isn't in a window, native AutoFill not shown")
            if !requireKeyboard {
                onProblem("Apple Passwords couldn't open because this page isn't on screen. Show the page, then click the box again.")
            }
            return
        }
        guard !requireKeyboard || Self.webViewHasKeyboard(web, in: window) else { return }
        // Same boxes already covered: just move the keyboard to the clicked one.
        if webView === web, Set(fields.keys) == Set(newTargets.map(\.fieldID)), let f = fields[activeID] {
            window.makeFirstResponder(f)
            return
        }
        teardown()
        self.onProblem = onProblem
        let scale = Double(web.magnification * web.pageZoom)
        let bounds = web.bounds
        var made: [NSTextField] = []
        for target in newTargets {
            guard let frame = AutoFillLogic.overlayFrame(
                cssX: target.cssX, cssY: target.cssY, cssWidth: target.cssWidth, cssHeight: target.cssHeight,
                scale: scale, viewWidth: Double(bounds.width), viewHeight: Double(bounds.height)) else { continue }
            let field = makeField(for: target, boxFrame: frame, flipped: web.isFlipped, viewHeight: Double(bounds.height))
            web.addSubview(field)
            let boxY = web.isFlipped ? frame.y : Double(bounds.height) - frame.y - frame.height
            boxFrames[target.fieldID] = NSRect(x: frame.x, y: boxY, width: frame.width, height: frame.height)
            fields[target.fieldID] = field
            order.append(target.fieldID)
            lastValues[target.fieldID] = target.value
            made.append(field)
        }
        targets = newTargets.filter { fields[$0.fieldID] != nil }
        guard let active = fields[activeID] ?? made.first else {
            AppLog.write("browser autofill: box is off screen, native AutoFill not shown")
            teardown()
            onProblem("Apple Passwords couldn't open on that box because it's off screen. Scroll until the box is fully visible, then click it again.")
            return
        }
        webView = web
        for (i, f) in made.enumerated() { f.nextKeyView = i + 1 < made.count ? made[i + 1] : nil }
        guard window.makeFirstResponder(active) else {
            AppLog.write("browser autofill: native field couldn't take the keyboard")
            teardown()
            onProblem("Apple Passwords couldn't open on that box. Click the box again, or type in it as usual.")
            return
        }
        if let editor = active.currentEditor() {
            editor.selectedRange = NSRange(location: (active.stringValue as NSString).length, length: 0)
        }
        installMouseMonitor()
        openedAt = ProcessInfo.processInfo.systemUptime
        retakes = 0
        let kinds = targets.map { AutoFillLogic.logName($0.kind) }
        if let code = targets.first(where: { $0.kind == .oneTimeCode }) {
            let key = "\(ObjectIdentifier(web).hashValue)-\(code.fieldID)"
            if lastLoggedCodeField != key {
                lastLoggedCodeField = key
                AppLog.write("browser autofill: one-time code field found (split=\(max(code.splitIDs.count, 1)))")
            }
        } else {
            AppLog.write("browser autofill: Apple Passwords field opened (\(kinds.joined(separator: ", "))) trigger=\(trigger)")
        }
    }

    private static func webViewHasKeyboard(_ web: WKWebView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder === web { return true }
        if let view = responder as? NSView, view.isDescendant(of: web) { return true }
        return false
    }

    private func makeField(for target: SystemAutoFillTarget, boxFrame: (x: Double, y: Double, width: Double, height: Double),
                           flipped: Bool, viewHeight: Double) -> NSTextField {
        let field: NSTextField = target.kind.isPassword ? BridgeSecureField() : BridgeField()
        (field as? BridgeLeaving)?.onLeftWindow = { [weak self] in self?.webViewLeft() }
        switch target.kind {
        case .username: field.contentType = .username; field.placeholderString = "Email or username"
        case .password: field.contentType = .password; field.placeholderString = "Password"
        case .newPassword: field.contentType = .newPassword; field.placeholderString = "New password"
        case .oneTimeCode: field.contentType = .oneTimeCode; field.placeholderString = "Code"
        case .none: break
        }
        let fontSize = min(18, max(11, boxFrame.height * 0.45))
        field.font = target.kind == .oneTimeCode
            ? .monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
            : .systemFont(ofSize: fontSize)
        field.alignment = target.splitIDs.count > 1 ? .center : .natural
        field.isBezeled = true
        field.bezelStyle = .squareBezel
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.focusRingType = .exterior
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.stringValue = target.value
        field.delegate = self
        field.setAccessibilityLabel(AutoFillLogic.logName(target.kind).capitalized)
        // A text field draws its text at the top, so it is sized to one line and centred on the box.
        let height = min(boxFrame.height, Double(field.intrinsicContentSize.height) + 2)
        let yTop = boxFrame.y + (boxFrame.height - height) / 2
        let y = flipped ? yTop : viewHeight - yTop - height
        field.frame = NSRect(x: boxFrame.x, y: y, width: boxFrame.width, height: height)
        return field
    }

    // MARK: typing and AutoFill

    func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSTextField, let id = fieldID(of: field) else { return }
        let duringKey = NSApp.currentEvent?.type == .keyDown
        let old = lastValues[id] ?? ""
        let new = field.stringValue
        if AutoFillLogic.looksLikeSystemFill(oldValue: old, newValue: new, duringKeyPress: duringKey) {
            noteSystemFill(id)
            // AutoFill may also fill the partner box (password) without telling that field's delegate.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.syncAll() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.syncAll() }
        }
        write(id)
        syncAll()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let field = control as? NSTextField, let id = fieldID(of: field) else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            finish(handBackTo: id, mode: "submit")
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finish(handBackTo: id, mode: "stay")
            return true
        case #selector(NSResponder.insertTab(_:)):
            if id == order.last { finish(handBackTo: id, mode: "next"); return true }
            return false
        case #selector(NSResponder.insertBacktab(_:)):
            if id == order.first { finish(handBackTo: id, mode: "stay"); return true }
            return false
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ note: Notification) {
        guard !finishing else { return }
        // Tabbing between our own fields ends one and begins the other; only a click somewhere else
        // (the page, the toolbar, another app) closes the native fields.
        let ended = note.object as? NSTextField
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShowing, !self.finishing else { return }
            if let window = self.webView?.window, self.ownsKeyboard(in: window) { return }
            let ms = Int((ProcessInfo.processInfo.systemUptime - self.openedAt) * 1000)
            let to = self.webView?.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"
            // The click that opened the field is still being finished by the page, and the page
            // takes the keyboard back for itself (measured: 2 ms after opening). That used to
            // close the field on every quick click. The field takes the keyboard again, twice at most.
            if ms < Int(Self.settleTime * 1000), self.retakes < 2, let web = self.webView, let window = web.window,
               window.firstResponder === web, let field = ended, self.fields.values.contains(where: { $0 === field }),
               window.makeFirstResponder(field) {
                self.retakes += 1
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
                }
                AppLog.write("browser autofill: kept the field open (the page took the keyboard back after \(ms) ms)")
                return
            }
            if ms < Int(Self.settleTime * 1000) {
                // The page took the keyboard back while the same click that opened the field was
                // still going on. Not the person's doing: nothing is remembered, so the click's
                // own `click` event can open it again.
                self.syncAll()
                self.teardown()
                AppLog.write("browser autofill: closed (the page took the keyboard back after \(ms) ms, keyboard now in \(to))")
            } else {
                self.closedByPerson(why: "the keyboard went to \(to) after \(ms) ms")
            }
        }
    }

    // MARK: a click somewhere else closes it

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.mouseWentDown(in: event.window, at: event.locationInWindow) }
            return event   // the click itself carries on to whatever was clicked
        }
    }

    /// A mouse press while native fields are showing. Inside one of the covered boxes: nothing.
    /// Anywhere else in the same window (the page, the toolbar, the tab bar, empty space): the
    /// fields close and stay closed. Other windows (macOS's own AutoFill list, Touch ID) are left alone.
    func mouseWentDown(in eventWindow: NSWindow?, at point: NSPoint) {
        guard isShowing, !finishing, let web = webView, let window = web.window, eventWindow === window else { return }
        let inWeb = web.convert(point, from: nil)
        for (id, box) in boxFrames {
            if box.insetBy(dx: -3, dy: -3).contains(inWeb) { return }
            if let f = fields[id], f.frame.insetBy(dx: -3, dy: -3).contains(inWeb) { return }
        }
        closedByPerson(why: "click elsewhere")
    }

    /// Keeps what was typed (it is already in the web box), removes the native fields, and
    /// remembers that this box was closed on purpose so the page's own focus event can't reopen it.
    private func closedByPerson(why: String) {
        guard isShowing, !finishing, let web = webView else { return }
        syncAll()
        let ids = Set(targets.flatMap { [$0.fieldID] + $0.splitIDs })
        let active = activeFieldID() ?? order.first
        dismissedWeb = web
        dismissal = AutoFillDismissal(fieldIDs: ids, at: ProcessInfo.processInfo.systemUptime)
        let quiet = active.flatMap { Self.call("__frequencyBridgeQuiet", [$0]) }
        teardown()
        if let quiet { web.evaluateJavaScript(quiet, in: nil, in: BrowserFormRelay.world) { _ in } }
        AppLog.write("browser autofill: closed (\(why)); it opens again when the box is clicked")
    }

    /// Asked before a native field is opened because the page reported focus on a box.
    func mayOpen(on web: WKWebView, activeID: String, byPointer: Bool, trigger: String) -> Bool {
        guard dismissedWeb === web else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        switch AutoFillLogic.reopen(dismissal: dismissal, activeID: activeID, byPointer: byPointer, now: now) {
        case .allow:
            return true
        case .allowAndForget:
            dismissal = nil; dismissedWeb = nil
            return true
        case .refuse:
            if now - lastRefusalLog > 2 {
                lastRefusalLog = now
                AppLog.write("browser autofill: stayed closed after a click elsewhere (trigger=\(trigger))")
            }
            return false
        }
    }

    /// The page went to a new address: its boxes are new, so nothing is "closed on purpose" any more.
    func pageNavigated(_ web: WKWebView) {
        if dismissedWeb === web { dismissal = nil; dismissedWeb = nil }
    }

    /// For checks: is a "closed on purpose" remembered for this page?
    func isHeldClosed(on web: WKWebView) -> Bool { dismissedWeb === web && dismissal != nil }

    private func ownsKeyboard(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        for f in fields.values {
            if responder === f { return true }
            if let editor = responder as? NSTextView, editor.delegate === f { return true }
        }
        return false
    }

    private func fieldID(of field: NSTextField) -> String? {
        fields.first(where: { $0.value === field })?.key
    }

    private func noteSystemFill(_ id: String) {
        guard !systemFilled.contains(id), let target = targets.first(where: { $0.fieldID == id }) else { return }
        systemFilled.insert(id)
        if target.kind == .oneTimeCode {
            AppLog.write("browser autofill: system filled a one-time code")
        } else {
            AppLog.write("browser autofill: system filled a login box (\(AutoFillLogic.logName(target.kind)))")
        }
    }

    /// Write any native field whose text changed since the last write (AutoFill can fill the
    /// password box while the email box is the one being edited).
    private func syncAll() {
        for id in order {
            guard let f = fields[id], f.stringValue != lastValues[id] else { continue }
            if (lastValues[id] ?? "").isEmpty, f.stringValue.count > 1 { noteSystemFill(id) }
            write(id)
        }
    }

    private func write(_ id: String) {
        guard let web = webView, let field = fields[id],
              let target = targets.first(where: { $0.fieldID == id }) else { return }
        let value = field.stringValue
        lastValues[id] = value
        let fromSystem = systemFilled.contains(id)
        let script: String?
        if target.splitIDs.count > 1 {
            let chars = AutoFillLogic.spreadCode(value, boxCount: target.splitIDs.count)
            script = Self.call("__frequencyBridgeSpread", [target.splitIDs, chars])
        } else {
            let clean = target.kind == .oneTimeCode && fromSystem ? AutoFillLogic.cleanCode(value) : value
            script = Self.call("__frequencyBridgeSet", [id, clean, fromSystem])
        }
        guard let script else { return reportWriteFailure() }
        web.evaluateJavaScript(script, in: nil, in: BrowserFormRelay.world) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                if case .success(let ok) = result, (ok as? Bool) == true {
                    if fromSystem { self.markAutofilled(target, in: web) }
                    return
                }
                // A late answer from a page the native field has already left must not close a newer one.
                guard self.webView === web else {
                    AppLog.write("browser autofill: couldn't write into the page's box (field already closed)")
                    return
                }
                self.reportWriteFailure()
            }
        }
    }

    private func reportWriteFailure() {
        AppLog.write("browser autofill: couldn't write into the page's box")
        let problem = onProblem
        teardown()
        problem?("Couldn't put that into the page's box. The page may have changed. Click the box and try again.")
    }

    /// macOS 27 lets an app's own script give a box Safari's yellow "AutoFilled" look.
    private func markAutofilled(_ target: SystemAutoFillTarget, in web: WKWebView) {
        guard #available(macOS 27.0, *) else { return }
        let ids = target.splitIDs.isEmpty ? [target.fieldID] : target.splitIDs
        guard let list = Self.json(ids) else { return }
        let script = """
        \(list).forEach(function (id) {
          var el = document.querySelector('[data-frequency-field-id="' + id + '"]');
          if (el && 'autofilled' in el) el.autofilled = true;
        })
        """
        web.evaluateJavaScript(script, in: nil, in: Self.autofillWorld) { _ in }
    }

    @available(macOS 27.0, *)
    private static let autofillWorld: WKContentWorld = {
        let config = WKContentWorld.Configuration()
        config.autofillScriptingEnabled = true
        return WKContentWorld(configuration: config)
    }()

    private static func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// `window.fn(...args) === true`, with the arguments passed as JSON (never pasted into the code).
    private static func call(_ fn: String, _ args: [Any]) -> String? {
        guard let list = json(args) else { return nil }
        return "typeof window.\(fn) === 'function' && window.\(fn).apply(null, \(list)) === true"
    }

    // MARK: closing

    /// Close the native fields and give the keyboard back to the web box.
    /// mode: "stay" keeps typing in the same box, "next" moves on (Tab), "submit" is Return.
    func finish(handBackTo id: String?, mode: String) {
        guard isShowing, !finishing else { return }
        syncAll()
        guard let web = webView, let id,
              let quiet = Self.call("__frequencyBridgeQuiet", [id]),
              let focus = Self.call("__frequencyBridgeFocus", [id, mode]) else {
            teardown()
            return
        }
        teardown()
        // Quiet the box first, so the focus event WebKit sends when the page gets the keyboard back
        // doesn't open the native field again.
        web.evaluateJavaScript(quiet, in: nil, in: BrowserFormRelay.world) { _ in
            MainActor.assumeIsolated {
                web.window?.makeFirstResponder(web)
                web.evaluateJavaScript(focus, in: nil, in: BrowserFormRelay.world) { result in
                    MainActor.assumeIsolated {
                        if case .success(let ok) = result, (ok as? Bool) == true { return }
                        AppLog.write("browser autofill: couldn't give the keyboard back to the page's box")
                    }
                }
            }
        }
    }

    /// The page scrolled or resized: the native field would float in the wrong place. Keep what
    /// was typed and let the person carry on in the web box.
    func pageMoved(_ web: WKWebView) {
        guard isShowing(on: web) else { return }
        let id = activeFieldID() ?? order.first
        finish(handBackTo: id, mode: "stay")
    }

    /// Close the native fields (offers cleared, private page). If one of them has the keyboard,
    /// the web box gets it back; otherwise the keyboard stays where the person put it.
    func dismiss() {
        guard isShowing, !finishing else { return }
        if let id = activeFieldID() {
            finish(handBackTo: id, mode: "stay")
        } else {
            syncAll()
            teardown()
        }
    }

    private func activeFieldID() -> String? {
        guard let window = webView?.window, let responder = window.firstResponder else { return nil }
        for (id, f) in fields {
            if responder === f { return id }
            if let editor = responder as? NSTextView, editor.delegate === f { return id }
        }
        return nil
    }

    private func webViewLeft() {
        guard isShowing, !finishing else { return }
        // Values were already written on every change; nothing to hand back to.
        teardown()
    }

    /// Removes the native fields. It never hands the keyboard to the web view itself: WebKit would
    /// send the box a focus event before it is quieted, and the native field would open again.
    /// `finish` does the hand-back in the safe order.
    private func teardown() {
        finishing = true
        for f in fields.values {
            f.delegate = nil
            (f as? BridgeLeaving)?.onLeftWindow = nil
            f.removeFromSuperview()
        }
        fields = [:]
        boxFrames = [:]
        order = []
        targets = []
        lastValues = [:]
        systemFilled = []
        webView = nil
        onProblem = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        finishing = false
    }
}

/// Lets the bridge notice when the web view (and so the field) leaves the window: a tab switch.
@MainActor
private protocol BridgeLeaving: AnyObject {
    var onLeftWindow: (() -> Void)? { get set }
}

private final class BridgeField: NSTextField, BridgeLeaving {
    var onLeftWindow: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { onLeftWindow?() }
    }
}

private final class BridgeSecureField: NSSecureTextField, BridgeLeaving {
    var onLeftWindow: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { onLeftWindow?() }
    }
}
