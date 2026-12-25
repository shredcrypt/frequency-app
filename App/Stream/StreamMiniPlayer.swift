import AppKit

/// Floating, always-on-top mini player window for Stream.
/// Reuses the live `StreamVideoView` from `StreamPlayerVC` so no second engine is spawned.
@MainActor
final class StreamMiniPlayerController: NSObject, NSWindowDelegate {
    struct State {
        var title: String
        var position: Double
        var duration: Double
        var paused: Bool
        var muted: Bool
        var volume: Double
        var ended: Bool
    }

    var onTogglePause: (() -> Void)?
    var onSeek: ((Double) -> Void)?
    var onSeekBy: ((Double) -> Void)?
    var onVolumeBy: ((Double) -> Void)?
    var onToggleMute: (() -> Void)?
    var onReturnToTab: (() -> Void)?
    var onClose: (() -> Void)?

    private(set) var window: StreamMiniPanel?
    private weak var attachedVideo: StreamVideoView?
    private var aspectRatio: CGFloat = StreamPlaybackPolicy.defaultAspect
    private var currentState: State

    private let content = StreamMiniContentView()
    private let videoHost = StreamMiniVideoHost()
    private let topScrim = StreamMiniScrimView(top: true)
    private let bottomScrim = StreamMiniScrimView(top: false)
    private let closeButton = StreamMiniButton()
    private let titleLabel = StreamTheme.label("", size: 12, weight: .semibold, color: .white)
    private let returnButton = StreamMiniButton()
    private let playButton = StreamMiniButton()
    private let backButton = StreamMiniButton()
    private let forwardButton = StreamMiniButton()
    private let timeLabel = StreamTheme.label("0:00", size: 11, color: NSColor(white: 1, alpha: 0.9))
    private let slider = NSSlider()
    private let muteButton = StreamMiniButton()

    private var controlsVisible = true
    private var draggingSlider = false
    private var hideTimer: Timer?
    private var clickTimer: Timer?
    private var tearingDown = false

    private static let savedFrameKey = "miniPlayerFrame"

    init(state: State, aspectRatio: CGFloat) {
        self.currentState = state
        self.aspectRatio = aspectRatio
        super.init()
        buildWindow()
        update(state)
    }

    private func buildWindow() {
        let savedRaw = StreamDefaults.shared.string(forKey: Self.savedFrameKey)
        let saved = savedRaw.flatMap {
            let r = NSRectFromString($0)
            return r.width > 0 && r.height > 0 ? r : nil
        }
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = StreamPlaybackPolicy.miniPlayerInitialFrame(saved: saved,
                                                                  videoAspect: aspectRatio,
                                                                  visibleFrame: visible)

        let panel = StreamMiniPanel(contentRect: initial,
                                    styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                    backing: .buffered,
                                    defer: false)
        panel.title = currentState.title.isEmpty ? "Stream" : currentState.title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .black
        panel.hasShadow = true
        panel.delegate = self
        panel.contentAspectRatio = NSSize(width: aspectRatio, height: 1)
        panel.contentMinSize = NSSize(width: StreamPlaybackPolicy.minWidth,
                                      height: round(StreamPlaybackPolicy.minWidth / aspectRatio))
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.layer?.cornerRadius = 12
        content.layer?.masksToBounds = true
        content.layer?.borderWidth = 0.75
        content.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        content.onHoverChanged = { [weak self] hovering in
            guard let self else { return }
            if hovering { self.showControls() } else { self.scheduleHide(delay: 0.5) }
        }
        content.onMouseMoved = { [weak self] in self?.showControls() }
        content.onKey = { [weak self] event in self?.handleKey(event) ?? false }

        videoHost.wantsLayer = true
        videoHost.layer?.backgroundColor = NSColor.black.cgColor
        videoHost.onClick = { [weak self] count in self?.videoClicked(count: count) }
        content.streamPin(videoHost)

        topScrim.translatesAutoresizingMaskIntoConstraints = false
        bottomScrim.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(topScrim)
        content.addSubview(bottomScrim)

        func configure(_ button: StreamMiniButton, _ symbol: String, size: CGFloat, _ action: Selector, _ tip: String) {
            button.image = StreamTheme.symbol(symbol, size: size, weight: .semibold)
            button.isBordered = false
            button.contentTintColor = .white
            button.target = self
            button.action = action
            button.toolTip = tip
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 26).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        }

