import Foundation

/// What an Instagram page shows at one moment. One script reads it all; everything the Send button decides
/// (who the chat is with, is it limited, did the message arrive) is decided from this, in plain Swift.
struct InstagramSight: Codable, Equatable {
    enum Place: String, Codable { case profile, missing, signedOut, elsewhere }
    /// `them` stands on the left, `us` on the right, `note` in the middle (a date, "Seen").
    enum Side: String, Codable { case them, us, note }

    struct Line: Codable, Equatable {
        var from: Side
        var text: String
        var picture = false
    }

    struct Chat: Codable, Equatable {
        var lines: [Line]
        /// What stands in the message box.
        var draft: String
        /// The box has a Send button that can be seen: "text" or "icon", or "" without one.
        var send: String
        var loading: Bool
        /// Texts in the chat but outside its messages, and icons in it whose name is about sending.
        var around: [String]
    }

    var place: Place
    /// The buttons at the top of the profile.
    var buttons: [String]
    /// Dialogs and alerts on screen. A chat window, and what people write in it, is not one.
    var alerts: [String]
    /// Instagram's own question ("Turn on notifications") that covers the chat.
    var asksNotNow: Bool
    /// The chat with exactly the person asked for, or nil.
    var chat: Chat?

    /// "You're doing this too much", or "we think this is automated": the words of the warning, or nil.
    var warning: String? {
        alerts.first { $0.range(of: "try again later|we (restrict|limit)|action blocked|temporarily blocked|automated (behavio|activity)|compromised|unusual activity",
                                options: [.regularExpression, .caseInsensitive]) != nil }.map(Self.plain)
    }
    var followed: String? { buttons.contains("Requested") ? "Requested" : buttons.contains("Following") ? "Following" : nil }

    // MARK: Text

