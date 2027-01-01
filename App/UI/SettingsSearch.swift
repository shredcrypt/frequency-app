import Foundation

/// One setting as the search box sees it: which tab it lives on, the group heading inside that tab,
/// its label, and the plain-words help shown under it. The Settings views read their labels and help
/// from here too, so what you search for is exactly what you see.
struct SettingsEntry: Hashable, Identifiable {
    let section: String   // tab name, e.g. "Browser"
    let group: String     // heading inside the tab, e.g. "YouTube"
    let title: String     // the switch / button label
    let help: String      // short help under it ("" = none)
    var keywords: String = "" // extra words people might type (not shown)

    var id: String { section + "|" + group + "|" + title }
    /// "Browser › YouTube" — where to find it.
    var place: String { group.isEmpty || group == section ? section : section + " › " + group }
}

enum SettingsSearch {
    /// The Settings tabs, left to right. These names are also the saved `settings.tab` values.
    static let sections = ["Studio Mode", "Accounts", "Mail", "Chat", "Layout", "Browser", "Notifications", "AI", "AI on Websites", "Fanvue", "iPhone", "Safety", "Privacy"]

    /// Settings whose label or help matches every word typed, best matches first.
    /// Empty (or only spaces) → every setting, in page order.
    /// Optional `translate` lets localized UI strings match queries in the active language as well as English.
    static func matches(_ query: String, in entries: [SettingsEntry] = SettingsIndex.all, translate: ((String) -> String)? = nil) -> [SettingsEntry] {
        let words = normalize(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return entries }
        var scored: [(score: Int, index: Int, entry: SettingsEntry)] = []
        for (i, e) in entries.enumerated() {
            let localizedTitle = translate.map { $0(e.title) } ?? ""
            let title = normalize(localizedTitle.isEmpty || localizedTitle == e.title ? e.title : "\(e.title) \(localizedTitle)")
            var restParts = [e.help, e.group, e.section, e.keywords]
            if let translate {
                restParts.append(contentsOf: [translate(e.help), translate(e.group), translate(e.section)])
            }
            let rest = normalize(restParts.joined(separator: " "))
            var score = 0
            var all = true
            for w in words {
                if title.contains(w) { score += 3 } else if rest.contains(w) { score += 1 } else { all = false; break }
            }
            if all { scored.append((score, i, e)) }
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }.map(\.entry)
    }

    /// The one calm line shown when nothing matches.
    static func noMatchLine(_ query: String) -> String {
        "No settings match “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”."
    }

    /// Lowercase, no accents, punctuation turned into spaces ("H.264" → "h 264", "Wi‑Fi" → "wi fi").
    static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let cleaned = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned).split(separator: " ").joined(separator: " ")
    }
}

/// Every setting on every Settings tab. Keep this in page order. Tabs that live in other files
/// (Mail, AI, Fanvue, iPhone) are listed here so search can find them; choosing one opens that tab.
enum SettingsIndex {
    // Accounts
    static let accounts = SettingsEntry(section: "Accounts", group: "Connected accounts", title: "Connected accounts",
        help: "Turn each account on or off, and choose Personal or Work.", keywords: "work personal space enable disable")
    static let profiles = SettingsEntry(section: "Accounts", group: "Browser profiles", title: "Instagram, Fansly and WeChat profiles",
        help: "Choose Personal or Work, and how each profile uses a VPN.", keywords: "instagram fansly wechat weixin profile vpn tunnel")
    static let vpnTunnels = SettingsEntry(section: "Accounts", group: "VPN tunnels", title: "Built-in VPN tunnels",
        help: "Frequency keeps its own encrypted copy of each VPN file on this Mac. The files you import stay where they are unless you move them to the Trash. Each tunnel starts only when its profile wakes and stops shortly after it sleeps. Voice and video calls are off in these tabs, because they could show your Mac's address.",
        keywords: "vpn wireguard proton tunnel proxy ip isolate")
    static let linkApp = SettingsEntry(section: "Accounts", group: "Add an account", title: "Add an account",
        help: "WhatsApp, Signal and Telegram link with a QR code. Messenger, LinkedIn and WeChat sign in on their own pages. Email accounts are in the Mail tab.",
        keywords: "whatsapp signal telegram messenger linkedin instagram fanvue fansly wechat weixin link sign in qr login")

