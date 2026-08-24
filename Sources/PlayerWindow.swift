import Cocoa
import IOKit.pwr_mgt
import UniformTypeIdentifiers
import AVFoundation
import CoreAudio
import MediaPlayer
import SwiftUI
import Combine


// ---------------------------------------------------------------------------
// PlayerWindow – full-featured player window with glass overlay controls
// Ports ALL features from the Electron React UI:
//   • Subtitle / Audio / Anime4K Shader popup menus
//   • Speed selector, seek ±10s, prev/next
//   • Pause indicator (center flash)
//   • Video info overlay (press 'i')
//   • Top bar with title, URL input, open file
//   • Click-to-pause, double-click fullscreen, scroll-wheel volume
//   • Comprehensive keyboard shortcuts
// ---------------------------------------------------------------------------

func createLiquidGlassView(material: NSVisualEffectView.Material = .hudWindow, blendingMode: NSVisualEffectView.BlendingMode = .withinWindow) -> NSView {
    if #available(macOS 14.0, *) {
        let vev = NSVisualEffectView()
        vev.material = material
        vev.blendingMode = blendingMode
        vev.state = .active
        return vev
    } else {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        return view
    }
}

class PlayerWindow: NSWindowController, NSWindowDelegate, MPVControllerDelegate, NSTextFieldDelegate {

    let mpv = MPVController()
    let videoView: VideoView
    var filePath: String?
    var currentMediaSource: String?
    private var currentMediaIsURL = false

    // ── Bottom controls bar ──
    private let controlsContainer = createLiquidGlassView()

    // Timeline row
    private let timelineSlider = GlassSlider()
    private let currentTimeLabel = NSTextField(labelWithString: "0:00")
    private let remainingTimeLabel = NSTextField(labelWithString: "-0:00")

    // Left group: track selectors
    private let subtitleButton = NSButton()
    private let audioButton = NSButton()
    private let shaderButton = NSButton()
    private let metalButton = NSButton()
    private let skipChapterButton = NSButton()

    // Chapters
    private var currentChapters: [ChapterInfo] = []
    private var currentChapterIndex: Int = -1

    // Center group: transport
    private let seekBackButton = NSButton()
    private let prevButton = NSButton()
    private let playPauseButton = NSButton()
    private let nextButton = NSButton()
    private let seekForwardButton = NSButton()

    // Right group: volume, speed, fullscreen
    private let volumeButton = NSButton()
    private let volumeSlider = GlassSlider()
    private let speedButton = NSButton()
    private let aspectButton = NSButton()
    private let fullscreenButton = NSButton()

    // ── Top bar ──
    private let topBar = createLiquidGlassView()
    private let titleLabel = NSTextField(labelWithString: "Glass Player")
    private let urlButton = NSButton()
    private let openFileButton = NSButton()
    private let urlTextField = NSTextField()
    private var urlInputVisible = false

    // ── Gradients ──
    private let topGradient = CAGradientLayer()
    private let bottomGradient = CAGradientLayer()

    // ── Pause indicator ──
    private var pauseIndicatorView: NSView?

    // ── Video info overlay ──
    private var videoInfoView: NSView?
    private var showingVideoInfo = false

    // ── MetalFX Live Telemetry HUD ──
    private var isShowingTelemetryHUD = false
    private var telemetryHUDView: NSView?
    private var telemetryHUDTimer: Timer?

    // ── State ──
    private var isPaused = true
    private var wasPausedByFocusLoss = false  // set by pause-on-focus-loss
    // ponytail: set when WE paused mpv on minimize/app-background so we can resume
    // without clobbering a user-initiated pause. Separate from wasPausedByFocusLoss
    // (focus loss is a setting; visibility-pause is unconditional power saving).
    private var wasPausedByVisibility = false
    private var duration: Double = 0
    private var currentTime: Double = 0
    private var currentVolume: Double = 100
    private var currentSpeed: Double = 1.0
    private var isMuted = false
    private var isSeeking = false
    private var hideTimer: Timer?
    private var resizeDebounceTimer: Timer?
    private var resizeWorkDebounceTimer: Timer?
    private var controlsVisible = true
    private var videoWidth: Int64 = 0
    private var videoHeight: Int64 = 0
    private var displayWidth: Int64 = 0   // video-out-params/dw (accounts for aspect override + PAR)
    private var displayHeight: Int64 = 0  // video-out-params/dh
    private var isFirstPause = true  // skip pause indicator on first load
    private var fileLoaded = false   // true between MPV_EVENT_FILE_LOADED and next START_FILE
    // ponytail: honors a pause the user hits while a file is still loading —
    // mpvFileLoaded used to force pause=no, wiping user intent the instant load finished.
    private var userPausedDuringLoad = false
    private var currentTracks: [TrackInfo] = []
    private var lastSeekTime: CFTimeInterval = 0
    private var keyMonitor: Any?
    private var lastDisplayedSecond: Int = -1  // coalesce time-pos updates
    private var lastSliderPush: CFTimeInterval = 0  // throttle timelineSlider writes
    private var singleClickWorkItem: DispatchWorkItem?
    private var cursorHidden = false

    // ── Display sleep prevention ──
    private var sleepAssertionID: IOPMAssertionID = 0
    private var isSleepPrevented = false

    // ── Hover bars (brightness left, volume right) ──
    private var brightnessHoverBar: NSView?
    private var volumeHoverBar: NSView?
    private var brightnessSliderV: GlassSlider?
    private var volumeSliderV: GlassSlider?
    private var brightnessHoverVisible = false
    private var volumeHoverVisible = false
    private var leftTrackingArea: NSTrackingArea?
    private var rightTrackingArea: NSTrackingArea?
    private var currentBrightness: Double = 50   // 0-100 scale
    private var isBuiltInDisplay = true

    // ── Aspect ratio ──
    private var currentAspect: String = "auto"

    // ── Format badges (Apple TV / Infuse style) ──
    private let badgeStack = NSStackView()
    private var currentBadges: FormatBadges? = nil

    // ── Timeline preview thumbnail ──
    private var previewContainer: NSView?
    private var previewImageView: NSImageView?
    private var previewTimeLabel: NSTextField?
    private var lastThumbnailTime: Double = -1
    private var thumbnailCache: [Int: NSImage] = [:]   // keyed by millisecond
    private var thumbnailTimes: [Int: Double] = [:]    // exact time per cache key
    private var thumbnailAccessOrder: [Int] = []       // LRU access order
    private var lastConfirmedThumbnailTime: Double = -1 // time matching the shown thumbnail
    private var pendingThumbnailTime: Double = -1
    private var isGeneratingThumbnail = false
    private var thumbnailMPV: ThumbnailMPV?
    private var isHoveringTimeline = false
    private let thumbnailCacheLimit: Int

    // ── Stall watchdog ──
    private var idleWatchdog: Timer?
    private var lastTimePosReceived: CFTimeInterval = 0
    // ponytail: consecutive stall count — after 3, stop nudging and surface an
    // error instead of looping seek-0 forever on a genuinely dead stream.
    private var consecutiveStalls = 0
    private var seekTimeoutTimer: Timer?
    private var isSeekInProgress = false
    private var seekCommandPending = false
    private var queuedSeekTarget: Double = -1

    // ── System brightness/volume sync ──
    private var systemSyncTimer: Timer?