        configure(closeButton, "xmark.circle.fill", size: 15, #selector(closeTapped), "Close mini player & pause")
        configure(returnButton, "pip.exit", size: 14, #selector(returnTapped), "Back to Stream tab (P / Esc)")
        configure(playButton, "pause.fill", size: 14, #selector(playTapped), "Play / Pause (Space)")
        configure(backButton, "gobackward.10", size: 13, #selector(backTapped), "Back 10 seconds")
        configure(forwardButton, "goforward.10", size: 13, #selector(forwardTapped), "Forward 10 seconds")
        configure(muteButton, "speaker.wave.2.fill", size: 13, #selector(muteTapped), "Mute (M)")

        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail

        let topRow = NSStackView(views: [closeButton, titleLabel, NSView(), returnButton])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6
        topRow.translatesAutoresizingMaskIntoConstraints = false
        topScrim.addSubview(topRow)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .mini
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bottomRow = NSStackView(views: [playButton, backButton, forwardButton, timeLabel, slider, muteButton])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 6
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        bottomScrim.addSubview(bottomRow)

        NSLayoutConstraint.activate([
            topScrim.topAnchor.constraint(equalTo: content.topAnchor),
            topScrim.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topScrim.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topScrim.heightAnchor.constraint(equalToConstant: 44),
            topRow.topAnchor.constraint(equalTo: topScrim.topAnchor, constant: 6),
            topRow.leadingAnchor.constraint(equalTo: topScrim.leadingAnchor, constant: 8),
            topRow.trailingAnchor.constraint(equalTo: topScrim.trailingAnchor, constant: -8),

            bottomScrim.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bottomScrim.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomScrim.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomScrim.heightAnchor.constraint(equalToConstant: 46),
            bottomRow.bottomAnchor.constraint(equalTo: bottomScrim.bottomAnchor, constant: -8),
            bottomRow.leadingAnchor.constraint(equalTo: bottomScrim.leadingAnchor, constant: 8),
            bottomRow.trailingAnchor.constraint(equalTo: bottomScrim.trailingAnchor, constant: -8),
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
        ])

        panel.contentView = content
        window = panel
    }

    func attach(video: StreamVideoView) {
        attachedVideo = video
        video.removeFromSuperview()
        video.frame = videoHost.bounds
        video.autoresizingMask = [.width, .height]
        videoHost.addSubview(video)
        videoHost.layoutSubtreeIfNeeded()
        window?.orderFrontRegardless()
        showControls()
    }

    func detachVideo() -> StreamVideoView? {
        let v = attachedVideo
        attachedVideo = nil
        v?.removeFromSuperview()
        return v
    }

    func setAspectRatio(_ ratio: CGFloat) {
        let clamped = min(max(ratio, StreamPlaybackPolicy.minAspect), StreamPlaybackPolicy.maxAspect)
        guard abs(clamped - aspectRatio) > 0.01, let win = window else { return }
        aspectRatio = clamped
        win.contentAspectRatio = NSSize(width: clamped, height: 1)
        win.contentMinSize = NSSize(width: StreamPlaybackPolicy.minWidth,
                                    height: round(StreamPlaybackPolicy.minWidth / clamped))
        // Keep the current width and smoothly fit the height to the real video proportions.
        var frame = win.frame
        let newH = round(frame.width / clamped)
        let deltaH = newH - frame.height
        frame.size.height = newH
        frame.origin.y -= deltaH / 2
        if let visible = win.screen?.visibleFrame {
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
        }
        win.setFrame(frame, display: true, animate: false)
    }

    func update(_ state: State) {
        currentState = state
        titleLabel.stringValue = state.title
        window?.title = state.title.isEmpty ? "Stream" : state.title
        let playIcon = state.ended ? "arrow.counterclockwise" : (state.paused ? "play.fill" : "pause.fill")
        playButton.image = StreamTheme.symbol(playIcon, size: 14, weight: .semibold)
        let muteIcon = (state.muted || state.volume == 0) ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.image = StreamTheme.symbol(muteIcon, size: 13, weight: .semibold)
        if !draggingSlider {
            timeLabel.stringValue = clock(state.position)
            slider.maxValue = max(state.duration, 1)
            slider.doubleValue = min(max(state.position, 0), slider.maxValue)
        }
        if state.paused || state.ended {
            showControls(keepVisible: true)
        }
    }

    func closePanel() {
        guard !tearingDown else { return }
        tearingDown = true
        hideTimer?.invalidate()
        hideTimer = nil
        clickTimer?.invalidate()
        clickTimer = nil
        saveFrame()
        window?.delegate = nil
        window?.orderOut(nil)
        window = nil
    }

    private func saveFrame() {
        guard let frame = window?.frame, frame.width >= 200, frame.height >= 100 else { return }
        StreamDefaults.shared.set(NSStringFromRect(frame), forKey: Self.savedFrameKey)
    }

    // MARK: window delegate

    func windowDidResize(_ notification: Notification) { saveFrame() }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose?()
        return false
    }

    // MARK: controls & gestures

    private func showControls(keepVisible: Bool = false) {
        if !controlsVisible {
            controlsVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                topScrim.animator().alphaValue = 1
                bottomScrim.animator().alphaValue = 1
            }
        }
        if keepVisible || currentState.paused || currentState.ended || draggingSlider {
            hideTimer?.invalidate()
            hideTimer = nil
        } else {
            scheduleHide(delay: 2.2)
        }
    }

    private func scheduleHide(delay: TimeInterval) {
        hideTimer?.invalidate()
        guard !currentState.paused, !currentState.ended, !draggingSlider else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideControlsIfIdle() }
        }
    }

    private func hideControlsIfIdle() {
        guard !currentState.paused, !currentState.ended, !draggingSlider else { return }
        if let win = window {
            let p = win.mouseLocationOutsideOfEventStream
            if topScrim.frame.contains(p) || bottomScrim.frame.contains(p) {
                scheduleHide(delay: 1.5)
                return
            }
        }
        controlsVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            topScrim.animator().alphaValue = 0
            bottomScrim.animator().alphaValue = 0
        }
    }