    // Mail (MailSetupViews.swift)
    static let mailGoogle = SettingsEntry(section: "Mail", group: "Google setup", title: "Google setup",
        help: "One-time setup so Gmail comes straight from Google to this Mac.", keywords: "gmail google cloud client project")
    static let mailAccounts = SettingsEntry(section: "Mail", group: "Accounts", title: "Email accounts",
        help: "Add Gmail or other email, turn on instant push, or remove an account.", keywords: "gmail imap push remove add email")
    static let mailUndo = SettingsEntry(section: "Mail", group: "Sending", title: "Undo Send window",
        help: "How long you have to take an email back after pressing Send.", keywords: "undo send delay")
    static let mailSignatures = SettingsEntry(section: "Mail", group: "Signatures", title: "Signatures", help: "", keywords: "signature")
    static let mailQuick = SettingsEntry(section: "Mail", group: "Quick replies", title: "Quick replies", help: "", keywords: "canned reply template")

    // Chat
    static let boxAtTop = SettingsEntry(section: "Chat", group: "Message box", title: "Message box at the top",
        help: "You type right under the chat's name, and the newest message is right under the box: newer is always higher. When off, the box is at the bottom. Option-Command-B switches it from any chat.",
        keywords: "input text field composer top bottom notch")
    static let gif = SettingsEntry(section: "Chat", group: "GIF search", title: "GIF search key",
        help: "Paste a Tenor or GIPHY key to search GIFs in chats.", keywords: "gif tenor giphy key")
    static let unarchive = SettingsEntry(section: "Chat", group: "Archive", title: "Bring archived chats back when a new message arrives",
        help: "When off, archived and low-priority chats stay where you put them and never notify.", keywords: "archive unarchive")
    static let igPacing = SettingsEntry(section: "Chat", group: "Instagram", title: "Pace Instagram messages",
        help: "At most 1 message every 3 seconds per chat, 15 a minute. Enter always works: a waiting message shows a small clock.",
        keywords: "instagram limit slow rate")

    // Layout
    static let language = SettingsEntry(section: "Layout", group: "Language", title: "App language",
        help: "Switch Frequency between English and Traditional Chinese (繁體中文).",
        keywords: "language chinese traditional 語言 繁體中文 中文 english")
    static let tabWidth = SettingsEntry(section: "Layout", group: "Tabs", title: "Width of every tab",
        help: "Every tab on the top bar uses this same width.", keywords: "tab size wide narrow")
    static let tabText = SettingsEntry(section: "Layout", group: "Tabs", title: "Tab text size",
        help: "⌘⇧= and ⌘⇧− change it too.", keywords: "font zoom bigger smaller")
    static let sidebarText = SettingsEntry(section: "Layout", group: "Sidebar", title: "Sidebar text size",
        help: "Sidebar and mail text. ⌘[ and ⌘] change it too. Drag the sidebar's edge to make it wider.", keywords: "font zoom bigger smaller mail")
    static let pageStrip = SettingsEntry(section: "Layout", group: "Pages", title: "Extra page strip",
        help: "An optional extra row for web pages. ⌘T always opens a normal tab.", keywords: "browser strip row pages")
    static let pageZoom = SettingsEntry(section: "Layout", group: "Pages", title: "Page zoom",
        help: "⌘= and ⌘− make the page you're on bigger or smaller. ⌘0 resets it. Each page remembers its size.", keywords: "zoom bigger smaller")
    static let compactMail = SettingsEntry(section: "Layout", group: "Compact layout", title: "Keep a narrow mail list on the left",
        help: "Keeps mail folders one click away in the compact layout.", keywords: "compact mail column")
    static let compactTabsAboveMail = SettingsEntry(section: "Layout", group: "Compact layout", title: "Show sidebar tabs above mail",
        help: "Places the sidebar tabs section at the top, above email. Drag the section or a tab to change it.", keywords: "compact tabs above mail email order sidebar")
    static let keepLoaded = SettingsEntry(section: "Layout", group: "Memory", title: "Keep everything loaded",
        help: "Nothing reloads when you switch. Uses more memory on purpose; turn it off to give memory back to macOS.",
        keywords: "ram memory speed fast flow")