    // ── Cached SF Symbol images (avoid repeated allocation) ──
    private static let symbolConfig14 = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
    private static let symbolConfig18 = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
    private let cachedPlayImage  = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig18)
    private let cachedPauseImage = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig18)
    private let cachedSpeakerMuted  = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig14)
    private let cachedSpeakerLow    = NSImage(systemSymbolName: "speaker.wave.1.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig14)
    private let cachedSpeakerNormal = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig14)
    private let cachedFSEnter = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig14)
    private let cachedFSExit  = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig14)

    // MARK: - Init

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable,
                        .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        window.minSize = NSSize(width: 480, height: 270)
        window.title = "Glass Player"
        window.center()
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)  // always dark over video

        // Memory-floor-aware cache limit (Phase 1B: UMA Efficiency)
        thumbnailCacheLimit = UniversalSharedMetalBufferFactory.shared.recommendedThumbnailCacheLimit

        // IINA pattern: .managed makes macOS place new windows on a regular
        // desktop Space (never on a fullscreen Space).  .fullScreenPrimary
        // allows the window to enter native fullscreen later.
        window.collectionBehavior = [.managed, .fullScreenPrimary]

        // Create video view
        videoView = VideoView(frame: window.contentView!.bounds)

        super.init(window: window)
        window.windowController = self
        window.delegate = self

        // Add video view
        window.contentView!.addSubview(videoView)
        videoView.frame = window.contentView!.bounds
        videoView.autoresizingMask = [.width, .height]

        // Drag & drop
        window.contentView!.registerForDraggedTypes([.fileURL])

        // Setup UI
        setupGradients()
        setupTopBar()
        setupControls()
        setupMouseTracking()
        setupClickHandlers()
        applyKeepOnTop()  // honor "Keep window on top" setting at launch

        // Initialize mpv
        mpv.delegate = self
        mpv.initialize()

        if mpv.shadersAvailable {
            shaderButton.isHidden = false
        }

        // Connect rendering
        videoView.videoLayer.initMPVRendering(mpv)

        // Detect built-in display via IOKit backlight service
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                IOServiceMatching("AppleBacklightDisplay"))
        isBuiltInDisplay = service != 0
        if service != 0 { IOObjectRelease(service) }

        // Setup hover bars
        setupHoverBars()

        // Register for macOS Now Playing (Control Center media controls)
        setupNowPlaying()

        // Register for window occlusion & minimization notifications for energy throttling
        NotificationCenter.default.addObserver(self, selector: #selector(windowOcclusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowMinimized), name: NSWindow.didMiniaturizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDeminiaturized), name: NSWindow.didDeminiaturizeNotification, object: window)

        // Recompute HDR/EDR gating when the display configuration changes
        // (external display connect/disconnect, XDR brightness mode, window
        // dragged to a different screen) — screen.maximumPotentialEDR can change.
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged), name: NSWindow.didChangeScreenNotification, object: window)

        // Register for memory pressure → evict thumbnail cache (Phase 1B)
        UMAMemoryPressureMonitor.shared.onPressure { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.thumbnailCache.removeAll(keepingCapacity: false)
                self.thumbnailAccessOrder.removeAll()
                self.thumbnailMPV?.shutdown()
                self.thumbnailMPV = nil
                NSLog("[PlayerWindow] Thumbnail cache and ThumbnailMPV evicted due to memory pressure")
            }
        }

        // Global key event monitor for reliable keyboard shortcuts
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self,
                  event.window == self.window else { return event }
            if self.handleKeyEvent(event) { return nil }
            return event
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    // MARK: - Thumbnail Policy

    /// Determines if a separate background headless mpv instance should spawn for timeline thumbnails.
    /// Returns false for network/URL sources to prevent concurrent stream cannibalization and cloud 429 rate-limiting.
    static func shouldSpawnBackgroundThumbnailMPV(isURL: Bool) -> Bool {
        return !isURL
    }

    // MARK: - File Loading

    func loadFile(_ path: String) {
        mpv.writeWatchLaterConfig()
        filePath = path
        currentMediaSource = path
        currentMediaIsURL = false
        mpv.configureNetworkDemuxer(isURL: false)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        mpv.loadFile(path)
        let filename = (path as NSString).lastPathComponent
        window?.title = filename
        titleLabel.stringValue = filename
        setupThumbnailGenerator()
        applyDefaultSpeed()
    }

    func loadUrl(_ url: String) {
        mpv.writeWatchLaterConfig()
        let cleaned = MPVController.normalizeInputURL(url)
        filePath = nil
        currentMediaSource = cleaned
        currentMediaIsURL = true
        mpv.configureNetworkDemuxer(isURL: true)
        thumbnailCache.removeAll()
        thumbnailAccessOrder.removeAll()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        mpv.loadUrl(cleaned)
        let decodedName = (cleaned as NSString).lastPathComponent.removingPercentEncoding ?? cleaned
        window?.title = decodedName
        titleLabel.stringValue = decodedName
        setupThumbnailGenerator()
        applyDefaultSpeed()
    }

    /// Apply the "Default Speed" setting on file load (default: 1x).
    /// Maps the preset label to its Double value via the speed preset tables.
    func applyDefaultSpeed() {
        let labels = ["0.25x", "0.5x", "0.75x", "1x", "1.25x", "1.5x", "2x", "3x", "4x"]
        let values: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]
        let label = UserDefaults.standard.string(forKey: "defaultSpeed") ?? "1x"
        guard let idx = labels.firstIndex(of: label), idx < values.count else { return }
        let s = values[idx]
        mpv.setSpeed(s)
        currentSpeed = s
        updateSpeedButton()
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Top Bar
    // ═══════════════════════════════════════════════════════════════════

    private func setupTopBar() {
        guard let contentView = window?.contentView else { return }

        topBar.wantsLayer = true
        topBar.layer?.cornerRadius = 0
        topBar.layer?.masksToBounds = true
        topBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(topBar)

        // Title label
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.backgroundColor = .clear
        titleLabel.isBezeled = false
        titleLabel.isEditable = false
        titleLabel.alignment = .left
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(titleLabel)

        // URL text field (hidden by default)
        urlTextField.placeholderString = "Paste URL (YouTube, HTTP, etc.)"
        urlTextField.font = .systemFont(ofSize: 12)
        urlTextField.textColor = .white
        urlTextField.backgroundColor = NSColor.white.withAlphaComponent(0.08)
        urlTextField.isBezeled = true
        urlTextField.bezelStyle = .roundedBezel
        urlTextField.focusRingType = .none
        urlTextField.isHidden = true
        urlTextField.target = self
        urlTextField.action = #selector(urlSubmitted)
        urlTextField.delegate = self
        urlTextField.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(urlTextField)

        // URL button
        configureIconButton(urlButton, symbolName: "link", size: 13)
        urlButton.target = self
        urlButton.action = #selector(toggleUrlInput)
        urlButton.alphaValue = 0.6
        urlButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(urlButton)

        // Open file button
        configureIconButton(openFileButton, symbolName: "folder", size: 13)
        openFileButton.target = self
        openFileButton.action = #selector(openFileAction)
        openFileButton.alphaValue = 0.6
        openFileButton.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(openFileButton)

        // Format badge stack (Dolby Vision • HDR • Atmos • 5.1 • 4K)
        badgeStack.orientation = .horizontal
        badgeStack.spacing = 5
        badgeStack.alignment = .centerY
        badgeStack.distribution = .fill
        badgeStack.translatesAutoresizingMaskIntoConstraints = false
        badgeStack.setHuggingPriority(.required, for: .horizontal)
        topBar.addSubview(badgeStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 38),

            // Title (right after traffic light buttons)
            titleLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 78),
            titleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeStack.leadingAnchor, constant: -8),

            // Format badge stack (between title and URL button)
            badgeStack.trailingAnchor.constraint(equalTo: urlButton.leadingAnchor, constant: -8),
            badgeStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            badgeStack.heightAnchor.constraint(equalToConstant: 20),

            // URL text field (overlaps title area when visible)
            urlTextField.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 78),
            urlTextField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            urlTextField.trailingAnchor.constraint(equalTo: urlButton.leadingAnchor, constant: -6),
            urlTextField.heightAnchor.constraint(equalToConstant: 24),

            // URL button
            urlButton.trailingAnchor.constraint(equalTo: openFileButton.leadingAnchor, constant: -2),
            urlButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            urlButton.widthAnchor.constraint(equalToConstant: 28),
            urlButton.heightAnchor.constraint(equalToConstant: 28),

            // Open file button
            openFileButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -8),
            openFileButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            openFileButton.widthAnchor.constraint(equalToConstant: 28),
            openFileButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    @objc private func toggleUrlInput() {
        urlInputVisible.toggle()
        urlTextField.isHidden = !urlInputVisible
        titleLabel.isHidden = urlInputVisible
        if urlInputVisible {
            window?.makeFirstResponder(urlTextField)
            urlButton.alphaValue = 1.0
        } else {
            urlTextField.stringValue = ""
            urlButton.alphaValue = 0.6
            window?.makeFirstResponder(nil)
        }
    }

    /// Dismiss URL input when it loses focus
    func controlTextDidEndEditing(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === urlTextField {
            // Auto-dismiss if user tabs/clicks away without submitting
            if urlInputVisible {
                urlInputVisible = false
                urlTextField.isHidden = true
                urlTextField.stringValue = ""
                titleLabel.isHidden = false
                urlButton.alphaValue = 0.6
            }
        }
    }

    @objc private func urlSubmitted() {
        let url = urlTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.isEmpty {
            if let appDelegate = NSApp.delegate as? AppDelegate {
                appDelegate.openURL(url)
            } else {
                loadUrl(url)
            }
        }
        urlInputVisible = false
        urlTextField.isHidden = true
        urlTextField.stringValue = ""
        titleLabel.isHidden = false
        urlButton.alphaValue = 0.6
    }

    @objc private func openFileAction() {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showOpenPanel()
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Gradients
    // ═══════════════════════════════════════════════════════════════════

    private func setupGradients() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true

        topGradient.colors = [
            NSColor.black.withAlphaComponent(0.6).cgColor,
            NSColor.clear.cgColor
        ]
        topGradient.locations = [0.0, 1.0]
        topGradient.frame = CGRect(x: 0, y: contentView.bounds.height - 80,
                                   width: contentView.bounds.width, height: 80)
        topGradient.autoresizingMask = [.layerWidthSizable, .layerMinYMargin]
        contentView.layer!.addSublayer(topGradient)

        bottomGradient.colors = [
            NSColor.clear.cgColor,
            NSColor.black.withAlphaComponent(0.6).cgColor
        ]
        bottomGradient.locations = [0.0, 1.0]
        bottomGradient.frame = CGRect(x: 0, y: 0,
                                      width: contentView.bounds.width, height: 120)
        bottomGradient.autoresizingMask = [.layerWidthSizable, .layerMaxYMargin]
        contentView.layer!.addSublayer(bottomGradient)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Controls Setup
    // ═══════════════════════════════════════════════════════════════════

    private func setupControls() {
        guard let contentView = window?.contentView else { return }

        // Glass container for bottom controls
        controlsContainer.wantsLayer = true
        controlsContainer.layer?.cornerRadius = 12
        controlsContainer.layer?.masksToBounds = true
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(controlsContainer)

        // ── Timeline row ──
        configureTimeLabel(currentTimeLabel)
        controlsContainer.addSubview(currentTimeLabel)

        timelineSlider.minValue = 0
        timelineSlider.maxValue = 100
        timelineSlider.doubleValue = 0
        timelineSlider.translatesAutoresizingMaskIntoConstraints = false
        // During drag: fast scrub seek + show preview
        timelineSlider.onValueChanged = { [weak self] value in
            guard let self = self else { return }
            guard self.duration > 0 else { return }
            let position = value / 100.0
            let time = position * self.duration
            self.currentTimeLabel.stringValue = self.formatTimePrecise(time)
            self.remainingTimeLabel.stringValue = "-" + self.formatTimePrecise(self.duration - time)
            self.isSeeking = true
            self.startSeekTimeoutTimer()
            self.showTimelinePreview(atPosition: position, time: time)
            let now = CACurrentMediaTime()
            if now - self.lastSeekTime > 0.025 {
                self.lastSeekTime = now
                if self.isSeekInProgress {
                    self.queuedSeekTarget = time
                    self.seekCommandPending = true
                } else {
                    self.isSeekInProgress = true
                    self.startSeekTimeoutTimer()
                    self.mpv.seekKeyframe(to: time)
                }
            }
        }
        // On release: final exact seek (use exact thumbnail time if available)
        timelineSlider.onDragEnded = { [weak self] value in
            guard let self = self else { return }
            self.hideTimelinePreview()
            self.isHoveringTimeline = false
            let seekTarget = (self.lastConfirmedThumbnailTime >= 0)
                ? self.lastConfirmedThumbnailTime
                : (value / 100.0) * self.duration
            if self.isSeekInProgress {
                self.queuedSeekTarget = seekTarget
                self.seekCommandPending = true
            } else {
                self.isSeekInProgress = true
                self.startSeekTimeoutTimer()
                self.mpv.seek(to: seekTarget)
            }
            self.lastConfirmedThumbnailTime = -1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                if let self = self, !self.isSeekInProgress {
                    self.isSeeking = false
                    self.lastDisplayedSecond = -1
                }
            }
        }
        controlsContainer.addSubview(timelineSlider)

        configureTimeLabel(remainingTimeLabel)
        controlsContainer.addSubview(remainingTimeLabel)

        // ── Left group: Track & processing selectors ──
        let leftControlsStack = NSStackView()
        leftControlsStack.orientation = .horizontal
        leftControlsStack.spacing = 3
        leftControlsStack.alignment = .centerY
        leftControlsStack.distribution = .fill
        leftControlsStack.translatesAutoresizingMaskIntoConstraints = false

        configureIconButton(subtitleButton, symbolName: "captions.bubble", size: 15)
        subtitleButton.target = self
        subtitleButton.action = #selector(showSubtitleMenu(_:))
        subtitleButton.toolTip = "Subtitles (S)"
        leftControlsStack.addArrangedSubview(subtitleButton)

        configureIconButton(audioButton, symbolName: "waveform", size: 15)
        audioButton.target = self
        audioButton.action = #selector(showAudioMenu(_:))
        audioButton.toolTip = "Audio Track (A)"
        leftControlsStack.addArrangedSubview(audioButton)

        configureIconButton(shaderButton, symbolName: "sparkles", size: 15)
        shaderButton.target = self
        shaderButton.action = #selector(showShaderMenu(_:))
        shaderButton.toolTip = "Anime4K Shaders"
        shaderButton.isHidden = !mpv.shadersAvailable
        leftControlsStack.addArrangedSubview(shaderButton)

        configureIconButton(metalButton, symbolName: "m.square.fill", size: 15)
        metalButton.target = self
        metalButton.action = #selector(showMetalMenu(_:))
        metalButton.toolTip = "Metal 4 & Neural Acceleration"
        leftControlsStack.addArrangedSubview(metalButton)

        configureIconButton(skipChapterButton, symbolName: "forward.frame.fill", size: 15)
        skipChapterButton.target = self
        skipChapterButton.action = #selector(skipChapterAction)
        skipChapterButton.toolTip = "Next Chapter (Shift+N)"
        skipChapterButton.isHidden = true
        leftControlsStack.addArrangedSubview(skipChapterButton)

        controlsContainer.addSubview(leftControlsStack)

        // ── Center group: Transport ──
        configureIconButton(seekBackButton, symbolName: "gobackward.5", size: 16)
        seekBackButton.target = self
        seekBackButton.action = #selector(seekBackAction)
        seekBackButton.toolTip = "Rewind 5s"
        seekBackButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(seekBackButton)

        configureIconButton(prevButton, symbolName: "backward.end.fill", size: 14)
        prevButton.target = self
        prevButton.action = #selector(prevAction)
        prevButton.toolTip = "Previous"
        prevButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(prevButton)

        // Play/Pause – larger, circular
        playPauseButton.bezelStyle = .regularSquare
        playPauseButton.isBordered = false
        playPauseButton.imagePosition = .imageOnly
        playPauseButton.focusRingType = .none
        playPauseButton.wantsLayer = true
        if let layer = playPauseButton.layer {
            layer.masksToBounds = true
            layer.cornerRadius = 20
            layer.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        }
        if let img = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
            playPauseButton.image = img.withSymbolConfiguration(config)
        }
        playPauseButton.contentTintColor = .white
        playPauseButton.target = self
        playPauseButton.action = #selector(playPauseAction)
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(playPauseButton)

        configureIconButton(nextButton, symbolName: "forward.end.fill", size: 14)
        nextButton.target = self
        nextButton.action = #selector(nextAction)
        nextButton.toolTip = "Next"
        nextButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(nextButton)

        configureIconButton(seekForwardButton, symbolName: "goforward.5", size: 16)
        seekForwardButton.target = self
        seekForwardButton.action = #selector(seekForwardAction)
        seekForwardButton.toolTip = "Forward 5s"
        seekForwardButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(seekForwardButton)

        // ── Right group: Volume, speed, fullscreen ──
        configureIconButton(volumeButton, symbolName: "speaker.wave.2.fill", size: 14)
        volumeButton.target = self
        volumeButton.action = #selector(toggleMuteAction)
        volumeButton.toolTip = "Mute (M)"
        volumeButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(volumeButton)

        volumeSlider.minValue = 0
        volumeSlider.maxValue = 200
        volumeSlider.doubleValue = 100
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.onValueChanged = { [weak self] value in
            guard let self = self else { return }
            self.currentVolume = value
            self.mpv.setVolume(value)
            self.updateVolumeIcon()
        }
        controlsContainer.addSubview(volumeSlider)

        // Speed button (text)
        speedButton.bezelStyle = .inline
        speedButton.isBordered = false
        speedButton.title = "1x"
        speedButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
        speedButton.contentTintColor = .white
        speedButton.target = self
        speedButton.action = #selector(showSpeedMenu(_:))
        speedButton.toolTip = "Playback Speed"
        speedButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(speedButton)

        // Aspect ratio button
        configureIconButton(aspectButton, symbolName: "aspectratio", size: 14)
        aspectButton.target = self
        aspectButton.action = #selector(showAspectMenu(_:))
        aspectButton.toolTip = "Aspect Ratio"
        aspectButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(aspectButton)

        configureIconButton(fullscreenButton, symbolName: "arrow.up.left.and.arrow.down.right", size: 14)
        fullscreenButton.target = self
        fullscreenButton.action = #selector(toggleFullscreenAction)
        fullscreenButton.toolTip = "Fullscreen (F)"
        fullscreenButton.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(fullscreenButton)

        // ── Layout ──
        NSLayoutConstraint.activate([
            // Controls container
            controlsContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            controlsContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            controlsContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),
            controlsContainer.heightAnchor.constraint(equalToConstant: 90),

            // ── Timeline row (top of controls) ──
            currentTimeLabel.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor, constant: 14),
            currentTimeLabel.topAnchor.constraint(equalTo: controlsContainer.topAnchor, constant: 8),
            currentTimeLabel.widthAnchor.constraint(equalToConstant: 72),

            timelineSlider.leadingAnchor.constraint(equalTo: currentTimeLabel.trailingAnchor, constant: 4),
            timelineSlider.centerYAnchor.constraint(equalTo: currentTimeLabel.centerYAnchor),
            timelineSlider.heightAnchor.constraint(equalToConstant: 24),

            remainingTimeLabel.leadingAnchor.constraint(equalTo: timelineSlider.trailingAnchor, constant: 4),
            remainingTimeLabel.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor, constant: -14),
            remainingTimeLabel.centerYAnchor.constraint(equalTo: currentTimeLabel.centerYAnchor),
            remainingTimeLabel.widthAnchor.constraint(equalToConstant: 60),

            // ── Controls row (bottom of controls) ──
            // Left group
            leftControlsStack.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor, constant: 10),
            leftControlsStack.bottomAnchor.constraint(equalTo: controlsContainer.bottomAnchor, constant: -10),
            leftControlsStack.heightAnchor.constraint(equalToConstant: 30),

            subtitleButton.widthAnchor.constraint(equalToConstant: 30),
            subtitleButton.heightAnchor.constraint(equalToConstant: 30),
            audioButton.widthAnchor.constraint(equalToConstant: 30),
            audioButton.heightAnchor.constraint(equalToConstant: 30),
            shaderButton.widthAnchor.constraint(equalToConstant: 30),
            shaderButton.heightAnchor.constraint(equalToConstant: 30),
            metalButton.widthAnchor.constraint(equalToConstant: 30),
            metalButton.heightAnchor.constraint(equalToConstant: 30),

            // Center group (anchored to center of container)
            playPauseButton.centerXAnchor.constraint(equalTo: controlsContainer.centerXAnchor),
            playPauseButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            playPauseButton.widthAnchor.constraint(equalToConstant: 40),
            playPauseButton.heightAnchor.constraint(equalToConstant: 40),

            seekBackButton.trailingAnchor.constraint(equalTo: prevButton.leadingAnchor, constant: -4),
            seekBackButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            seekBackButton.widthAnchor.constraint(equalToConstant: 30),
            seekBackButton.heightAnchor.constraint(equalToConstant: 30),

            prevButton.trailingAnchor.constraint(equalTo: playPauseButton.leadingAnchor, constant: -6),
            prevButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            prevButton.widthAnchor.constraint(equalToConstant: 28),
            prevButton.heightAnchor.constraint(equalToConstant: 30),

            nextButton.leadingAnchor.constraint(equalTo: playPauseButton.trailingAnchor, constant: 6),
            nextButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            nextButton.widthAnchor.constraint(equalToConstant: 28),
            nextButton.heightAnchor.constraint(equalToConstant: 30),

            seekForwardButton.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 4),
            seekForwardButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            seekForwardButton.widthAnchor.constraint(equalToConstant: 30),
            seekForwardButton.heightAnchor.constraint(equalToConstant: 30),

            // Right group
            fullscreenButton.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor, constant: -10),
            fullscreenButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            fullscreenButton.widthAnchor.constraint(equalToConstant: 28),
            fullscreenButton.heightAnchor.constraint(equalToConstant: 30),

            aspectButton.trailingAnchor.constraint(equalTo: fullscreenButton.leadingAnchor, constant: -2),
            aspectButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            aspectButton.widthAnchor.constraint(equalToConstant: 28),
            aspectButton.heightAnchor.constraint(equalToConstant: 30),

            speedButton.trailingAnchor.constraint(equalTo: aspectButton.leadingAnchor, constant: -4),
            speedButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            speedButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            speedButton.heightAnchor.constraint(equalToConstant: 30),

            volumeSlider.trailingAnchor.constraint(equalTo: speedButton.leadingAnchor, constant: -8),
            volumeSlider.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            volumeSlider.widthAnchor.constraint(equalToConstant: 70),
            volumeSlider.heightAnchor.constraint(equalToConstant: 24),

            volumeButton.trailingAnchor.constraint(equalTo: volumeSlider.leadingAnchor, constant: -4),
            volumeButton.centerYAnchor.constraint(equalTo: subtitleButton.centerYAnchor),
            volumeButton.widthAnchor.constraint(equalToConstant: 28),
            volumeButton.heightAnchor.constraint(equalToConstant: 30),
        ])

        // Start auto-hide timer
        resetHideTimer()
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Click & Scroll Handlers
    // ═══════════════════════════════════════════════════════════════════

    private func setupClickHandlers() {
        let clickGesture = NSClickGestureRecognizer(target: self, action: #selector(videoClicked(_:)))
        clickGesture.numberOfClicksRequired = 1
        videoView.addGestureRecognizer(clickGesture)

        let doubleClickGesture = NSClickGestureRecognizer(target: self, action: #selector(videoDoubleClicked(_:)))
        doubleClickGesture.numberOfClicksRequired = 2
        videoView.addGestureRecognizer(doubleClickGesture)
    }

    @objc private func videoClicked(_ gesture: NSClickGestureRecognizer) {
        let location = gesture.location(in: window?.contentView)
        if controlsContainer.frame.contains(location) { return }
        if topBar.frame.contains(location) { return }
        // Delay single click to distinguish from double-click
        singleClickWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.controlsVisible {
                // Force-hide controls (bypass isPaused guard)
                self.controlsVisible = false
                self.hideTimer?.invalidate()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.3
                    self.controlsContainer.animator().alphaValue = 0.0
                    self.topBar.animator().alphaValue = 0.0
                }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.3)
                self.topGradient.opacity = 0.0
                self.bottomGradient.opacity = 0.0
                // ponytail: hide overlays after fade so compositor can skip
                // alpha-0 layers and direct-scanout the Metal framebuffer.
                CATransaction.setCompletionBlock { [weak self] in
                    self?.setOverlayHidden(true)
                }
                CATransaction.commit()
                // Hide traffic light buttons with controls
                self.setTrafficLightsHidden(true)
                // Only hide cursor if mouse is inside this window
                if !self.cursorHidden, self.mouseIsInsideWindow() {
                    NSCursor.hide()
                    self.cursorHidden = true
                }
            } else {
                self.showControls()
                self.resetHideTimer()
            }
        }
        singleClickWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    @objc private func videoDoubleClicked(_ gesture: NSClickGestureRecognizer) {
        let location = gesture.location(in: window?.contentView)
        if controlsContainer.frame.contains(location) { return }
        if topBar.frame.contains(location) { return }
        // Cancel pending single-click (prevent pause on double-click)
        singleClickWorkItem?.cancel()
        singleClickWorkItem = nil
        window?.toggleFullScreen(nil)
    }

    // Scroll wheel → volume (smooth trackpad + discrete mouse wheel)
    override func scrollWheel(with event: NSEvent) {
        let delta: Double
        if event.hasPreciseScrollingDeltas {
            // Trackpad: smooth, proportional
            delta = event.scrollingDeltaY * 0.5
        } else {
            // Mouse wheel: fixed steps
            delta = event.scrollingDeltaY > 0 ? 5.0 : -5.0
        }
        guard abs(delta) > 0.01 else { return }
        let newVol = min(200, max(0, currentVolume + delta))
        mpv.setVolume(newVol)
        currentVolume = newVol
        volumeSlider.doubleValue = newVol
        updateVolumeIcon()
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Popup Menus
    // ═══════════════════════════════════════════════════════════════════

    /// Shared track-menu builder. Subtitles pass offAction; audio passes nil.
    private func buildTrackMenu(
        trackType: String,
        offAction: Selector?,
        setAction: Selector,
        emptyLabel: String,
        addExtAction: Selector
    ) -> NSMenu {
        let menu = NSMenu()
        let tracks = currentTracks.filter { $0.type == trackType }

        // "Off" option for subtitles only
        if let off = offAction {
            let offItem = NSMenuItem(title: "Off", action: off, keyEquivalent: "")
            offItem.target = self
            let selected = tracks.first(where: { $0.selected })
            if selected == nil { offItem.state = .on }
            menu.addItem(offItem)
            menu.addItem(.separator())
        }

        for track in tracks {
            let item = NSMenuItem(title: track.label, action: setAction, keyEquivalent: "")
            item.target = self
            item.tag = track.id
            item.state = track.selected ? .on : .off
            menu.addItem(item)
        }

        if tracks.isEmpty {
            let item = NSMenuItem(title: emptyLabel, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let addExtItem = NSMenuItem(title: addExtAction == #selector(addExternalSubtitle)
                                    ? "Add External Subtitle..." : "Add External Audio...",
                                    action: addExtAction, keyEquivalent: "")
        addExtItem.target = self
        menu.addItem(addExtItem)

        return menu
    }

    @objc private func showSubtitleMenu(_ sender: NSButton) {
        let menu = buildTrackMenu(
            trackType: "sub",
            offAction: #selector(setSubTrackOff),
            setAction: #selector(setSubTrackAction(_:)),
            emptyLabel: "No subtitles available",
            addExtAction: #selector(addExternalSubtitle)
        )
        showMenu(menu, from: sender)
    }

    @objc private func showAudioMenu(_ sender: NSButton) {
        let menu = buildTrackMenu(
            trackType: "audio",
            offAction: nil,
            setAction: #selector(setAudioTrackAction(_:)),
            emptyLabel: "No audio tracks available",
            addExtAction: #selector(addExternalAudio)
        )
        showMenu(menu, from: sender)
    }

    // MARK: - External Track Loading

    @objc func addExternalSubtitle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Add External Subtitle"
        panel.message = "Choose a subtitle file"
        if #available(macOS 12.0, *) {
            var types: [UTType] = []
            for ext in ["srt", "ass", "ssa", "sub", "vtt", "idx", "sup", "lrc"] {
                if let t = UTType(filenameExtension: ext) { types.append(t) }
            }
            panel.allowedContentTypes = types
        }
        if panel.runModal() == .OK, let url = panel.url {
            mpv.addExternalSubtitle(url.path)
        }
    }

    @objc func addExternalAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Add External Audio"
        panel.message = "Choose an audio file"
        if #available(macOS 12.0, *) {
            var types: [UTType] = [.audio, .mp3, .wav, .aiff]
            for ext in ["flac", "m4a", "ogg", "opus", "aac", "wma"] {
                if let t = UTType(filenameExtension: ext) { types.append(t) }
            }
            panel.allowedContentTypes = types
        }
        if panel.runModal() == .OK, let url = panel.url {
            mpv.addExternalAudio(url.path)
        }
    }

    @objc private func showShaderMenu(_ sender: NSButton) {
        let menu = NSMenu()

        // "Off" option
        let offItem = NSMenuItem(title: "Off", action: #selector(clearShadersAction), keyEquivalent: "")
        offItem.target = self
        if mpv.currentShaderPreset == nil { offItem.state = .on }
        menu.addItem(offItem)

        menu.addItem(.separator())

        // HQ presets
        let hqHeader = NSMenuItem(title: "── Anime4K (HQ) ──", action: nil, keyEquivalent: "")
        hqHeader.isEnabled = false
        menu.addItem(hqHeader)

        for preset in ["Mode A (HQ)", "Mode B (HQ)", "Mode C (HQ)",
                       "Mode A+A (HQ)", "Mode B+B (HQ)", "Mode C+A (HQ)"] {
            let item = NSMenuItem(title: preset, action: #selector(applyShaderAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset
            item.state = mpv.currentShaderPreset == preset ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // Fast presets
        let fastHeader = NSMenuItem(title: "── Anime4K (Fast) ──", action: nil, keyEquivalent: "")
        fastHeader.isEnabled = false
        menu.addItem(fastHeader)

        for preset in ["Mode A (Fast)", "Mode B (Fast)", "Mode C (Fast)",
                       "Mode A+A (Fast)", "Mode B+B (Fast)", "Mode C+A (Fast)"] {
            let item = NSMenuItem(title: preset, action: #selector(applyShaderAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset
            item.state = mpv.currentShaderPreset == preset ? .on : .off
            menu.addItem(item)
        }

        showMenu(menu, from: sender)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Metal 4 & MetalFX Menu & Telemetry HUD
    // ═══════════════════════════════════════════════════════════════════

    @objc private func showMetalMenu(_ sender: NSButton) {
        let menu = NSMenu()

        let currentSuperRes = UserDefaults.standard.string(forKey: "metalFXSuperResolution") ?? "auto"
        let currentSM = UserDefaults.standard.string(forKey: "smoothMotion")
            ?? UserDefaults.standard.string(forKey: "metalFXFrameInterpolation")
            ?? "match_display"
        let currentMI = UserDefaults.standard.string(forKey: "motionInterpolation") ?? "off"
        let currentAI = UserDefaults.standard.string(forKey: "aiDenoise") ?? "off"

        // Header: Metal 4 & AI Processing
        let m4Header = NSMenuItem(title: "── Metal 4 & AI Acceleration ──", action: nil, keyEquivalent: "")
        m4Header.isEnabled = false
        menu.addItem(m4Header)

        // Submenu 1: Super-Resolution (Upscaling)
        let srItem = NSMenuItem(title: "MetalFX Super-Resolution", action: nil, keyEquivalent: "")
        let srSubmenu = NSMenu()
        srSubmenu.appearance = NSAppearance(named: .darkAqua)

        let srOptions: [(String, String)] = [
            ("auto", "Auto (MetalFX on Upscale)"),
            ("metalfx_spatial", "MetalFX Spatial (GPU / Neural)"),
            ("metalfx_temporal", "MetalFX Temporal"),
            ("off", "Off (Standard Linear)")
        ]
        for (key, title) in srOptions {
            let item = NSMenuItem(title: title, action: #selector(setMetalFXSuperResAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = currentSuperRes == key ? .on : .off
            srSubmenu.addItem(item)
        }
        srItem.submenu = srSubmenu
        menu.addItem(srItem)

        // Submenu 2: Smooth Motion (Judder Reduction - Zero-Copy)
        let smItem = NSMenuItem(title: "Smooth Motion (Zero-Copy)", action: nil, keyEquivalent: "")
        let smSubmenu = NSMenu()
        smSubmenu.appearance = NSAppearance(named: .darkAqua)

        let smOptions: [(String, String)] = [
            ("match_display", "Match Display Refresh (ProMotion 120Hz/60Hz)"),
            ("oversample", "Oversample (Sharp, Zero Judder)"),
            ("mitchell", "Mitchell-Netravali (Cinematic)"),
            ("linear", "Linear"),
            ("off", "Off (Native Video Cadence)")
        ]
        for (key, title) in smOptions {
            let item = NSMenuItem(title: title, action: #selector(setSmoothMotionAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = currentSM == key ? .on : .off
            smSubmenu.addItem(item)
        }
        smItem.submenu = smSubmenu
        menu.addItem(smItem)

        // Submenu 3: Motion Interpolation (Frame Generation / MEMC)
        let miItem = NSMenuItem(title: "Frame Generation (MEMC)", action: nil, keyEquivalent: "")
        let miSubmenu = NSMenu()
        miSubmenu.appearance = NSAppearance(named: .darkAqua)

        let miOptions: [(String, String)] = [
            ("off", "Off (Default, Zero-Copy)"),
            ("anime_mci", "Anime Motion Compensated (60 FPS - Deep In-Betweening)"),
            ("anime_flow", "Anime Smooth Flow (60 FPS - Cadence Dedup)"),
            ("60fps", "Standard 60 FPS (Native Progressive)"),
            ("svp", "SVP 4 Mac (IPC Bridge)"),
            ("vapoursynth_60", "VapourSynth Optical Flow (60 FPS)")
        ]
        for (key, title) in miOptions {
            let item = NSMenuItem(title: title, action: #selector(setMotionInterpolationAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = currentMI == key ? .on : .off
            miSubmenu.addItem(item)
        }
        miItem.submenu = miSubmenu
        menu.addItem(miItem)

        // Submenu 4: AI Video Denoise
        let aiItem = NSMenuItem(title: "AI Video Denoise", action: nil, keyEquivalent: "")
        let aiSubmenu = NSMenu()
        aiSubmenu.appearance = NSAppearance(named: .darkAqua)

        let aiOptions: [(String, String)] = [
            ("off", "Off"),
            ("subtle", "Subtle Denoise"),
            ("high", "High Artifact Reduction")
        ]
        for (key, title) in aiOptions {
            let item = NSMenuItem(title: title, action: #selector(setAIDenoiseAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = currentAI == key ? .on : .off
            aiSubmenu.addItem(item)
        }
        aiItem.submenu = aiSubmenu
        menu.addItem(aiItem)

        menu.addItem(.separator())

        // Telemetry HUD Toggle
        let hudItem = NSMenuItem(title: "Live MetalFX Telemetry HUD", action: #selector(toggleTelemetryHUD), keyEquivalent: "M")
        hudItem.keyEquivalentModifierMask = [.shift]
        hudItem.target = self
        hudItem.state = isShowingTelemetryHUD ? .on : .off
        menu.addItem(hudItem)

        menu.addItem(.separator())

        // Settings Navigation
        let settingsItem = NSMenuItem(title: "Metal & AI Settings…", action: #selector(openMetalSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        showMenu(menu, from: sender)
    }

    @objc private func setMetalFXSuperResAction(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        UserDefaults.standard.set(mode, forKey: "metalFXSuperResolution")
        videoView.videoLayer.update(force: true)
        updateFormatBadges()
        mpv.showText("MetalFX Super-Resolution: \(sender.title)")
    }

    @objc private func setSmoothMotionAction(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        UserDefaults.standard.set(mode, forKey: "smoothMotion")
        UserDefaults.standard.set(mode, forKey: "metalFXFrameInterpolation")
        mpv.applySmoothMotion()
        videoView.videoLayer.update(force: true)
        updateFormatBadges()
        mpv.showText("Smooth Motion: \(sender.title)")
    }

    @objc private func setMotionInterpolationAction(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        UserDefaults.standard.set(mode, forKey: "motionInterpolation")
        mpv.applyMotionInterpolation()
        videoView.videoLayer.update(force: true)
        updateFormatBadges()
        mpv.showText("Frame Generation: \(sender.title)")
    }

    @objc private func setFrameInterpolationAction(_ sender: NSMenuItem) {
        setSmoothMotionAction(sender)
    }

    @objc private func setAIDenoiseAction(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        UserDefaults.standard.set(mode, forKey: "aiDenoise")
        mpv.applyAIDenoise()
        videoView.videoLayer.update(force: true)
        updateFormatBadges()
        mpv.showText("AI Denoise: \(sender.title)")
    }

    @objc private func openMetalSettingsAction() {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.settingsWindow?.showSection(named: "Metal 4 & AI")
        }
    }

    @objc func toggleTelemetryHUD() {
        if isShowingTelemetryHUD {
            hideTelemetryHUD()
        } else {
            showTelemetryHUD()
        }
    }

    private func showTelemetryHUD() {
        guard let contentView = window?.contentView else { return }
        isShowingTelemetryHUD = true
        telemetryHUDView?.removeFromSuperview()

        let hudW: CGFloat = 340
        let hudH: CGFloat = 190
        let panel = createLiquidGlassView()
        panel.frame = NSRect(
            x: contentView.bounds.width - hudW - 20,
            y: contentView.bounds.height - hudH - 50,
            width: hudW,
            height: hudH
        )
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.masksToBounds = true
        panel.autoresizingMask = [.minXMargin, .minYMargin]

        let titleLabel = makeInfoLabel("⚡ MetalFX Live Telemetry", size: 12, weight: .bold, color: NSColor(red: 0.2, green: 0.7, blue: 1.0, alpha: 1.0))
        titleLabel.frame = NSRect(x: 14, y: hudH - 28, width: hudW - 28 - 24, height: 18)
        panel.addSubview(titleLabel)

        let closeBtn = NSButton(frame: NSRect(x: hudW - 32, y: hudH - 28, width: 20, height: 20))
        closeBtn.bezelStyle = .inline
        closeBtn.isBordered = false
        closeBtn.title = "✕"
        closeBtn.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        closeBtn.target = self
        closeBtn.action = #selector(hideTelemetryHUD)
        panel.addSubview(closeBtn)

        let contentLabel = makeInfoLabel("", size: 11, weight: .regular, color: .white)
        contentLabel.frame = NSRect(x: 14, y: 12, width: hudW - 28, height: hudH - 46)
        contentLabel.maximumNumberOfLines = 8
        contentLabel.tag = 9999
        panel.addSubview(contentLabel)

        contentView.addSubview(panel)
        telemetryHUDView = panel
        updateTelemetryHUDContent()

        telemetryHUDTimer?.invalidate()
        telemetryHUDTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateTelemetryHUDContent()
        }
    }

    @objc private func hideTelemetryHUD() {
        isShowingTelemetryHUD = false
        telemetryHUDTimer?.invalidate()
        telemetryHUDTimer = nil
        telemetryHUDView?.removeFromSuperview()
        telemetryHUDView = nil
    }

    private func updateTelemetryHUDContent() {
        guard let panel = telemetryHUDView, let label = panel.viewWithTag(9999) as? NSTextField else { return }
        let stats = videoView.videoLayer.liveTelemetryStats
        let info = mpv.getVideoInfo()

        let scaleFactorX = stats.inputW > 0 ? Double(stats.outputW) / Double(stats.inputW) : 1.0
        let scaleFactorY = stats.inputH > 0 ? Double(stats.outputH) / Double(stats.inputH) : 1.0
        let pixelMultiplier = scaleFactorX * scaleFactorY

        let modeText = stats.mode == "spatial" ? "Spatial (Apple Neural/GPU)" : (stats.mode == "temporal" ? "Temporal" : "Off (Standard Direct)")
        let latencyText = stats.latencyMs > 0 ? String(format: "%.2f ms / frame", stats.latencyMs) : "N/A"
        let fiMode = videoView.videoLayer.currentFrameInterpolationMode
        let effFPS = UniversalMetalRuntime.effectiveInterpolatedFPS(sourceFPS: info.fps, mode: fiMode, displayRefreshRate: 120.0)
        let colorMode = videoView.videoLayer.isHDRActive ? "EDR HDR (.rgba16Float)" : "SDR (.bgra8Unorm)"

        var text = ""
        text += "• Pipeline:  \(modeText)\n"
        text += "• Scaling:   \(stats.inputW)×\(stats.inputH) ➔ \(stats.outputW)×\(stats.outputH) (\(String(format: "%.1f", pixelMultiplier))×)\n"
        text += "• Latency:   \(latencyText)\n"
        text += "• Pacing:    \(String(format: "%.1f", info.fps)) fps ➔ \(String(format: "%.1f", effFPS)) fps (\(fiMode.uppercased()))\n"
        text += "• Storage:   UMA Zero-Copy Shared (\(colorMode))\n"
        text += "• Processed: \(stats.frameCount) frames"

        label.stringValue = text
    }

    @objc private func showSpeedMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let speeds: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]

        for s in speeds {
            let title = s == Double(Int(s)) ? "\(Int(s))x" : "\(s)x"
            let item = NSMenuItem(title: title, action: #selector(setSpeedAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s
            item.state = abs(currentSpeed - s) < 0.01 ? .on : .off
            menu.addItem(item)
        }

        showMenu(menu, from: sender)
    }

    private func showMenu(_ menu: NSMenu, from button: NSButton) {
        // Force dark appearance on popup menus (prevent wallpaper bleed-through)
        menu.appearance = NSAppearance(named: .darkAqua)
        let point = NSPoint(x: 0, y: button.bounds.height + 4)
        menu.popUp(positioning: nil, at: point, in: button)
    }

    // ── Menu actions ──

    @objc private func setSubTrackOff() {
        mpv.disableSubtitles()
        mpv.refreshTrackList()
    }

    @objc private func setSubTrackAction(_ sender: NSMenuItem) {
        mpv.setSubTrack(sender.tag)
    }

    @objc private func setAudioTrackAction(_ sender: NSMenuItem) {
        mpv.setAudioTrack(sender.tag)
    }

    @objc private func applyShaderAction(_ sender: NSMenuItem) {
        if let preset = sender.representedObject as? String {
            applyShaderPresetAndRefresh(preset)
            updateShaderButton()
            updateFormatBadges()
        }
    }

    @objc private func clearShadersAction() {
        clearShadersAndRefresh()
        updateShaderButton()
        updateFormatBadges()
    }

    /// Apply an Anime4K preset and force the current frame to re-render with the
    /// new shaders. `change-list glsl-shaders set` changes params but does NOT
    /// set MPV_RENDER_UPDATE_FRAME, so renderFrame()'s shouldRenderUpdateFrame()
    /// gate early-returns and the on-screen frame stays frozen (audio keeps
    /// playing because it needs no render). Forcing an update bypasses the gate
    /// and mpv_render_context_render re-renders the current frame with the new
    /// shader list. The delayed second force covers the case where the first
    // render raced the async shader-list apply.
    private func applyShaderPresetAndRefresh(_ preset: String) {
        guard mpv.applyShaderPreset(preset, displayMax: screenMaxDimension()) else { return }
        videoView.videoLayer.update(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.videoView.videoLayer.update(force: true)
            // Re-render flushes the shader-list change so the next frame is
            // drawn through the new shader chain. Badge refresh is a no-op for
            // the resolution badge now (plain source res only — the dynamic
            // upscale indicator was removed), but keeps format/audio badges in
            // sync after the shader swap.
            self?.updateFormatBadges()
        }
    }

    private func clearShadersAndRefresh() {
        mpv.clearShaders()
        videoView.videoLayer.update(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.videoView.videoLayer.update(force: true)
        }
    }

    @objc private func setSpeedAction(_ sender: NSMenuItem) {
        if let speed = sender.representedObject as? Double {
            mpv.setSpeed(speed)
            currentSpeed = speed
            updateSpeedButton()
        }
    }

    @objc private func showAspectMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let aspects = [("Auto", "auto"), ("16:9", "16:9"), ("4:3", "4:3"),
                       ("21:9", "21:9"), ("1:1", "1:1"), ("2.35:1", "2.35:1")]
        for (title, value) in aspects {
            let item = NSMenuItem(title: title, action: #selector(setAspectAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = currentAspect == value ? .on : .off
            menu.addItem(item)
        }
        showMenu(menu, from: sender)
    }

    @objc private func setAspectAction(_ sender: NSMenuItem) {
        if let aspect = sender.representedObject as? String {
            currentAspect = aspect
            mpv.setAspectOverride(aspect)
            // Tint button when non-auto
            aspectButton.contentTintColor = aspect == "auto" ? .white :
                NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)
            // Wait for mpv to compute new display dimensions, then animate resize
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self else { return }
                let dims = self.mpv.getDisplayDimensions()
                if dims.width > 0 && dims.height > 0 {
                    self.displayWidth = dims.width
                    self.displayHeight = dims.height
                }
                self.resizeWindowToVideo()
            }
        }
    }

    // ── Chapter Actions ──

    @objc private func skipChapterAction() {
        mpv.nextChapter()
    }

    @objc private func showChapterMenu(_ sender: NSButton) {
        guard !currentChapters.isEmpty else { return }
        let menu = NSMenu()
        for ch in currentChapters {
            let titleText = "\(formatTime(ch.time))  \(ch.title)"
            let item = NSMenuItem(title: titleText, action: #selector(selectChapterAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = ch.index
            item.state = (ch.index == currentChapterIndex) ? .on : .off
            menu.addItem(item)
        }
        showMenu(menu, from: sender)
    }

    @objc private func selectChapterAction(_ sender: NSMenuItem) {
        mpv.setChapter(sender.tag)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Pause Indicator
    // ═══════════════════════════════════════════════════════════════════

    private func showPauseIndicator(paused: Bool) {
        guard let contentView = window?.contentView else { return }

        // Remove previous
        pauseIndicatorView?.removeFromSuperview()

        let size: CGFloat = 72
        let indicator = NSView(frame: NSRect(
            x: (contentView.bounds.width - size) / 2,
            y: (contentView.bounds.height - size) / 2,
            width: size, height: size
        ))
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = size / 2
        indicator.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor

        // Icon
        let symbolName = paused ? "pause" : "play.fill"
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 30, weight: .medium)
            let imgView = NSImageView(frame: NSRect(x: (size - 40) / 2, y: (size - 40) / 2, width: 40, height: 40))
            imgView.image = img.withSymbolConfiguration(config)
            imgView.contentTintColor = .white
            indicator.addSubview(imgView)
        }

        contentView.addSubview(indicator)
        pauseIndicatorView = indicator

        // Animate: scale up + fade out
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.6
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            indicator.animator().alphaValue = 0.0
        }) {
            indicator.removeFromSuperview()
        }

        // Scale animation via layer
        let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
        scaleAnim.values = [0.75, 1.05, 1.2]
        scaleAnim.keyTimes = [0, 0.4, 1.0]
        scaleAnim.duration = 0.6
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        indicator.layer?.add(scaleAnim, forKey: "scale")
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Video Info Overlay (press 'i')
    // ═══════════════════════════════════════════════════════════════════

    private func toggleVideoInfo() {
        if showingVideoInfo {
            hideVideoInfo()
        } else {
            showVideoInfo()
        }
    }

    private func showVideoInfo() {
        guard let contentView = window?.contentView else { return }
        showingVideoInfo = true

        // Gather video info off main thread to avoid blocking UI
        UniversalSiliconQoS.heavy.async { [weak self] in
            guard let self = self else { return }
            let info = self.mpv.getVideoInfo()
            DispatchQueue.main.async {
                self.buildVideoInfoPanel(info: info, contentView: contentView)
            }
        }
    }

    private func buildVideoInfoPanel(info: VideoInfo, contentView: NSView) {

        let panelWidth: CGFloat = 360
        let pad: CGFloat = 16
        let rowH: CGFloat = 18
        let sectionGap: CGFloat = 10

        let metalFXStatus = videoView.videoLayer.metalFXStatusString

        // Build sections
        let sections: [(String, [(String, String)])] = [
            ("FILE", [
                ("Name", info.filename),
                ("Format", info.fileFormat),
                ("Size", formatBytes(info.fileSize)),
                ("Duration", formatTime(info.duration)),
            ]),
            ("VIDEO", [
                ("Codec", info.videoCodec),
                ("Resolution", info.width > 0 ? "\(info.width)×\(info.height)" : "N/A"),
                ("FPS", info.fps > 0 ? String(format: "%.3f", info.fps) : "N/A"),
                ("Bitrate", formatBitrate(info.videoBitrate)),
                ("Pixel Format", info.pixelFormat),
                ("HW Decode", info.hwdec.contains("videotoolbox-copy") ? "videotoolbox-copy (Frame Gen)" : (info.hwdec.contains("videotoolbox") ? "videotoolbox (Zero-Copy UMA)" : (info.hwdec.isEmpty ? "none" : info.hwdec))),
                ("ProRes RAW", currentBadges?.isProResRAW == true ? "Active (Hardware Decoded)" : "No"),
            ]),
            ("METAL 4 & AI", [
                ("Super-Resolution", metalFXStatus),
                ("Smooth Motion", videoView.videoLayer.smoothMotionStatusString),
                ("Frame Generation", videoView.videoLayer.motionInterpolationStatusString),
            ]),
            ("AUDIO", [
                ("Codec", info.audioCodec),
                ("Sample Rate", info.audioSampleRate > 0 ? "\(info.audioSampleRate) Hz" : "N/A"),
                ("Channels", info.audioChannels > 0 ? "\(info.audioChannels)" : "N/A"),
                ("Bitrate", formatBitrate(info.audioBitrate)),
            ]),
        ]

        // Calculate total height dynamically
        var totalH: CGFloat = pad + 22 + 8  // top padding + header + gap
        for (_, rows) in sections {
            totalH += 16 + 4   // section title + gap
            totalH += CGFloat(rows.count) * rowH
            totalH += sectionGap
        }
        totalH += pad   // bottom padding

        let panel = createLiquidGlassView()
        panel.frame = NSRect(
            x: 20,
            y: contentView.bounds.height - totalH - 50,
            width: panelWidth,
            height: totalH
        )
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.masksToBounds = true
        panel.autoresizingMask = [.minYMargin]

        // Position items from top to bottom
        var y = totalH - pad

        // Header
        let header = makeInfoLabel("Video Information", size: 13, weight: .semibold, color: .white)
        header.frame = NSRect(x: pad, y: y - 18, width: panelWidth - 2 * pad - 30, height: 18)
        panel.addSubview(header)

        // Close button
        let closeBtn = NSButton(frame: NSRect(x: panelWidth - pad - 22, y: y - 18, width: 22, height: 22))
        closeBtn.bezelStyle = .inline
        closeBtn.isBordered = false
        closeBtn.title = "✕"
        closeBtn.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        closeBtn.target = self
        closeBtn.action = #selector(closeVideoInfoAction)
        panel.addSubview(closeBtn)

        y -= 22 + 8

        // Sections
        for (sectionTitle, rows) in sections {
            let sLabel = makeInfoLabel(sectionTitle, size: 10, weight: .bold,
                                       color: NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0))
            sLabel.frame = NSRect(x: pad, y: y - 14, width: panelWidth - 2 * pad, height: 14)
            panel.addSubview(sLabel)
            y -= 16 + 4

            for (key, value) in rows {
                let displayValue = value.isEmpty ? "N/A" : value

                let kLabel = makeInfoLabel(key, size: 11, weight: .regular,
                                           color: NSColor.white.withAlphaComponent(0.5))
                kLabel.frame = NSRect(x: pad, y: y - rowH, width: 110, height: rowH)
                panel.addSubview(kLabel)

                let vLabel = makeInfoLabel(displayValue, size: 11, weight: .regular, color: .white)
                vLabel.frame = NSRect(x: pad + 114, y: y - rowH,
                                      width: panelWidth - 2 * pad - 114, height: rowH)
                vLabel.alignment = .right
                vLabel.lineBreakMode = .byTruncatingMiddle
                panel.addSubview(vLabel)

                y -= rowH
            }
            y -= sectionGap
        }

        // Animate in
        panel.alphaValue = 0
        contentView.addSubview(panel)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            panel.animator().alphaValue = 1.0
        }

        videoInfoView = panel
    }

    private func hideVideoInfo() {
        showingVideoInfo = false
        if let view = videoInfoView {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                view.animator().alphaValue = 0
            }) {
                view.removeFromSuperview()
            }
        }
        videoInfoView = nil
    }

    @objc private func closeVideoInfoAction() {
        hideVideoInfo()
    }

    private func makeInfoLabel(_ text: String, size: CGFloat, weight: NSFont.Weight,
                               color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        return label
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Format Badges (Apple TV / Infuse style)
    //
    // Small rounded pills in the top bar showing content capabilities:
    //   • Dolby Vision (with Dolby Double-D icon)
    //   • HDR10 / HLG
    //   • Dolby Atmos (with Dolby Double-D icon)
    //   • Channel layout (5.1, 7.1, Stereo)
    //   • Resolution (4K, 1080p)
    // Styled to match Apple TV app: semi-transparent dark background,
    // compact rounded-rect pills with white text.
    // ═══════════════════════════════════════════════════════════════════

    func updateFormatBadges() {
        // ponytail: getFormatBadges + getVideoInfo do blocking mpv_get_property
        // calls; on the main thread during file load they contend mpv's core
        // lock and hang the UI (same bug class as updateNowPlayingInfo — the
        // 100s watchdog hang). Probe off-main, apply badges on main.
        UniversalSiliconQoS.heavy.async { [weak self] in
            guard let self = self else { return }
            let badges = self.mpv.getFormatBadges()
            let info = self.mpv.getVideoInfo()
            DispatchQueue.main.async { [weak self] in
                self?.applyFormatBadges(badges, info: info)
            }
        }
    }

    private func applyFormatBadges(_ badges: FormatBadges, info: VideoInfo) {
        currentBadges = badges

        // Clear existing badges
        for view in badgeStack.arrangedSubviews {
            badgeStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        // ── Apple ProRes RAW badge ──
        if badges.isProResRAW {
            badgeStack.addArrangedSubview(makeFormatBadge("PRORES RAW",
                bg: NSColor(red: 0.95, green: 0.45, blue: 0.15, alpha: 0.9)))
        }

        // ── Video format badges ──
        if badges.isDolbyVision {
            badgeStack.addArrangedSubview(makeDolbyBadge("VISION"))
        } else if badges.isHDR10 {
            badgeStack.addArrangedSubview(makeFormatBadge("HDR10",
                bg: NSColor(red: 0.85, green: 0.65, blue: 0.13, alpha: 0.9)))
        } else if badges.isHLG {
            badgeStack.addArrangedSubview(makeFormatBadge("HLG",
                bg: NSColor(red: 0.55, green: 0.75, blue: 0.25, alpha: 0.9)))
        }

        // ── MetalFX Super-Resolution badge ──
        let superResSetting = UserDefaults.standard.string(forKey: "metalFXSuperResolution") ?? "auto"
        let isSpatialSupported = UniversalMetalRuntime.supportsMetalFXSpatial()
        let drawableSize = videoView.videoLayer.drawableSize
        let targetW = Int(drawableSize.width) > 0 ? Int(drawableSize.width) : (info.width > 0 ? Int(info.width) : 1920)
        let targetH = Int(drawableSize.height) > 0 ? Int(drawableSize.height) : (info.height > 0 ? Int(info.height) : 1080)
        let srcW = info.width > 0 ? info.width : 1920
        let srcH = info.height > 0 ? info.height : 1080

        let isMetalFXActive = UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: superResSetting,
            sourceWidth: srcW,
            sourceHeight: srcH,
            targetWidth: targetW,
            targetHeight: targetH,
            isDeviceSupported: isSpatialSupported
        )

        if isMetalFXActive {
            badgeStack.addArrangedSubview(makeFormatBadge("MetalFX",
                bg: NSColor(red: 0.15, green: 0.55, blue: 0.95, alpha: 0.9)))
        }

        // ── Smooth Motion & Frame Generation badges ──
        let smSetting = UserDefaults.standard.string(forKey: "smoothMotion")
            ?? UserDefaults.standard.string(forKey: "metalFXFrameInterpolation")
            ?? "match_display"
        let miSetting = UserDefaults.standard.string(forKey: "motionInterpolation") ?? "off"
        let batteryPreference = UserDefaults.standard.bool(forKey: "batterySaverMode")
        let isBatterySaverEngaged = UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: batteryPreference)
        let srcFPS = info.fps > 0 ? info.fps : 24.0

        let isMIActive = UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: miSetting,
            sourceFPS: srcFPS,
            isBatterySaverEngaged: isBatterySaverEngaged
        )

        let isSMActive = UniversalMetalRuntime.shouldApplySmoothMotion(
            mode: smSetting,
            sourceFPS: srcFPS,
            isBatterySaverEngaged: isBatterySaverEngaged
        )

        if isMIActive {
            let effFPS = UniversalMetalRuntime.effectiveInterpolatedFPS(
                sourceFPS: srcFPS,
                mode: miSetting,
                displayRefreshRate: 120.0
            )
            let badgeLabel = (miSetting == "anime_mci" || miSetting == "mci") ? "Anime MCI 60 FPS" :
                             (miSetting == "anime_flow" || miSetting == "dedup") ? "Anime Flow 60 FPS" :
                             String(format: "%.0f FPS MEMC", effFPS)
            badgeStack.addArrangedSubview(makeFormatBadge(badgeLabel,
                bg: NSColor(red: 0.2, green: 0.75, blue: 0.45, alpha: 0.9)))
        } else if isSMActive && smSetting != "off" {
            badgeStack.addArrangedSubview(makeFormatBadge("Smooth Motion",
                bg: NSColor(red: 0.2, green: 0.70, blue: 0.55, alpha: 0.9)))
        }

        // ── Resolution badge ──
        // Plain source resolution only. The dynamic "res ➔ upscaled" indicator
        // is intentionally disabled when Anime4K is on — the upscaled number
        // (video-out-params) lags the shader toggle and flickered the badge, so
        // it caused more confusion than it conveyed. Anime4K status is shown in
        // the shader menu instead.
        if let res = badges.resolution {
            badgeStack.addArrangedSubview(makeFormatBadge(res,
                bg: NSColor.white.withAlphaComponent(0.15)))
        }

        // ── Audio format badges ──
        if badges.isDolbyAtmos {
            badgeStack.addArrangedSubview(makeDolbyBadge("ATMOS"))
        }

        // ── Channel layout badge ──
        if let ch = badges.channelLabel, !badges.isDolbyAtmos || ch != "Stereo" {
            badgeStack.addArrangedSubview(makeFormatBadge(ch,
                bg: NSColor.white.withAlphaComponent(0.15)))
        }

        // Animate in
        badgeStack.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.4
            badgeStack.animator().alphaValue = 1.0
        }

        NSLog("[PlayerWindow] Format badges: DV=%d HDR10=%d HLG=%d Atmos=%d res=%@ ch=%@",
              badges.isDolbyVision ? 1 : 0,
              badges.isHDR10 ? 1 : 0,
              badges.isHLG ? 1 : 0,
              badges.isDolbyAtmos ? 1 : 0,
              badges.resolution ?? "nil",
              badges.channelLabel ?? "nil")
    }

    /// Create a standard format pill badge (resolution, channel layout, HDR)
    private func makeFormatBadge(_ text: String, bg: NSColor) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = bg.cgColor
        container.layer?.cornerRadius = 4
        container.layer?.masksToBounds = true
        container.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 9.5, weight: .bold)
        label.textColor = .white
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(equalToConstant: 18),
        ])

        return container
    }

    /// Create a Dolby-branded badge ("VISION" or "ATMOS")
    /// Styled like Apple TV app: dark pill with Dolby Double-D + label text
    private func makeDolbyBadge(_ type: String) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 4
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1.0
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.3).cgColor
        container.layer?.backgroundColor = NSColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 0.85).cgColor
        container.translatesAutoresizingMaskIntoConstraints = false

        // Dolby Double-D symbol
        let dolbyLabel = NSTextField(labelWithString: "\u{1D53B}")
        dolbyLabel.font = .systemFont(ofSize: 12, weight: .black)
        dolbyLabel.textColor = .white
        dolbyLabel.backgroundColor = .clear
        dolbyLabel.isBezeled = false
        dolbyLabel.isEditable = false
        dolbyLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(dolbyLabel)

        let typeLabel = NSTextField(labelWithString: type)
        typeLabel.font = .systemFont(ofSize: 8.5, weight: .bold)
        typeLabel.textColor = .white
        typeLabel.backgroundColor = .clear
        typeLabel.isBezeled = false
        typeLabel.isEditable = false
        typeLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(typeLabel)

        NSLayoutConstraint.activate([
            dolbyLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 5),
            dolbyLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            typeLabel.leadingAnchor.constraint(equalTo: dolbyLabel.trailingAnchor, constant: 2),
            typeLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            typeLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(equalToConstant: 18),
        ])

        return container
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Now Playing (macOS Control Center integration)
    //
    // Registers with MPNowPlayingInfoCenter + MPRemoteCommandCenter
    // so media shows in Control Center / AirPlay panel with proper
    // metadata. For Atmos content, macOS shows "Dolby Atmos" next to
    // the speaker controls when multichannel audio is passed through.
    // ═══════════════════════════════════════════════════════════════════

    private func setupNowPlaying() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.mpv.togglePause()
            return .success
        }

        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.mpv.togglePause()
            return .success
        }

        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.mpv.togglePause()
            return .success
        }

        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.mpv.nextFile()
            return .success
        }

        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.mpv.prevFile()
            return .success
        }

        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.mpv.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        // ponytail: getVideoInfo() does ~30 synchronous mpv_get_property calls
        // that each block on mpv's core lock. On the main thread during file
        // load (mpv busy decoding), this deadlocked the UI for 100s — the
        // pause-property change fires mid-load and routes here. Capture the
        // UI state, probe mpv off-main, then set the info center on main.
        let currentTime = self.currentTime
        let isPaused = self.isPaused
        let currentSpeed = self.currentSpeed
        UniversalSiliconQoS.heavy.async { [weak self] in
            guard let self = self else { return }
            let info = self.mpv.getVideoInfo()
            var nowPlayingInfo: [String: Any] = [
                MPMediaItemPropertyTitle: info.filename,
                MPMediaItemPropertyPlaybackDuration: info.duration,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
                MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : currentSpeed,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            ]
            nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
            DispatchQueue.main.async {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
                MPNowPlayingInfoCenter.default().playbackState = isPaused ? .paused : .playing
            }
        }
    }

    private func clearNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Actions
    // ═══════════════════════════════════════════════════════════════════

    @objc private func playPauseAction() {
        mpv.togglePause()
    }

    @objc private func seekBackAction() {
        mpv.seek(by: -5)
    }

    @objc private func seekForwardAction() {
        mpv.seek(by: 5)
    }

    @objc private func prevAction() {
        mpv.prevFile()
    }

    @objc private func nextAction() {
        mpv.nextFile()
    }

    @objc private func toggleMuteAction() {
        mpv.toggleMute()
    }

    @objc private func toggleFullscreenAction() {
        window?.toggleFullScreen(nil)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Keyboard Handling
    // ═══════════════════════════════════════════════════════════════════

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        // Escape dismisses URL input
        if urlInputVisible {
            if event.keyCode == 53 { // Escape
                toggleUrlInput()
                return true
            }
            return false
        }

        // Handle shortcuts with modifiers
        let isCommand = event.modifierFlags.contains(.command)
        let isControl = event.modifierFlags.contains(.control)
        let isShift = event.modifierFlags.contains(.shift)

        if isCommand || isControl {
            if event.keyCode == 31 { // O
                openFileAction()
                return true
            }
            if event.keyCode == 32 { // U
                toggleUrlInput()
                return true
            }
            if event.keyCode == 43 { // , (comma)
                if let appDelegate = NSApp.delegate as? AppDelegate {
                    appDelegate.showSettings()
                    return true
                }
            }
            if event.keyCode == 40 { // K
                if mpv.shadersAvailable {
                    cycleShaderPreset()
                    return true
                }
            }
            if event.keyCode == 126 { // Up arrow
                adjustBrightness(by: 5)
                return true
            }
            if event.keyCode == 125 { // Down arrow
                adjustBrightness(by: -5)
                return true
            }
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "]" {
                mpv.adjustAudioDelay(by: 0.001)
                mpv.showText("Audio Delay: \(Int(round(mpv.getAudioDelay() * 1000.0))) ms")
                return true
            }
            if chars == "[" {
                mpv.adjustAudioDelay(by: -0.001)
                mpv.showText("Audio Delay: \(Int(round(mpv.getAudioDelay() * 1000.0))) ms")
                return true
            }
        }

        if isShift {
            if event.keyCode == 0 { // A
                cycleAspectOverride()
                return true
            }
            if event.keyCode == 46 { // M (Shift+M)
                toggleTelemetryHUD()
                return true
            }
            if event.keyCode == 45 { // N (Shift+N) - Next Chapter
                mpv.nextChapter()
                return true
            }
            if event.keyCode == 35 { // P (Shift+P) - Previous Chapter
                mpv.prevChapter()
                return true
            }
        }

        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        switch event.keyCode {
        case 49:  // Space
            mpv.togglePause()
        case 40:  // K
            mpv.togglePause()
        case 123: // Left arrow
            mpv.seek(by: -5)
        case 124: // Right arrow
            mpv.seek(by: 5)
        case 125: // Down arrow
            let vol = max(0, currentVolume - 5)
            mpv.setVolume(vol)
            currentVolume = vol
            volumeSlider.doubleValue = vol
            updateVolumeIcon()
        case 126: // Up arrow
            let vol = min(200, currentVolume + 5)
            mpv.setVolume(vol)
            currentVolume = vol
            volumeSlider.doubleValue = vol
            updateVolumeIcon()
        case 3:   // F
            window?.toggleFullScreen(nil)
        case 53:  // Escape
            if let w = window, w.styleMask.contains(.fullScreen) {
                w.toggleFullScreen(nil)
            }
        case 46:  // M
            mpv.toggleMute()
        case 1:   // S
            mpv.cycleSubtitle()
        case 0:   // A
            mpv.cycleAudio()
        case 34:  // I
            toggleVideoInfo()
        case 38:  // J — seek backward 10s
            mpv.seek(by: -10)
        case 37:  // L — seek forward 10s
            mpv.seek(by: 10)
        case 43:  // , (comma) — frame back step
            mpv.frameBackStep()
        case 47:  // . (period) — frame step
            mpv.frameStep()
        case 33:  // [ — slow down
            let newSpeed = max(0.25, currentSpeed - 0.25)
            mpv.setSpeed(newSpeed)
            currentSpeed = newSpeed
            updateSpeedButton()
        case 30:  // ] — speed up
            let newSpeed = min(4.0, currentSpeed + 0.25)
            mpv.setSpeed(newSpeed)
            currentSpeed = newSpeed
            updateSpeedButton()
        default:
            if chars == ";" {
                mpv.adjustAudioDelay(by: 0.1)
                mpv.showText("Audio Delay: \(Int(round(mpv.getAudioDelay() * 1000.0))) ms")
                return true
            }
            if chars == "'" {
                mpv.adjustAudioDelay(by: -0.1)
                mpv.showText("Audio Delay: \(Int(round(mpv.getAudioDelay() * 1000.0))) ms")
                return true
            }
            if chars == "\\" {
                mpv.setAudioDelay(0)
                mpv.showText("Audio Delay: 0 ms")
                return true
            }
            return false
        }
        return true
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Mouse Tracking (auto-hide)
    // ═══════════════════════════════════════════════════════════════════

    private func setupMouseTracking() {
        guard let contentView = window?.contentView else { return }
        let trackingArea = NSTrackingArea(
            rect: contentView.bounds,
            // ponytail: .activeInKeyWindow, not .activeAlways — .activeAlways kept
            // delivery on while the app was in the background, so every mouse pass
            // across a background player window woke the process (mouseMoved →
            // showControls + resetHideTimer + edge/timeline hover math). Key-window
            // gating stops those wakeups when the user isn't even looking at us.
            options: [.mouseMoved, .mouseEnteredAndExited,
                      .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        contentView.addTrackingArea(trackingArea)
        setupEdgeTrackingAreas()
    }

    /// Create dedicated tracking areas for the left/right edge zones.
    /// These fire mouseEntered/mouseExited reliably even during fast cursor movement.
    private func setupEdgeTrackingAreas() {
        guard let contentView = window?.contentView else { return }

        // Remove old tracking areas if present
        if let old = leftTrackingArea  { contentView.removeTrackingArea(old) }
        if let old = rightTrackingArea { contentView.removeTrackingArea(old) }

        let edgeWidth: CGFloat = 80
        let bounds = contentView.bounds
        let topInset: CGFloat = 50
        let bottomInset: CGFloat = 60
        let h = max(0, bounds.height - topInset - bottomInset)

        let leftRect  = NSRect(x: 0, y: bottomInset, width: edgeWidth, height: h)
        let rightRect = NSRect(x: bounds.width - edgeWidth, y: bottomInset,
                               width: edgeWidth, height: h)

        leftTrackingArea = NSTrackingArea(
            rect: leftRect,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: ["edge": "left"]
        )
        rightTrackingArea = NSTrackingArea(
            rect: rightRect,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: ["edge": "right"]
        )
        contentView.addTrackingArea(leftTrackingArea!)
        contentView.addTrackingArea(rightTrackingArea!)
    }

    override func mouseEntered(with event: NSEvent) {
        guard let info = event.trackingArea?.userInfo as? [String: String],
              let edge = info["edge"] else { return }
        if edge == "left" && !brightnessHoverVisible {
            brightnessHoverVisible = true
            showHoverBar(brightnessHoverBar, show: true)
        } else if edge == "right" && !volumeHoverVisible {
            volumeHoverVisible = true
            showHoverBar(volumeHoverBar, show: true)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        // ponytail: skip edge/timeline hover work on the move that wakes hidden
        // controls — those checks only matter while controls are visible.
        let wasVisible = controlsVisible
        showControls()
        resetHideTimer()
        guard wasVisible, let contentView = window?.contentView else { return }
        let location = contentView.convert(event.locationInWindow, from: nil)

        // Check edge hover for brightness/volume bars
        checkEdgeHover(at: location)

        // Check timeline hover for preview thumbnails
        checkTimelineHover(at: location)
    }

    private func resetHideTimer() {
        // ponytail: re-arm the existing one-shot timer by fireDate instead of
        // alloc/dealloc + RunLoop re-register per mouse move. Re-reads the
        // interval each call (one string + one Double parse) — no cache, so a
        // `defaults write` change is picked up without a window restart.
        let interval = Self.controlsAutohideInterval()
        guard interval > 0 else { return }  // "never" → leave controls visible
        if let t = hideTimer, t.isValid {
            t.fireDate = Date().addingTimeInterval(interval)
        } else {
            hideTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                self?.hideControls()
            }
        }
    }

    /// Re-arm the hide timer with the current `cursorAutohide` value.
    /// Called from SettingsWindow when the setting changes. No cache to clear.
    func invalidateAutohideCache() {
        hideTimer?.invalidate()
        hideTimer = nil
        resetHideTimer()
    }

    /// Resolve the controls/cursor auto-hide interval (seconds) from the
    /// `cursorAutohide` setting. Returns 0 for "never" (auto-hide disabled).
    static func controlsAutohideInterval() -> TimeInterval {
        let saved = UserDefaults.standard.string(forKey: "cursorAutohide") ?? "3000"
        if saved == "never" { return 0 }
        let ms = Double(saved) ?? 3000
        return max(0, ms) / 1000.0
    }

    private func showControls() {
        guard !controlsVisible else { return }
        controlsVisible = true
        // Unhide overlay layers/views before fade-in. hideControls() hides
        // them after the fade so the Metal layer can be direct-scanned out
        // while controls are off (compositor skips hidden layers → idle power).
        setOverlayHidden(false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            controlsContainer.animator().alphaValue = 1.0
            topBar.animator().alphaValue = 1.0
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.3)
        topGradient.opacity = 1.0
        bottomGradient.opacity = 1.0
        CATransaction.commit()
        // Show traffic light buttons with title bar
        setTrafficLightsHidden(false)
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }

    private func hideControls() {
        guard controlsVisible, !isPaused else { return }
        // Keep controls visible while the cursor is over the top bar or the
        // controls bar — the user is aiming for a button (notably the close
        // traffic light in fullscreen, which sits above contentView's tracking
        // area so mouseMoved doesn't reset the timer while hovering it). Without
        // this guard the auto-hide timer fires mid-aim and the button retracts
        // before the click lands. Re-arm the timer so it retries after the
        // cursor leaves the interactive zone.
        if let w = window, let contentView = w.contentView {
            let loc = contentView.convert(w.mouseLocationOutsideOfEventStream, from: nil)
            if topBar.frame.contains(loc) || controlsContainer.frame.contains(loc) {
                resetHideTimer()
                return
            }
        }
        controlsVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.5
            controlsContainer.animator().alphaValue = 0.0
            topBar.animator().alphaValue = 0.0
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.5)
        topGradient.opacity = 0.0
        bottomGradient.opacity = 0.0
        // ponytail: hide the overlay layers once the opacity/alpha fade
        // finishes. Alpha-0 layers still force the WindowServer compositor
        // to run every frame, which blocks direct scanout of the Metal
        // framebuffer. isHidden = true lets Core Animation skip them entirely
        // so the Metal layer is scanned out directly — the main idle-power
        // win on Apple Silicon. Idempotent if the parallel NSView completion
        // already hid them.
        CATransaction.setCompletionBlock { [weak self] in
            self?.setOverlayHidden(true)
        }
        CATransaction.commit()
        // Hide traffic light buttons with title bar
        setTrafficLightsHidden(true)
        // Only hide cursor if this window is key and mouse is inside it
        if !cursorHidden, window?.isKeyWindow == true, mouseIsInsideWindow() {
            NSCursor.hide()
            cursorHidden = true
        }
    }

    /// Show/hide the macOS traffic light buttons (close, minimize, zoom)
    /// so they fade with the title bar overlay.
    private func setTrafficLightsHidden(_ hidden: Bool) {
        guard let w = window else { return }
        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            w.standardWindowButton(buttonType)?.isHidden = hidden
        }
    }

    /// Toggle `isHidden` on the four overlay layers/views (topBar,
    /// controlsContainer, topGradient, bottomGradient). Called after the
    /// hide fade completes (and before the show fade starts) so the
    /// compositor can skip alpha-0 overlays and direct-scanout the Metal
    /// layer. Idempotent.
    private func setOverlayHidden(_ hidden: Bool) {
        topBar.isHidden = hidden
        controlsContainer.isHidden = hidden
        topGradient.isHidden = hidden
        bottomGradient.isHidden = hidden
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - UI Update Helpers
    // ═══════════════════════════════════════════════════════════════════

    private func updateVolumeIcon() {
        if isMuted || currentVolume == 0 {
            volumeButton.image = cachedSpeakerMuted
        } else if currentVolume < 50 {
            volumeButton.image = cachedSpeakerLow
        } else {
            volumeButton.image = cachedSpeakerNormal
        }
    }

    private func updateSpeedButton() {
        if currentSpeed == Double(Int(currentSpeed)) {
            speedButton.title = "\(Int(currentSpeed))x"
        } else {
            speedButton.title = "\(currentSpeed)x"
        }
        speedButton.contentTintColor = abs(currentSpeed - 1.0) < 0.01 ? .white :
            NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)
    }

    private func updateShaderButton() {
        if mpv.currentShaderPreset != nil {
            shaderButton.contentTintColor = NSColor(red: 1.0, green: 0.42, blue: 0.8, alpha: 1.0)
        } else {
            shaderButton.contentTintColor = .white
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - MPVControllerDelegate
    // ═══════════════════════════════════════════════════════════════════

    func mpvPropertyChanged(_ name: String, value: Any?) {
        switch name {
        case "time-pos":
            if let time = value as? Double, !isSeeking {
                lastTimePosReceived = CACurrentMediaTime()
                consecutiveStalls = 0  // healthy frame → reset stall counter
                currentTime = time
                // Coalesce: only update labels when displayed second changes
                let sec = Int(time)
                if sec != lastDisplayedSecond {
                    lastDisplayedSecond = sec
                    currentTimeLabel.stringValue = formatTime(time)
                    remainingTimeLabel.stringValue = "-" + formatTime(duration - time)
                }
                // ponytail: throttle the knob write to ~30Hz unless the user is
                // hovering the timeline (hover-preview must stay frame-accurate).
                // 30Hz is visually identical to per-frame for a slider knob but
                // halves main-thread wakeups + needsDisplay on 60fps sources.
                // Labels stay coalesced by second (nobody reads sub-second text).
                if duration > 0 {
                    let now = CACurrentMediaTime()
                    if isHoveringTimeline || (now - lastSliderPush) >= 1.0 / 30.0 {
                        timelineSlider.doubleValue = (time / duration) * 100.0
                        lastSliderPush = now
                    }
                }
            }
        case "duration":
            if let dur = value as? Double {
                duration = dur
                remainingTimeLabel.stringValue = "-" + formatTime(dur)
                if dur > 0 && !currentChapters.isEmpty {
                    timelineSlider.chapterMarkers = currentChapters.map { $0.time / dur }
                }
            }
        case "pause":
            if let flag = value as? Int32 {
                let wasPaused = isPaused
                isPaused = flag != 0

                // ponytail: if the user pauses before FILE_LOADED, remember it so
                // mpvFileLoaded doesn't force pause=no over their intent.
                if isPaused && !fileLoaded {
                    userPausedDuringLoad = true
                }

                playPauseButton.image = isPaused ? cachedPlayImage : cachedPauseImage

                // Show pause indicator (skip the very first pause event)
                if !isFirstPause && wasPaused != isPaused {
                    showPauseIndicator(paused: isPaused)
                }
                isFirstPause = false

                if isPaused {
                    showControls()
                    allowSleep()
                    stopIdleWatchdog()
                } else {
                    resetHideTimer()
                    preventSleep()
                    // ponytail: idleWatchdog only acts on URL sources; skip the
                    // 5s timer for local files (no-op body otherwise).
                    if currentMediaIsURL { startIdleWatchdog() }
                }
                // Update Now Playing state
                updateNowPlayingInfo()
            }
        case "media-title":
            if let title = value as? String {
                titleLabel.stringValue = title
                window?.title = title
            }
        case "video-params/w":
            if let w = value as? Int64 { videoWidth = w }
        case "video-params/h":
            if let h = value as? Int64 { videoHeight = h }
        case "video-out-params/dw":
            if let dw = value as? Int64 { displayWidth = dw; scheduleResizeToVideo() }
        case "video-out-params/dh":
            if let dh = value as? Int64 { displayHeight = dh; scheduleResizeToVideo() }
        case "speed":
            if let s = value as? Double {
                currentSpeed = s
                updateSpeedButton()
            }
        case "volume":
            if let v = value as? Double {
                currentVolume = v
                volumeSlider.doubleValue = v
                // Note: volumeSliderV is system volume, not mpv volume
                updateVolumeIcon()
            }
        case "mute":
            if let flag = value as? Int32 {
                isMuted = flag != 0
                updateVolumeIcon()
            }
        default:
            break
        }
    }

    func mpvPlaybackRestarted() {
        stopSeekTimeoutTimer()
        if seekCommandPending {
            seekCommandPending = false
            isSeekInProgress = true
            startSeekTimeoutTimer()
            if isSeeking {
                mpv.seekKeyframe(to: queuedSeekTarget)
            } else {
                mpv.seek(to: queuedSeekTarget)
            }
        } else {
            isSeekInProgress = false
            isSeeking = false
            lastDisplayedSecond = -1
        }
    }

    func mpvFileLoaded() {
        print("[PlayerWindow] File loaded")
        isFirstPause = true  // reset for new file
        fileLoaded = true
        lastTimePosReceived = CACurrentMediaTime()

        // Update current media source and file path to keep states synchronized (e.g. during playlist transition)
        if let currentPath = mpv.getString("path") {
            currentMediaSource = currentPath
            let isURL = currentPath.contains("://") || currentPath.hasPrefix("http")
            currentMediaIsURL = isURL
            filePath = isURL ? nil : currentPath

            // Re-setup thumbnail generator for the new track
            setupThumbnailGenerator()
        }

        // ponytail: DO NOT seek(to: 0) here. The previous kickstart seek forced
        // every file to start from 0, overriding mpv's watch-later resume
        // (save-position-on-quit / watch-later-options=start) — so "resume play"
        // was silently broken and re-opening a file restarted from the beginning.
        // mpv restores the saved position itself.
        // Honor a pause the user hit during loading instead of forcing play.
        if userPausedDuringLoad {
            mpv.setPaused(true)
            userPausedDuringLoad = false
        } else {
            mpv.setPropertyString("pause", "no")
        }

        let shouldAutoApply = UserDefaults.standard.bool(forKey: "autoApplyShaders")
        if shouldAutoApply && mpv.shadersAvailable {
            var configuredPreset = UserDefaults.standard.string(forKey: "defaultShaderPreset") ?? "Off"
            if configuredPreset == "Auto " + "(Recommended)" {
                configuredPreset = "Off"
                UserDefaults.standard.set("Off", forKey: "defaultShaderPreset")
            }
            if configuredPreset == "Off" {
                clearShadersAndRefresh()
            } else {
                applyShaderPresetAndRefresh(configuredPreset)
            }
            updateShaderButton()
        }

        // Update shader button visibility (lazy check)
        if mpv.shadersAvailable && shaderButton.isHidden {
            shaderButton.isHidden = false
        }

        // Detect format badges after a short delay (mpv needs time to probe)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.updateFormatBadges()
            self?.updateHDRMode()
            self?.updateNowPlayingInfo()
            // Clear any custom Finder thumbnail/icon set on the file so it displays the standard Glass Player icon instead
            if let path = self?.filePath, !(self?.currentMediaIsURL ?? true) {
                NSWorkspace.shared.setIcon(nil, forFile: path, options: [])
            }
        }
    }

    func mpvStartFile() {
        // Reset UI state when a new file begins loading
        isSeeking = false
        fileLoaded = false
        userPausedDuringLoad = false
        lastDisplayedSecond = -1
        lastConfirmedThumbnailTime = -1
        currentChapters = []
        currentChapterIndex = -1
        skipChapterButton.isHidden = true
        timelineSlider.chapterMarkers = []
        thumbnailCache.removeAll(keepingCapacity: true)
        thumbnailTimes.removeAll(keepingCapacity: true)
        thumbnailAccessOrder.removeAll()
        lastThumbnailTime = -1
        timelineSlider.doubleValue = 0
        currentTimeLabel.stringValue = "0:00"
        remainingTimeLabel.stringValue = "-0:00"
        hideTimelinePreview()
        stopIdleWatchdog()
    }

    func mpvPlaybackEnded(error: String?) {
        if let err = error {
            print("[PlayerWindow] Playback ended with error: \(err)")
            // Surface the reason instead of leaving a black window with no feedback.
            mpv.showText("Playback error: \(err)", duration: 4000)
        } else {
            print("[PlayerWindow] Playback ended")
        }
    }

    func mpvTracksChanged(_ tracks: [TrackInfo]) {
        currentTracks = tracks

        // Update subtitle button tint (highlight if any sub is selected)
        let hasSub = tracks.contains(where: { $0.type == "sub" && $0.selected })
        subtitleButton.contentTintColor = hasSub ?
            NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0) : .white

        // Dim audio button if only one audio track
        let audioCount = tracks.filter { $0.type == "audio" }.count
        audioButton.alphaValue = audioCount > 1 ? 1.0 : 0.5
    }

    func mpvChaptersChanged(_ chapters: [ChapterInfo], currentChapter: Int) {
        self.currentChapters = chapters
        self.currentChapterIndex = currentChapter

        let hasChapters = !chapters.isEmpty
        skipChapterButton.isHidden = !hasChapters

        if hasChapters {
            if duration > 0 {
                timelineSlider.chapterMarkers = chapters.map { $0.time / duration }
            }
            if currentChapter >= 0 && currentChapter < chapters.count {
                let nextIndex = currentChapter + 1
                if nextIndex < chapters.count {
                    skipChapterButton.toolTip = "Next: \(chapters[nextIndex].title) (Shift+N)"
                } else {
                    skipChapterButton.toolTip = "Current: \(chapters[currentChapter].title) (Last Chapter)"
                }
            } else {
                skipChapterButton.toolTip = "Next Chapter (Shift+N)"
            }
        } else {
            timelineSlider.chapterMarkers = []
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Window Sizing
    // ═══════════════════════════════════════════════════════════════════

    /// Debounced resize – coalesces rapid display-dimension updates
    /// (e.g. dw and dh arriving separately) into a single smooth resize.
    private func scheduleResizeToVideo() {
        resizeDebounceTimer?.invalidate()
        resizeDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.resizeWindowToVideo()
        }
    }

    private func resizeWindowToVideo() {
        resizeDebounceTimer?.invalidate()
        resizeDebounceTimer = nil

        // Use display dimensions (accounts for aspect override + pixel aspect ratio).
        // Fall back to coded dimensions if display dims not yet available.
        var dw = displayWidth
        var dh = displayHeight
        if dw <= 0 || dh <= 0 {
            // Try querying mpv directly
            let dims = mpv.getDisplayDimensions()
            dw = dims.width
            dh = dims.height
        }
        if dw <= 0 || dh <= 0 {
            dw = videoWidth
            dh = videoHeight
        }
        guard dw > 0 && dh > 0 else { return }
        guard let win = window, !win.styleMask.contains(.fullScreen) else { return }
        guard let screen = win.screen ?? NSScreen.main else { return }

        // windowResize setting: "Fit to video" (default), "Never resize",
        // or "Resize to NN%" (scale video dims by that fraction).
        let mode = UserDefaults.standard.string(forKey: "windowResize") ?? "Fit to video"
        if mode == "Never resize" { return }
        var scaleFactor = 1.0
        if mode.hasPrefix("Resize to ") {
            let pctStr = mode.replacingOccurrences(of: "Resize to ", with: "")
                .replacingOccurrences(of: "%", with: "")
            scaleFactor = (Double(pctStr) ?? 100.0) / 100.0
        }

        let aspect = Double(dw) / Double(dh)
        let screenFrame = screen.visibleFrame

        var newWidth = Double(dw) * scaleFactor
        var newHeight = Double(dh) * scaleFactor

        let maxWidth = screenFrame.width * 0.8
        let maxHeight = screenFrame.height * 0.8

        if newWidth > maxWidth {
            newWidth = maxWidth
            newHeight = newWidth / aspect
        }
        if newHeight > maxHeight {
            newHeight = maxHeight
            newWidth = newHeight * aspect
        }

        let newSize = NSSize(width: newWidth, height: newHeight)
        var frame = win.frame
        let oldCenter = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = newSize
        frame.origin = NSPoint(x: oldCenter.x - newWidth / 2,
                               y: oldCenter.y - newHeight / 2)

        // Smooth animated resize
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            win.animator().setFrame(frame, display: true)
        }, completionHandler: {
            win.aspectRatio = newSize
        })
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Window Delegate
    // ═══════════════════════════════════════════════════════════════════

    func windowWillClose(_ notification: Notification) {
        hideTimer?.invalidate()
        resizeDebounceTimer?.invalidate()
        // ponytail: these two were not invalidated here — a resize/seek within
        // the 0.15s before close fired post-shutdown and dereferenced a nil
        // mpvHandle inside getVideoInfo / setPropertyString. Stop them too.
        resizeWorkDebounceTimer?.invalidate()
        resizeWorkDebounceTimer = nil
        stopSeekTimeoutTimer()
        singleClickWorkItem?.cancel()
        allowSleep()
        stopIdleWatchdog()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        // Stop system sync timer
        stopSystemSync()

        NotificationCenter.default.removeObserver(self)

        // Clear Now Playing info from Control Center
        clearNowPlaying()

        // Clean up thumbnail preview resources (dispatch cleanup to E-cores)
        let cacheToClean = thumbnailCache
        thumbnailCache.removeAll()
        UniversalSiliconQoS.maintenance.async {
            _ = cacheToClean.count  // Release images on background thread
        }
        previewContainer?.removeFromSuperview()
        previewContainer = nil
        previewImageView = nil
        previewTimeLabel = nil
        isGeneratingThumbnail = false
        pendingThumbnailTime = -1
        let thumbToDestroy = thumbnailMPV
        thumbnailMPV = nil
        thumbToDestroy?.stop()
        UniversalSiliconQoS.maintenance.async {
            thumbToDestroy?.shutdown()
        }

        // Ensure watch-later position is saved while playback state and mpv core are fully active
        mpv.writeWatchLaterConfig()
        videoView.uninit()
        mpv.stop()
        mpv.shutdown()

        // Remove from AppDelegate's tracking so rclone/welcome can create a fresh player
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.removePlayerWindow(self)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Restore cursor when player loses focus (user switched to rclone browser, etc.)
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        hideTimer?.invalidate()
        stopSystemSync()
        // pauseOnFocusLoss: auto-pause playback when window loses focus.
        if (UserDefaults.standard.object(forKey: "pauseOnFocusLoss") as? Bool ?? false),
           !isPaused {
            mpv.setPaused(true)
            wasPausedByFocusLoss = true
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Restart auto-hide when player regains focus
        if !isPaused {
            resetHideTimer()
        }
        // Resume only if still paused AND the pause was our auto-pause. Guards
        // against the user manually re-pausing while unfocused (menu/Dock) —
        // without this, refocusing would force-unpause a user who re-paused.
        if wasPausedByFocusLoss && isPaused {
            wasPausedByFocusLoss = false
            mpv.setPaused(false)
        } else if wasPausedByFocusLoss {
            // User changed pause state while unfocused — clear stale flag, no resume.
            wasPausedByFocusLoss = false
        }
        if mpv.shadersAvailable {
            shaderButton.isHidden = false
            updateShaderButton()
        }
    }

    /// Apply the "Keep window on top during playback" setting (default: off).
    /// Called at init and live from SettingsWindow when the setting changes.
    func applyKeepOnTop() {
        let on = (UserDefaults.standard.object(forKey: "keepOnTop") as? Bool) ?? false
        window?.level = on ? .floating : .normal
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullscreenButton.image = cachedFSExit
        // Hide titlebar in fullscreen, flush top bar to top edge
        window?.titlebarAppearsTransparent = true
        window?.toolbar?.isVisible = false
        // Clear aspect ratio lock — fullscreen should fill the entire screen
        // (mpv handles letterboxing internally)
        window?.resizeIncrements = NSSize(width: 1, height: 1)
        // topBar is managed via Auto Layout constraints pinned to contentView.topAnchor,
        // so it automatically adjusts — no manual frame manipulation needed.
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fullscreenButton.image = cachedFSEnter
        window?.titlebarAppearsTransparent = true
        // Restore correct aspect ratio constraint after leaving fullscreen
        resizeWindowToVideo()
    }

    func windowDidResize(_ notification: Notification) {
        // Debounce expensive resize work (tracking areas + format badges) to avoid
        // running dozens of times during a drag. Pattern matches scheduleResizeToVideo().
        resizeWorkDebounceTimer?.invalidate()
        resizeWorkDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.setupEdgeTrackingAreas()
            self?.updateFormatBadges()
        }
    }

    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let win = window else { return }
        let occluded = !win.occlusionState.contains(.visible)
        videoView.videoLayer.isOccluded = occluded
        // ponytail: when un-occluding, force a fresh render — the layer may have
        // discarded its drawable while hidden, so a paused window would show a
        // stale/blank frame until the next mpv update fires. Cheap correctness
        // fix; renderFrame no-ops if still occluded.
        if !occluded {
            videoView.videoLayer.update(force: true)
        }
    }

    @objc private func windowMinimized(_ notification: Notification) {
        // ponytail: pause the mpv CORE, not just the renderer — a docked window
        // has no viewer, so decode + demux + audio + network read-ahead are pure
        // waste. render-gate alone (isOccluded) left the demuxer/decoder hot.
        setVisible(false)
    }

    @objc private func windowDeminiaturized(_ notification: Notification) {
        setVisible(true)
    }

    /// Central visibility gate. Pauses the mpv core (decode/demux/audio/read-ahead)
    /// when the window goes invisible (minimized or app backgrounded), resumes when
    /// shown again. NOT wired to partial occlusion — that would cut audio every time
    /// another window briefly overlapped, a worse UX than the power saved.
    func setVisible(_ visible: Bool) {
        videoView.videoLayer.isOccluded = !visible
        if !visible {
            if !isPaused && !wasPausedByVisibility {
                wasPausedByVisibility = true
                mpv.setPaused(true)
            }
            stopIdleWatchdog()
            stopSystemSync()
            allowSleep()
            // Shrink network read-ahead so a hidden URL source stops filling the
            // demuxer buffer. Restored on show.
            if currentMediaIsURL {
                mpv.setPropertyString("demuxer-readahead-secs", "5")
            }
        } else {
            if wasPausedByVisibility {
                wasPausedByVisibility = false
                mpv.setPaused(false)
            }
            if currentMediaIsURL {
                let ud = UserDefaults.standard
                let restore = (ud.object(forKey: "readaheadSecs") as? String) ?? "60"
                mpv.setPropertyString("demuxer-readahead-secs", restore)
            }
            // Refresh the paused frame after restore (layer may have dropped its drawable).
            videoView.videoLayer.update(force: true)
            if !isPaused && currentMediaIsURL { startIdleWatchdog() }
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Hover Bars (brightness/volume on edges)
    // ═══════════════════════════════════════════════════════════════════

    private func setupHoverBars() {
        guard let contentView = window?.contentView else { return }

        // ── Brightness bar (left edge) ──
        let bBar = createLiquidGlassView()
        bBar.wantsLayer = true
        bBar.layer?.cornerRadius = 10
        bBar.layer?.masksToBounds = true
        bBar.alphaValue = 0
        bBar.translatesAutoresizingMaskIntoConstraints = false

        let bIcon = NSImageView(frame: NSRect(x: 6, y: 170, width: 24, height: 20))
        if let img = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            bIcon.image = img.withSymbolConfiguration(config)
        }
        bIcon.contentTintColor = .white
        bBar.addSubview(bIcon)

        let bSlider = GlassSlider(frame: NSRect(x: 8, y: 10, width: 20, height: 155))
        bSlider.isVertical = true
        bSlider.minValue = 0
        bSlider.maxValue = 100
        // Read initial display brightness
        if let dispBrightness = getDisplayBrightness() {
            bSlider.doubleValue = Double(dispBrightness) * 100
        } else {
            bSlider.doubleValue = 50
        }
        bSlider.onValueChanged = { [weak self] value in
            self?.setDisplayBrightness(Float(value / 100.0))
        }
        bBar.addSubview(bSlider)
        brightnessSliderV = bSlider

        contentView.addSubview(bBar)
        brightnessHoverBar = bBar

        // ── Volume bar (right edge) ──
        let vBar = createLiquidGlassView()
        vBar.wantsLayer = true
        vBar.layer?.cornerRadius = 10
        vBar.layer?.masksToBounds = true
        vBar.alphaValue = 0
        vBar.translatesAutoresizingMaskIntoConstraints = false

        let vIcon = NSImageView(frame: NSRect(x: 6, y: 170, width: 24, height: 20))
        if let img = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            vIcon.image = img.withSymbolConfiguration(config)
        }
        vIcon.contentTintColor = .white
        vBar.addSubview(vIcon)

        let vSlider = GlassSlider(frame: NSRect(x: 8, y: 10, width: 20, height: 155))
        vSlider.isVertical = true
        vSlider.minValue = 0
        vSlider.maxValue = 100
        // Read initial system volume
        vSlider.doubleValue = Double(getSystemVolume()) * 100
        vSlider.onValueChanged = { [weak self] value in
            self?.setSystemVolume(Float(value / 100.0))
        }
        vBar.addSubview(vSlider)
        volumeSliderV = vSlider

        contentView.addSubview(vBar)
        volumeHoverBar = vBar

        // Auto Layout: anchor hover bars above the controls container
        NSLayoutConstraint.activate([
            // Brightness bar: left edge, sits above controls
            bBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bBar.bottomAnchor.constraint(equalTo: controlsContainer.topAnchor, constant: -8),
            bBar.widthAnchor.constraint(equalToConstant: 36),
            bBar.heightAnchor.constraint(equalToConstant: 200),

            // Volume bar: right edge, sits above controls
            vBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            vBar.bottomAnchor.constraint(equalTo: controlsContainer.topAnchor, constant: -8),
            vBar.widthAnchor.constraint(equalToConstant: 36),
            vBar.heightAnchor.constraint(equalToConstant: 200),
        ])

        // Bring controls above hover bars
        contentView.addSubview(controlsContainer, positioned: .above, relativeTo: vBar)
        contentView.addSubview(topBar, positioned: .above, relativeTo: controlsContainer)
    }

    @objc private func brightnessSliderAction(_ sender: NSSlider) {
        // Control actual display brightness (nits), not mpv video brightness
        let brightness = Float(sender.doubleValue / 100.0)
        setDisplayBrightness(brightness)
    }

    @objc private func volumeHoverAction(_ sender: NSSlider) {
        // Control system volume (0-100), independent of mpv volume
        setSystemVolume(Float(sender.doubleValue / 100.0))
    }

    private func showHoverBar(_ bar: NSView?, show: Bool) {
        guard let bar = bar else { return }
        if show {
            // Instant appear — no animation delay
            bar.alphaValue = 1.0
            // Sync slider with current system value
            if bar === brightnessHoverBar {
                if let b = getDisplayBrightness() {
                    brightnessSliderV?.doubleValue = Double(b) * 100
                }
            } else if bar === volumeHoverBar {
                volumeSliderV?.doubleValue = Double(getSystemVolume()) * 100
            }
            startSystemSyncIfNeeded()
        } else {
            // Quick fade out
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                bar.animator().alphaValue = 0.0
            }
            if !brightnessHoverVisible && !volumeHoverVisible {
                stopSystemSync()
            }
        }
    }

    // Detect edge hover for brightness/volume bars (supplements dedicated
    // tracking areas for cases where the mouse is already moving inside the edge).
    private func checkEdgeHover(at location: NSPoint) {
        guard let contentView = window?.contentView else { return }
        let bounds = contentView.bounds
        let edgeWidth: CGFloat = 80

        // Left edge → brightness
        let inLeftEdge = location.x < edgeWidth && location.y > 60 && location.y < bounds.height - 50
        if inLeftEdge != brightnessHoverVisible {
            brightnessHoverVisible = inLeftEdge
            showHoverBar(brightnessHoverBar, show: inLeftEdge)
        }

        // Right edge → volume (system volume)
        let inRightEdge = location.x > bounds.width - edgeWidth && location.y > 60 && location.y < bounds.height - 50
        if inRightEdge != volumeHoverVisible {
            volumeHoverVisible = inRightEdge
            showHoverBar(volumeHoverBar, show: inRightEdge)
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Timeline Preview Thumbnail
    // ═══════════════════════════════════════════════════════════════════

    /// Initialize thumbnail state for a new file
    private func setupThumbnailGenerator() {
        thumbnailCache.removeAll()
        thumbnailAccessOrder.removeAll()
        lastThumbnailTime = -1
        isGeneratingThumbnail = false
        pendingThumbnailTime = -1

        // Only create ThumbnailMPV for local files, NEVER for remote URLs (prevents competing streams & cloud 429 rate limits)
        guard Self.shouldSpawnBackgroundThumbnailMPV(isURL: currentMediaIsURL) else {
            let thumbToDestroy = thumbnailMPV
            thumbnailMPV = nil
            thumbToDestroy?.stop()
            UniversalSiliconQoS.maintenance.async { thumbToDestroy?.shutdown() }
            return
        }

        if let thumb = thumbnailMPV, let source = currentMediaSource {
            thumb.loadSource(source, isURL: currentMediaIsURL)
        }
    }

    /// Lazily create + load the thumbnail mpv on first use (timeline hover).
    private func ensureThumbnailMPV() {
        guard Self.shouldSpawnBackgroundThumbnailMPV(isURL: currentMediaIsURL) else { return }
        guard thumbnailMPV == nil, let source = currentMediaSource else { return }
        thumbnailMPV = ThumbnailMPV()
        thumbnailMPV?.loadSource(source, isURL: currentMediaIsURL)
    }

    /// Lazily create the preview popup view
    private func ensurePreviewView() {
        guard previewContainer == nil else { return }

        let container = createLiquidGlassView()
        let isURL = currentMediaIsURL
        let previewW: CGFloat = isURL ? 120 : 180
        let previewH: CGFloat = isURL ? 36 : 120
        container.frame = NSRect(x: 0, y: 0, width: previewW, height: previewH)
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.masksToBounds = true
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
        container.layer?.borderWidth = 1
        container.alphaValue = 0
        container.translatesAutoresizingMaskIntoConstraints = true

        if !isURL {
            // Thumbnail image for local files
            let imgView = NSImageView(frame: NSRect(x: 4, y: 22, width: 172, height: 94))
            imgView.imageScaling = .scaleProportionallyUpOrDown
            imgView.wantsLayer = true
            imgView.layer?.cornerRadius = 4
            imgView.layer?.masksToBounds = true
            imgView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
            container.addSubview(imgView)
            previewImageView = imgView
        } else {
            previewImageView = nil
        }

        // Time label
        let tLabel = NSTextField(labelWithString: "0:00.000")
        tLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        tLabel.textColor = .white
        tLabel.backgroundColor = .clear
        tLabel.isBezeled = false
        tLabel.isEditable = false
        tLabel.alignment = .center
        tLabel.frame = isURL ? NSRect(x: 0, y: 8, width: previewW, height: 20) : NSRect(x: 0, y: 2, width: previewW, height: 18)
        container.addSubview(tLabel)
        previewTimeLabel = tLabel

        previewContainer = container
    }

    // ── Timeline hover detection for preview ──

    private func checkTimelineHover(at location: NSPoint) {
        guard duration > 0, controlsVisible,
              let contentView = window?.contentView else {
            if isHoveringTimeline { isHoveringTimeline = false; hideTimelinePreview() }
            return
        }

        // Convert slider bounds to contentView coordinates
        let sliderFrame = timelineSlider.convert(timelineSlider.bounds, to: contentView)
        // Expand hit area vertically for easier hover (±12pt above/below slider)
        let hoverRect = sliderFrame.insetBy(dx: 0, dy: -12)

        if hoverRect.contains(location) {
            isHoveringTimeline = true
            // Use the slider's own click mapping so the preview frame equals the
            // frame a click at this X would seek to (frame-accurate sync). Fall
            // back to raw mapping only if the slider declines the point.
            let position = timelineSlider.fraction(forContentViewPoint: location, in: contentView)
                ?? min(max(Double((location.x - sliderFrame.origin.x) / sliderFrame.width), 0), 1)
            let time = position * duration
            showTimelinePreview(atPosition: position, time: time)
        } else if isHoveringTimeline {
            isHoveringTimeline = false
            hideTimelinePreview()
        }
    }

    /// Show preview thumbnail at a timeline position
    private func showTimelinePreview(atPosition position: Double, time: Double) {
        guard duration > 0 else { return }
        ensurePreviewView()
        guard let container = previewContainer, let contentView = window?.contentView else { return }

        // Add to content view if not already
        if container.superview == nil {
            contentView.addSubview(container, positioned: .above, relativeTo: controlsContainer)
        }

        // Position the preview centered on the cursor X
        let sliderFrame = timelineSlider.convert(timelineSlider.bounds, to: contentView)
        let knobX = sliderFrame.origin.x + CGFloat(position) * sliderFrame.width
        let isURL = currentMediaIsURL
        let previewW: CGFloat = isURL ? 120 : 180
        let previewH: CGFloat = isURL ? 36 : 120
        let padding: CGFloat = 8

        // Clamp X so it doesn't go off-screen
        var x = knobX - previewW / 2
        x = max(16, min(x, contentView.bounds.width - previewW - 16))

        let y = controlsContainer.frame.maxY + padding

        container.frame = NSRect(x: x, y: y, width: previewW, height: previewH)

        // Update time label (always ms-accurate + chapter title if available)
        let hoveredChapter = currentChapters.last(where: { $0.time <= time + 0.05 })
        if let ch = hoveredChapter, !ch.title.isEmpty {
            previewTimeLabel?.stringValue = "\(formatTimePrecise(time)) • \(ch.title)"
        } else {
            previewTimeLabel?.stringValue = formatTimePrecise(time)
        }

        // Fade in
        if container.alphaValue < 0.5 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                container.animator().alphaValue = 1.0
            }
        }

        // For URL sources, do not run background ThumbnailMPV (prevents stream collisions)
        guard Self.shouldSpawnBackgroundThumbnailMPV(isURL: currentMediaIsURL) else { return }

        // Generate thumbnail (millisecond-precision cache to avoid stale frame on click)
        let msKey = Int(time * 1000)   // cache key per millisecond
        if let cached = thumbnailCache[msKey] {
            previewImageView?.image = cached
            lastConfirmedThumbnailTime = thumbnailTimes[msKey] ?? time
        } else if msKey != Int(lastThumbnailTime * 1000) {
            lastThumbnailTime = time
            generateThumbnail(at: time, cacheKey: msKey)
        }
    }

    /// Generate a thumbnail using a dedicated headless mpv instance
    private func generateThumbnail(at time: Double, cacheKey: Int) {
        if let win = window, !win.occlusionState.contains(.visible) || win.isMiniaturized {
            return
        }
        guard !isGeneratingThumbnail else {
            pendingThumbnailTime = time
            return
        }
        ensureThumbnailMPV()
        guard let thumbMPV = thumbnailMPV else { return }
        isGeneratingThumbnail = true
        let capturedTime = time  // capture exact requested time

        // Dispatch to background: seek the thumbnail mpv + screenshot (no main player disruption)
        UniversalSiliconQoS.heavy.async { [weak self] in
            guard let self = self else { return }

            let image = thumbMPV.generateThumbnail(at: capturedTime)

            DispatchQueue.main.async {
                if let image = image {
                    // Cap cache size — LRU eviction: batch remove oldest 25% when over limit
                    if self.thumbnailCache.count > self.thumbnailCacheLimit {
                        let countToRemove = min(self.thumbnailCacheLimit / 4, self.thumbnailAccessOrder.count)
                        if countToRemove > 0 {
                            let keysToRemove = Array(self.thumbnailAccessOrder.prefix(countToRemove))
                            self.thumbnailAccessOrder.removeFirst(countToRemove)
                            for oldestKey in keysToRemove {
                                self.thumbnailCache.removeValue(forKey: oldestKey)
                                self.thumbnailTimes.removeValue(forKey: oldestKey)
                            }
                        }
                    }
                    self.thumbnailCache[cacheKey] = image
                    self.thumbnailTimes[cacheKey] = capturedTime
                    if let idx = self.thumbnailAccessOrder.firstIndex(of: cacheKey) {
                        self.thumbnailAccessOrder.remove(at: idx)
                    }
                    self.thumbnailAccessOrder.append(cacheKey)  // store exact time
                    self.previewImageView?.image = image
                    self.lastConfirmedThumbnailTime = capturedTime
                } else {
                    // ponytail: nil = seek timed out (slow network). Reset
                    // lastThumbnailTime so this position can be retried on the
                    // next hover instead of being permanently skipped — a failed
                    // gen otherwise leaves lastThumbnailTime == time and the
                    // msKey != lastThumbnailTime guard blocks re-request, so the
                    // popup stays stuck on the last good (or empty) frame.
                    if Int(self.lastThumbnailTime * 1000) == cacheKey {
                        self.lastThumbnailTime = -1
                    }
                }
                self.isGeneratingThumbnail = false

                if self.pendingThumbnailTime >= 0 {
                    let pending = self.pendingThumbnailTime
                    self.pendingThumbnailTime = -1
                    self.generateThumbnail(at: pending, cacheKey: Int(pending * 1000))
                }
            }
        }
    }

    private func normalizeInputURL(_ value: String) -> String {
        return MPVController.normalizeInputURL(value)
    }

    /// Hide the preview popup
    private func hideTimelinePreview() {
        guard let container = previewContainer else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            container.animator().alphaValue = 0.0
        }) {
            container.removeFromSuperview()
        }
        lastThumbnailTime = -1
        lastConfirmedThumbnailTime = -1
    }

    /// Format time with milliseconds: "H:MM:SS.mmm" or "M:SS.mmm"
    /// Always shows hours for videos ≥ 1h to avoid ambiguity
    /// Uses manual zero-padding to avoid String(format:) NSString bridging overhead
    private func formatTimePrecise(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 && seconds < 360000 else { return "0:00.000" }
        let total = Int(seconds)
        let ms = Int((seconds - Double(total)) * 1000)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        // Manual ms padding: avoid String(format:"%03d") which bridges to NSString
        let msStr: String
        if ms < 10 { msStr = "00\(ms)" }
        else if ms < 100 { msStr = "0\(ms)" }
        else { msStr = "\(ms)" }
        // Always show hours format for videos >= 1 hour, to avoid confusion
        if h > 0 || duration >= 3600 {
            return "\(h):\(m < 10 ? "0" : "")\(m):\(s < 10 ? "0" : "")\(s).\(msStr)"
        }
        return "\(m):\(s < 10 ? "0" : "")\(s).\(msStr)"
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Display Sleep Prevention
    // ═══════════════════════════════════════════════════════════════════

    private func preventSleep() {
        guard !isSleepPrevented else { return }
        let reason = "Glass Player video playback" as CFString
        let success = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &sleepAssertionID
        )
        if success == kIOReturnSuccess {
            isSleepPrevented = true
        }
    }

    private func allowSleep() {
        guard isSleepPrevented else { return }
        IOPMAssertionRelease(sleepAssertionID)
        isSleepPrevented = false
    }

    // ───────────────────────────────────────────────────────────────────
    // MARK: - Idle (Stall) Watchdog
    // Fires after 5 s of no time-pos events while playing.
    // A "seek 0 relative+exact" nudge unblocks mpv on network stalls / codec hiccups.
    // ───────────────────────────────────────────────────────────────────

    private func startIdleWatchdog() {
        stopIdleWatchdog()
        idleWatchdog = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self, !self.isPaused else { return }
            // Never interrupt an in-flight seek command with a 0-seek nudge
            guard !self.isSeekInProgress && !self.isSeeking && !self.seekCommandPending else { return }
            let elapsed = CACurrentMediaTime() - self.lastTimePosReceived
            // Only trigger for genuine stalls (>8s) and only for network sources
            guard elapsed > 8.0 else { return }
            guard let source = self.currentMediaSource, source.contains("://") else { return }
            // Verify demuxer cache is actually depleted before nudging
            let cacheTime = self.mpv.getPropertyDouble("demuxer-cache-time")
            guard cacheTime < 1.0 else { return }
            self.consecutiveStalls += 1
            if self.consecutiveStalls > 3 {
                // ponytail: genuine dead stream — stop nudging, surface an error.
                NSLog("[PlayerWindow] Stall watchdog: %d consecutive stalls, giving up", self.consecutiveStalls)
                self.mpv.showText("Stream stalled — network is unreachable or stream ended.", duration: 4000)
                self.stopIdleWatchdog()
                return
            }
            NSLog("[PlayerWindow] Stall watchdog: no time-pos for %.1f s (stream), cache=%.1fs, nudging (%d/3)",
                  elapsed, cacheTime, self.consecutiveStalls)
            self.mpv.seek(by: 0)
            self.lastTimePosReceived = CACurrentMediaTime()
        }
        // ponytail: tolerance lets the OS coalesce this 5s timer with other timer
        // work in the same cluster instead of pinning an exact 0.2Hz wakeup.
        idleWatchdog?.tolerance = 1.5
    }

    private func stopIdleWatchdog() {
        idleWatchdog?.invalidate()
        idleWatchdog = nil
    }

    private func startSeekTimeoutTimer() {
        seekTimeoutTimer?.invalidate()
        seekTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.isSeeking {
                NSLog("[PlayerWindow] Seek timeout - forcing unstick")
                self.isSeeking = false
                self.lastDisplayedSecond = -1
                self.mpv.setPropertyString("pause", "no")
            }
        }
    }

    private func stopSeekTimeoutTimer() {
        seekTimeoutTimer?.invalidate()
        seekTimeoutTimer = nil
    }

    private func cycleAspectOverride() {
        let aspects = ["auto", "16:9", "4:3", "21:9", "1:1", "2.35:1"]
        let currentIdx = aspects.firstIndex(of: currentAspect) ?? 0
        let nextIdx = (currentIdx + 1) % aspects.count
        let nextAspect = aspects[nextIdx]
        currentAspect = nextAspect
        mpv.setAspectOverride(nextAspect)
        aspectButton.contentTintColor = nextAspect == "auto" ? .white :
            NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)
        mpv.showText("Aspect Ratio: \(nextAspect)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }
            let dims = self.mpv.getDisplayDimensions()
            if dims.width > 0 && dims.height > 0 {
                self.displayWidth = dims.width
                self.displayHeight = dims.height
            }
            self.resizeWindowToVideo()
        }
    }

    private func cycleShaderPreset() {
        let presets = ["Off", "Mode A (HQ)", "Mode B (HQ)", "Mode C (HQ)",
                       "Mode A+A (HQ)", "Mode B+B (HQ)", "Mode C+A (HQ)", "Mode A (Fast)",
                       "Mode B (Fast)", "Mode C (Fast)", "Mode A+A (Fast)", "Mode B+B (Fast)",
                       "Mode C+A (Fast)"]
        let currentPreset = mpv.currentShaderPreset ?? "Off"
        let currentIdx = presets.firstIndex(of: currentPreset) ?? 0
        let nextIdx = (currentIdx + 1) % presets.count
        let nextPreset = presets[nextIdx]
        
        if nextPreset == "Off" {
            clearShadersAndRefresh()
        } else {
            applyShaderPresetAndRefresh(nextPreset)
        }
        updateShaderButton()
        updateFormatBadges()
        mpv.showText("Anime4K Shader: \(nextPreset)")
    }

    private func adjustBrightness(by delta: Double) {
        let currentB = getDisplayBrightness() ?? 0.5
        let newB = max(0, min(1.0, currentB + Float(delta / 100.0)))
        setDisplayBrightness(newB)
        brightnessSliderV?.doubleValue = Double(newB) * 100
        mpv.showText("Brightness: \(Int(newB * 100))%")
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Helpers
    // ═══════════════════════════════════════════════════════════════════

    private func screenMaxDimension() -> Int64 {
        let screen = window?.screen ?? NSScreen.main
        let scale  = screen?.backingScaleFactor ?? 2.0
        let sz     = screen?.frame.size ?? .zero
        return Int64(max(sz.width, sz.height) * scale)
    }


    @objc private func screenParametersChanged(_ notification: Notification) {
        updateHDRMode()
        if let screen = window?.screen {
            let refresh = screen.maximumFramesPerSecond > 0 ? Double(screen.maximumFramesPerSecond) : 60.0
            mpv.updateDisplayFPS(refresh)
        }
    }

    /// Recomputes HDR/EDR output mode: screen supports EDR headroom AND
    /// content is HDR (PQ/HLG) AND user toggle is on. Drives ViewLayer's
    /// pixel format/FBO, VideoView's colorspace, and mpv's target-trc/
    /// target-prim/target-peak. Called at file-load boundaries and on
    /// screen-configuration changes only (IMPLEMENTATION_PLAN.md Phase M2).
    func updateHDRMode() {
        let screen = window?.screen ?? NSScreen.main
        let screenSupportsEDR = (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        let contentGamma = mpv.getString("video-params/gamma")?.lowercased() ?? ""
        let contentIsHDR = contentGamma == "pq" || contentGamma == "hlg"
        let userEnabled = UserDefaults.standard.bool(forKey: "enableHDR")
        let shouldEnableHDR = PlayerWindow.shouldEnableHDR(
            screenSupportsEDR: screenSupportsEDR, contentIsHDR: contentIsHDR, userToggleOn: userEnabled)

        videoView.videoLayer.configureHDR(shouldEnableHDR)
        videoView.updateColorSpace(forHDR: videoView.videoLayer.isHDRActive, screen: screen)

        // ponytail: mpv_set_property_string blocks on mpv's core lock while mpv
        // is busy (file load / decode). Calling it on the main thread deadlocked
        // the UI for ~23s when a screen-change notification fired mid-load
        // (Finder-open hang report: screenParametersChanged → updateHDRMode →
        // setPropertyString → __psynch_cvwait → watchdog kill). Layer config
        // above stays on main; the mpv writes are independent and go off-main.
        let isHDRActive = videoView.videoLayer.isHDRActive
        let peakNits = screen.map { Int(100 * $0.maximumExtendedDynamicRangeColorComponentValue) }
        UniversalSiliconQoS.heavy.async { [weak self] in
            guard let self = self else { return }
            if isHDRActive, let peakNits = peakNits {
                self.mpv.setPropertyString("target-trc", "pq")
                self.mpv.setPropertyString("target-prim", "bt.2020")
                self.mpv.setPropertyString("target-peak", "\(peakNits)")
            } else {
                self.mpv.setPropertyString("target-trc", "auto")
                self.mpv.setPropertyString("target-prim", "display-p3")
            }
        }
    }


    /// Pure HDR/EDR gate: pulled out of updateHDRMode() so it's testable
    /// without a screen, mpv handle, or GPU (see selfCheckHDRGate in AppDelegate).
    static func shouldEnableHDR(screenSupportsEDR: Bool, contentIsHDR: Bool, userToggleOn: Bool) -> Bool {
        screenSupportsEDR && contentIsHDR && userToggleOn
    }

    private func configureIconButton(_ button: NSButton, symbolName: String, size: CGFloat) {
        button.bezelStyle = .inline
        button.isBordered = false
        button.imagePosition = .imageOnly
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            button.image = img.withSymbolConfiguration(config)
        }
        button.contentTintColor = .white
    }

    private func configureTimeLabel(_ label: NSTextField) {
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            // Manual formatting avoids String(format:) NSString bridging overhead
            return "\(h):\(m < 10 ? "0" : "")\(m):\(s < 10 ? "0" : "")\(s)"
        }
        return "\(m):\(s < 10 ? "0" : "")\(s)"
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "N/A" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        let d = Double(bytes)
        let i = Int(log(d) / log(1024))
        let clamped = min(i, units.count - 1)
        return String(format: "%.1f %@", d / pow(1024, Double(clamped)), units[clamped])
    }

    private func formatBitrate(_ bps: Double) -> String {
        if bps <= 0 { return "N/A" }
        if bps >= 1_000_000 { return String(format: "%.1f Mbps", bps / 1_000_000) }
        if bps >= 1_000 { return String(format: "%.0f Kbps", bps / 1_000) }
        return String(format: "%.0f bps", bps)
    }

    /// Check if the mouse cursor is currently inside this window's frame
    private func mouseIsInsideWindow() -> Bool {
        guard let win = window else { return false }
        let mouseLocation = NSEvent.mouseLocation
        return win.frame.contains(mouseLocation)
    }

    override func mouseExited(with event: NSEvent) {
        // Check if this exit is from an edge tracking area
        if let info = event.trackingArea?.userInfo as? [String: String],
           let edge = info["edge"] {
            if edge == "left" && brightnessHoverVisible {
                brightnessHoverVisible = false
                showHoverBar(brightnessHoverBar, show: false)
            } else if edge == "right" && volumeHoverVisible {
                volumeHoverVisible = false
                showHoverBar(volumeHoverBar, show: false)
            }
            return
        }

        // Window-wide exit: restore cursor and hide hover bars
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        if brightnessHoverVisible {
            brightnessHoverVisible = false
            showHoverBar(brightnessHoverBar, show: false)
        }
        if volumeHoverVisible {
            volumeHoverVisible = false
            showHoverBar(volumeHoverBar, show: false)
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - System Display Brightness (IOKit)
    // ═══════════════════════════════════════════════════════════════════

    /// Cached DisplayServices framework handle (loaded once, kept for app lifetime)
    private static var displayServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    }()

    /// Read the built-in display's backlight brightness (0.0 – 1.0)
    private func getDisplayBrightness() -> Float? {
        // Try IOKit first (Intel Macs, older macOS)
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("AppleBacklightDisplay"))
        if service != 0 {
            var brightness: Float = 0
            let result = IODisplayGetFloatParameter(
                service, 0, kIODisplayBrightnessKey as CFString, &brightness)
            IOObjectRelease(service)
            if result == kIOReturnSuccess { return brightness }
        }
        // Fallback: DisplayServices private framework (Apple Silicon / newer macOS)
        if let handle = PlayerWindow.displayServicesHandle,
           let sym = dlsym(handle, "DisplayServicesGetBrightness") {
            typealias Fn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
            let getBrightness = unsafeBitCast(sym, to: Fn.self)
            var brightness: Float = 0
            if getBrightness(CGMainDisplayID(), &brightness) == 0 {
                return brightness
            }
        }
        return nil
    }

    /// Set the built-in display's backlight brightness (0.0 – 1.0)
    /// Uses Accelerate vDSP clamp (Phase 1C: SIMD/Accelerate Abstraction)
    private func setDisplayBrightness(_ value: Float) {
        let clamped = max(clampVolumeAccelerate(value), Float(0.01))  // Never go to absolute 0
        // Try IOKit first
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("AppleBacklightDisplay"))
        if service != 0 {
            let result = IODisplaySetFloatParameter(
                service, 0, kIODisplayBrightnessKey as CFString, clamped)
            IOObjectRelease(service)
            if result == kIOReturnSuccess { return }
        }
        // Fallback: DisplayServices private framework (Apple Silicon / newer macOS)
        if let handle = PlayerWindow.displayServicesHandle,
           let sym = dlsym(handle, "DisplayServicesSetBrightness") {
            typealias Fn = @convention(c) (UInt32, Float) -> Int32
            let setBrightness = unsafeBitCast(sym, to: Fn.self)
            _ = setBrightness(CGMainDisplayID(), clamped)
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - System Volume (CoreAudio)
    // ═══════════════════════════════════════════════════════════════════

    private func getDefaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID)
        return deviceID
    }

    /// Read macOS system output volume (0.0 – 1.0)
    private func getSystemVolume() -> Float {
        let deviceID = getDefaultOutputDeviceID()
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(deviceID, &address) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
            return volume
        }
        // Fallback: try channel 1 (left)
        address.mElement = 1
        if AudioObjectHasProperty(deviceID, &address) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        }
        return volume
    }

    /// Set macOS system output volume (0.0 – 1.0)
    /// Uses Accelerate vDSP clamp (Phase 1C: SIMD/Accelerate Abstraction)
    private func setSystemVolume(_ value: Float) {
        let deviceID = getDefaultOutputDeviceID()
        var vol = clampVolumeAccelerate(value)
        let size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(deviceID, &address) {
            AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &vol)
            return
        }
        // Per-channel fallback
        for ch: UInt32 in [1, 2] {
            address.mElement = ch
            if AudioObjectHasProperty(deviceID, &address) {
                AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &vol)
            }
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - System Sync Timer
    // ═══════════════════════════════════════════════════════════════════

    /// Polls system brightness / volume while hover bars are visible
    private func startSystemSyncIfNeeded() {
        guard systemSyncTimer == nil else { return }
        systemSyncTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) {
            [weak self] _ in
            guard let self = self else { return }
            if self.brightnessHoverVisible {
                if let b = self.getDisplayBrightness() {
                    self.brightnessSliderV?.doubleValue = Double(b) * 100
                }
            }
            if self.volumeHoverVisible {
                self.volumeSliderV?.doubleValue = Double(self.getSystemVolume()) * 100
            }
        }
        // ponytail: 50% tolerance — lets the OS coalesce this 2Hz poll with other
        // timer work instead of pinning an exact wakeup. Brightness/volume sliders
        // don't need sub-500ms precision.
        systemSyncTimer?.tolerance = 0.2
    }

    private func stopSystemSync() {
        systemSyncTimer?.invalidate()
        systemSyncTimer = nil
    }
}

