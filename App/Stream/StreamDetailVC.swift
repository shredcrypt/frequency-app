import AppKit

/// A title: artwork, info, Resume / Library buttons on the left; episodes or streams on the right.
@MainActor
final class StreamDetailVC: NSViewController, StreamScreen, NSTableViewDataSource, NSTableViewDelegate {
    private enum Pane { case episodes, streams(StreamVideo?) }

    private let ref: StreamMetaRef
    private let entry: StreamMainWindow.StreamEntry
    private var focus: String?
    private var openStreams: Bool
    private var meta: StreamMetaDetail?
    private var pane: Pane = .episodes
    private var season: Int = 1
    private var episodes: [StreamVideo] = []

    // Streams for the selected video
    private var streamAddons: [StreamAddon] = []
    private var results: [Int: [StreamItem]] = [:]
    private var failed = 0
    private var streamTasks: [Task<Void, Never>] = []
    private var metaTask: Task<Void, Never>?
    private var shown: [StreamItem] = []
    private var shownTexts: [NSAttributedString] = []
    private var cachedHeights: [CGFloat?] = []
    private var cachedWidth: CGFloat = 0
    private var unsupported = 0
    /// Stream sources (add-ons) can be filtered and one can be pinned first. Neither touches sign-in.
    private var selectedSource: String? = StreamDefaults.shared.string(forKey: "stream.source")
    private var pinnedSource: String? = StreamDefaults.shared.string(forKey: "stream.pinnedSource")

    // Left column
    private let backdrop = StreamArtView()
    private let poster = StreamArtView()
    private let nameLabel = StreamTheme.label("", size: 26, weight: .bold, color: .white, lines: 3)
    private let infoLabel = StreamTheme.label("", size: 13, color: StreamTheme.dim, lines: 2)
    private let descView = NSTextView()
    private let resumeButton = NSButton()
    private let libraryButton = NSButton()
    // Right column
    private let seasonPopup = NSPopUpButton()
    private let sourcePopup = NSPopUpButton()
    private let pinButton = NSButton()
    private let backToEpisodes = NSButton()
    private let paneTitle = StreamTheme.label("", size: 16, weight: .semibold, color: .white)
    private let paneNote = StreamTheme.label("", size: 12, color: StreamTheme.dim, lines: 2)
    private let table = NSTableView()
    private let tableScroll = NSScrollView()
    private let status = StreamStatusView()
    private let pageStatus = StreamStatusView()
    private var tokens: [StreamImageToken] = []
    private var observers: [NSObjectProtocol] = []