    // Browser
    static let importBookmarks = SettingsEntry(section: "Browser", group: "Bookmarks", title: "Import bookmarks from Chrome or Safari",
        help: "Bring your saved browser bookmarks and folders straight into Frequency.",
        keywords: "chrome safari import bookmarks favourites 書籤 匯入")
    static let blockAds = SettingsEntry(section: "Browser", group: "Web pages", title: "Block ads and trackers",
        help: "Stops ad and tracker requests before they are sent. Works on pages already open.", keywords: "adblock ads trackers privacy")
    static let defaultBrowser = SettingsEntry(section: "Browser", group: "Web pages", title: "Make Frequency the default browser",
        help: "Links from other apps then open in Frequency. macOS asks first.", keywords: "default browser links open")
    static let passwords = SettingsEntry(section: "Browser", group: "Website passwords", title: "Offer saved logins on web pages",
        help: "Nothing is filled until you choose a login. Frequency asks before saving a new one.", keywords: "password login autofill keychain")
    static let addPassword = SettingsEntry(section: "Browser", group: "Website passwords", title: "Add Password…",
        help: "", keywords: "password login")
    static let browserKeepAll = SettingsEntry(section: "Browser", group: "Memory", title: "Keep all browser tabs & profiles loaded",
        help: "Prevents any browser page, YouTube tab, or Instagram, Fansly or WeChat profile from unloading on idle or memory pressure.",
        keywords: "keep everything loaded flow mode browser ram")
    static let keepSites = SettingsEntry(section: "Browser", group: "Memory", title: "Sites that stay loaded",
        help: "A site here keeps its page in memory when you leave it. Subdomains are included.", keywords: "keep memory ram cloudflare stay loaded")
    static let neverSaveSites = SettingsEntry(section: "Browser", group: "Website passwords", title: "Sites where Frequency never saves a login",
        help: "It still fills logins you already saved.", keywords: "never save password login")
    static let ytLean = SettingsEntry(section: "Browser", group: "YouTube", title: "Lean mode",
        help: "No live chat, recommendations or hover previews.", keywords: "youtube light")
    static let ytComments = SettingsEntry(section: "Browser", group: "YouTube", title: "Show comments under the video", help: "", keywords: "youtube")
    static let ytQueue = SettingsEntry(section: "Browser", group: "YouTube", title: "Show the queue beside the video", help: "", keywords: "youtube playlist")
    static let ytTracking = SettingsEntry(section: "Browser", group: "YouTube", title: "Block YouTube's tracking and ads",
        help: "YouTube still learns what you watched and what you scrolled past, so it can stop repeating videos you skip.", keywords: "youtube ads privacy history recommendations")
    static let ytH264 = SettingsEntry(section: "Browser", group: "YouTube", title: "Prefer H.264 video",
        help: "Uses less memory than AV1 or VP9. YouTube has no H.264 above 1080p, so 1440p and 4K still use them.", keywords: "youtube codec memory ram")
    static let ytRecommended = SettingsEntry(section: "Browser", group: "YouTube", title: "Use recommended YouTube settings",
        help: "", keywords: "youtube reset default")

    // Notifications
    static let notifMac = SettingsEntry(section: "Notifications", group: "macOS", title: "macOS alert style",
        help: "For notifications to stay on screen, macOS must be set to Persistent.", keywords: "persistent temporary banner alert system")
    static let notifPerApp = SettingsEntry(section: "Notifications", group: "Each app", title: "Stays on screen or disappears",
        help: "Choose for each app, and how its notifications stack.", keywords: "sticky stack group whatsapp signal email")
    static let notifSounds = SettingsEntry(section: "Notifications", group: "General", title: "Play notification sounds",
        help: "Email, WhatsApp and Signal each have their own sound; every other app shares one. Incoming WhatsApp calls ring continuously until answered, declined, or missed.",
        keywords: "sound chime audio ringtone call mail whatsapp signal mute")
    static let hideText = SettingsEntry(section: "Notifications", group: "General", title: "Hide message text in notifications",
        help: "", keywords: "privacy preview content")
    static let testNotif = SettingsEntry(section: "Notifications", group: "General", title: "Send a test notification",
        help: "", keywords: "test try")

    // AI (AIDrafts.swift)
    static let aiKey = SettingsEntry(section: "AI", group: "OpenRouter", title: "OpenRouter key", help: "", keywords: "ai key openrouter")
    static let aiBackups = SettingsEntry(section: "AI", group: "Backups", title: "Backup keys (Groq, Google)",
        help: "Used only after OpenRouter's free requests for the day are used up.", keywords: "ai backup groq google gemini aistudio limit")
    static let aiDrafts = SettingsEntry(section: "AI", group: "Drafts", title: "Draft replies automatically for new messages",
        help: "Nothing is ever sent automatically.", keywords: "ai draft reply")
    static let aiPopup = SettingsEntry(section: "AI", group: "Drafts", title: "Show a pop-up card", help: "", keywords: "ai popup overlay card pause")
    static let aiHow = SettingsEntry(section: "AI", group: "How drafts show up", title: "How drafts show up", help: "", keywords: "ai cards message box")
    static let aiStyle = SettingsEntry(section: "AI", group: "Style", title: "Reply style",
        help: "", keywords: "ai style periods paragraph tone")
    static let aiModels = SettingsEntry(section: "AI", group: "Models", title: "AI models", help: "", keywords: "ai model")

