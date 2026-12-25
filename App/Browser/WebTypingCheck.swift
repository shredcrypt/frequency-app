import AppKit
import WebKit

/// Test app only (`--check-web-typing`): a browser page built the way a Frequency tab is, in a
/// window off screen, typed into with real key presses. Each editor is typed into with quotes and
/// words the Mac would change by itself; after every press the cursor must be right after what was
/// typed. Also writes which of the Mac's automatic text changes the page has switched on.
@MainActor
enum WebTypingCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-web-typing") else { return }
        Task { await run() }
    }

    private static var failures: [String] = []

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check web-typing: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures.append(name) }
    }

    /// The switches WebKit keeps per web view (the Edit ▸ Spelling and Substitutions menu items).
    static let switches = ["isAutomaticQuoteSubstitutionEnabled", "isAutomaticDashSubstitutionEnabled",
                           "isAutomaticSpellingCorrectionEnabled", "isAutomaticTextReplacementEnabled",
                           "isContinuousSpellCheckingEnabled", "isGrammarCheckingEnabled", "smartInsertDeleteEnabled"]

    static func describe(_ web: WKWebView) -> String {
        switches.map { name in
            let sel = NSSelectorFromString(name)
            guard web.responds(to: sel) else { return "\(name)=missing" }
            typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
            let on = unsafeBitCast(web.method(for: sel), to: Getter.self)(web, sel)
            return "\(name.replacingOccurrences(of: "is", with: "").replacingOccurrences(of: "Enabled", with: ""))=\(on)"
        }.joined(separator: " ")
    }

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        BrowserModel.shared.prepareTabConfiguration(config)
        let web = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        web.customUserAgent = SafariIdentity.userAgent
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFront(nil)
        let switchesNow = describe(web)
        AppLog.write("check web-typing: page switches \(switchesNow)")
        // --web-smart-quotes-on: the page as it was before (the Mac allowed to swap " for “), to
        // show the checks below fail without the fix. Put back at the end of the check.
        let forced = CommandLine.arguments.contains("--web-smart-quotes-on")
        func setQuotes(_ on: Bool) {
            for name in ["setAutomaticQuoteSubstitutionEnabled:", "setAutomaticDashSubstitutionEnabled:"] {
                let sel = NSSelectorFromString(name)
                guard web.responds(to: sel) else { continue }
                typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
                unsafeBitCast(web.method(for: sel), to: Setter.self)(web, sel, on)
            }
        }
        let predictions = web.configuration.allowsInlinePredictions
        let saved = TypingQuiet.webTextChanges.map { UserDefaults.standard.object(forKey: $0) as? Bool == false }
        let quiet = switchesNow.contains("AutomaticQuoteSubstitution=false") && switchesNow.contains("AutomaticDashSubstitution=false")
        check("page_does_not_change_typing", quiet && !saved.contains(false) && !predictions,
              "switches=\(switchesNow) saved_off(quotes,dashes,autocorrect)=\(saved) word_finishing=\(predictions)")
        if forced {
            setQuotes(true)
            AppLog.write("check web-typing: smart quotes put back on for this run → \(describe(web))")
        }

        // A plain page: a text box, and an editor that keeps its own copy of the text and draws it
        // again on every change (the way React-style editors on Reddit and X work).
        let html = """
        <!doctype html><meta charset=utf-8><body style="font:16px -apple-system">
        <textarea id=ta style="width:600px;height:80px"></textarea>
        <div id=ce contenteditable=true style="width:600px;min-height:80px;border:1px solid #999"></div>
        <script>
        function caret(el) {
          if (el.tagName === 'TEXTAREA') return [el.value, el.selectionStart];
          const s = getSelection(); if (!s.rangeCount) return [el.innerText, -1];
          const r = s.getRangeAt(0).cloneRange(); r.selectNodeContents(el); r.setEnd(s.focusNode, s.focusOffset);
          return [el.innerText, r.toString().length];
        }
        window.__state = id => JSON.stringify(caret(document.getElementById(id)));
        window.__place = (id, text, at) => {
          const el = document.getElementById(id); el.focus();
          if (el.tagName === 'TEXTAREA') { el.value = text; el.setSelectionRange(at, at); return; }
          el.textContent = text; const r = document.createRange();
          r.setStart(el.firstChild || el, el.firstChild ? at : 0); r.collapse(true);
          const s = getSelection(); s.removeAllRanges(); s.addRange(r);
        };
        </script>
        """
        web.loadHTMLString(html, baseURL: URL(string: "https://typing-check.invalid/"))
        for _ in 0..<40 where web.isLoading { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(400))
        window.makeFirstResponder(web)

        func js(_ s: String) async -> String {
            (try? await web.evaluateJavaScript(s)) as? String ?? ""
        }
        func press(_ ch: String) async {
            guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, characters: ch,
                                              charactersIgnoringModifiers: ch, isARepeat: false, keyCode: 0) else { return }
            web.keyDown(with: down)
            try? await Task.sleep(for: .milliseconds(60))
        }
        func state(_ id: String) async -> (String, Int) {
            let raw = await js("__state('\(id)')")
            guard let data = raw.data(using: .utf8), let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  arr.count == 2 else { return (raw, -2) }
            return ((arr[0] as? String) ?? "", (arr[1] as? Int) ?? -2)
        }

        for id in ["ta", "ce"] {
            for (name, start, at, insert) in [("quote_middle", "hello world", 5, " \"there\" it's"),
                                              ("misspelled_words_quotes", "ok then", 2, " \"teh\" dont "),
                                              ("quotes_end", "she said", 8, " \"ok\" and 'fine' x")] {
                _ = await js("__place('\(id)', '\(start)', \(at)); 'ok'")
                try? await Task.sleep(for: .milliseconds(150))
                var want = at
                var jumped: [String] = []
                for c in insert {
                    await press(String(c))
                    want += 1
                    let (t, cur) = await state(id)
                    if cur != want { jumped.append("after \(c): at \(cur) wanted \(want) text=\(t)") }
                    if !jumped.isEmpty { break }
                }
                try? await Task.sleep(for: .milliseconds(1200))
                let (t, cur) = await state(id)
                if jumped.isEmpty, cur != want { jumped.append("later: at \(cur) wanted \(want)") }
                check("\(id)_\(name)", jumped.isEmpty, jumped.isEmpty ? "text=\(t)" : jumped.joined(separator: "; ") + " text=\(t)")
                // The page must hold exactly the quotes typed (fails with --web-smart-quotes-on).
                let kept = !t.contains("“") && !t.contains("”") && !t.contains("‘") && !t.contains("’")
                check("\(id)_\(name)_quotes_as_typed", kept && t.contains("\""), "text=\(t)")
            }
        }

        // Real editors from the web (the kind Reddit and X use), when asked: --typing-url <address>.
        let args = CommandLine.arguments
        // The editor X's post box is built on (Draft.js), on a page of its own.
        let draftPage = """
        <!doctype html><meta charset=utf-8><body style="font:16px -apple-system"><div id=root style="width:600px;border:1px solid #999;min-height:80px"></div>
        <script src="https://unpkg.com/react@16.14.0/umd/react.production.min.js"></script>
        <script src="https://unpkg.com/react-dom@16.14.0/umd/react-dom.production.min.js"></script>
        <script src="https://unpkg.com/immutable@3.8.2/dist/immutable.min.js"></script>
        <script src="https://unpkg.com/draft-js@0.11.7/dist/Draft.min.js"></script>
        <script>
        const e = React.createElement;
        function App() { const [s, set] = React.useState(Draft.EditorState.createEmpty());
          return e(Draft.Editor, { editorState: s, onChange: set }); }
        ReactDOM.render(e(App), document.getElementById('root'));
        </script>
        """
        var pages: [(String, URL?)] = []
        if args.contains("--web-draftjs") { pages.append(("draftjs", nil)) }
        for (i, a) in args.enumerated() where a == "--typing-url" && i + 1 < args.count {
            if let url = URL(string: args[i + 1]) { pages.append((url.host ?? "?", url)) }
        }
        for (label, url) in pages {
            if let url { web.load(URLRequest(url: url)) }
            else { web.loadHTMLString(draftPage, baseURL: URL(string: "https://draft-check.invalid/")) }
            for _ in 0..<150 where web.isLoading { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .milliseconds(2500))
            let focused = await js("""
              (() => { const e = document.querySelector('[contenteditable=true]'); if (!e) return 'none';
                e.focus(); const r = document.createRange(); r.selectNodeContents(e); r.collapse(false);
                const s = getSelection(); s.removeAllRanges(); s.addRange(r); return 'ok'; })()
            """)
            _ = await js("""
              (() => { const e = document.querySelector('[contenteditable=true]');
                window.__state = () => { const s = getSelection(); if (!s.rangeCount) return JSON.stringify(['', -1]);
                  const p = s.focusNode && (s.focusNode.nodeType === 3 ? s.focusNode.parentElement : s.focusNode);
                  const block = p && p.closest('p,div[data-block],[data-offset-key],li,h1,h2') || e;
                  const r = document.createRange(); r.selectNodeContents(block); r.setEnd(s.focusNode, s.focusOffset);
                  return JSON.stringify([block.innerText, r.toString().length]); }; return 'ok'; })()
            """)
            if url != nil { await press("\r") }
            for c in "hello world" { await press(String(c)) }
            for _ in 0..<6 {
                let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
                if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, characters: left, charactersIgnoringModifiers: left,
                                             isARepeat: false, keyCode: 123) { web.keyDown(with: ev) }
                try? await Task.sleep(for: .milliseconds(80))
            }
            let (t0, c0) = await state("")
            var want = c0
            var jumped: [String] = []
            for c in " \"there\" it's" {
                await press(String(c))
                want += 1
                let (t, cur) = await state("")
                if cur != want { jumped.append("after \(c): at \(cur) wanted \(want) text=\(t)"); break }
            }
            try? await Task.sleep(for: .milliseconds(1200))
            let (t, cur) = await state("")
            if jumped.isEmpty, cur != want { jumped.append("later: at \(cur) wanted \(want)") }
            let keptQuotes = !t.contains("“") && !t.contains("”") && !t.contains("‘") && !t.contains("’")
            // prosemirror.net's demo curls quotes itself (its own typing rules, not the Mac's).
            if label != "prosemirror.net" { check("site_\(label)_quotes_as_typed", keptQuotes && t.contains("\""), "text=\(t)") }
            check("site_\(label)", focused == "ok" && c0 >= 0 && jumped.isEmpty,
                  "editor=\(focused) start=\(c0) in '\(t0)' " + (jumped.isEmpty ? "text=\(t)" : jumped.joined(separator: "; ")))
        }

        if forced { setQuotes(false) }
        window.contentView = nil
        window.close()
        AppLog.write("check web-typing: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