    init(ref: StreamMetaRef, focus: String?, openStreams: Bool, entry: StreamMainWindow.StreamEntry) {
        self.ref = ref
        self.focus = focus
        self.openStreams = openStreams
        self.entry = entry
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    weak var owner: StreamMainWindow?
    var main: StreamMainWindow? { owner }

    // MARK: layout

    override func loadView() {
        let root = StreamColorView(StreamTheme.bg)
        view = root
        backdrop.radius = 0
        backdrop.alphaValue = 0.16
        backdrop.layer?.backgroundColor = NSColor.clear.cgColor
        root.streamPin(backdrop)

        poster.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        descView.isEditable = false
        descView.isSelectable = true
        descView.drawsBackground = false
        descView.textColor = StreamTheme.dim
        descView.font = .systemFont(ofSize: 13)
        descView.textContainerInset = .zero
        descView.textContainer?.lineFragmentPadding = 0
        let descScroll = NSScrollView()
        descScroll.documentView = descView
        descScroll.drawsBackground = false
        descScroll.hasVerticalScroller = true
        descScroll.autohidesScrollers = true
        descScroll.translatesAutoresizingMaskIntoConstraints = false
        descView.autoresizingMask = [.width]
        descView.isVerticallyResizable = true
        descView.textContainer?.widthTracksTextView = true

        for (b, sel) in [(resumeButton, #selector(resume)), (libraryButton, #selector(toggleLibrary))] {
            b.bezelStyle = .push
            b.controlSize = .large
            b.target = self
            b.action = sel
            b.translatesAutoresizingMaskIntoConstraints = false
        }
        resumeButton.bezelColor = StreamTheme.accent
        resumeButton.image = StreamTheme.symbol("play.fill", size: 12)
        resumeButton.imagePosition = .imageLeading

        let buttons = NSStackView(views: [resumeButton, libraryButton])
        buttons.orientation = .vertical
        buttons.alignment = .leading
        buttons.spacing = 8

        let left = NSStackView(views: [poster, nameLabel, infoLabel, buttons, descScroll])
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 12
        left.setCustomSpacing(16, after: infoLabel)
        left.setCustomSpacing(16, after: buttons)
        left.translatesAutoresizingMaskIntoConstraints = false

        // Right column header
        seasonPopup.target = self
        seasonPopup.action = #selector(seasonChanged)
        seasonPopup.translatesAutoresizingMaskIntoConstraints = false
        sourcePopup.target = self
        sourcePopup.action = #selector(sourceChanged)
        sourcePopup.translatesAutoresizingMaskIntoConstraints = false
        sourcePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourcePopup.toolTip = "Show streams from one source"
        pinButton.image = StreamTheme.symbol("pin", size: 13)
        pinButton.isBordered = false
        pinButton.contentTintColor = StreamTheme.dim
        pinButton.target = self
        pinButton.action = #selector(togglePin)
        pinButton.translatesAutoresizingMaskIntoConstraints = false
        pinButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        pinButton.toolTip = "Pin this source to the top of the list"
        backToEpisodes.title = "Episodes"
        backToEpisodes.image = StreamTheme.symbol("chevron.left", size: 11, weight: .semibold)
        backToEpisodes.imagePosition = .imageLeading
        backToEpisodes.bezelStyle = .push
        backToEpisodes.target = self
        backToEpisodes.action = #selector(showEpisodes)
        backToEpisodes.translatesAutoresizingMaskIntoConstraints = false
        let header = NSStackView(views: [backToEpisodes, seasonPopup, sourcePopup, pinButton, paneTitle])
        header.orientation = .horizontal
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false
        paneTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let col = NSTableColumn(identifier: .init("c"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 6)
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableScroll.documentView = table
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        let rightBox = StreamColorView(StreamTheme.panel.withAlphaComponent(0.85))
        rightBox.layer?.cornerRadius = 12
        for v in [header, paneNote, tableScroll, status] as [NSView] { rightBox.addSubview(v) }

        root.addSubview(left)
        root.addSubview(rightBox)
        root.addSubview(pageStatus)
        NSLayoutConstraint.activate([
            left.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            left.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            left.widthAnchor.constraint(equalToConstant: 280),
            left.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
            poster.widthAnchor.constraint(equalToConstant: 150),
            poster.heightAnchor.constraint(equalToConstant: 225),
            nameLabel.widthAnchor.constraint(equalTo: left.widthAnchor),
            infoLabel.widthAnchor.constraint(equalTo: left.widthAnchor),
            descScroll.widthAnchor.constraint(equalTo: left.widthAnchor),
            descScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            resumeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            libraryButton.widthAnchor.constraint(equalTo: resumeButton.widthAnchor),

            rightBox.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            rightBox.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 28),
            rightBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            rightBox.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            header.topAnchor.constraint(equalTo: rightBox.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: rightBox.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(lessThanOrEqualTo: rightBox.trailingAnchor, constant: -16),
            paneNote.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            paneNote.leadingAnchor.constraint(equalTo: rightBox.leadingAnchor, constant: 16),
            paneNote.trailingAnchor.constraint(equalTo: rightBox.trailingAnchor, constant: -16),
            tableScroll.topAnchor.constraint(equalTo: paneNote.bottomAnchor, constant: 8),
            tableScroll.leadingAnchor.constraint(equalTo: rightBox.leadingAnchor, constant: 8),
            tableScroll.trailingAnchor.constraint(equalTo: rightBox.trailingAnchor, constant: -8),
            tableScroll.bottomAnchor.constraint(equalTo: rightBox.bottomAnchor, constant: -8),
            status.centerXAnchor.constraint(equalTo: tableScroll.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: tableScroll.widthAnchor, constant: -40),
            pageStatus.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            pageStatus.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])

        nameLabel.stringValue = ref.name
        loadArt(poster: ref.poster, background: ref.background)
        observers.append(NotificationCenter.default.addObserver(forName: StreamAccount.libraryDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateButtons() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: tableScroll, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.relayoutRowHeights() }
        })
        tableScroll.postsFrameChangedNotifications = true
        resumeButton.isHidden = true
        libraryButton.isHidden = true
        backToEpisodes.isHidden = true
        seasonPopup.isHidden = true
        sourcePopup.isHidden = true
        pinButton.isHidden = true
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func loadArt(poster p: URL?, background b: URL?) {
        let scale = view.window?.backingScaleFactor ?? 2
        if let t = StreamImages.shared.load(p, points: NSSize(width: 150, height: 225), scale: scale, { [weak self] in self?.poster.image = $0 }) { tokens.append(t) }
        // The backdrop is drawn faint and blurred by scaling, so a small decode is enough.
        if let b, let t = StreamImages.shared.load(b, points: NSSize(width: 480, height: 270), scale: 1, { [weak self] in self?.backdrop.image = $0 }) { tokens.append(t) }
    }

    // MARK: lifecycle

    func didShow() {
        if let s = entry.state["season"] as? Int { season = s }
        if let f = entry.state["streamsFor"] as? String { focus = f; openStreams = true }
        if StreamAddonClient.cachedMeta(type: ref.type, id: ref.id) == nil {
            pageStatus.show("Loading…", spinning: true)
        }
        metaTask?.cancel()
        metaTask = Task { await loadMeta() }
    }

    func willHide() {
        metaTask?.cancel()
        metaTask = nil
        streamTasks.forEach { $0.cancel() }
        tokens.forEach { $0.cancel() }
        tokens = []
    }

    func save(into e: StreamMainWindow.StreamEntry) {
        e.state["season"] = season
        if case .streams(let v) = pane, let id = v?.id { e.state["streamsFor"] = id } else { e.state["streamsFor"] = nil }
    }

    private func loadMeta() async {
        do {
            let m = try await StreamAddonClient.meta(type: ref.type, id: ref.id, addons: StreamAccount.shared.addons)
            pageStatus.hide()
            apply(m)
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? "Couldn't load this title."
            AppLog.write("stream: could not load this title: \(msg)")
            pageStatus.show(StreamNet.isOffline(error) ? "You're offline. Connect to the internet and try again." : msg,
                            button: "Try Again") { [weak self] in
                self?.pageStatus.show("Loading…", spinning: true)
                self?.metaTask?.cancel()
                self?.metaTask = Task { await self?.loadMeta() }
            }
        }
    }

    private func apply(_ m: StreamMetaDetail) {
        meta = m
        nameLabel.stringValue = m.name
        var info: [String] = []
        if let r = m.releaseInfo { info.append(r) }
        if let r = m.runtime { info.append(r) }
        if let r = m.rating { info.append("★ \(r)") }
        if !m.genres.isEmpty { info.append(m.genres.prefix(3).joined(separator: ", ")) }
        infoLabel.stringValue = info.joined(separator: "  ·  ")
        descView.string = m.description ?? ""
        if ref.poster == nil || ref.background == nil { loadArt(poster: ref.poster == nil ? m.poster : nil, background: m.background) }
        updateButtons()

        if m.hasEpisodes {
            let seasons = m.seasons
            seasonPopup.removeAllItems()
            for s in seasons { seasonPopup.addItem(withTitle: s == 0 ? "Specials" : s == -1 ? "Videos" : "Season \(s)") }
            let resumeVid = StreamAccount.shared.item(m.id)?.videoId
            let target = m.video(focus) ?? m.video(resumeVid)
            if entry.state["season"] == nil || !seasons.contains(season) {
                season = target.map { $0.season ?? -1 } ?? seasons.first(where: { $0 > 0 }) ?? seasons.first ?? 1
            }
            if let i = seasons.firstIndex(of: season) { seasonPopup.selectItem(at: i) }
            if openStreams, let v = m.video(focus) { showStreams(v) } else { showEpisodes() }
            if !openStreams, let t = target, (t.season ?? -1) == season, let row = episodes.firstIndex(where: { $0.id == t.id }) {
                table.scrollRowToVisible(row)
            }
        } else {
            showStreams(nil)
        }
    }

    // MARK: buttons

    private func updateButtons() {
        guard let m = meta else { return }
        let li = StreamAccount.shared.item(m.id)
        if let li, li.offset > 0 {
            var t = "Resume"
            if m.hasEpisodes, let v = m.video(li.videoId), let code = v.code { t += " \(code)" }
            t += " · \(clock(li.offset))"
            resumeButton.title = t
            resumeButton.isHidden = false
        } else {
            resumeButton.isHidden = true
        }
        let inLib = li?.inLibrary ?? false
        libraryButton.title = inLib ? "✓  In your Library" : "＋  Add to Library"
        libraryButton.isHidden = false
    }

    @objc private func toggleLibrary() {
        guard let m = meta else { return }
        StreamAccount.shared.setInLibrary(m.ref, !(StreamAccount.shared.item(m.id)?.inLibrary ?? false))
    }

    @objc private func resume() {
        guard let m = meta, let li = StreamAccount.shared.item(m.id) else { return }
        let vid = li.videoId ?? m.movieVideoId
        let video = m.video(vid)
        if let saved = StreamLastStreams.get(vid), saved.isPlayable {
            play(saved, video: video, fromSaved: true)
        } else if m.hasEpisodes, let v = video {
            if (v.season ?? -1) != season, let i = m.seasons.firstIndex(of: v.season ?? -1) { season = v.season ?? -1; seasonPopup.selectItem(at: i) }
            showStreams(v)
        } else {
            showStreams(nil)
        }
    }

    // MARK: panes

    @objc private func seasonChanged() {
        guard let m = meta else { return }
        let seasons = m.seasons
        let i = seasonPopup.indexOfSelectedItem
        guard i >= 0, i < seasons.count else { return }
        season = seasons[i]
        showEpisodes()
    }

    @objc private func showEpisodes() {
        guard let m = meta else { return }
        streamTasks.forEach { $0.cancel() }
        streamTasks = []
        pane = .episodes
        episodes = m.videos(inSeason: season)
        backToEpisodes.isHidden = true
        seasonPopup.isHidden = m.seasons.count < 2 && season == -1
        sourcePopup.isHidden = true
        pinButton.isHidden = true
        paneTitle.stringValue = m.seasons.count < 2 ? (season == -1 ? "Videos" : "Episodes") : ""
        paneTitle.isHidden = paneTitle.stringValue.isEmpty
        paneNote.stringValue = ""
        paneNote.isHidden = true
        status.hide()
        table.reloadData()
        if episodes.isEmpty { status.show("No episodes listed yet.") }
    }

    private func showStreams(_ video: StreamVideo?) {
        guard let m = meta else { return }
        pane = .streams(video)
        let vid = video?.id ?? m.movieVideoId
        backToEpisodes.isHidden = video == nil
        seasonPopup.isHidden = true
        sourcePopup.isHidden = false
        pinButton.isHidden = false
        if let v = video {
            paneTitle.stringValue = [v.code, v.title].compactMap { $0 }.joined(separator: " · ")
        } else {
            paneTitle.stringValue = "Choose a stream"
        }
        paneTitle.isHidden = false
        let li = StreamAccount.shared.item(m.id)
        if let li, li.videoId == vid || (video == nil && li.videoId == nil), li.offset > 0 {
            paneNote.stringValue = "Playback continues from \(clock(li.offset))."
        } else {
            paneNote.stringValue = ""
        }
        paneNote.isHidden = paneNote.stringValue.isEmpty
        loadStreams(type: m.type, id: vid)
    }

    private func loadStreams(type: String, id: String) {
        streamTasks.forEach { $0.cancel() }
        results = [:]; failed = 0; shown = []; shownTexts = []; cachedHeights = []; unsupported = 0
        table.reloadData()
        streamAddons = StreamAddonClient.streamAddons(type: type, id: id, addons: StreamAccount.shared.addons)
        guard !streamAddons.isEmpty else {
            status.show("None of your add-ons offer streams for this title.\nAdd-ons are managed in your Stremio account.")
            return
        }
        updateSourcePopup()
        status.show("Looking for streams…", spinning: true)
        streamTasks = StreamAddonClient.streams(type: type, id: id, candidates: streamAddons) { [weak self] i, r in
            guard let self else { return }
            switch r {
            case .success(let s): self.results[i] = s
            case .failure: self.results[i] = []; self.failed += 1
            }
            self.rebuildStreams()
        }
    }

    private static func sameSource(_ a: String, _ b: String) -> Bool {
        a.localizedCaseInsensitiveCompare(b) == .orderedSame
    }

    /// Pinned source first; everything else keeps the add-on order Stremio gave us.
    private var orderedAddonNames: [String] {
        guard let pinned = pinnedSource else { return streamAddons.map(\.name) }
        return streamAddons.enumerated().sorted { a, b in
            let aPin = Self.sameSource(a.element.name, pinned)
            let bPin = Self.sameSource(b.element.name, pinned)
            if aPin != bPin { return aPin }
            return a.offset < b.offset
        }.map(\.element.name)
    }

    private var orderedResultIndices: [Int] {
        let indices = results.keys.sorted()
        guard let pinned = pinnedSource else { return indices }
        return indices.sorted { a, b in
            guard a < streamAddons.count, b < streamAddons.count else { return a < b }
            let aPin = Self.sameSource(streamAddons[a].name, pinned)
            let bPin = Self.sameSource(streamAddons[b].name, pinned)
            if aPin != bPin { return aPin }
            return a < b
        }
    }

    private func updateSourcePopup() {
        let names = orderedAddonNames
        sourcePopup.removeAllItems()
        sourcePopup.addItem(withTitle: "All sources")
        for name in names {
            sourcePopup.addItem(withTitle: name)
            sourcePopup.itemArray.last?.representedObject = name
        }
        if let s = selectedSource, names.contains(where: { Self.sameSource($0, s) }) {
            sourcePopup.selectItem(withTitle: s)
        } else {
            selectedSource = nil
            StreamDefaults.shared.removeObject(forKey: "stream.source")
            sourcePopup.selectItem(at: 0)
        }
        updatePinButton()
    }

    private func updatePinButton() {
        guard let s = selectedSource else {
            pinButton.isEnabled = false
            pinButton.image = StreamTheme.symbol("pin", size: 13)
            pinButton.contentTintColor = StreamTheme.dim
            pinButton.toolTip = "Pick a source, then pin it to the top"
            return
        }
        let pinned = pinnedSource.map { Self.sameSource($0, s) } ?? false
        pinButton.isEnabled = true
        pinButton.image = StreamTheme.symbol(pinned ? "pin.fill" : "pin", size: 13)
        pinButton.contentTintColor = pinned ? StreamTheme.accent : StreamTheme.dim
        pinButton.toolTip = pinned ? "Unpin \(s)" : "Pin \(s) to the top"
    }

    @objc private func sourceChanged() {
        if sourcePopup.indexOfSelectedItem == 0 {
            selectedSource = nil
            StreamDefaults.shared.removeObject(forKey: "stream.source")
        } else if let s = sourcePopup.selectedItem?.representedObject as? String {
            selectedSource = s
            StreamDefaults.shared.set(s, forKey: "stream.source")
        }
        updatePinButton()
        rebuildStreams()
        AppLog.write("stream: source filter → \(selectedSource ?? "all")")
    }

    @objc private func togglePin() {
        guard let s = selectedSource else { return }
        if let p = pinnedSource, Self.sameSource(p, s) {
            pinnedSource = nil
            StreamDefaults.shared.removeObject(forKey: "stream.pinnedSource")
        } else {
            pinnedSource = s
            StreamDefaults.shared.set(s, forKey: "stream.pinnedSource")
        }
        updateSourcePopup()
        rebuildStreams()
        AppLog.write("stream: pinned source → \(pinnedSource ?? "none")")
    }

    private func showAllSources() {
        sourcePopup.selectItem(at: 0)
        sourceChanged()
    }

    private func rebuildStreams() {
        let all = orderedResultIndices.flatMap { results[$0]! }
        let playable = all.filter { if case .unsupported = $0.kind { return false }; return true }
        shown = selectedSource.map { s in playable.filter { Self.sameSource($0.addon, s) } } ?? playable
        shownTexts = shown.map(streamText)
        cachedWidth = max(200, tableScroll.contentSize.width - 40)
        cachedHeights = Array(repeating: nil, count: shown.count)
        unsupported = all.count - playable.count
        table.reloadData()
        let answered = results.count, total = streamAddons.count
        var notes: [String] = []
        if case .streams(let v) = pane, let m = meta, let li = StreamAccount.shared.item(m.id), li.offset > 0,
           li.videoId == (v?.id ?? m.movieVideoId) || (v == nil && li.videoId == nil) {
            notes.append("Playback continues from \(clock(li.offset)).")
        }
        if unsupported > 0 {
            notes.append("\(unsupported) other result\(unsupported == 1 ? "" : "s") need torrent streaming, which Stream doesn't support, so they're hidden.")
        }
        if let s = selectedSource { notes.append("Showing \(s) only.") }
        paneNote.stringValue = notes.joined(separator: " ")
        paneNote.isHidden = notes.isEmpty
        if let s = selectedSource, shown.isEmpty, answered >= total {
            status.show("No streams from \(s).", button: "Show All Sources") { [weak self] in self?.showAllSources() }
            return
        }
        if answered < total {
            if shown.isEmpty { status.show("Looking for streams… (\(answered) of \(total) add-ons answered)", spinning: true) } else { status.hide() }
        } else if shown.isEmpty {
            if failed == total {
                status.show("Your add-ons didn't answer. Check your connection and try again.", button: "Try Again") { [weak self] in
                    guard let self, case .streams(let v) = self.pane else { return }
                    self.showStreams(v)
                }
            } else if unsupported > 0 {
                status.show("Only torrent links were found for this, and Stream can't play those.")
            } else {
                status.show("No streams found for this.")
            }
        } else {
            status.hide()
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int {
        if case .episodes = pane { return episodes.count }
        return shown.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .episodes = pane { return 86 }
        guard row < shown.count else { return 44 }
        let w = max(200, tableScroll.contentSize.width - 40)
        if abs(w - cachedWidth) >= 1.0 || cachedHeights.count != shown.count {
            cachedWidth = w
            cachedHeights = Array(repeating: nil, count: shown.count)
        }
        if let cached = cachedHeights[row] { return cached }
        let attr = row < shownTexts.count ? shownTexts[row] : streamText(shown[row])
        let h = attr.boundingRect(with: NSSize(width: w, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let clamped = min(160, ceil(h) + 18)
        cachedHeights[row] = clamped
        return clamped
    }

    private func relayoutRowHeights() {
        guard case .streams = pane, !shown.isEmpty else { return }
        let w = max(200, tableScroll.contentSize.width - 40)
        guard abs(w - cachedWidth) >= 1.0 else { return }
        cachedWidth = w
        cachedHeights = Array(repeating: nil, count: shown.count)
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<shown.count))
    }

    private func streamText(_ s: StreamItem) -> NSAttributedString {
        let a = NSMutableAttributedString()
        a.append(NSAttributedString(string: s.addon + "  ", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: StreamTheme.faint]))
        let nameColor: NSColor
        if case .external = s.kind { nameColor = StreamTheme.dim } else { nameColor = .white }
        a.append(NSAttributedString(string: s.name.replacingOccurrences(of: "\n", with: " · "),
                                    attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: nameColor]))
        if case .external = s.kind {
            a.append(NSAttributedString(string: "   opens in your browser", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: StreamTheme.faint]))
        }
        if !s.detail.isEmpty {
            let lines = s.detail.split(separator: "\n", omittingEmptySubsequences: true).prefix(5).joined(separator: "\n")
            a.append(NSAttributedString(string: "\n" + lines, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: StreamTheme.dim]))
        }
        return a
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if case .episodes = pane {
            let cell = (tableView.makeView(withIdentifier: StreamEpisodeCell.id, owner: nil) as? StreamEpisodeCell) ?? StreamEpisodeCell()
            guard row < episodes.count else { return cell }
            let v = episodes[row]
            let li = meta.flatMap { StreamAccount.shared.item($0.id) }
            let progress: Double? = (li?.videoId == v.id && (li?.offset ?? 0) > 0) ? li?.progress : nil
            cell.configure(v, progress: progress, scale: view.window?.backingScaleFactor ?? 2)
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("stream")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? StreamOptionCell) ?? StreamOptionCell(id)
        if row < shownTexts.count { cell.text.attributedStringValue = shownTexts[row] }
        else if row < shown.count { cell.text.attributedStringValue = streamText(shown[row]) }
        return cell
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        table.deselectAll(nil)
        switch pane {
        case .episodes:
            guard row < episodes.count else { return }
            showStreams(episodes[row])
        case .streams(let v):
            guard row < shown.count else { return }
            let s = shown[row]
            switch s.kind {
            case .external(let u): AppModel.shared.openLink(u)
            case .playable: play(s, video: v, fromSaved: false)
            case .unsupported: break
            }
        }
    }

    private func play(_ s: StreamItem, video: StreamVideo?, fromSaved: Bool) {
        guard let m = meta else { return }
        let vid = video?.id ?? m.movieVideoId
        var start = 0.0
        if let li = StreamAccount.shared.item(m.id), li.offset > 0, li.videoId == vid || (video == nil && li.videoId == nil) {
            start = li.offset
        }
        let req = StreamPlayRequest(ref: m.ref, videoId: vid, video: video, stream: s, start: start,
                              next: video.flatMap { m.next(after: $0.id) }, fromSaved: fromSaved)
        main?.push(.player(req))
    }
}

// MARK: - Cells

final class StreamEpisodeCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("episode")
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
    private let thumb = StreamArtView()
    private let title = StreamTheme.label("", size: 13, weight: .semibold, color: .white)
    private let date = StreamTheme.label("", size: 11, color: StreamTheme.faint)
    private let overview = StreamTheme.label("", size: 12, color: StreamTheme.dim, lines: 2)
    private let bar = StreamProgressStrip()
    private var token: StreamImageToken?

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        thumb.radius = 6
        for v in [thumb, title, date, overview, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 128),
            thumb.heightAnchor.constraint(equalToConstant: 72),
            bar.leadingAnchor.constraint(equalTo: thumb.leadingAnchor, constant: 6),
            bar.trailingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: -6),
            bar.bottomAnchor.constraint(equalTo: thumb.bottomAnchor, constant: -6),
            bar.heightAnchor.constraint(equalToConstant: 3),
            title.topAnchor.constraint(equalTo: thumb.topAnchor, constant: 1),
            title.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 14),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            date.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            date.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            overview.topAnchor.constraint(equalTo: date.bottomAnchor, constant: 4),
            overview.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            overview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        overview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ v: StreamVideo, progress: Double?, scale: CGFloat) {
        token?.cancel()
        thumb.image = nil
        let num = v.episode.map { "\($0). " } ?? ""
        title.stringValue = num + v.title
        var d = v.released.map { Self.dateFormatter.string(from: $0) } ?? ""
        if v.isUpcoming { d = d.isEmpty ? "Upcoming" : "Upcoming · \(d)" }
        date.stringValue = d
        overview.stringValue = v.overview ?? ""
        alphaValue = v.isUpcoming ? 0.5 : 1
        bar.isHidden = progress == nil
        bar.value = progress ?? 0
        token = StreamImages.shared.load(v.thumbnail, points: NSSize(width: 128, height: 72), scale: scale) { [weak self] in self?.thumb.image = $0 }
    }
    override func prepareForReuse() { super.prepareForReuse(); token?.cancel(); thumb.image = nil }
}

final class StreamOptionCell: NSTableCellView {
    let text = NSTextField(labelWithString: "")
    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        text.maximumNumberOfLines = 0
        text.lineBreakMode = .byWordWrapping
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
}