    // Fanvue (Fanvue.swift)
    static let fanvueAccount = SettingsEntry(section: "Fanvue", group: "Account", title: "Fanvue sign-in", help: "", keywords: "fanvue login schedule posts")
    static let fanvueCaptions = SettingsEntry(section: "Fanvue", group: "Captions", title: "Caption style", help: "", keywords: "fanvue caption ai")

    // iPhone (PhoneSettings.swift)
    static let phonePair = SettingsEntry(section: "iPhone", group: "Pair your iPhone", title: "Pair your iPhone",
        help: "", keywords: "phone pairing code qr")
    static let phoneKeep = SettingsEntry(section: "iPhone", group: "Keep the iPhone app working", title: "Keep the iPhone app working",
        help: "", keywords: "phone 7 days install renew")

    // AI on Websites (AgentTasksUI.swift)
    static let aiWeb = SettingsEntry(section: "AI on Websites", group: "What the AI may do", title: "Let the AI use websites",
        help: "Off stops everything at once, also what it is doing right now.", keywords: "claude agent background computer use stop disable")
    static let aiWebPress = SettingsEntry(section: "AI on Websites", group: "What the AI may do", title: "Let the AI click and type",
        help: "Off: it can only open pages and read them.", keywords: "claude agent read only cursor mouse keyboard typing")
    static let aiWebChats = SettingsEntry(section: "AI on Websites", group: "What the AI may do", title: "Let the AI open Instagram chats",
        help: "It reads the chat and sends nothing, but opening a chat marks it as seen.", keywords: "claude agent instagram read seen")
    static let aiWebGlide = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Move the mouse to each button",
        help: "The mouse travels to the button and then clicks. You can see it when you watch a task. Off: it clicks right away.", keywords: "claude agent cursor human movement glide animation natural")
    static let aiWebWobble = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Move like a real hand",
        help: "Every move is different: its own curve and speed, a little wobble, sometimes a bit too far and back. Off: always the same smooth curve.", keywords: "claude agent human natural wobble shake random cursor")
    static let aiWebPauses = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Short pauses",
        help: "Small stops before a click, while the button is held down, and between steps. Up to about a second each.", keywords: "claude agent human natural wait delay random")
    static let aiWebLetters = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Type letter by letter",
        help: "With a natural rhythm, 15 seconds at most for a long text. Off: the whole text appears at once.", keywords: "claude agent human keyboard typing rhythm speed")
    static let aiWebScroll = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Scroll smoothly",
        help: "The page glides to the button. Off: it jumps there.", keywords: "claude agent human scrolling jump")
    static let aiWebSlow = SettingsEntry(section: "AI on Websites", group: "How the mouse and keyboard move", title: "Take it slow",
        help: "Waits 2 seconds after every click and every typed text, so you have time to look and press Pause. Tasks take longer.", keywords: "claude agent speed pause wait delay slower")
    static let aiWebCovered = SettingsEntry(section: "AI on Websites", group: "How it works", title: "Press buttons that are covered",
        help: "When a banner or pop-up is on top of a button, the AI presses the button anyway. Off: it stops and says so.", keywords: "claude agent banner cookie popup")
    static let aiWebPages = SettingsEntry(section: "AI on Websites", group: "How it works", title: "Pages open at the same time",
        help: "Fewer pages use less memory (about 150 to 300 MB each while open). Other tasks wait their turn.", keywords: "claude agent memory ram parallel tasks")

    // Safety
    static let safety = SettingsEntry(section: "Safety", group: "Sending limits", title: "Sending limits for each app",
        help: "Frequency paces what you send so you stay at half of each app's limit.", keywords: "rate limit pace slow ban safe")

    // Privacy
    static let snooper = SettingsEntry(section: "Privacy", group: "Snooper Mode", title: "Blur everything until I hover over it",
        help: "Tabs, sidebar, chats, emails and web pages stay blurred unless the pointer is on them. Nothing on disk changes.", keywords: "snooper blur hide screen tabs email")
    static let lock = SettingsEntry(section: "Privacy", group: "Lock", title: "Require Touch ID to open Frequency", help: "", keywords: "lock touch id password")
    static let lockAfter = SettingsEntry(section: "Privacy", group: "Lock", title: "Lock after being away", help: "", keywords: "lock idle minutes")
    static let linkPreviews = SettingsEntry(section: "Privacy", group: "Chats", title: "Show link previews",
        help: "The website sees your IP address, like iMessage previews.", keywords: "link preview ip")
    static let readReceipts = SettingsEntry(section: "Privacy", group: "Chats", title: "Send read receipts when I open a chat", help: "", keywords: "read receipt seen blue ticks")
    static let storage = SettingsEntry(section: "Privacy", group: "Storage", title: "Where your data is kept",
        help: "Encrypted on this Mac only. No servers.", keywords: "database encryption storage")

    // Studio Mode
    static let studioMode = SettingsEntry(section: "Studio Mode", group: "Studio Mode", title: "Studio Mode workspace",
        help: "Always-on unified floating tabs, adaptive toolbar, inline media pill, split workspace, and faster chat flow.",
        keywords: "studio modern redesign glass ui")
    static let studioChrome = SettingsEntry(section: "Studio Mode", group: "Features", title: "Unified floating tabs and smart toolbar",
        help: "Sleek Apple-style tab bar, Space filters, and context-aware toolbar.",
        keywords: "chrome tabs toolbar spaces")
    static let studioNowPlaying = SettingsEntry(section: "Studio Mode", group: "Features", title: "Now Playing media pill",
        help: "Pause, resume, or seek background YouTube and web audio from any tab.",
        keywords: "youtube audio play pause seek")
    static let studioSplit = SettingsEntry(section: "Studio Mode", group: "Features", title: "Built-in Split View",
        help: "View chats beside YouTube, Drive, or another inbox with ⌘\\.",
        keywords: "split side by side dual")
    static let studioBlitz = SettingsEntry(section: "Studio Mode", group: "Features", title: "Unread Blitz and chat filters",
        help: "Jump to next unread with ⌘J and filter chats by Unread, AI Ready, or Needs Reply.",
        keywords: "unread triage queue")
    static let studioMission = SettingsEntry(section: "Studio Mode", group: "Features", title: "Mission Control start page",
        help: "Time-aware greeting, unread pulse, bookmarks, and recent pages on blank tabs.",
        keywords: "start page home bookmarks")
    static let studioPalette = SettingsEntry(section: "Studio Mode", group: "Features", title: "Universal Command Bar",
        help: "Ranked search across open tabs, unread chats, bookmarks, settings, and actions with ⌘K.",
        keywords: "command palette search k")
    static let studioMomentum = SettingsEntry(section: "Studio Mode", group: "Features", title: "Reply momentum counter",
        help: "Calm daily counter of sent replies on the start page.",
        keywords: "counter stats daily")
    static let studioTelemetry = SettingsEntry(section: "Studio Mode", group: "Usage data", title: "Local usage log",
        help: "Off unless you turn it on. Nothing is ever sent anywhere. Stores anonymous feature counts and AI speed locally in usage-telemetry.jsonl. Never records message text, drafts, names, or URLs.",
        keywords: "telemetry analytics jsonl stats ai acceptance")
    static let studioSnippets = SettingsEntry(section: "Studio Mode", group: "Quick snippets", title: "Chat quick snippets",
        help: "One-click reply chips shown via the bolt button or typing / in a chat.",
        keywords: "quick reply template slash")

    static let all: [SettingsEntry] = [
        accounts, profiles, vpnTunnels, linkApp,
        mailGoogle, mailAccounts, mailUndo, mailSignatures, mailQuick,
        boxAtTop, gif, unarchive, igPacing,
        language, tabWidth, tabText, sidebarText, pageStrip, pageZoom, compactMail, compactTabsAboveMail, keepLoaded,
        importBookmarks, blockAds, defaultBrowser, passwords, addPassword, browserKeepAll, keepSites, neverSaveSites,
        ytLean, ytComments, ytQueue, ytTracking, ytH264, ytRecommended,
        notifMac, notifPerApp, notifSounds, hideText, testNotif,
        aiKey, aiBackups, aiDrafts, aiPopup, aiHow, aiStyle, aiModels,
        aiWeb, aiWebPress, aiWebChats, aiWebGlide, aiWebWobble, aiWebPauses, aiWebLetters, aiWebScroll, aiWebSlow, aiWebCovered, aiWebPages,
        fanvueAccount, fanvueCaptions,
        phonePair, phoneKeep,
        safety,
        snooper, lock, lockAfter, linkPreviews, readReceipts, storage,
        studioMode, studioChrome, studioNowPlaying, studioSplit, studioBlitz,
        studioMission, studioPalette, studioMomentum, studioTelemetry, studioSnippets,
    ]
}
