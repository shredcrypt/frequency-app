import AppKit

struct StreamPosterEntry {
    let meta: StreamMetaPreview
    var progress: Double?
    var caption: String?
}

// MARK: - Poster tile

final class StreamPosterCell: StreamFlippedView {
    let art = StreamArtView()
    let title = StreamTheme.label("", size: 12, color: StreamTheme.dim)
    let bar = StreamProgressStrip()
    let placeholder = StreamTheme.label("", size: 13, weight: .semibold, color: StreamTheme.faint, lines: 4)
    var hovering = false { didSet { art.layer?.borderWidth = hovering ? 2 : 0 } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        art.layer?.borderColor = StreamTheme.accent.cgColor
        for v in [art, title, bar, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = true; addSubview(v) }
        placeholder.alignment = .center
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, artH = bounds.height - 22
        art.frame = NSRect(x: 0, y: 0, width: w, height: artH)
        placeholder.frame = NSRect(x: 8, y: artH / 2 - 30, width: w - 16, height: 60)
        bar.frame = NSRect(x: 8, y: artH - 10, width: w - 16, height: 3)
        title.frame = NSRect(x: 2, y: artH + 5, width: w - 4, height: 16)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

final class StreamPosterItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("StreamPosterItem")
    private var token: StreamImageToken?
    var cell: StreamPosterCell { view as! StreamPosterCell }

    override func loadView() { view = StreamPosterCell(frame: .zero) }

    func configure(_ e: StreamPosterEntry) {
        token?.cancel()
        cell.art.image = nil
        cell.hovering = false
        cell.title.stringValue = e.caption ?? e.meta.name
        cell.toolTip = e.meta.name
        cell.placeholder.stringValue = e.meta.name
        cell.placeholder.isHidden = false
        cell.bar.isHidden = e.progress == nil
        cell.bar.value = e.progress ?? 0
        let scale = view.window?.backingScaleFactor ?? 2
        token = StreamImages.shared.load(e.meta.poster, points: e.meta.shape.size, scale: scale) { [weak self] img in
            guard let self else { return }
            self.cell.art.image = img
            self.cell.placeholder.isHidden = img != nil
        }
    }

    /// Off screen: let go of the artwork.
    func clear() {
        token?.cancel(); token = nil
        cell.art.image = nil
    }
    override func prepareForReuse() { super.prepareForReuse(); clear() }
}

// MARK: - Horizontal scroller that hands vertical gestures to the page

final class StreamHScrollView: NSScrollView {
    private var forwarding = false
    override func scrollWheel(with e: NSEvent) {
        if e.phase == .began || (e.phase == [] && e.momentumPhase == []) {
            forwarding = abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX)
        }
        if forwarding, let outer = superview?.enclosingScrollView { outer.scrollWheel(with: e) } else { super.scrollWheel(with: e) }
    }
}

// MARK: - One row of posters (a catalog or Continue Watching)