// ---------------------------------------------------------------------------
// ThumbnailMPV moved to Sources/ThumbnailController.swift (X1 extraction).
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// GlassSlider – Slider that uses the exact native macOS Tahoe liquid glass
// appearance on macOS 26+, with a clean fallback on older macOS versions.
//
// macOS 26+  → SwiftUI Slider + .glassEffect(.regular.interactive())
//              hosted via NSHostingView. This is identical to the Control
//              Center slider: thin track at rest, expands to bright white pill
//              on hover, liquid-glass knob while dragging. Zero custom drawing.
//
// macOS < 26 → Plain NSSlider with a simple rounded white translucent bar and
//              the native system knob (always clearly visible).
// ---------------------------------------------------------------------------
// MARK: – SwiftUI bridge for the Tahoe liquid-glass slider (macOS 26+ only)
@available(macOS 10.15, *)
class SliderCoordinator: ObservableObject {
    @Published var value: Double = 0
    @Published var minValue: Double = 0
    @Published var maxValue: Double = 1
    @Published var isVertical: Bool = false
    @Published var isHovered: Bool = false
    @Published var isDragging: Bool = false
    @Published var chapterMarkers: [Double] = []

    var onValueChanged: ((Double) -> Void)?
    var onDragEnded:    ((Double) -> Void)?
}

