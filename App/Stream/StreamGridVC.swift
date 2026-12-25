import AppKit

/// A scrolling grid: one catalog ("See all", with genre filter and paging) or the Library.
@MainActor
final class StreamGridVC: NSViewController, StreamScreen, NSCollectionViewDataSource, NSCollectionViewDelegate {
    enum Mode { case catalog(StreamCatalog), library }
    let mode: Mode
    private let entry: StreamMainWindow.StreamEntry
    private var entries: [StreamPosterEntry] = []
    private var seen = Set<String>()
    private var loading = false
    private var reachedEnd = false
    private var genre: String?
    private var typeFilter: String?
    private let collection = NSCollectionView()
    private let layout = NSCollectionViewFlowLayout()
    private let scroll = NSScrollView()
    private let status = StreamStatusView()
    private let titleLabel = StreamTheme.label("", size: 22, weight: .bold, color: .white)
    private let filter = NSPopUpButton()
    private var observers: [NSObjectProtocol] = []
    private var loadTask: Task<Void, Never>?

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
        filter.translatesAutoresizingMaskIntoConstraints = false
        filter.target = self
        filter.action = #selector(filterChanged)

        layout.minimumLineSpacing = 22
        layout.minimumInteritemSpacing = 16
        layout.sectionInset = NSEdgeInsets(top: 10, left: 28, bottom: 30, right: 28)
        collection.collectionViewLayout = layout
        collection.register(StreamPosterItem.self, forItemWithIdentifier: StreamPosterItem.id)
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        scroll.documentView = collection
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        for v in [titleLabel, filter, scroll, status] as [NSView] { root.addSubview(v) }
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            filter.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            filter.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            status.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])

        switch mode {
        case .catalog(let c):
            titleLabel.stringValue = c.title
            layout.itemSize = itemSize(.poster)
            if c.extras.contains("genre") && !c.genres.isEmpty {
                filter.addItem(withTitle: "All genres")
                filter.addItems(withTitles: c.genres)
            } else {
                filter.isHidden = true
            }
        case .library:
            titleLabel.stringValue = "Library"
            layout.itemSize = itemSize(.poster)
            filter.addItems(withTitles: ["Everything", "Movies", "Series", "Other"])
            observers.append(NotificationCenter.default.addObserver(forName: StreamAccount.libraryDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadLibrary() }
            })
        }

        scroll.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.maybeLoadMore() }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func itemSize(_ s: StreamPosterShape) -> NSSize { NSSize(width: s.size.width, height: s.size.height + 22) }

    func didShow() {
        if let g = entry.state["genre"] as? String { genre = g; filter.selectItem(withTitle: g) }
        if let t = entry.state["filter"] as? Int { filter.selectItem(at: t) }
        switch mode {
        case .catalog: loadMore()
        case .library: filterChanged()
        }
        if let y = entry.state["y"] as? CGFloat {
            view.layoutSubtreeIfNeeded()
            collection.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func save(into e: StreamMainWindow.StreamEntry) {
        e.state["y"] = scroll.contentView.bounds.origin.y
        e.state["genre"] = genre
        e.state["filter"] = filter.indexOfSelectedItem
    }

    func willHide() {
        loadTask?.cancel()
        loadTask = nil
        loading = false
    }

    @objc private func filterChanged() {
        switch mode {
        case .catalog:
            genre = filter.indexOfSelectedItem <= 0 ? nil : filter.titleOfSelectedItem
            loadTask?.cancel()
            entries = []; seen = []; reachedEnd = false; loading = false
            collection.reloadData()
            loadMore()
        case .library:
            typeFilter = [nil, "movie", "series", "other"][max(0, filter.indexOfSelectedItem)]
            reloadLibrary()
        }
    }

    private func reloadLibrary() {
        let all = StreamAccount.shared.library
        let list = all.filter { li in
            guard let t = typeFilter else { return true }
            return t == "other" ? (li.type != "movie" && li.type != "series") : li.type == t
        }
        entries = list.map { StreamPosterEntry(meta: $0.preview, progress: $0.progress.flatMap { $0 > 0 ? $0 : nil }) }
        collection.reloadData()
        if all.isEmpty {
            status.show("Your library is empty.\nOpen any movie or series and choose “Add to Library”.")
        } else if entries.isEmpty {
            status.show("Nothing of this kind in your library.")
        } else {
            status.hide()
        }
    }

    private func maybeLoadMore() {
        guard case .catalog = mode else { return }
        let b = scroll.contentView.bounds
        let h = scroll.documentView?.frame.height ?? 0
        if b.maxY > h - b.height * 1.5 { loadMore() }
    }

    private func loadMore() {
        guard case .catalog(let c) = mode, !loading, !reachedEnd else { return }
        if !entries.isEmpty && !c.pageable { reachedEnd = true; return }
        loading = true
        var extra: [(String, String)] = []
        if let g = genre { extra.append(("genre", g)) }
        if !entries.isEmpty { extra.append(("skip", String(entries.count))) }
        if entries.isEmpty { status.show("Loading…", spinning: true) }
        loadTask = Task {
            do {
                let metas = try await StreamAddonClient.catalog(c, extra: extra)
                guard !Task.isCancelled else { return }
                let fresh = metas.filter { seen.insert($0.id).inserted }
                if fresh.isEmpty { reachedEnd = true }
                if entries.isEmpty, let s = fresh.first?.shape { layout.itemSize = itemSize(s) }
                let start = entries.count
                entries += fresh.map { StreamPosterEntry(meta: $0) }
                if start == 0 { collection.reloadData() } else if !fresh.isEmpty {
                    collection.insertItems(at: Set((start..<entries.count).map { IndexPath(item: $0, section: 0) }))
                }
                if entries.isEmpty { status.show("Nothing here.") } else { status.hide() }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.write("stream: could not load this list: \(error.localizedDescription)")
                if entries.isEmpty {
                    status.show("Couldn't load this list. Check your connection.", button: "Try Again") { [weak self] in
                        self?.reachedEnd = false; self?.loadMore()
                    }
                }
                reachedEnd = true
            }
            loading = false
        }
    }

    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let item = cv.makeItem(withIdentifier: StreamPosterItem.id, for: ip) as! StreamPosterItem
        if ip.item < entries.count { item.configure(entries[ip.item]) }
        return item
    }

    func collectionView(_ cv: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt ip: IndexPath) {
        (item as? StreamPosterItem)?.clear()
    }

    func collectionView(_ cv: NSCollectionView, didSelectItemsAt ips: Set<IndexPath>) {
        guard let i = ips.first?.item, i < entries.count else { return }
        cv.deselectAll(nil)
        main?.push(.detail(entries[i].meta.ref, focus: nil, openStreams: false))
    }
}