@MainActor
final class StreamPosterRow: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    enum Source { case catalog(StreamCatalog, [(String, String)]), continueWatching }
    enum Load { case idle, loading, done, failed }

    let source: Source
    private(set) var entries: [StreamPosterEntry] = []
    private(set) var load: Load = .idle
    private var active = false
    private var shape: StreamPosterShape = .poster
    private var loadTask: Task<Void, Never>?
    private let collection = NSCollectionView()
    private let scroll = StreamHScrollView()
    private let layout = NSCollectionViewFlowLayout()
    private let header: NSTextField
    private let sub: NSTextField
    private let seeAll = NSButton()
    private let spinner = NSProgressIndicator()
    private var heightConstraint: NSLayoutConstraint!

    var onOpen: ((StreamPosterEntry) -> Void)?
    var onSeeAll: (() -> Void)?
    var onLoaded: (() -> Void)?

    init(title: String, subtitle: String?, source: Source, canSeeAll: Bool) {
        self.source = source
        header = StreamTheme.label(title, size: 17, weight: .semibold, color: .white)
        sub = StreamTheme.label(subtitle ?? "", size: 12, color: StreamTheme.faint)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        seeAll.title = "See all"
        seeAll.isBordered = false
        seeAll.contentTintColor = StreamTheme.accent
        seeAll.target = self
        seeAll.action = #selector(seeAllTapped)
        seeAll.translatesAutoresizingMaskIntoConstraints = false
        seeAll.isHidden = !canSeeAll

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 14
        layout.minimumInteritemSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 0, left: 28, bottom: 0, right: 28)
        collection.collectionViewLayout = layout
        collection.register(StreamPosterItem.self, forItemWithIdentifier: StreamPosterItem.id)
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        scroll.documentView = collection
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false

        for v in [header, sub, seeAll, spinner, scroll] as [NSView] { addSubview(v) }
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            sub.firstBaselineAnchor.constraint(equalTo: header.firstBaselineAnchor),
            sub.leadingAnchor.constraint(equalTo: header.trailingAnchor, constant: 10),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: seeAll.leadingAnchor, constant: -10),
            seeAll.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            seeAll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
            spinner.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            spinner.leadingAnchor.constraint(equalTo: sub.trailingAnchor, constant: 10),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightConstraint,
        ])
        header.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyShape(.poster)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyShape(_ s: StreamPosterShape) {
        shape = s
        layout.itemSize = NSSize(width: s.size.width, height: s.size.height + 22)
        heightConstraint.constant = 30 + s.size.height + 22 + 14
    }

    /// Fills from cache synchronously when possible (so Back restores instantly), else fetches.
    func loadIfNeeded() {
        guard load == .idle else { return }
        switch source {
        case .continueWatching:
            reloadContinueWatching()
        case .catalog(let c, let extra):
            if let hit = StreamAddonClient.cachedCatalog(c, extra: extra) {
                setEntries(hit.map { StreamPosterEntry(meta: $0) }); load = .done; onLoaded?(); return
            }
            load = .loading
            spinner.startAnimation(nil)
            loadTask?.cancel()
            loadTask = Task { [weak self] in
                do {
                    let metas = try await StreamAddonClient.catalog(c, extra: extra)
                    guard let self, !Task.isCancelled else { return }
                    self.setEntries(metas.map { StreamPosterEntry(meta: $0) })
                    self.load = .done
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.load = .failed
                    self.isHidden = true
                    AppLog.write("stream: a home row could not load; hiding just that row")
                }
                guard let self else { return }
                self.loadTask = nil
                self.spinner.stopAnimation(nil)
                self.onLoaded?()
            }
        }
    }

    func reloadContinueWatching() {
        let items = StreamAccount.shared.continueWatching.prefix(40)
        setEntries(items.map { li in
            var cap = li.name
            if li.type != "movie", let v = li.videoId, let ep = Self.episodeCode(v) { cap = "\(ep) · \(li.name)" }
            return StreamPosterEntry(meta: li.preview, progress: li.progress ?? 0, caption: cap)
        })
        load = .done
        onLoaded?()
    }

    /// "tt123:2:5" → "S2 E5"
    static func episodeCode(_ videoId: String) -> String? {
        let p = videoId.split(separator: ":")
        guard p.count >= 3, let s = Int(p[p.count - 2]), let e = Int(p[p.count - 1]) else { return nil }
        return "S\(s) E\(e)"
    }

    private func setEntries(_ e: [StreamPosterEntry]) {
        entries = e
        if let first = e.first?.meta.shape, first != shape { applyShape(first) }
        isHidden = e.isEmpty
        if active { collection.reloadData() }
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        if load == .loading {
            load = .idle
            spinner.stopAnimation(nil)
        }
    }

    /// Rows far off screen show nothing (their tiles and artwork are released).
    func setActive(_ a: Bool) {
        guard a != active else { return }
        active = a
        collection.reloadData()
    }

    var scrollX: CGFloat {
        get { scroll.contentView.bounds.origin.x }
        set { scroll.contentView.scroll(to: NSPoint(x: newValue, y: 0)); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { active ? entries.count : 0 }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let item = cv.makeItem(withIdentifier: StreamPosterItem.id, for: ip) as! StreamPosterItem
        if ip.item < entries.count { item.configure(entries[ip.item]) }
        if case .continueWatching = source {
            let m = NSMenu()
            let mi = NSMenuItem(title: "Remove from Continue Watching", action: #selector(dismissItem(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = entries[ip.item].meta.id
            m.addItem(mi)
            item.view.menu = m
        } else {
            item.view.menu = nil
        }
        return item
    }

    func collectionView(_ cv: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt ip: IndexPath) {
        (item as? StreamPosterItem)?.clear()
    }

    func collectionView(_ cv: NSCollectionView, didSelectItemsAt ips: Set<IndexPath>) {
        guard let i = ips.first?.item, i < entries.count else { return }
        cv.deselectAll(nil)
        onOpen?(entries[i])
    }

    @objc private func dismissItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        StreamAccount.shared.dismissContinueWatching(id)
    }

    @objc private func seeAllTapped() { onSeeAll?() }
}

// MARK: - Home and Search: a vertical page of rows