@available(macOS 26.0, *)
private struct LiquidGlassSliderView: View {
    @ObservedObject var coordinator: SliderCoordinator

    var body: some View {
        GeometryReader { geo in
            let thickness: CGFloat = coordinator.isHovered || coordinator.isDragging ? 20 : 4
            let range = max(0.001, coordinator.maxValue - coordinator.minValue)
            let fraction = (coordinator.value - coordinator.minValue) / range
            let clampedFraction = max(0, min(1, fraction))

            ZStack(alignment: coordinator.isVertical ? .bottom : .leading) {
                // Background Track — real Liquid Glass on the expanded drag track
                // (macOS 26+). Thin at-rest track stays a plain white line.
                if coordinator.isDragging {
                    Capsule()
                        .fill(Color.clear)
                        .frame(
                            width: coordinator.isVertical ? thickness : geo.size.width,
                            height: coordinator.isVertical ? geo.size.height : thickness
                        )
                        .glassEffect(.regular, in: .capsule)
                } else {
                    Capsule()
                        .fill(Color.white.opacity(coordinator.isHovered ? 0.25 : 0.15))
                        .frame(
                            width: coordinator.isVertical ? thickness : geo.size.width,
                            height: coordinator.isVertical ? geo.size.height : thickness
                        )
                }

                // Progress Fill
                if coordinator.isDragging {
                    Capsule()
                        .fill(Color.white.opacity(0.55))
                        .frame(
                            width: coordinator.isVertical ? thickness : geo.size.width * clampedFraction,
                            height: coordinator.isVertical ? geo.size.height * clampedFraction : thickness
                        )
                } else {
                    Capsule()
                        .fill(Color.white.opacity(coordinator.isHovered ? 0.95 : 0.85))
                        .frame(
                            width: coordinator.isVertical ? thickness : geo.size.width * clampedFraction,
                            height: coordinator.isVertical ? geo.size.height * clampedFraction : thickness
                        )
                }

                // Chapter Markers (Horizontal only, within track caps)
                if !coordinator.isVertical && !coordinator.chapterMarkers.isEmpty {
                    ForEach(Array(coordinator.chapterMarkers.enumerated()), id: \.offset) { _, marker in
                        if marker > 0.005 && marker < 0.995 {
                            Rectangle()
                                .fill(Color.black.opacity(0.35))
                                .frame(width: 1.5, height: thickness)
                                .offset(x: geo.size.width * CGFloat(marker) - 0.75)
                        }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            .contentShape(Rectangle())
            .onHover { hover in
                withAnimation(.spring(response: 0.2, dampingFraction: 0.8)) {
                    coordinator.isHovered = hover
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        coordinator.isDragging = true
                        let rawFraction: Double
                        if coordinator.isVertical {
                            rawFraction = Double(1 - (gesture.location.y / geo.size.height))
                        } else {
                            rawFraction = Double(gesture.location.x / geo.size.width)
                        }
                        let newFraction = max(0, min(1, rawFraction))
                        let newVal = coordinator.minValue + newFraction * range
                        coordinator.value = newVal
                        coordinator.onValueChanged?(newVal)
                    }
                    .onEnded { gesture in
                        withAnimation(.spring(response: 0.2, dampingFraction: 0.8)) {
                            coordinator.isDragging = false
                        }
                        coordinator.onDragEnded?(coordinator.value)
                    }
            )
        }
    }
}




// MARK: – Legacy bar-only cell for older macOS (native knob, custom bar)
private class LegacyGlassSliderCell: NSSliderCell {
    // Simple animated bar height — driven by the parent slider
    var barHeight: CGFloat = 4
    var chapterMarkers: [Double] = []

    override func barRect(flipped: Bool) -> NSRect {
        guard let cv = controlView else { return super.barRect(flipped: flipped) }
        let b = cv.bounds
        let knobReserve: CGFloat = 17   // standard NSSlider knob width

        if (cv as? NSSlider)?.isVertical == true {
            return NSRect(x: (b.width - barHeight) / 2, y: knobReserve / 2,
                          width: barHeight, height: max(0, b.height - knobReserve))
        } else {
            return NSRect(x: knobReserve / 2, y: (b.height - barHeight) / 2,
                          width: max(0, b.width - knobReserve), height: barHeight)
        }
    }

    override func drawBar(inside aRect: NSRect, flipped: Bool) {
        let r = min(aRect.height, aRect.width) / 2
        // Track background
        NSColor.white.withAlphaComponent(barHeight > 8 ? 0.88 : 0.22).setFill()
        NSBezierPath(roundedRect: aRect, xRadius: r, yRadius: r).fill()
        // Fill (progress)
        let range = maxValue - minValue
        let frac = range > 0 ? (doubleValue - minValue) / range : 0
        var fill = aRect
        if (controlView as? NSSlider)?.isVertical == true {
            fill.size.height = aRect.height * CGFloat(frac)
        } else {
            fill.size.width = aRect.width * CGFloat(frac)
        }
        NSColor.white.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: fill, xRadius: r, yRadius: r).fill()

        // Chapter markers
        let isVertical = (controlView as? NSSlider)?.isVertical == true
        if !isVertical && !chapterMarkers.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            let trackPath = NSBezierPath(roundedRect: aRect, xRadius: r, yRadius: r)
            trackPath.addClip()

            NSColor.black.withAlphaComponent(0.35).setFill()
            for marker in chapterMarkers {
                if marker > 0.005 && marker < 0.995 {
                    let x = aRect.origin.x + aRect.width * CGFloat(marker)
                    let markerRect = NSRect(x: x - 0.75, y: aRect.origin.y, width: 1.5, height: aRect.height)
                    NSBezierPath(rect: markerRect).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    override func drawFocusRingMask(withFrame cellFrame: NSRect, in controlView: NSView) {}
}

// MARK: – Legacy NSSlider wrapper for older macOS
private class LegacyGlassNSSlider: NSSlider {
    var onValueChanged: ((Double) -> Void)?
    var onDragEnded:    ((Double) -> Void)?
    var chapterMarkers: [Double] = [] {
        didSet { legacyCell.chapterMarkers = chapterMarkers; needsDisplay = true }
    }

    private var legacyCell: LegacyGlassSliderCell { cell as! LegacyGlassSliderCell }
    private var currentBarHeight: CGFloat = 4 {
        didSet { legacyCell.barHeight = currentBarHeight; needsDisplay = true }
    }
    private var hoverTA: NSTrackingArea?
    private var isHovering = false

    override var mouseDownCanMoveWindow: Bool { false }
    override var doubleValue: Double { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize {
        isVertical ? NSSize(width: 24, height: NSView.noIntrinsicMetric)
                   : NSSize(width: NSView.noIntrinsicMetric, height: 24)
    }

    override init(frame frameRect: NSRect) { super.init(frame: frameRect); setup() }
    required init?(coder: NSCoder) { super.init(coder: coder); setup() }

    private func setup() {
        self.cell = LegacyGlassSliderCell()
        isContinuous  = true
        focusRingType = .none
        refusesFirstResponder = true
        legacyCell.barHeight = 4
    }

    // Hover
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = hoverTA { removeTrackingArea(ta) }
        let opts: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect]
        hoverTA = NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil)
        addTrackingArea(hoverTA!)
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovering = true; animateBar(to: 20)
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovering = false; animateBar(to: 4)
    }

    // Drag
    override func mouseDown(with event: NSEvent) {
        animateBar(to: 20)
        window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp],
                            timeout: .infinity, mode: .eventTracking) { [weak self] ev, stop in
            guard let self = self, let ev = ev else { stop.pointee = true; return }
            let pt = self.convert(ev.locationInWindow, from: nil)
            let reserve: CGFloat = 17
            let fraction: CGFloat
            if self.isVertical {
                let u = self.bounds.height - reserve
                fraction = u > 0 ? max(0, min(1, (pt.y - reserve / 2) / u)) : 0
            } else {
                let u = self.bounds.width - reserve
                fraction = u > 0 ? max(0, min(1, (pt.x - reserve / 2) / u)) : 0
            }
            self.doubleValue = self.minValue + Double(fraction) * (self.maxValue - self.minValue)
            self.onValueChanged?(self.doubleValue)
            if ev.type == .leftMouseUp { stop.pointee = true }
        }
        onDragEnded?(doubleValue)
        // Restore bar state
        if let wp = window?.mouseLocationOutsideOfEventStream {
            let lp = convert(wp, from: nil)
            animateBar(to: bounds.contains(lp) && isHovering ? 20 : 4)
        } else {
            animateBar(to: 4)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }

    private func animateBar(to target: CGFloat) {
        let delta = target - currentBarHeight
        guard abs(delta) > 0.5 else { currentBarHeight = target; return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.currentBarHeight = target
        }
    }
}

// MARK: – GlassSlider: public API surface
//
// Drop-in replacement for NSSlider with:
//   • macOS 26+: exact native Tahoe liquid glass (SwiftUI custom view, no shrunk border)
//   • macOS < 26: native knob + white translucent bar (LegacyGlassNSSlider)
//
// Callers set .doubleValue / .minValue / .maxValue and receive callbacks via
// onValueChanged and onDragEnded exactly like before.
// ---------------------------------------------------------------------------
class GlassSlider: NSView {

    // MARK: – Public interface (mirrors NSSlider API used in the codebase)
    var onValueChanged: ((Double) -> Void)?
    var onDragEnded:    ((Double) -> Void)?

    var minValue: Double = 0   { didSet { coordinator.minValue = minValue } }
    var maxValue: Double = 1   { didSet { coordinator.maxValue = maxValue } }
    var doubleValue: Double = 0 {
        didSet {
            let clamped = doubleValue.clamped(to: minValue...maxValue)
            if clamped != doubleValue { doubleValue = clamped; return }
            coordinator.value = doubleValue
            applyValue()
        }
    }
    var isVertical: Bool = false {
        didSet {
            coordinator.isVertical = isVertical
            rebuildImpl()
        }
    }
    var chapterMarkers: [Double] = [] {
        didSet {
            coordinator.chapterMarkers = chapterMarkers
            (hostView as? LegacyGlassNSSlider)?.chapterMarkers = chapterMarkers
        }
    }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: – Implementation (set once at init / OS check)
    private let coordinator = SliderCoordinator()
    private var hostView: NSView?   // either NSHostingView (Tahoe) or LegacyGlassNSSlider

    // MARK: – Init
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildImpl()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        buildImpl()
    }
    convenience init() { self.init(frame: .zero) }

    // MARK: – Build the correct implementation
    private func buildImpl() {
        hostView?.removeFromSuperview()
        hostView = nil

        if #available(macOS 26.0, *) {
            buildTahoeImpl()
        } else {
            buildLegacyImpl()
        }
    }
    private func rebuildImpl() { buildImpl() }

