import AppKit
import UniformTypeIdentifiers

/// Full-pane player. The video engine exists only while this screen is up and not "asleep":
/// leaving the player, leaving the Stream tab, or a few minutes paused frees it completely
/// (the exact position is kept, so Play continues from there).
@MainActor
final class StreamPlayerVC: NSViewController, StreamScreen {
    private var req: StreamPlayRequest
    private let entry: StreamMainWindow.StreamEntry
    private var player: StreamPlayerClient?
    private var video: StreamVideoView?
    private var miniPlayer: StreamMiniPlayerController?
    private var asleep = false

    var isActivelyPlaying: Bool {
        StreamPlaybackPolicy.leaveTabAction(hasPlayer: player != nil,
                                            asleep: asleep,
                                            paused: paused,
                                            failed: failed,
                                            ended: ended,
                                            inMiniPlayer: false) == .keepPlayingInBackground
    }
    var isMiniPlayer: Bool { miniPlayer != nil }
    var leaveTabAction: StreamPlaybackPolicy.LeaveTabAction {
        StreamPlaybackPolicy.leaveTabAction(hasPlayer: player != nil,
                                            asleep: asleep,
                                            paused: paused,
                                            failed: failed,
                                            ended: ended,
                                            inMiniPlayer: miniPlayer != nil)
    }

    // Playback state
    private var position: Double = 0
    private var duration: Double = 0
    private var paused = false
    private var loading = true
    private var buffering = false
    private var ended = false
    private var failed = false
    private var lastTickPos: Double = -1
    private var watchedPending: Double = 0
    private var watchedTotal: Double = 0
    private var countedView = false
    private var lastSave = Date()
    private var lastPush = Date()
    private var loadStarted = Date()
    private var restoreSub: SubChoice?
    private var restoreAudio: Int?

    // Subtitles from add-ons
    private var addonSubs: [StreamSubtitle] = []
    private var subsLoaded = false
    private var subsTask: Task<Void, Never>?
    private var activeAddonSub: URL?
    private var subPrefApplied = false

    private enum SubChoice { case off, track(Int), addon(StreamSubtitle) }

    // Timers / power
    private var tick: Timer?
    private var sleepTimer: Timer?
    private var hideTimer: Timer?
    private var clickTimer: Timer?
    private var activity: NSObjectProtocol?
    private var observers: [NSObjectProtocol] = []
    private weak var trackedWindow: NSWindow?
    private var fullScreenTarget: Bool?
    private var reportedMainFullScreen = false
    private var nextTask: Task<Void, Never>?

    // UI
    private let root = StreamPlayerRootView()
    private let videoHost = NSView()
    private let still = StreamArtView()
    private let center = StreamStatusView()
    private let bigPlay = NSButton()
    private let topBar = NSVisualEffectView()
    private let titleLabel = StreamTheme.label("", size: 14, weight: .semibold, color: .white)
    private let startOver = NSButton()
    private let controls = NSVisualEffectView()
    private let playButton = NSButton()
    private let timeLabel = StreamTheme.label("0:00", size: 12, color: .white)
    private let durLabel = StreamTheme.label("0:00", size: 12, color: StreamTheme.dim)
    private let slider = NSSlider()
    private let subsButton = NSButton()
    private let audioButton = NSButton()
    private let muteButton = NSButton()
    private let volume = NSSlider()
    private let nextButton = NSButton()
    private let pipButton = NSButton()
    private let fsButton = NSButton()
    private let miniPlaceholder = NSView()
    private let miniTitleLabel = StreamTheme.label("", size: 13, color: StreamTheme.dim, lines: 2)
    private var dragging = false
    private var controlsVisible = true
    private var lastControlActivityUptime: TimeInterval = 0
    private var stillToken: StreamImageToken?

    var isPlayer: Bool { true }
    var firstResponderView: NSView? { root }