@MainActor
final class StreamRowsVC: NSViewController, StreamScreen {
    enum Mode { case home, search(String) }
    let mode: Mode
    private let entry: StreamMainWindow.StreamEntry
    private var rows: [StreamPosterRow] = []
    private let scroll = NSScrollView()
    private let doc = StreamFlippedView()
    private let stack = NSStackView()
    private let status = StreamStatusView()
    private var observers: [NSObjectProtocol] = []
    private var lastActiveBounds: NSRect = .zero

    init(mode: Mode, entry: StreamMainWindow.StreamEntry) {
        self.mode = mode
        self.entry = entry
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    weak var owner: StreamMainWindow?
    var main: StreamMainWindow? { owner }

    override func loadView() {
        let root = StreamColorView(StreamTheme.bg)
        view = root
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 26
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 0, bottom: 30, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        root.streamPin(scroll)
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        root.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        scroll.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateActiveIfNeeded() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateActive() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: StreamAccount.libraryDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rows.first { if case .continueWatching = $0.source { return true }; return false }?.reloadContinueWatching() }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func didShow() {
        buildRows()
        view.layoutSubtreeIfNeeded()
        if let y = entry.state["y"] as? CGFloat {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if let xs = entry.state["x"] as? [CGFloat] {
            for (r, x) in zip(rows, xs) where x > 0 { r.scrollX = x }
        }
        updateActive()
    }

    func save(into e: StreamMainWindow.StreamEntry) {
        e.state["y"] = scroll.contentView.bounds.origin.y
        e.state["x"] = rows.map(\.scrollX)
    }

    func willHide() {
        rows.forEach {
            $0.cancelLoad()
            $0.setActive(false)
        }
    }

    func addonsChanged() {
        if case .home = mode { buildRows(); updateActive() }
    }

    private func buildRows() {
        rows.forEach {
            $0.cancelLoad()
            $0.removeFromSuperview()
        }
        rows = []
        lastActiveBounds = .zero
        let addons = StreamAccount.shared.addons
        switch mode {
        case .home:
            let cw = StreamPosterRow(title: "Continue Watching", subtitle: nil, source: .continueWatching, canSeeAll: false)
            add(cw)
            for a in addons where !a.isLocalOnly {
                for c in a.catalogs where c.onHome {
                    let r = StreamPosterRow(title: c.title, subtitle: a.name, source: .catalog(c, []), canSeeAll: true)
                    r.onSeeAll = { [weak self] in self?.main?.push(.catalog(c)) }
                    add(r)
                }
            }
            if addons.isEmpty {
                status.show("Loading your add-ons…", spinning: true)
            } else {
                status.hide()
            }
        case .search(let q):
            for a in addons where !a.isLocalOnly {
                for c in a.catalogs where c.searchable {
                    add(StreamPosterRow(title: StreamContentType.plural(c.type), subtitle: "\(c.name) · \(a.name)", source: .catalog(c, [("search", q)]), canSeeAll: false))
                }
            }
            if rows.isEmpty { status.show("None of your add-ons can search.") } else { status.show("Searching for “\(q)”…", spinning: true) }
        }
    }

    private func add(_ r: StreamPosterRow) {
        r.onOpen = { [weak self] e in self?.main?.push(.detail(e.meta.ref, focus: nil, openStreams: false)) }
        r.onLoaded = { [weak self] in self?.rowLoaded() }
        rows.append(r)
        stack.addArrangedSubview(r)
        r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func rowLoaded() {
        updateActive()
        if case .search(let q) = mode, rows.allSatisfy({ $0.load == .done || $0.load == .failed }) {
            if rows.allSatisfy(\.isHidden) {
                let anyFailed = rows.contains { $0.load == .failed }
                status.show(anyFailed ? "Couldn't search right now. Check your connection." : "Nothing found for “\(q)”.")
            } else {
                status.hide()
            }
        }
    }

    private func updateActiveIfNeeded() {
        let vis = scroll.contentView.bounds
        if vis.size == lastActiveBounds.size && abs(vis.origin.y - lastActiveBounds.origin.y) < 24 {
            return
        }
        updateActive()
    }

    /// Rows near the visible area get loaded and populated; rows far away release their tiles.
    private func updateActive() {
        let vis = scroll.contentView.bounds
        lastActiveBounds = vis
        let keep = vis.insetBy(dx: 0, dy: -vis.height * 0.6)
        let prefetch = vis.insetBy(dx: 0, dy: -vis.height * 1.2)
        for r in rows {
            let f = r.isHidden ? .zero : r.convert(r.bounds, to: doc)
            if r.isHidden && r.load == .idle {
                r.loadIfNeeded()
                continue
            }
            if f.intersects(prefetch) { r.loadIfNeeded() }
            r.setActive(!r.isHidden && f.intersects(keep))
        }
    }
}