    /// The same text whichever way Instagram writes it: no invisible marks, single spaces.
    static func plain(_ s: String) -> String {
        let kept = String(String.UnicodeScalarView(s.unicodeScalars.filter { ![0x200B, 0xFEFF, 0xFE0F].contains($0.value) }))
        return kept.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func saysNotSent(_ s: String) -> Bool {
        s.range(of: "(couldn.t|could not|failed to|not) (be )?(send|sent|deliver|delivered)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Instagram's own small words under a message.
    private static func isStatus(_ s: String) -> Bool {
        s.range(of: #"^((seen|sent|delivered)( (by|just|yesterday|today|on|\d).*)?|you sent|edited|sending.*)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Did it arrive?

    enum Arrival: Equatable {
        /// The old conversation, and after it exactly this message from us.
        case arrived
        /// The old conversation, and nothing new from us.
        case notThere
        /// Instagram says that something wasn't sent.
        case refused
        /// The page doesn't continue the conversation that was there before, so it proves nothing.
        case unclear
    }

    /// What was said, in order: no dates, pictures, status words or "couldn't send" notices.
    static func said(_ lines: [Line], besides text: String) -> [(at: Int, line: Line)] {
        lines.enumerated().compactMap { n, l in
            let t = plain(l.text)
            if l.from == .note || l.picture || t.isEmpty { return nil }
            if t != text, isStatus(t) || saysNotSent(t) { return nil }
            return (n, Line(from: l.from, text: t))
        }
    }

    /// Compares the chat from before the press with the chat now. Instagram may draw more of the old messages
    /// than before, or only the newest of them, so both are laid over each other by their end. A copy of the
    /// same text from earlier, or one that the other person wrote, can't pass for this message.
    static func arrival(of message: String, before: Chat, now: Chat, alertsBefore: [String], alertsNow: [String]) -> Arrival {
        let text = plain(message)
        func notices(_ c: Chat, _ alerts: [String]) -> Int { (c.around + alerts).filter { saysNotSent($0) }.count }
        if notices(now, alertsNow) > notices(before, alertsBefore) { return .refused }
        let old = said(before.lines, besides: text).map(\.line), new = said(now.lines, besides: text)

        func refusals(_ lines: ArraySlice<Line>) -> Int { lines.filter { plain($0.text) != text && saysNotSent(plain($0.text)) }.count }
        // A notice that already stood under the last old message is not about this one.
        let known = refusals(before.lines[((said(before.lines, besides: text).last?.at ?? -1) + 1)...])

        func judge(after end: Int) -> Arrival {
            if refusals(now.lines[(end == 0 ? 0 : new[end - 1].at + 1)...]) > known { return .refused }
            let ours = new[end...].map(\.line).filter { $0.from == .us }
            if ours.isEmpty { return .notThere }
            guard ours[0].text == text else { return .unclear }
            if ours.count == 1 { return .arrived }
            // "Sent" with Instagram's own "Sent" under it, or the card Instagram adds under a link.
            if isStatus(text) { return ours.count == 2 && ours[1].text == text ? .arrived : .unclear }
            let card = end > 0 && text.range(of: "https?://|www\\.", options: [.regularExpression, .caseInsensitive]) != nil
            return card && !ours.dropFirst().contains { $0.text == text } ? .arrived : .unclear
        }
        // It was empty. Anything else from before that shows up now was simply drawn late.
        if old.isEmpty { return judge(after: 0) }
        // The usual case: all of it is still there, from the top. Only where it is also all there at the very end
        // ("yes", "yes") it can't be told whether one was added below or an older one appeared above.
        if new.count >= old.count, new.prefix(old.count).map(\.line) == old {
            if new.count > old.count, new.suffix(old.count).map(\.line) == old { return .unclear }
            return judge(after: old.count)
        }
        // Otherwise every place where the old conversation could end must lead to the same answer. Places that
        // have all of it count first; only if there is none, those where its top is no longer drawn.
        func ends(_ range: ClosedRange<Int>) -> [Int] {
            range.filter { end in
                let k = min(end, old.count)
                return new[(end - k)..<end].map(\.line) == Array(old.suffix(k))
            }
        }
        if new.isEmpty { return .unclear }
        let whole = new.count >= old.count ? ends(old.count...new.count) : []
        let answers = (whole.isEmpty ? ends(1...min(new.count, old.count)) : whole).map { judge(after: $0) }
        guard let first = answers.first, answers.allSatisfy({ $0 == first }) else { return .unclear }
        return first
    }

    /// Nothing was said in this chat yet, as far as it shows.
    static func isEmpty(_ c: Chat, besides text: String) -> Bool { said(c.lines, besides: plain(text)).isEmpty }

    // MARK: Reading the page

    /// Reads the page for the chat with, or profile of, `user`, and marks three things for the next click:
    /// the top of the profile (data-fq-top), the message box (data-fq-box) and its Send button (data-fq-send).
    ///
    /// The chat: going up from a message box, the first part of the page that links to a profile outside its
    /// scrolling messages is the chat with its header, and that link must be theirs and the only one. A link
    /// inside a message proves nothing. It stops before anything bigger than one chat: a second box, the
    /// profile page itself, or Instagram's side menu.
    static func script(user: String) -> String {
        """
        (() => {
          const user = '\(user.lowercased())', BOX = '[contenteditable="true"][role="textbox"]', BUTTON = 'button, [role="button"]';
          const all = (sel, from) => Array.from((from || document).querySelectorAll(sel));
          const seen = e => { const r = e.getBoundingClientRect(); return r.width >= 2 && r.height >= 2; };
          const label = e => (e.innerText || '').trim();
          const own = e => Array.from(e.childNodes).map(k => k.nodeType === 3 ? k.data : '').join('').trim();
          const emoji = i => i.alt && !/\\p{L}/u.test(i.alt);
          const words = el => { let s = ''; const w = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
            for (let n = w.nextNode(); n; n = w.nextNode()) s += n.nodeType === 3 ? n.data : n.tagName === 'IMG' ? (emoji(n) ? n.alt : '') : n.tagName === 'BR' ? ' ' : ''; return s; };
          const mark = (name, e) => { all('[' + name + ']').forEach(o => { if (o !== e) o.removeAttribute(name); }); if (e) e.setAttribute(name, ''); };

          const names = ['Follow', 'Follow Back', 'Following', 'Requested', 'Message'];
          const heads = all('header').filter(h => all(BUTTON, h).some(b => names.includes(label(b))));
          const top = heads.find(h => all(BUTTON, h).some(b => names.includes(label(b)) && seen(b)));
          const at = location.pathname.toLowerCase().split('/')[1];
          const place = all('a[href^="/accounts/login"], input[type="password"]').length ? 'signedOut' : at === user
            ? (!top && /(this page|profile) isn.t available/i.test(document.body.innerText) ? 'missing' : 'profile')
            : ['accounts', 'challenge', 'checkpoint', 'suspended', 'consent', 'two_factor'].includes(at) ? 'signedOut' : 'elsewhere';
          mark('data-fq-top', at === user ? top : null);

          const reserved = ['direct', 'accounts', 'about', 'legal', 'privacy', 'terms', 'help', 'stories', 'explore', 'reels'];
          const profile = a => { try { const u = new URL(a.href); if (!/^(www\\.)?instagram\\.com$/.test(u.hostname)) return ''; const m = u.pathname.toLowerCase().match(/^\\/([a-z0-9._]+)\\/?$/); return m && !reserved.includes(m[1]) ? m[1] : ''; } catch (e) { return ''; } };
          // The outermost part between e and p (p too) that scrolls. Where the box scrolls together with its
          // messages, p itself is that part, and then a link in a message still proves nothing.
          const memo = new Map();
          const scroller = (e, p) => {
            const k = e.parentElement;
            if (!k || k === p.parentElement) return null;
            if (!memo.has(p)) memo.set(p, new Map());
            const known = memo.get(p);
            if (!known.has(k)) known.set(k, (k === p ? null : scroller(k, p)) || (/auto|scroll/.test(getComputedStyle(k).overflowY) ? k : null));
            return known.get(k);
          };
          const menu = 'nav, [role="navigation"], a[href^="/explore"], a[href^="/reels"], a[href^="/direct/inbox"]';
          const find = () => {
            for (const b of all(BOX).filter(seen))
              for (let p = b.parentElement; p && p !== document.body; p = p.parentElement) {
                if (heads.some(h => p.contains(h)) || all(BOX, p).filter(seen).length > 1 || p.querySelector(menu)) break;
                const who = all('a[href]', p).filter(a => profile(a) && seen(a) && !scroller(a, p)).map(profile);
                if (!who.length) continue;
                // Without a part of its own that scrolls, header and messages can't be told apart.
                const messages = all('*', p).some(e => !b.contains(e) && !e.contains(b) && /auto|scroll/.test(getComputedStyle(e).overflowY));
                if (messages && who.every(w => w === user)) return [b, p];
                break;
              }
            return null; };
          const found = find();
          const alerts = all('[role="dialog"], [role="alert"]').filter(d => seen(d) && !d.querySelector(BOX) && !(found && found[1].contains(d) && scroller(d, found[1])))
            .map(d => label(d).slice(0, 500)).slice(0, 10);
          const asksNotNow = all('[role="dialog"] button').some(b => seen(b) && label(b) === 'Not Now');

          let chat = null, box = null, send = null;
          if (found) {
            const [b, p] = found; box = b;
            const parts = all('*', p).filter(e => seen(e) && !b.contains(e) && !e.contains(b));
            const isSend = e => label(e) === 'Send' || e.getAttribute('aria-label') === 'Send' || !!e.querySelector('svg[aria-label="Send"]');
            send = parts.filter(e => e.matches(BUTTON) && isSend(e) && !scroller(e, p)).pop() || null;

            // A line is a whole block of text, so an emoji, a link or a name inside it stays part of it.
            const blocks = new Set(), pictures = new Set(), around = [];
            for (const e of parts) {
              const inside = scroller(e, p);
              for (const a of ['aria-label', 'title']) if (/sen[dt]|deliver/i.test(e.getAttribute(a) || '')) around.push(e.getAttribute(a).slice(0, 120));
              if (e.tagName === 'IMG' && !emoji(e)) { if (inside && e.alt && e.getBoundingClientRect().width > 60) pictures.add(e); continue; }
              if (e.tagName !== 'IMG' && !own(e)) continue;
              if (!inside) { around.push(own(e).slice(0, 120)); continue; }
              let k = e.tagName === 'IMG' ? e.parentElement : e;
              while (/^(inline|contents)$/.test(getComputedStyle(k).display) && k.parentElement !== p && scroller(k.parentElement, p)) k = k.parentElement;
              blocks.add(k);
            }
            const inBlock = e => { for (let k = e.parentElement; k && k !== p; k = k.parentElement) if (blocks.has(k)) return true; return false; };
            // Where Instagram draws it says whose it is. Only something short, right in the middle, is nobody's:
            // in a narrow chat a long message can have the same room on both sides.
            const side = e => { const s = scroller(e, p), o = s.getBoundingClientRect(); let r = e.getBoundingClientRect();
              if (e.tagName !== 'IMG') { const g = document.createRange(); g.selectNodeContents(e); r = g.getBoundingClientRect(); }
              const left = r.left - o.left - s.clientLeft, right = s.clientWidth - left - r.width;
              return Math.abs(left - right) < 10 && r.width < s.clientWidth * 0.6 ? 'note' : left < right ? 'them' : 'us'; };
            // The answer has to stay under what a script may send back (80,000 characters): the newest lines count.
            let room = 30000; const lines = [];
            for (const e of parts.filter(e => (blocks.has(e) || pictures.has(e)) && !inBlock(e)).reverse()) {
              const picture = pictures.has(e), text = (picture ? '[picture] ' + e.alt : words(e).trim()).slice(0, 4000);
              if ((room -= text.length + 60) < 0 || lines.length >= 120) break;
              lines.unshift({ from: side(e), text, picture });
            }
            chat = { lines, draft: words(b), send: !send ? '' : label(send) === 'Send' ? 'text' : 'icon', loading: all('[role="progressbar"]', p).some(seen), around: around.slice(-80) };
          }
          mark('data-fq-box', box); mark('data-fq-send', send);
          return { place, buttons: top && at === user ? all(BUTTON, top).filter(seen).map(label).filter(Boolean).slice(0, 20) : [], alerts, asksNotNow, chat };
        })()
        """
    }
}