    private func videoClicked(count: Int) {
        showControls()
        clickTimer?.invalidate()
        if count >= 2 {
            onReturnToTab?()
            return
        }
        clickTimer = Timer.scheduledTimer(withTimeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTogglePause?() }
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        showControls()
        switch event.keyCode {
        case 49: onTogglePause?(); return true                                     // Space
        case 123: onSeekBy?(event.modifierFlags.contains(.shift) ? -60 : -10); return true
        case 124: onSeekBy?(event.modifierFlags.contains(.shift) ? 60 : 10); return true
        case 126: onVolumeBy?(5); return true
        case 125: onVolumeBy?(-5); return true
        case 53: onReturnToTab?(); return true                                     // Esc
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "m": onToggleMute?(); return true
        case "p": onReturnToTab?(); return true
        default: return false
        }
    }

    @objc private func closeTapped() { onClose?() }
    @objc private func returnTapped() { onReturnToTab?() }
    @objc private func playTapped() { onTogglePause?() }
    @objc private func backTapped() { onSeekBy?(-10) }
    @objc private func forwardTapped() { onSeekBy?(10) }
    @objc private func muteTapped() { onToggleMute?() }

    @objc private func sliderMoved() {
        let up = NSApp.currentEvent?.type == .leftMouseUp
        draggingSlider = !up
        timeLabel.stringValue = clock(slider.doubleValue)
        if up {
            onSeek?(slider.doubleValue)
            scheduleHide(delay: 2.2)
        } else {
            showControls(keepVisible: true)
        }
    }
}

/// Floating panel that accepts keys when clicked without stealing main-window status.
final class StreamMiniPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class StreamMiniButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class StreamMiniContentView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onMouseMoved: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }
    override func mouseMoved(with event: NSEvent) { onMouseMoved?() }
    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

/// Click plays/pauses, double-click returns to the tab, drag moves the floating window.
private final class StreamMiniVideoHost: NSView {
    var onClick: ((Int) -> Void)?
    private var downLocation: NSPoint = .zero
    private var draggingWindow = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        downLocation = event.locationInWindow
        draggingWindow = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !draggingWindow else { return }
        let dx = event.locationInWindow.x - downLocation.x
        let dy = event.locationInWindow.y - downLocation.y
        if hypot(dx, dy) >= 4 {
            draggingWindow = true
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if draggingWindow {
            draggingWindow = false
            return
        }
        onClick?(event.clickCount)
    }
}

/// Subtle translucent gradient scrim so white mini-player controls stay legible over any frame.
private final class StreamMiniScrimView: NSView {
    private let gradient = CAGradientLayer()

    init(top: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        let dark = NSColor(white: 0, alpha: 0.72).cgColor
        let clear = NSColor(white: 0, alpha: 0).cgColor
        gradient.colors = top ? [dark, clear] : [clear, dark]
        gradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        layer?.addSublayer(gradient)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }
}