    init(_ req: StreamPlayRequest, entry: StreamMainWindow.StreamEntry) {
        self.req = req
        self.entry = entry
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    weak var owner: StreamMainWindow?
    var main: StreamMainWindow? { owner }
    private static var muted: Bool { StreamDefaults.shared.bool(forKey: "debugMute") }
    private var savedVolume: Double {
        get { StreamDefaults.shared.object(forKey: "volume") as? Double ?? 100 }
        set { StreamDefaults.shared.set(newValue, forKey: "volume") }
    }

    // MARK: layout

    override func loadView() {
        view = root
        root.controller = self
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        videoHost.wantsLayer = true
        videoHost.layer?.backgroundColor = NSColor.black.cgColor
        root.streamPin(videoHost)
        still.radius = 0
        still.layer?.backgroundColor = NSColor.black.cgColor
        still.alphaValue = 0.35
        still.isHidden = true
        root.streamPin(still)

        bigPlay.image = StreamTheme.symbol("play.circle.fill", size: 64)
        bigPlay.isBordered = false
        bigPlay.contentTintColor = .white
        bigPlay.target = self
        bigPlay.action = #selector(wake)
        bigPlay.isHidden = true
        bigPlay.translatesAutoresizingMaskIntoConstraints = false
        center.text.textColor = .white
        root.addSubview(bigPlay)
        root.addSubview(center)

        // Top bar
        topBar.material = .hudWindow
        topBar.blendingMode = .withinWindow
        topBar.state = .active
        topBar.appearance = NSAppearance(named: .darkAqua)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        let back = NSButton(image: StreamTheme.symbol("chevron.left", size: 15, weight: .semibold)!, target: self, action: #selector(close))
        back.isBordered = false
        back.contentTintColor = .white
        back.toolTip = "Back (Esc)"
        startOver.title = "Start from the beginning"
        startOver.bezelStyle = .push
        startOver.controlSize = .small
        startOver.target = self
        startOver.action = #selector(restartFromBeginning)
        startOver.isHidden = true
        let topStack = NSStackView(views: [back, titleLabel, startOver])
        topStack.spacing = 12
        topStack.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topBar.addSubview(topStack)

        // Controls
        controls.material = .hudWindow
        controls.blendingMode = .withinWindow
        controls.state = .active
        controls.appearance = NSAppearance(named: .darkAqua)
        controls.wantsLayer = true
        controls.layer?.cornerRadius = 14
        controls.translatesAutoresizingMaskIntoConstraints = false
        func iconButton(_ b: NSButton, _ symbol: String, _ sel: Selector, _ tip: String) {
            b.image = StreamTheme.symbol(symbol, size: 17)
            b.isBordered = false
            b.contentTintColor = .white
            b.target = self
            b.action = sel
            b.toolTip = tip
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 30).isActive = true
        }
        iconButton(playButton, "pause.fill", #selector(togglePause), "Play / Pause (Space)")
        iconButton(subsButton, "captions.bubble", #selector(showSubtitleMenu(_:)), "Subtitles")
        iconButton(audioButton, "waveform", #selector(showAudioMenu(_:)), "Audio language")
        iconButton(muteButton, "speaker.wave.2.fill", #selector(toggleMute), "Mute (M)")
        iconButton(nextButton, "forward.end.fill", #selector(playNext), "Next episode")
        iconButton(pipButton, "pip.enter", #selector(toggleMiniPlayer), "Mini player (P)")
        iconButton(fsButton, "arrow.up.left.and.arrow.down.right", #selector(toggleFullScreen), "Full screen (F)")
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.controlSize = .small
        slider.translatesAutoresizingMaskIntoConstraints = false
        volume.minValue = 0
        volume.maxValue = 100
        volume.doubleValue = savedVolume
        volume.isContinuous = true
        volume.controlSize = .mini
        volume.target = self
        volume.action = #selector(volumeMoved)
        volume.translatesAutoresizingMaskIntoConstraints = false
        volume.widthAnchor.constraint(equalToConstant: 70).isActive = true
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        durLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let row = NSStackView(views: [playButton, timeLabel, slider, durLabel, subsButton, audioButton, muteButton, volume, nextButton, pipButton, fsButton])
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(row)

        root.addSubview(topBar)
        root.addSubview(controls)
        setupMiniPlaceholder()
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 64),
            topStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 84),
            topStack.trailingAnchor.constraint(lessThanOrEqualTo: topBar.trailingAnchor, constant: -20),
            topStack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -12),

            controls.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            controls.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            controls.heightAnchor.constraint(equalToConstant: 48),
            row.leadingAnchor.constraint(equalTo: controls.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: controls.trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),

            center.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            center.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            center.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -60),
            bigPlay.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bigPlay.bottomAnchor.constraint(equalTo: center.topAnchor, constant: -16),
        ])
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.stringValue = req.title
        nextButton.isHidden = req.next == nil
        audioButton.isHidden = true
        updatePipButton()
    }

    private func setupMiniPlaceholder() {
        miniPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        miniPlaceholder.isHidden = true
        let icon = NSImageView()
        icon.image = StreamTheme.symbol("pip.fill", size: 32, weight: .light)
        icon.contentTintColor = StreamTheme.dim
        let heading = StreamTheme.label("Playing in mini player", size: 15, weight: .semibold, color: .white)
        heading.alignment = .center
        miniTitleLabel.alignment = .center
        let backToTab = StreamTheme.button("Back to Tab", primary: true, target: self, action: #selector(bringBackFromMiniPlayer))
        let stopBtn = StreamTheme.button("Close Player", target: self, action: #selector(close))
        let buttons = NSStackView(views: [backToTab, stopBtn])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let stack = NSStackView(views: [icon, heading, miniTitleLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        miniPlaceholder.streamPin(stack)
        miniTitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        root.addSubview(miniPlaceholder)
        NSLayoutConstraint.activate([
            miniPlaceholder.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            miniPlaceholder.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            miniPlaceholder.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -60),
        ])
    }

    // MARK: lifecycle

    override func viewDidAppear() {
        super.viewDidAppear()
        windowDidChange()
    }

    func windowDidChange() {
        guard !observers.isEmpty, let win = view.window else { return }
        let changed = trackedWindow !== win
        trackedWindow = win
        if fullScreenTarget == nil || changed {
            if changed { fullScreenTarget = nil }
            syncFullScreenState(win)
        }
    }

    func didShow() {
        let nc = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rescheduleSleep() }
            })
        }
        // Only this player's own window matters. These notifications are global, and a Stream
        // window going full screen must not change another window's button or Frequency's chrome.
        // Observe both `will` and `did` so Frequency hides tabs/toolbar before the transition
        // starts and always restores them on any exit path (green button, Esc, or tab switch).
        observers.append(nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let win = note.object as? NSWindow, win === (self.view.window ?? self.trackedWindow) else { return }
                self.fullScreenTarget = true
                self.applyFullScreenUI(true, window: win)
            }
        })
        observers.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let win = note.object as? NSWindow, win === (self.view.window ?? self.trackedWindow) else { return }
                self.fullScreenTarget = nil
                self.applyFullScreenUI(true, window: win)
            }
        })
        observers.append(nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let win = note.object as? NSWindow, win === (self.view.window ?? self.trackedWindow) else { return }
                self.fullScreenTarget = false
                self.applyFullScreenUI(false, window: win)
            }
        })
        observers.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let win = note.object as? NSWindow, win === (self.view.window ?? self.trackedWindow) else { return }
                self.fullScreenTarget = nil
                self.applyFullScreenUI(false, window: win)
            }
        })
        if let win = view.window {
            trackedWindow = win
            syncFullScreenState(win)
        }
        if let pos = entry.state["asleepAt"] as? Double {
            // Window was closed / app hidden while this was open: come back asleep at the same spot.
            position = pos
            duration = entry.state["duration"] as? Double ?? 0
            goToSleepUI()
        } else {
            startEngine(at: req.start)
            if req.start > 5 { flashStartOver() }
        }
        fetchSubtitles()
        if !asleep { startTick() }
        showControls()
    }

    private func startTick() {
        guard tick == nil else { return }
        tick = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
    }

    private func stopTick() {
        tick?.invalidate()
        tick = nil
    }

    func willHide() {
        exitMiniPlayer(pause: false, focusTab: false)
        saveProgress(push: true)
        stopTick()
        sleepTimer?.invalidate(); hideTimer?.invalidate(); clickTimer?.invalidate()
        flashWork?.cancel(); flashWork = nil
        subsTask?.cancel(); nextTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        stillToken?.cancel()
        teardownEngine()
        NSCursor.setHiddenUntilMouseMoves(false)
        if let win = view.window ?? trackedWindow, win.styleMask.contains(.fullScreen), fullScreenTarget != false {
            fullScreenTarget = false
            win.toggleFullScreen(nil)
        }
        noteFullScreen(false)
        trackedWindow = nil
        fullScreenTarget = nil
    }

    private func syncFullScreenState(_ win: NSWindow) {
        applyFullScreenUI(win.styleMask.contains(.fullScreen), window: win)
    }

    private func applyFullScreenUI(_ on: Bool, window: NSWindow? = nil) {
        let icon = on ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fsButton.image = StreamTheme.symbol(icon, size: 17)
        noteFullScreen(on, window: window)
    }

    /// Tell Frequency whether to hide its own tabs and sidebar. Only the main window has that
    /// chrome; a Stream tab popped into its own window must not strip the main window bare.
    private func noteFullScreen(_ on: Bool, window: NSWindow? = nil) {
        let target = window ?? view.window ?? trackedWindow
        if on {
            guard StreamPaneRouter.shared.isMainWindow(target) else { return }
            reportedMainFullScreen = true
            StreamPaneRouter.shared.setFullScreen(true)
        } else {
            guard reportedMainFullScreen || StreamPaneRouter.shared.isMainWindow(target) else { return }
            reportedMainFullScreen = false
            StreamPaneRouter.shared.setFullScreen(false)
        }
    }

    func save(into e: StreamMainWindow.StreamEntry) {
        if player != nil { position = player?.position ?? position }
        e.state["asleepAt"] = position
        e.state["duration"] = duration
    }

    func saveForQuit() {
        if let p = player?.position { position = p }
        saveProgress(push: true)
    }

    /// Called when the user switches to another tab while playback stays alive in the background.
    func didMoveToBackground() {
        noteFullScreen(false)
        rescheduleSleep()
    }

    /// Called when the user comes back to the Stream tab while playback stayed alive.
    func didReturnFromBackground() {
        if let win = view.window {
            trackedWindow = win
            syncFullScreenState(win)
        }
        updateTimeUI()
        updatePipButton()
        if miniPlayer == nil { showControls() }
        rescheduleSleep()
    }

    func memoryPressure() {
        if paused || asleep { sleepNow() }
    }

    // MARK: engine

    private func startEngine(at t: Double) {
        videoHost.layoutSubtreeIfNeeded()
        let v = StreamVideoView(frame: videoHost.bounds)
        v.autoresizingMask = [.width, .height]
        videoHost.addSubview(v)
        let p = StreamPlayerClient(view: v, volume: savedVolume, muted: Self.muted, overrides: StreamDefaults.shared.string(forKey: "debugMPV"))
        p.onEvent = { [weak self] e in self?.handle(e) }
        player = p
        video = v
        if case .playable(let url) = req.stream.kind { p.load(url, start: t, headers: req.stream.headers) }
        asleep = false
        still.isHidden = true
        bigPlay.isHidden = true
        loading = true; failed = false; ended = false; buffering = false; paused = false
        subPrefApplied = false
        lastTickPos = -1
        loadStarted = Date()
        center.show("Connecting to the stream…", spinning: true)
        updatePlayButton()
        updatePipButton()
        beginActivity()
        startTick()
    }

    private func teardownEngine() {
        endActivity()
        guard let p = player else { return }
        let v = video
        player = nil
        video = nil
        updatePipButton()
        p.destroy {
            v?.removeFromSuperview()
            StreamMem.relieve()
        }
    }

    /// Free the engine, keep the spot.
    private func sleepNow() {
        guard player != nil, !asleep else { return }
        exitMiniPlayer(pause: false, focusTab: false)
        if let p = player?.position { position = p }
        restoreSub = currentSubChoice()
        restoreAudio = player?.tracks().first { $0.type == "audio" && $0.selected }?.id
        saveProgress(push: true)
        teardownEngine()
        goToSleepUI()
    }

    private func goToSleepUI() {
        stopTick()
        asleep = true
        paused = true
        loading = false
        buffering = false
        updatePlayButton()
        still.isHidden = false
        if still.image == nil {
            stillToken = StreamImages.shared.load(req.ref.background ?? req.ref.poster, points: NSSize(width: 640, height: 360), scale: 1) { [weak self] in self?.still.image = $0 }
        }
        bigPlay.isHidden = false
        center.show("Paused at \(clock(position)). The player was put to sleep to save memory.\nPress Play or Space to continue.")
        updateTimeUI()
        updatePipButton()
        showControls()
    }

    @objc private func wake() {
        guard asleep else { return }
        startEngine(at: position)
    }

    // MARK: events

    private func handle(_ e: StreamPlayerClient.Event) {
        switch e {
        case .loaded:
            if let d = player?.double("duration"), d > 0 { duration = d }
            refreshTracks()
            applyRestoredChoices()
            updateMiniPlayerUI()
        case .restarted:
            loading = false
            failed = false
            updateCenter()
            updateMiniPlayerUI()
        case .pause(let p):
            paused = p
            updatePlayButton()
            if p {
                if !loading { stopTick() }
                saveProgress(push: true)
                showControls()
            } else {
                startTick()
                scheduleHide()
            }
            updateMiniPlayerUI()
            rescheduleSleep()
            p ? endActivity() : beginActivity()
        case .buffering(let b):
            buffering = b
            updateCenter()
        case .cache(let pct):
            if buffering { center.show("Buffering… \(pct)%", spinning: true) }
        case .eof(let atEnd):
            if atEnd && !loading { finished() }
        case .duration(let d):
            if d > 0 { duration = d; updateTimeUI(); updateMiniPlayerUI() }
        case .failed(let msg):
            failed = true
            loading = false
            AppLog.write("stream: playback failed: \(msg)")
            if req.fromSaved { StreamLastStreams.forget(req.videoId) }
            let detail = req.fromSaved
                ? "The link saved from last time has probably expired. Pick a stream again and playback will continue where you left off."
                : "The link may have expired, or the server refused it. Try another stream."
            showError("This stream couldn't be played.", detail: detail)
        case .tracksChanged:
            refreshTracks()
        case .engineFailed(let msg):
            AppLog.write("stream: video engine failed: \(msg)")
            showError("The video player couldn't start.", detail: "Try again in a moment. If it keeps happening, reinstall Frequency.")
        case .subFailed:
            activeAddonSub = nil
            flash("That subtitle couldn't be loaded. Try another one.")
        }
    }

    private func updateCenter() {
        if failed || asleep { return }
        if ended { return }
        if loading {
            let waited = Date().timeIntervalSince(loadStarted)
            if waited > 20 {
                center.show("Still connecting… this link is slow to start.", spinning: true, button: "Choose Another Stream") { [weak self] in self?.chooseAnotherStream() }
            } else {
                center.show("Connecting to the stream…", spinning: true)
            }
        } else if buffering {
            center.show("Buffering…", spinning: true)
        } else {
            center.hide()
        }
    }

    private func showError(_ text: String, detail: String?) {
        exitMiniPlayer(pause: false, focusTab: true)
        stopTick()
        teardownEngine()
        loading = false
        failed = true
        still.isHidden = false
        if still.image == nil {
            stillToken = StreamImages.shared.load(req.ref.background ?? req.ref.poster, points: NSSize(width: 640, height: 360), scale: 1) { [weak self] in self?.still.image = $0 }
        }
        bigPlay.isHidden = true
        center.show(text + (detail.map { "\n\n" + $0 } ?? ""), button: "Choose Another Stream") { [weak self] in self?.chooseAnotherStream() }
        updatePipButton()
        showControls()
    }

    private func finished() {
        guard !ended else { return }
        ended = true
        saveProgress(push: true, finished: true)
        updateMiniPlayerUI()
        if let n = req.next {
            center.show("Up next: \([n.code, n.title].compactMap { $0 }.joined(separator: " · "))", button: "Play Next Episode") { [weak self] in self?.playNext() }
        } else {
            center.show("Finished.", button: "Back") { [weak self] in self?.close() }
        }
        showControls()
    }

    private func onTick() {
        guard let p = player, !asleep else { return }
        if let pos = p.position {
            if !paused && !loading && lastTickPos >= 0 {
                let d = pos - lastTickPos
                if d > 0 && d < 3 { watchedPending += d; watchedTotal += d }
            }
            lastTickPos = pos
            position = pos
        }
        if !dragging { updateTimeUI() }
        updateMiniPlayerUI()
        if loading { updateCenter() }
        if !countedView && duration > 0 && watchedTotal > duration * 0.7 { countedView = true; saveProgress(push: true, countView: true) }
        if Date().timeIntervalSince(lastSave) > 15 {
            saveProgress(push: Date().timeIntervalSince(lastPush) > 120)
        }
    }

    private func saveProgress(push: Bool, finished: Bool = false, countView: Bool = false) {
        lastSave = Date()
        guard duration > 0, position >= 10 || finished || req.start > 0 else { return }
        let nearEnd = position / duration > 0.95
        if push { lastPush = Date() }
        StreamAccount.shared.recordProgress(req.ref, videoId: req.videoId, position: position, duration: duration,
                                      watched: watchedPending, finished: finished || nearEnd, countView: countView, push: push)
        watchedPending = 0
        if !finished && position > 10 { StreamLastStreams.set(req.videoId, req.stream) }
    }

    // MARK: sleep timer

    private func rescheduleSleep() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        guard StreamPlaybackPolicy.shouldSleep(hasPlayer: player != nil,
                                               asleep: asleep,
                                               paused: paused,
                                               failed: failed,
                                               ended: ended) else { return }
        let w = miniPlayer?.window ?? view.window
        let background = !NSApp.isActive || w?.isMiniaturized == true || w?.occlusionState.contains(.visible) == false
        let delay: TimeInterval = (StreamDefaults.shared.object(forKey: "debugSleepSeconds") as? Double)
            ?? (background ? 120 : 300)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleepNow() }
        }
    }

    // MARK: power

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing video")
    }
    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    // MARK: controls

    private func updatePlayButton() {
        playButton.image = StreamTheme.symbol(paused ? "play.fill" : "pause.fill", size: 17)
    }

    private func updatePipButton() {
        let enabled = StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: player != nil, asleep: asleep, failed: failed)
        pipButton.isEnabled = enabled
        pipButton.alphaValue = enabled ? 1 : 0.45
    }

    private func currentMiniState() -> StreamMiniPlayerController.State {
        StreamMiniPlayerController.State(title: req.title,
                                         position: position,
                                         duration: duration,
                                         paused: paused,
                                         muted: player?.flag("mute") ?? false,
                                         volume: volume.doubleValue,
                                         ended: ended)
    }

    private func updateMiniPlayerUI() {
        guard let mini = miniPlayer else { return }
        if let w = player?.int("width"), let h = player?.int("height"), w > 0, h > 0 {
            mini.setAspectRatio(StreamPlaybackPolicy.normalizedAspectRatio(width: w, height: h))
        }
        mini.update(currentMiniState())
    }

    @objc func toggleMiniPlayer() {
        if miniPlayer != nil {
            exitMiniPlayer(pause: false, focusTab: false)
        } else {
            enterMiniPlayer()
        }
    }

    @objc private func bringBackFromMiniPlayer() {
        exitMiniPlayer(pause: false, focusTab: false)
    }

    func enterMiniPlayer() {
        guard miniPlayer == nil,
              StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: player != nil, asleep: asleep, failed: failed),
              let video else { return }
        if let win = view.window, win.styleMask.contains(.fullScreen), fullScreenTarget != false {
            fullScreenTarget = false
            applyFullScreenUI(false, window: win)
            win.toggleFullScreen(nil)
        }
        let ratio = StreamPlaybackPolicy.normalizedAspectRatio(width: player?.int("width") ?? 0,
                                                               height: player?.int("height") ?? 0)
        let mini = StreamMiniPlayerController(state: currentMiniState(), aspectRatio: ratio)
        mini.onTogglePause = { [weak self] in self?.togglePause() }
        mini.onSeek = { [weak self] t in self?.seek(to: t) }
        mini.onSeekBy = { [weak self] d in self?.seek(by: d) }
        mini.onVolumeBy = { [weak self] d in self?.changeVolume(by: d) }
        mini.onToggleMute = { [weak self] in self?.toggleMute() }
        mini.onReturnToTab = { [weak self] in self?.exitMiniPlayer(pause: false, focusTab: true) }
        mini.onClose = { [weak self] in self?.exitMiniPlayer(pause: true, focusTab: false) }
        miniPlayer = mini
        mini.attach(video: video)
        topBar.isHidden = true
        controls.isHidden = true
        center.isHidden = true
        miniTitleLabel.stringValue = req.title
        miniPlaceholder.isHidden = false
        rescheduleSleep()
        AppLog.write("stream: mini player opened")
    }

    func exitMiniPlayer(pause: Bool, focusTab: Bool) {
        guard let mini = miniPlayer else { return }
        miniPlayer = nil
        if let v = mini.detachVideo() {
            v.removeFromSuperview()
            v.translatesAutoresizingMaskIntoConstraints = true
            v.frame = videoHost.bounds
            v.autoresizingMask = [.width, .height]
            videoHost.addSubview(v)
            videoHost.layoutSubtreeIfNeeded()
        }
        mini.closePanel()
        miniPlaceholder.isHidden = true
        topBar.isHidden = false
        controls.isHidden = false
        updateCenter()
        updatePipButton()
        showControls()
        if pause, let p = player, !paused, !failed, !ended {
            p.set("pause", "yes")
            saveProgress(push: true)
        }
        if focusTab {
            StreamPaneRouter.shared.returnToStreamTab()
        }
        rescheduleSleep()
        AppLog.write("stream: mini player closed (paused=\(pause), focusTab=\(focusTab))")
    }

    private func updateTimeUI() {
        timeLabel.stringValue = clock(position)
        durLabel.stringValue = duration > 0 ? clock(duration) : "–:––"
        slider.maxValue = max(duration, 1)
        slider.doubleValue = position
    }

    @objc func togglePause() {
        if asleep { wake(); return }
        guard let p = player, !failed else { return }
        if ended { p.command(["seek", "0", "absolute"]); ended = false; center.hide(); p.set("pause", "no"); return }
        p.set("pause", paused ? "no" : "yes")
    }

    @objc private func sliderMoved() {
        let up = NSApp.currentEvent?.type == .leftMouseUp
        dragging = !up
        timeLabel.stringValue = clock(slider.doubleValue)
        if up { seek(to: slider.doubleValue) }
        showControls()
    }

    func seek(to t: Double) {
        let target = max(0, min(t, duration > 0 ? duration - 1 : t))
        position = target
        if asleep { updateTimeUI(); return }
        guard let p = player else { return }
        if ended { ended = false; center.hide() }
        p.command(["seek", String(format: "%.2f", target), "absolute"])
        lastTickPos = -1
        updateTimeUI()
        updateMiniPlayerUI()
    }

    func seek(by d: Double) {
        let base = player?.position ?? position
        seek(to: base + d)
        flash(d > 0 ? "+\(Int(d)) s" : "\(Int(d)) s")
    }

    @objc private func volumeMoved() {
        savedVolume = volume.doubleValue
        player?.set("volume", String(Int(volume.doubleValue)))
        if volume.doubleValue > 0 { player?.set("mute", "no") }
        updateMuteIcon(false)
        updateMiniPlayerUI()
    }

    func changeVolume(by d: Double) {
        volume.doubleValue = max(0, min(100, volume.doubleValue + d))
        volumeMoved()
        flash("Volume \(Int(volume.doubleValue))%")
    }

    @objc func toggleMute() {
        guard let p = player else { return }
        let m = !(p.flag("mute") ?? false)
        p.set("mute", m ? "yes" : "no")
        updateMuteIcon(m)
    }

    private func updateMuteIcon(_ muted: Bool) {
        muteButton.image = StreamTheme.symbol(muted || volume.doubleValue == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 17)
        updateMiniPlayerUI()
    }

    @objc func toggleFullScreen() {
        if miniPlayer != nil {
            exitMiniPlayer(pause: false, focusTab: true)
            return
        }
        guard let window = view.window else { return }
        let entering = !window.styleMask.contains(.fullScreen)
        fullScreenTarget = entering
        // Hide (or bring back) Frequency's tabs and sidebar right away, not only after the window
        // animation ends.
        applyFullScreenUI(entering, window: window)
        window.toggleFullScreen(nil)
    }

    @objc func close() {
        exitMiniPlayer(pause: false, focusTab: false)
        if let win = view.window, win.styleMask.contains(.fullScreen), fullScreenTarget != false {
            fullScreenTarget = false
            win.toggleFullScreen(nil)
        }
        applyFullScreenUI(false, window: view.window)
        main?.goBack(nil)
    }

    @objc private func restartFromBeginning() {
        startOver.isHidden = true
        seek(to: 0)
    }

    private func flashStartOver() {
        startOver.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.startOver.isHidden = true }
    }

    private func chooseAnotherStream() {
        let ref = req.ref
        main?.replaceTop(.detail(ref, focus: req.video?.id, openStreams: true))
    }

    /// Brief message in the middle (seek, volume…).
    private var flashWork: DispatchWorkItem?
    private func flash(_ text: String) {
        guard !loading, !buffering, !failed, !asleep, !ended else { return }
        center.show(text)
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.loading, !self.buffering, !self.failed, !self.asleep, !self.ended else { return }
            self.center.hide()
        }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    func showControls() {
        guard miniPlayer == nil else { return }
        if !controlsVisible {
            controlsVisible = true
            controls.animator().alphaValue = 1
            topBar.animator().alphaValue = 1
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastControlActivityUptime >= 0.25 || hideTimer?.isValid != true {
            lastControlActivityUptime = now
            scheduleHide()
        }
    }

    private func scheduleHide() {
        if let hideTimer, hideTimer.isValid {
            hideTimer.fireDate = Date(timeIntervalSinceNow: 2.8)
            return
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideControlsIfIdle() }
        }
    }

    private func hideControlsIfIdle() {
        guard miniPlayer == nil, !paused, !loading, !failed, !ended, !asleep, !dragging else { return }
        if let w = view.window {
            let p = w.mouseLocationOutsideOfEventStream
            if controls.frame.contains(controls.superview!.convert(p, from: nil)) || topBar.frame.contains(topBar.superview!.convert(p, from: nil)) {
                scheduleHide(); return
            }
        }
        controlsVisible = false
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.4
            controls.animator().alphaValue = 0
            topBar.animator().alphaValue = 0
        }
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    /// Single click: play/pause. Double click: full screen.
    func videoClicked(count: Int) {
        clickTimer?.invalidate()
        if count >= 2 { toggleFullScreen(); return }
        clickTimer = Timer.scheduledTimer(withTimeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.togglePause() }
        }
    }

    // MARK: tracks & subtitles

    private func fetchSubtitles() {
        let ref = req.ref, vid = req.videoId, fn = req.stream.filename
        let addons = StreamAccount.shared.addons
        subsTask?.cancel()
        subsLoaded = false
        addonSubs = []
        subsTask = Task { [weak self] in
            let subs = await StreamAddonClient.subtitles(type: ref.type, id: vid, addons: addons, filename: fn)
            guard let self, !Task.isCancelled else { return }
            self.addonSubs = subs
            self.subsLoaded = true
            self.applySubtitlePreference()
        }
    }

    private func refreshTracks() {
        guard let p = player else { return }
        let t = p.tracks()
        audioButton.isHidden = t.filter { $0.type == "audio" }.count < 2
        applySubtitlePreference()
    }

    private var subPref: String? { StreamDefaults.shared.string(forKey: "subtitleLanguage") }

    /// Picks subtitles in the language you chose last time (embedded first, then add-ons).
    private func applySubtitlePreference() {
        guard let p = player, !subPrefApplied, !loading || p.int("track-list/count") ?? 0 > 0 else { return }
        if restoreSub != nil { return }
        guard let pref = subPref else { subPrefApplied = true; return }
        if pref == "off" { p.set("sid", "no"); subPrefApplied = true; return }
        let tracks = p.tracks().filter { $0.type == "sub" }
        guard !tracks.isEmpty || subsLoaded else { return }
        if let t = tracks.first(where: { $0.lang.map(normalizedLanguage) == pref }) {
            p.set("sid", String(t.id)); subPrefApplied = true; return
        }
        guard subsLoaded else { return }
        if let s = addonSubs.first(where: { normalizedLanguage($0.lang) == pref }) { selectAddonSub(s, remember: false) }
        subPrefApplied = true
    }

    private func currentSubChoice() -> SubChoice {
        guard let p = player else { return .off }
        if let u = activeAddonSub, let s = addonSubs.first(where: { $0.url == u }) {
            if p.tracks().contains(where: { $0.type == "sub" && $0.selected && $0.externalFile == u.absoluteString }) { return .addon(s) }
        }
        if let t = p.tracks().first(where: { $0.type == "sub" && $0.selected && !$0.external }) { return .track(t.id) }
        return .off
    }

    private func applyRestoredChoices() {
        guard let p = player else { return }
        if let a = restoreAudio { p.set("aid", String(a)); restoreAudio = nil }
        guard let r = restoreSub else { return }
        restoreSub = nil
        subPrefApplied = true
        switch r {
        case .off: p.set("sid", "no")
        case .track(let id): p.set("sid", String(id))
        case .addon(let s): activeAddonSub = nil; selectAddonSub(s, remember: false)
        }
    }

    @objc private func showSubtitleMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let tracks = player?.tracks() ?? []
        let subs = tracks.filter { $0.type == "sub" }
        let off = NSMenuItem(title: "Off", action: #selector(pickSubOff), keyEquivalent: "")
        off.target = self
        off.state = subs.contains(where: \.selected) ? .off : .on
        menu.addItem(off)
        let embedded = subs.filter { !$0.external }
        if !embedded.isEmpty {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem.sectionHeader(title: "In the video"))
            for t in embedded {
                let mi = NSMenuItem(title: t.label, action: #selector(pickSubTrack(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = t.id
                mi.state = t.selected ? .on : .off
                menu.addItem(mi)
            }
        }
        menu.addItem(.separator())
        if !subsLoaded {
            menu.addItem(NSMenuItem.sectionHeader(title: "Add-on subtitles: loading…"))
        } else if addonSubs.isEmpty {
            menu.addItem(NSMenuItem.sectionHeader(title: "No subtitles from your add-ons"))
        } else {
            menu.addItem(NSMenuItem.sectionHeader(title: "From your add-ons"))
            var order: [String] = []
            var groups: [String: [StreamSubtitle]] = [:]
            for s in addonSubs {
                let k = normalizedLanguage(s.lang)
                if groups[k] == nil { order.append(k) }
                groups[k, default: []].append(s)
            }
            let preferred = [subPref, Locale.current.language.languageCode?.identifier, "en"].compactMap { $0 }
            order.sort { a, b in
                let ia = preferred.firstIndex(of: a) ?? 99, ib = preferred.firstIndex(of: b) ?? 99
                return ia != ib ? ia < ib : languageName(a) < languageName(b)
            }
            for k in order {
                let list = groups[k]!
                let parent = NSMenuItem(title: "\(languageName(k)) (\(list.count))", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for (i, s) in list.enumerated() {
                    let mi = NSMenuItem(title: "\(languageName(k)) \(i + 1) · \(s.addon)", action: #selector(pickAddonSub(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = s.url
                    mi.state = activeAddonSub == s.url && subs.contains(where: { $0.selected && $0.external }) ? .on : .off
                    if mi.state == .on { parent.state = .on }
                    sub.addItem(mi)
                }
                parent.submenu = sub
                menu.addItem(parent)
            }
        }
        menu.addItem(.separator())
        let file = NSMenuItem(title: "Load Subtitle File…", action: #selector(loadSubFile), keyEquivalent: "")
        file.target = self
        menu.addItem(file)
        if player == nil { menu.items.forEach { $0.isEnabled = false } }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func pickSubOff() {
        player?.set("sid", "no")
        activeAddonSub = nil
        StreamDefaults.shared.set("off", forKey: "subtitleLanguage")
    }

    @objc private func pickSubTrack(_ mi: NSMenuItem) {
        guard let p = player else { return }
        p.set("sid", String(mi.tag))
        activeAddonSub = nil
        if let l = p.tracks().first(where: { $0.id == mi.tag && $0.type == "sub" })?.lang {
            StreamDefaults.shared.set(normalizedLanguage(l), forKey: "subtitleLanguage")
        }
    }

    @objc private func pickAddonSub(_ mi: NSMenuItem) {
        guard let u = mi.representedObject as? URL, let s = addonSubs.first(where: { $0.url == u }) else { return }
        selectAddonSub(s, remember: true)
    }

    private func selectAddonSub(_ s: StreamSubtitle, remember: Bool) {
        guard let p = player else { return }
        if remember { StreamDefaults.shared.set(normalizedLanguage(s.lang), forKey: "subtitleLanguage") }
        activeAddonSub = s.url
        if let t = p.tracks().first(where: { $0.type == "sub" && $0.externalFile == s.url.absoluteString }) {
            p.set("sid", String(t.id))
        } else {
            p.command(["sub-add", s.url.absoluteString, "select", s.addon, s.lang], reply: StreamPlayerClient.subAddReply)
        }
    }

    @objc private func loadSubFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub"].compactMap { UTType(filenameExtension: $0) }
        guard let w = view.window else { return }
        panel.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let u = panel.url else { return }
            self?.player?.command(["sub-add", u.path, "select"], reply: StreamPlayerClient.subAddReply)
        }
    }

    @objc private func showAudioMenu(_ sender: NSButton) {
        let menu = NSMenu()
        for t in (player?.tracks() ?? []).filter({ $0.type == "audio" }) {
            let mi = NSMenuItem(title: t.label, action: #selector(pickAudio(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = t.id
            mi.state = t.selected ? .on : .off
            menu.addItem(mi)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func pickAudio(_ mi: NSMenuItem) { player?.set("aid", String(mi.tag)) }

    // MARK: next episode

    @objc private func playNext() {
        guard let next = req.next else { return }
        let finishedThis = duration > 0 && position / duration > 0.9
        saveProgress(push: true, finished: finishedThis)
        let ref = req.ref, prev = req.stream
        center.show("Finding the next episode…", spinning: true)
        nextTask?.cancel()
        nextTask = Task { [weak self] in
            let addons = StreamAccount.shared.addons
            let streams = await StreamAddonClient.allStreams(type: ref.type, id: next.id, addons: addons)
            guard let self, !Task.isCancelled else { return }
            let playable = streams.filter(\.isPlayable)
            let match = prev.bingeGroup.flatMap { g in playable.first { $0.bingeGroup == g } }
            guard let s = match else {
                // No equivalent stream: let the person pick.
                self.main?.replaceTop(.detail(ref, focus: next.id, openStreams: true))
                return
            }
            let meta = StreamAddonClient.cachedMeta(type: ref.type, id: ref.id)
            let after: StreamVideo?
            if let meta { after = meta.next(after: next.id) } else {
                after = (try? await StreamAddonClient.meta(type: ref.type, id: ref.id, addons: addons))?.next(after: next.id)
            }
            self.switchTo(StreamPlayRequest(ref: ref, videoId: next.id, video: next, stream: s, start: 0, next: after, fromSaved: false))
        }
    }

    private func switchTo(_ r: StreamPlayRequest) {
        req = r
        position = 0; duration = 0; watchedPending = 0; watchedTotal = 0; countedView = false
        titleLabel.stringValue = r.title
        miniTitleLabel.stringValue = r.title
        nextButton.isHidden = r.next == nil
        activeAddonSub = nil
        restoreSub = nil
        fetchSubtitles()
        if let p = player, case .playable(let url) = r.stream.kind {
            loading = true; ended = false; failed = false
            subPrefApplied = false
            loadStarted = Date()
            center.show("Connecting to the stream…", spinning: true)
            p.load(url, start: 0, headers: r.stream.headers)
            p.set("pause", "no")
        } else {
            teardownEngine()
            startEngine(at: 0)
        }
        updateMiniPlayerUI()
    }

    // MARK: keys

    func handleKey(_ e: NSEvent) -> Bool {
        showControls()
        switch e.keyCode {
        case 49: togglePause(); return true                         // space
        case 123: seek(by: e.modifierFlags.contains(.shift) ? -60 : -10); return true
        case 124: seek(by: e.modifierFlags.contains(.shift) ? 60 : 10); return true
        case 126: changeVolume(by: 5); return true
        case 125: changeVolume(by: -5); return true
        case 53:                                                     // esc
            if let win = view.window, win.styleMask.contains(.fullScreen) {
                if fullScreenTarget != false {
                    fullScreenTarget = false
                    applyFullScreenUI(false, window: win)
                    win.toggleFullScreen(nil)
                }
            } else { close() }
            return true
        default: break
        }
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "f": toggleFullScreen(); return true
        case "p": toggleMiniPlayer(); return true
        case "m": toggleMute(); return true
        case "n": if req.next != nil { playNext() }; return true
        default: return false
        }
    }

    // MARK: test hooks

    var debugState: StreamJSON {
        var s: StreamJSON = ["asleep": asleep, "engine": player != nil, "position": position, "duration": duration,
                       "paused": paused, "loading": loading, "buffering": buffering, "failed": failed, "ended": ended,
                       "miniPlayer": miniPlayer != nil, "leaveTabAction": "\(leaveTabAction)",
                       "title": req.title, "addonSubs": addonSubs.count, "status": center.isHidden ? "" : center.text.stringValue]
        if let p = player {
            s["tracks"] = p.tracks().map { ["id": $0.id, "type": $0.type, "lang": $0.lang ?? "", "selected": $0.selected, "external": $0.external, "label": $0.label] }
            s["hwdec"] = p.string("hwdec-current") ?? ""
            s["cacheSeconds"] = p.cachedAhead ?? 0
            s["videoSize"] = "\(p.int("width") ?? 0)x\(p.int("height") ?? 0)"
            s["log"] = Array(p.log.suffix(8))
        }
        return s
    }
    func debugSleep() { sleepNow() }
    func debugWake() { wake() }
    func debugSubtitle(_ i: Int) {
        if i < 0 { pickSubOff(); return }
        if i < addonSubs.count { selectAddonSub(addonSubs[i], remember: true) }
    }
    func debugFrame(_ path: String) { player?.command(["screenshot-to-file", path, "subtitles"]) }
    func debugVideoFrame(_ path: String) -> Bool { video?.snapshot(to: URL(fileURLWithPath: path)) ?? false }
    func debugSet(_ name: String, _ value: String) { player?.set(name, value) }
}

/// Black root view: keyboard, mouse movement (shows controls), clicks on the video.
final class StreamPlayerRootView: NSView {
    weak var controller: StreamPlayerVC?
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MainActor.assumeIsolated { controller?.windowDidChange() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { MainActor.assumeIsolated { controller?.showControls() } }
    override func mouseDown(with event: NSEvent) {
        MainActor.assumeIsolated { controller?.videoClicked(count: event.clickCount) }
    }
    override func keyDown(with event: NSEvent) {
        let handled = MainActor.assumeIsolated { controller?.handleKey(event) ?? false }
        if !handled { super.keyDown(with: event) }
    }
}