    @available(macOS 26.0, *)
    private func buildTahoeImpl() {
        coordinator.minValue = minValue
        coordinator.maxValue = maxValue
        coordinator.value = doubleValue
        coordinator.isVertical = isVertical
        coordinator.chapterMarkers = chapterMarkers
        coordinator.onValueChanged = { [weak self] v in
            guard let self = self else { return }
            self.doubleValue = v
            self.onValueChanged?(v)
        }
        coordinator.onDragEnded = { [weak self] v in
            self?.onDragEnded?(v)
        }

        let hosting = NSHostingView(rootView: LiquidGlassSliderView(coordinator: coordinator))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.focusRingType = .none
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        hostView = hosting
    }

    private func buildLegacyImpl() {
        let legacy = LegacyGlassNSSlider()
        legacy.translatesAutoresizingMaskIntoConstraints = false
        legacy.minValue    = minValue
        legacy.maxValue    = maxValue
        legacy.doubleValue = doubleValue
        legacy.chapterMarkers = chapterMarkers
        if isVertical { legacy.isVertical = true }
        legacy.onValueChanged = { [weak self] v in self?.onValueChanged?(v) }
        legacy.onDragEnded    = { [weak self] v in self?.onDragEnded?(v) }
        addSubview(legacy)
        NSLayoutConstraint.activate([
            legacy.topAnchor.constraint(equalTo: topAnchor),
            legacy.bottomAnchor.constraint(equalTo: bottomAnchor),
            legacy.leadingAnchor.constraint(equalTo: leadingAnchor),
            legacy.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        hostView = legacy
    }

    // MARK: – Value / bounds propagation
    private func applyValue() {
        if #available(macOS 26.0, *) {
            // Already updated coordinator.value directly in doubleValue's didSet
        } else {
            (hostView as? LegacyGlassNSSlider)?.doubleValue = doubleValue
        }
    }

    private func applyBounds() {
        if #available(macOS 26.0, *) {
            coordinator.minValue = minValue
            coordinator.maxValue = maxValue
        } else {
            let l = hostView as? LegacyGlassNSSlider
            l?.minValue = minValue; l?.maxValue = maxValue
        }
    }

    /// Fraction (0...1) the slider would set if clicked at `point` (given in
    /// `contentView` coordinates). Mirrors each impl's click mapping so a
    /// timeline hover-preview time equals the time a click at that X seeks to
    /// — frame-accurate hover/click sync. Returns nil when the point is
    /// outside the slider's track bounds.
    func fraction(forContentViewPoint point: NSPoint, in contentView: NSView) -> Double? {
        let local = self.convert(point, from: contentView)
        let w = self.bounds.width
        guard w > 0 else { return nil }
        if local.x < 0 || local.x > w { return nil }
        if #available(macOS 26.0, *) {
            // Tahoe SwiftUI Slider: knob center tracks the click X proportionally.
            return min(max(Double(local.x / w), 0), 1)
        } else {
            // LegacyGlassNSSlider.mouseDown reserves 17px for the knob.
            let reserve: CGFloat = 17
            let u = w - reserve
            guard u > 0 else { return min(max(Double(local.x / w), 0), 1) }
            return min(max(Double((local.x - reserve / 2) / u), 0), 1)
        }
    }
}

// MARK: – Comparable clamping helper
private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}





