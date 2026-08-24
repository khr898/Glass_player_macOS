import Cocoa

// ---------------------------------------------------------------------------
// MARK: - Centralized Self-Healing App Data & Storage Directories
// ---------------------------------------------------------------------------

/// Centralized, robust app-data and watch_later folder management.
/// Automatically self-heals by creating missing directories with full intermediate paths.
extension MPVController {
    static func appDataDir() -> URL {
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let gpDir = appSupport.appendingPathComponent("GlassPlayer", isDirectory: true)
            do {
                try fm.createDirectory(at: gpDir, withIntermediateDirectories: true)
                return gpDir
            } catch {
                NSLog("[Storage] Failed creating Application Support directory: %@", error.localizedDescription)
            }
        }

        // Fallback 1: ~/.config/GlassPlayer
        let homeConfig = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("GlassPlayer", isDirectory: true)
        do {
            try fm.createDirectory(at: homeConfig, withIntermediateDirectories: true)
            return homeConfig
        } catch {
            NSLog("[Storage] Failed creating .config directory: %@", error.localizedDescription)
        }

        // Fallback 2: Temporary directory
        let tempDir = fm.temporaryDirectory.appendingPathComponent("GlassPlayer", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    @discardableResult
    static func ensureWatchLaterDirectoryExists() -> URL {
        let watchLaterURL = appDataDir().appendingPathComponent("watch_later", isDirectory: true)
        var isDir: ObjCBool = false
        let fm = FileManager.default
        if !fm.fileExists(atPath: watchLaterURL.path, isDirectory: &isDir) || !isDir.boolValue {
            do {
                try fm.createDirectory(at: watchLaterURL, withIntermediateDirectories: true)
                NSLog("[Storage] Created missing watch_later directory at: %@", watchLaterURL.path)
            } catch {
                NSLog("[Storage] Failed to create watch_later directory: %@", error.localizedDescription)
            }
        }
        return watchLaterURL
    }
}

// ---------------------------------------------------------------------------
// Track information parsed from mpv's track-list
// ---------------------------------------------------------------------------
struct TrackInfo {
    let id: Int
    let type: String          // "video", "audio", "sub"
    let title: String?
    let lang: String?
    let codec: String?
    var selected: Bool
    let label: String         // pre-computed at init

    init(id: Int, type: String, title: String?, lang: String?,
         codec: String?, selected: Bool) {
        self.id = id
        self.type = type
        self.title = title
        self.lang = lang
        self.codec = codec
        self.selected = selected

        // Pre-format display label once at creation
        var parts: [String] = []
        if let t = title, !t.isEmpty { parts.append(t) }
        if let l = lang, !l.isEmpty { parts.append("(\(l))") }
        if let c = codec, !c.isEmpty { parts.append("[\(c)]") }
        self.label = parts.isEmpty ? "\(type.capitalized) Track \(id)" : parts.joined(separator: " ")
    }
}

// ---------------------------------------------------------------------------
// Chapter information parsed from mpv's chapter-list
// ---------------------------------------------------------------------------
struct ChapterInfo: Equatable {
    let index: Int
    let title: String
    let time: Double // Start time in seconds
}

// ---------------------------------------------------------------------------
// Video information snapshot
// ---------------------------------------------------------------------------
struct VideoInfo {
    var filename: String = ""
    var fileFormat: String = ""
    var fileSize: Int64 = 0
    var duration: Double = 0
    var videoCodec: String = ""
    var width: Int64 = 0
    var height: Int64 = 0
    var fps: Double = 0
    var videoBitrate: Double = 0
    var hwdec: String = ""
    var pixelFormat: String = ""
    var colormatrix: String = ""
    var colorspace: String = ""
    var audioCodec: String = ""
    var audioSampleRate: Int64 = 0
    var audioChannels: Int64 = 0
    var audioBitrate: Double = 0
    // HDR / Dolby / Atmos detection
    var gamma: String = ""
    var primaries: String = ""
    var audioChannelLayout: String = ""
    var audioCodecDesc: String = ""
}

/// Content format badges detected from mpv properties.
/// Matches Apple TV / Infuse badge display.
struct FormatBadges {
    var isDolbyVision: Bool = false
    var isHDR10: Bool = false
    var isHLG: Bool = false
    var isDolbyAtmos: Bool = false
    var isProResRAW: Bool = false
    var isMetalFXActive: Bool = false
    var metalFXMode: String? = nil
    var isFrameInterpolationActive: Bool = false
    var interpolatedFPS: Double? = nil
    var channelLabel: String? = nil   // "5.1", "7.1", "Stereo"
    var resolution: String? = nil     // "4K", "1080p", "720p"
}

// ---------------------------------------------------------------------------
// Delegate protocol
// ---------------------------------------------------------------------------
protocol MPVControllerDelegate: AnyObject {
    func mpvPropertyChanged(_ name: String, value: Any?)
    func mpvFileLoaded()
    func mpvStartFile()       // Called when mpv begins loading a new file
    /// `error` is non-nil when mpv failed to load/decode (MPV_END_FILE_REASON_ERROR),
    /// nil on clean end-of-file. Lets the delegate surface a reason instead of a black window.
    func mpvPlaybackEnded(error: String?)
    func mpvTracksChanged(_ tracks: [TrackInfo])
    func mpvPlaybackRestarted()
    func mpvChaptersChanged(_ chapters: [ChapterInfo], currentChapter: Int)
}

extension MPVControllerDelegate {
    func mpvChaptersChanged(_ chapters: [ChapterInfo], currentChapter: Int) {}
}

// ---------------------------------------------------------------------------
// Anime4K shader presets (matches the Electron version exactly)
// ---------------------------------------------------------------------------
let kShaderPresets: [String: [String]] = [
    // ── HQ Presets (higher-end GPU: M1 Pro/Max, M2 Pro/Max, M3/M4) ──
    "Mode A (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_VL.glsl",
        "Anime4K_Upscale_CNN_x2_VL.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    "Mode B (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_Soft_VL.glsl",
        "Anime4K_Upscale_CNN_x2_VL.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    "Mode C (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Upscale_Denoise_CNN_x2_VL.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    "Mode A+A (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_VL.glsl",
        "Anime4K_Upscale_CNN_x2_VL.glsl",
        "Anime4K_Restore_CNN_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    "Mode B+B (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_Soft_VL.glsl",
        "Anime4K_Upscale_CNN_x2_VL.glsl",
        "Anime4K_Restore_CNN_Soft_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    "Mode C+A (HQ)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Upscale_Denoise_CNN_x2_VL.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Restore_CNN_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
    ],
    // ── Fast Presets (lower-end GPU: M1, M2, Intel) ──
    "Mode A (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    "Mode B (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_Soft_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    "Mode C (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Upscale_Denoise_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    "Mode A+A (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_Restore_CNN_S.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    "Mode B+B (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_Soft_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Restore_CNN_Soft_S.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
    "Mode C+A (Fast)": [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Upscale_Denoise_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Restore_CNN_S.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ],
]

// ---------------------------------------------------------------------------
// MPVController – manages mpv handle, render context, event loop & properties
// ---------------------------------------------------------------------------

class MPVController {

    var mpvHandle: OpaquePointer?
    var mpvRenderContext: OpaquePointer?
    /// CGL context reference – owned by ViewLayer's Metal pipeline.
    /// Used internally by mpv's render API (the only remaining OpenGL
    /// dependency). All display rendering uses Metal 3 via CAMetalLayer.
    var openGLContext: CGLContextObj?

    weak var delegate: MPVControllerDelegate?

    private var eventThread: Thread?
    private var lastTimePosDispatch: CFTimeInterval = 0
    private var eventLoopRunning = true
    /// Grace period after a new file starts — bypass time-pos throttle for first 2 s
    private var fileLoadedAt: CFTimeInterval = 0

    // Parsed track list (thread-safe protected wrapper)
    private let tracksLock = NSLock()
    private var _tracks: [TrackInfo] = []
    var tracks: [TrackInfo] {
        get {
            tracksLock.lock()
            defer { tracksLock.unlock() }
            return _tracks
        }
        set {
            tracksLock.lock()
            _tracks = newValue
            tracksLock.unlock()
        }
    }

    // Parsed chapter list (thread-safe protected wrapper)
    private let chaptersLock = NSLock()
    private var _chapters: [ChapterInfo] = []
    var chapters: [ChapterInfo] {
        get {
            chaptersLock.lock()
            defer { chaptersLock.unlock() }
            return _chapters
        }
        set {
            chaptersLock.lock()
            _chapters = newValue
            chaptersLock.unlock()
        }
    }
    private var _currentChapter: Int = -1
    var currentChapter: Int {
        get {
            chaptersLock.lock()
            defer { chaptersLock.unlock() }
            return _currentChapter
        }
        set {
            chaptersLock.lock()
            _currentChapter = newValue
            chaptersLock.unlock()
        }
    }
    // Current shader preset name (nil = none)
    var currentShaderPreset: String?
    // Whether shaders are available
    var shadersAvailable: Bool = false
    // Shader directory path
    var shaderDir: String?

    // MARK: - Initialization

    func initialize(ipcServer: String? = nil) {
        // 1. Create mpv handle
        mpvHandle = mpv_create()
        guard mpvHandle != nil else {
            fatalError("[MPV] Failed to create mpv instance")
        }

        if let ipc = ipcServer, !ipc.isEmpty {
            setOption("input-ipc-server", ipc)
        }

        // 2. Set critical options BEFORE mpv_initialize
        // ponytail: vo=libmpv — no display VO. We render via the libmpv render
        // API (mpv_render_context_create) into our own Metal view, so mpv must
        // NOT open its own window. vo=gpu-next (the previous value) is a display
        // VO: with it, mpv opened its own "<video> - mpv" window and routed the
        // video there, leaving the Glass Player view black. The render API is
        // the only output path; mpv.conf also documents this as the intent.
        setOption("vo", "libmpv")
        setOption("hwdec", "videotoolbox")
        setOption("hwdec-codecs", "all")
        setOption("hwdec-software-fallback", "yes")
        setOption("keep-open", "yes")
        setOption("input-default-bindings", "yes")
        setOption("input-vo-keyboard", "no")
        setOption("osc", "no")
        setOption("osd-level", "0")
        setOption("idle", "yes")
        setOption("force-window", "no")

        // Audio
        let aoChoice = UserDefaults.standard.string(forKey: "audioOutput") ?? "avfoundation"
        setOption("ao", aoChoice)
        setOption("audio-channels", "auto")
        setOption("audio-spdif", "")

        // Watch-later (auto-resume) — native mpv resume, same design as Windows port
        let watchLaterURL = Self.ensureWatchLaterDirectoryExists()
        let watchLaterDir = watchLaterURL.path
        setOption("watch-later-dir", watchLaterDir)
        setOption("watch-later-options", "start,vid,aid,sid,volume,speed")
        let resumeEnabled = UserDefaults.standard.object(forKey: "resumePlayback") as? Bool ?? true
        setOption("save-position-on-quit", resumeEnabled ? "yes" : "no")

        // Network streaming, fast seek & in-memory zero disk cache
        let cacheConfig = Self.slidingWindowCacheSettings()
        setOption("cache", "yes")
        setOption("cache-on-disk", "no")
        setOption("demuxer-cache-dir", "")
        setOption("demuxer-seekable-cache", cacheConfig.seekableCache)
        setOption("demuxer-max-bytes", cacheConfig.maxBytes)
        setOption("demuxer-max-back-bytes", cacheConfig.maxBackBytes)
        setOption("demuxer-readahead-secs", cacheConfig.readaheadSecs)
        setOption("cache-secs", cacheConfig.cacheSecs)
        setOption("hr-seek-framedrop", "yes")
        setOption("force-seekable", "yes")
        setOption("stream-lavf-o", Self.streamOptionsForURL(isURL: true))

        // Volume max 200%
        setOption("volume-max", "200")

        // Quality
        setOption("profile", "high-quality")
        setOption("video-sync", "display-resample")
        let initRefresh = Int(UniversalMetalRuntime.currentDisplayRefreshRate())
        setOption("override-display-fps", "\(initRefresh)")

        // Display P3 wide gamut – matches MacBook Pro's native panel gamut.
        // mpv renders in P3 colorspace with standard gamma for maximum color.
        // HDR tone mapping is handled by a conditional profile in mpv.conf.
        setOption("target-prim", "display-p3")

        // Try to load config file from bundle resources
        let execPath = ProcessInfo.processInfo.arguments.first ?? ""
        let macosDir = (execPath as NSString).deletingLastPathComponent
        let contentsDir = (macosDir as NSString).deletingLastPathComponent
        let configDir = (contentsDir as NSString)
            .appendingPathComponent("Resources")
            .appending("/configs")

        if FileManager.default.fileExists(atPath: configDir + "/mpv.conf") {
            setOption("config-dir", configDir)
            setOption("config", "yes")
            NSLog("[MPV] Loading config from: %@", configDir)
        }

        // Find shaders
        findShaders(contentsDir: contentsDir)

        // 3. Initialize mpv
        let err = mpv_initialize(mpvHandle!)
        if err < 0 {
            fatalError("[MPV] Failed to initialize: \(String(cString: mpv_error_string(err)))")
        }

        // 3.5  Apply any user-changed settings from the Settings UI.
        //      UserDefaults keys that map to mpv properties are applied here
        //      so they survive app restarts.
        applyUserDefaultsToMPV()

        // 4. Observe properties for UI updates
        observeProperty("time-pos", format: MPV_FORMAT_DOUBLE)
        observeProperty("duration", format: MPV_FORMAT_DOUBLE)
        observeProperty("pause", format: MPV_FORMAT_FLAG)
        observeProperty("media-title", format: MPV_FORMAT_STRING)
        observeProperty("video-params/w", format: MPV_FORMAT_INT64)
        observeProperty("video-params/h", format: MPV_FORMAT_INT64)
        observeProperty("video-out-params/dw", format: MPV_FORMAT_INT64)
        observeProperty("video-out-params/dh", format: MPV_FORMAT_INT64)
        observeProperty("speed", format: MPV_FORMAT_DOUBLE)
        observeProperty("volume", format: MPV_FORMAT_DOUBLE)
        observeProperty("mute", format: MPV_FORMAT_FLAG)
        observeProperty("track-list/count", format: MPV_FORMAT_INT64)
        observeProperty("sid", format: MPV_FORMAT_INT64)
        observeProperty("aid", format: MPV_FORMAT_INT64)
        observeProperty("chapters", format: MPV_FORMAT_INT64)
        observeProperty("chapter", format: MPV_FORMAT_INT64)
        observeProperty("chapter-list/count", format: MPV_FORMAT_INT64)

        // 5. Start event loop
        startEventLoop()

        // 6. Observe power state changes for AC/Battery dynamic switching
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePowerSourceChanged),
            name: UniversalMetalRuntime.powerSourceDidChangeNotification,
            object: nil
        )

        NSLog("[MPV] Initialized successfully")
    }

    @objc private func handlePowerSourceChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.applyBatterySaverMode()
        }
    }

    // MARK: - Shader Discovery

    private func findShaders(contentsDir: String) {
        let bundleShaders = contentsDir + "/Resources/shaders"
        let home = NSHomeDirectory()
        let candidates = [
            bundleShaders,
            home + "/.config/mpv/shaders",
            home + "/Library/Application Support/mpv/shaders",
            home + "/.mpv/shaders",
        ]
        for dir in candidates {
            if FileManager.default.fileExists(atPath: dir) {
                let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                if files.contains(where: { $0.contains("Anime4K") }) {
                    shaderDir = dir
                    shadersAvailable = true
                    NSLog("[MPV] Found Anime4K shaders in: %@", dir)
                    return
                }
            }
        }
        NSLog("[MPV] No Anime4K shaders found")
    }

    // MARK: - Rendering

    func shouldRenderUpdateFrame() -> Bool {
        guard let ctx = mpvRenderContext else { return false }
        let flags = mpv_render_context_update(ctx)
        return flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) > 0
    }

    /// Lock the offscreen CGL context used by mpv's render API.
    /// This context is NOT used for display – Metal handles all screen output.
    /// Called only for mpv frame-skip operations during edge-case recovery.
    func lockAndSetOpenGLContext() {
        guard let ctx = openGLContext else { return }
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
    }

    /// Unlock the offscreen CGL context after mpv render operations.
    func unlockOpenGLContext() {
        guard let ctx = openGLContext else { return }
        CGLUnlockContext(ctx)
    }

    // MARK: - Commands

    func loadFile(_ path: String) {
        command(["loadfile", path])
        command(["set", "pause", "no"])
    }

    func loadUrl(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = Self.normalizeInputURL(trimmed)
        command(["loadfile", normalized])
        command(["set", "pause", "no"])
    }

    func togglePause() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "cycle pause")
    }

    /// Set pause state explicitly (used by the pause-on-focus-loss setting,
    /// which must not cycle to avoid races with user key presses).
    func setPaused(_ paused: Bool) {
        setPropertyString("pause", paused ? "yes" : "no")
    }

    func stop() {
        command(["stop"])
    }

    func seek(by seconds: Double) {
        command(["seek", "\(seconds)", "relative"])
    }

    func seek(to position: Double) {
        command(["seek", "\(position)", "absolute"])
    }

    /// Fast keyframe seek for scrubbing — snaps to nearest keyframe (instant)
    func seekKeyframe(to position: Double) {
        command(["seek", "\(position)", "absolute+keyframes"])
    }

    func frameStep() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "frame-step")
    }

    func frameBackStep() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "frame-back-step")
    }

    /// Set mpv volume (0-200).
    /// Uses Accelerate vDSP clamp (Phase 1C: SIMD/Accelerate Abstraction)
    func setVolume(_ volume: Double) {
        guard let handle = mpvHandle else { return }
        var vol = clampRangeAccelerate(volume, lower: 0, upper: 200)
        mpv_set_property(handle, "volume", MPV_FORMAT_DOUBLE, &vol)
    }

    func getVolume() -> Double {
        guard let handle = mpvHandle else { return 100 }
        var vol: Double = 100
        mpv_get_property(handle, "volume", MPV_FORMAT_DOUBLE, &vol)
        return vol
    }

    func toggleMute() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "cycle mute")
    }

    func setSpeed(_ speed: Double) {
        guard let handle = mpvHandle else { return }
        var s = clampRangeAccelerate(speed, lower: 0.25, upper: 4.0)
        mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &s)
    }

    func adjustAudioDelay(by delta: Double) {
        command(["add", "audio-delay", "\(delta)"])
    }

    func setAudioDelay(_ delay: Double) {
        guard let handle = mpvHandle else { return }
        var d = delay
        mpv_set_property(handle, "audio-delay", MPV_FORMAT_DOUBLE, &d)
    }

    func getAudioDelay() -> Double {
        guard let handle = mpvHandle else { return 0 }
        var d: Double = 0
        mpv_get_property(handle, "audio-delay", MPV_FORMAT_DOUBLE, &d)
        return d
    }

    func getSpeed() -> Double {
        guard let handle = mpvHandle else { return 1.0 }
        var s: Double = 1.0
        mpv_get_property(handle, "speed", MPV_FORMAT_DOUBLE, &s)
        return s
    }

    func getPropertyDouble(_ name: String) -> Double {
        guard let handle = mpvHandle else { return 0 }
        var val: Double = 0
        mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &val)
        return val
    }

    func showText(_ text: String, duration: Int = 2000) {
        command(["show-text", text, "\(duration)"])
    }

    // MARK: - Track Selection

    func cycleSubtitle() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "cycle sub")
    }

    func cycleAudio() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "cycle audio")
    }

    func setSubTrack(_ id: Int) {
        guard let handle = mpvHandle else { return }
        var val = Int64(id)
        mpv_set_property(handle, "sid", MPV_FORMAT_INT64, &val)
    }

    func disableSubtitles() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "set sid no")
    }

    func setAudioTrack(_ id: Int) {
        guard let handle = mpvHandle else { return }
        var val = Int64(id)
        mpv_set_property(handle, "aid", MPV_FORMAT_INT64, &val)
    }

    func toggleSubVisibility() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "cycle sub-visibility")
    }

    /// Add an external subtitle file.
    // ponytail: no explicit refreshTrackList — mpv fires track-list/count on add,
    // which the event-loop observer forwards. Calling refresh here reads the
    // pre-add state (race). Observer self-corrects within a frame.
    func addExternalSubtitle(_ path: String) {
        command(["sub-add", path])
    }

    /// Add an external audio file. See addExternalSubtitle re: refresh race.
    func addExternalAudio(_ path: String) {
        command(["audio-add", path])
    }

    /// Set mpv software brightness (-100 to 100)
    /// Set mpv software brightness (-100 to 100)
    /// Uses Accelerate vDSP clamp (Phase 1C: SIMD/Accelerate Abstraction)
    func setBrightness(_ value: Double) {
        guard let handle = mpvHandle else { return }
        var v = clampRangeAccelerate(value, lower: -100, upper: 100)
        mpv_set_property(handle, "brightness", MPV_FORMAT_DOUBLE, &v)
    }

    func getBrightness() -> Double {
        guard let handle = mpvHandle else { return 0 }
        var v: Double = 0
        mpv_get_property(handle, "brightness", MPV_FORMAT_DOUBLE, &v)
        return v
    }

    /// Return (displayWidth, displayHeight) from video-out-params.
    /// These account for pixel aspect ratio AND video-aspect-override.
    /// Falls back to video-params/w,h if out-params unavailable.
    func getDisplayDimensions() -> (width: Int64, height: Int64) {
        guard let handle = mpvHandle else { return (0, 0) }
        var dw: Int64 = 0
        var dh: Int64 = 0
        mpv_get_property(handle, "video-out-params/dw", MPV_FORMAT_INT64, &dw)
        mpv_get_property(handle, "video-out-params/dh", MPV_FORMAT_INT64, &dh)
        if dw > 0 && dh > 0 { return (dw, dh) }
        // Fallback to coded dimensions
        mpv_get_property(handle, "video-params/w", MPV_FORMAT_INT64, &dw)
        mpv_get_property(handle, "video-params/h", MPV_FORMAT_INT64, &dh)
        return (dw, dh)
    }

    /// Set aspect ratio override (empty string = auto)
    func setAspectOverride(_ aspect: String) {
        guard let handle = mpvHandle else { return }
        if aspect.isEmpty || aspect == "auto" {
            mpv_command_string(handle, "set video-aspect-override -1")
        } else {
            mpv_command_string(handle, "set video-aspect-override \(aspect)")
        }
    }

    func prevFile() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "playlist-prev")
    }

    func nextFile() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "playlist-next")
    }

    // MARK: - Track List Parsing

    func refreshTrackList() {
        guard let handle = mpvHandle else { return }
        var count: Int64 = 0
        mpv_get_property(handle, "track-list/count", MPV_FORMAT_INT64, &count)

        var newTracks: [TrackInfo] = []
        for i in 0..<Int(count) {
            let prefix = "track-list/\(i)"

            // ponytail: a track can be removed between count and per-index read.
            // Check the id read's return code; on error skip the index instead of
            // appending a Track 0 · unknown phantom entry.
            var trackId: Int64 = 0
            let idOk = mpv_get_property(handle, "\(prefix)/id", MPV_FORMAT_INT64, &trackId) >= 0
            guard idOk,
                  let type = getString("\(prefix)/type"), !type.isEmpty else {
                continue
            }
            let title = getString("\(prefix)/title")
            let lang = getString("\(prefix)/lang")
            let codec = getString("\(prefix)/codec")

            var sel: Int32 = 0
            mpv_get_property(handle, "\(prefix)/selected", MPV_FORMAT_FLAG, &sel)

            newTracks.append(TrackInfo(
                id: Int(trackId),
                type: type,
                title: title,
                lang: lang,
                codec: codec,
                selected: sel != 0
            ))
        }
        tracks = newTracks
        let snapshot = newTracks
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.mpvTracksChanged(snapshot)
        }
    }

    // MARK: - Chapter List Parsing & Navigation

    func refreshChapterList() {
        guard let handle = mpvHandle else { return }
        var count: Int64 = 0
        mpv_get_property(handle, "chapters", MPV_FORMAT_INT64, &count)

        var newChapters: [ChapterInfo] = []
        for i in 0..<Int(count) {
            let prefix = "chapter-list/\(i)"
            var timeVal: Double = 0.0
            let timeOk = mpv_get_property(handle, "\(prefix)/time", MPV_FORMAT_DOUBLE, &timeVal) >= 0
            let title = getString("\(prefix)/title") ?? "Chapter \(i + 1)"

            newChapters.append(ChapterInfo(
                index: i,
                title: title,
                time: timeOk ? timeVal : 0.0
            ))
        }
        chapters = newChapters

        var curr: Int64 = -1
        mpv_get_property(handle, "chapter", MPV_FORMAT_INT64, &curr)
        currentChapter = Int(curr)

        let snapshot = newChapters
        let current = Int(curr)
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.mpvChaptersChanged(snapshot, currentChapter: current)
        }
    }

    func nextChapter() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "add chapter 1")
    }

    func prevChapter() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "add chapter -1")
    }

    func setChapter(_ index: Int) {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "set chapter \(index)")
    }

    func getString(_ name: String) -> String? {
        guard let handle = mpvHandle else { return nil }
        guard let cstr = mpv_get_property_string(handle, name) else { return nil }
        // ponytail: empty C string → return nil without allocating a Swift String.
        if cstr[0] == 0 { mpv_free(cstr); return nil }
        let str = String(cString: cstr)
        mpv_free(cstr)
        return str
    }

    // MARK: - Video Info

    func getVideoInfo() -> VideoInfo {
        var info = VideoInfo()
        // ponytail: bail on torn-down handle — getters below would deref NULL.
        // Returns a zeroed VideoInfo; callers (badges, info panel) render empty.
        guard let handle = mpvHandle else { return info }
        info.filename = getString("filename") ?? ""
        info.fileFormat = getString("file-format") ?? ""

        var fileSize: Int64 = 0
        mpv_get_property(handle, "file-size", MPV_FORMAT_INT64, &fileSize)
        info.fileSize = fileSize

        var dur: Double = 0
        mpv_get_property(handle, "duration", MPV_FORMAT_DOUBLE, &dur)
        info.duration = dur

        info.videoCodec = getString("video-codec") ?? ""

        var w: Int64 = 0, h: Int64 = 0
        mpv_get_property(handle, "width", MPV_FORMAT_INT64, &w)
        mpv_get_property(handle, "height", MPV_FORMAT_INT64, &h)
        info.width = w
        info.height = h

        var fps: Double = 0
        mpv_get_property(handle, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &fps)
        info.fps = fps

        var vbr: Double = 0
        mpv_get_property(handle, "video-bitrate", MPV_FORMAT_DOUBLE, &vbr)
        info.videoBitrate = vbr

        info.hwdec = getString("hwdec-current") ?? "none"
        info.pixelFormat = getString("video-params/pixelformat") ?? ""
        info.colormatrix = getString("video-params/colormatrix") ?? ""
        info.colorspace = getString("video-params/colorlevels") ?? ""
        info.gamma = getString("video-params/gamma") ?? ""
        info.primaries = getString("video-params/primaries") ?? ""

        info.audioCodec = getString("audio-codec-name") ?? ""
        info.audioCodecDesc = getString("audio-codec") ?? ""
        info.audioChannelLayout = getString("audio-params/channels") ?? ""

        var sr: Int64 = 0
        mpv_get_property(handle, "audio-params/samplerate", MPV_FORMAT_INT64, &sr)
        info.audioSampleRate = sr

        var ch: Int64 = 0
        mpv_get_property(handle, "audio-params/channel-count", MPV_FORMAT_INT64, &ch)
        info.audioChannels = ch

        var abr: Double = 0
        mpv_get_property(handle, "audio-bitrate", MPV_FORMAT_DOUBLE, &abr)
        info.audioBitrate = abr

        return info
    }

    func formatResolution(w: Int64, h: Int64) -> String {
        guard w > 0, h > 0 else { return "Unknown" }
        let standards: [(name: String, w: Int64, h: Int64)] = [
            ("4K", 3840, 2160),
            ("1600p", 2560, 1600),
            ("1440p", 2560, 1440),
            ("1200p", 1920, 1200),
            ("1080p", 1920, 1080),
            ("900p", 1600, 900),
            ("768p", 1024, 768),
            ("720p", 1280, 720),
            ("576p", 1024, 576),
            ("540p", 960, 540),
            ("480p", 854, 480),
            ("360p", 640, 360)
        ]

        for std in standards {
            let hDiff = abs(Double(h - std.h)) / Double(std.h)
            let wDiff = abs(Double(w - std.w)) / Double(std.w)
            if hDiff <= 0.03 || wDiff <= 0.03 {
                return std.name
            }
        }
        return "\(h)p"
    }

    /// Detect whether video stream is Apple ProRes RAW (hardware decoded on Apple Silicon via VideoToolbox / FFmpeg 9).
    static func detectProResRAW(codec: String, pixelFormat: String) -> Bool {
        let c = codec.lowercased()
        let p = pixelFormat.lowercased()
        if c.contains("prores_raw") || c.contains("prores raw") || c.contains("apv") {
            return true
        }
        if p.contains("prores_raw") || p.contains("apv") {
            return true
        }
        return false
    }

    /// Detect format badges from current media properties.
    /// Mimics Apple TV / Infuse format badge detection.
    func getFormatBadges() -> FormatBadges {
        let info = getVideoInfo()
        var badges = FormatBadges()

        // ── Resolution badge ──
        if info.width > 0 && info.height > 0 {
            badges.resolution = formatResolution(w: info.width, h: info.height)
        }

        // ── Apple ProRes RAW detection ──
        if Self.detectProResRAW(codec: info.videoCodec, pixelFormat: info.pixelFormat) {
            badges.isProResRAW = true
        } else {
            for track in tracks where track.type == "video" {
                if let codec = track.codec, Self.detectProResRAW(codec: codec, pixelFormat: "") {
                    badges.isProResRAW = true
                    break
                }
            }
        }

        // ── HDR / Dolby Vision detection ──
        // Dolby Vision: pixelformat contains "dovi" or codec is HEVC with DV profile,
        // or video-params/gamma is "pq" with BT.2020 primaries and DV metadata present
        let pixFmt = info.pixelFormat.lowercased()
        let gamma = info.gamma.lowercased()
        let primaries = info.primaries.lowercased()
        let videoCodec = info.videoCodec.lowercased()

        // Check for Dolby Vision: look for DV-specific pixel formats or codec profiles
        if pixFmt.contains("dovi") || pixFmt.contains("dvhe") || pixFmt.contains("dvh1") {
            badges.isDolbyVision = true
        } else if videoCodec.contains("dolby vision") || videoCodec.contains("dovi") {
            badges.isDolbyVision = true
        }
        // Also check track codec from track-list for DV profile
        if !badges.isDolbyVision {
            for track in tracks where track.type == "video" {
                if let codec = track.codec?.lowercased() {
                    if codec.contains("dovi") || codec.contains("dvhe") || codec.contains("dvh1") || codec.contains("dolby vision") {
                        badges.isDolbyVision = true
                        break
                    }
                }
            }
        }

        // HDR10: PQ transfer + BT.2020 primaries (but not DV)
        if gamma == "pq" && primaries.contains("bt.2020") {
            if !badges.isDolbyVision {
                badges.isHDR10 = true
            }
        }

        // HLG: Hybrid Log-Gamma
        if gamma == "hlg" {
            badges.isHLG = true
        }

        // ── Audio: Dolby Atmos detection ──
        let aCodec = info.audioCodec.lowercased()
        let aDesc = info.audioCodecDesc.lowercased()
        let aLayout = info.audioChannelLayout.lowercased()

        // E-AC3 JOC = Dolby Atmos over DD+
        // TrueHD with 7.1+ channels = Atmos (TrueHD is the lossless Atmos carrier)
        if aCodec.contains("eac3") || aDesc.contains("e-ac-3") || aDesc.contains("enhanced ac-3") {
            // E-AC3 can carry Atmos (JOC). Channel count > 6 or object metadata = Atmos
            // ponytail: was always-true (both branches set Atmos) — stereo E-AC3 without
            // JOC was mislabeled. Now only flag when JOC/Atmos metadata or >6 channels.
            if info.audioChannels > 6 || aDesc.contains("atmos") || aDesc.contains("joc") {
                badges.isDolbyAtmos = true
            }
        } else if aCodec.contains("truehd") || aDesc.contains("truehd") {
            // TrueHD is always Atmos on Blu-ray when 7.1+
            if info.audioChannels >= 8 {
                badges.isDolbyAtmos = true
            }
        }

        // ── Channel layout label ──
        if aLayout.contains("7.1") { badges.channelLabel = "7.1" }
        else if aLayout.contains("5.1") { badges.channelLabel = "5.1" }
        else if info.audioChannels >= 8 { badges.channelLabel = "7.1" }
        else if info.audioChannels >= 6 { badges.channelLabel = "5.1" }
        else if info.audioChannels == 2 { badges.channelLabel = "Stereo" }
        else if info.audioChannels == 1 { badges.channelLabel = "Mono" }

        return badges
    }

    // MARK: - Anime4K Shader Presets

    /// True when Anime4K ×2 upscale shaders should run for `sourceMax` on a
    /// screen whose larger axis is `displayMax` (backing pixels).
    ///
    /// Resource cap: the render target (ViewLayer's IOSurface FBO) is sized to
    /// the window backing pixels (≤ screen), and mpv renders into it at that
    /// size — so the pipeline NEVER renders more pixels than the window, no
    /// matter what the shader's ×2 intermediate is. The cap below is a second
    /// guard: halt the ×2 stages when the source already meets/exceeds the
    /// screen, because ×2-then-downscale-to-window adds no visible detail there
    /// and only burns GPU.
    ///
    /// The previous gate was `sourceMax * 2 <= displayMax`, which halted ×2
    /// whenever the ×2 intermediate would exceed the screen — that killed
    /// Anime4K on every sub-4K screen (1080p on 1440p, 1440p on 4K, …) so the
    /// badge never showed an upscale arrow and the shaders underperformed.
    /// The intermediate overshoot is mpv-internal and bounded by the FBO on
    /// output, so it is safe; what matters is whether the SOURCE is smaller
    /// than the screen (upscaling could help) or not.
    static func shouldUpscale(sourceMax: Int64, displayMax: Int64) -> Bool {
        guard sourceMax > 0, displayMax > 0 else { return false }
        return sourceMax < displayMax
    }

    func applyShaderPreset(_ preset: String, displayMax: Int64) -> Bool {
        guard let dir = shaderDir else { return false }
        guard var shaderNames = kShaderPresets[preset] else { return false }

        let info = getVideoInfo()
        let sourceMax = max(info.width, info.height)
        let upscale = MPVController.shouldUpscale(sourceMax: sourceMax, displayMax: displayMax)
        if !upscale {
            // Drop the res-changing stages; keep Restore/Clamp/Denoise enhancers.
            // AutoDownscalePre without a following Upscale only loses resolution.
            shaderNames = shaderNames.filter { !$0.contains("Upscale") && !$0.contains("AutoDownscalePre") }
        }

        // GPU-tier swap: fall back from VL to L for high-res sources to prevent GPU starvation
        if info.height >= 1536 {
            shaderNames = shaderNames.map { $0.replacingOccurrences(of: "_VL.glsl", with: "_L.glsl") }
            NSLog("[MPV] Height %d >= 1536, falling back VL→L.", info.height)
        }

        let paths = shaderNames
            .map { "\(dir)/\($0)" }
            .filter { FileManager.default.fileExists(atPath: $0) }

        guard !paths.isEmpty else { return false }

        let joined = paths.joined(separator: ":")
        guard mpvHandle != nil else { return false }
        // ponytail: use safe array API instead of interpolated command string —
        // avoids breakage if a shader path contains a quote or colon.
        command(["change-list", "glsl-shaders", "set", joined])
        currentShaderPreset = preset
        NSLog("[MPV] Applied shader preset: %@ (%d shaders, upscale=%d)", preset, paths.count, upscale ? 1 : 0)
        return true
    }

    func clearShaders() {
        guard let handle = mpvHandle else { return }
        mpv_command_string(handle, "change-list glsl-shaders clr \"\"")
        currentShaderPreset = nil
        NSLog("[MPV] Shaders cleared")
    }

    // MARK: - Property observation

    private func observeProperty(_ name: String, format: mpv_format) {
        mpv_observe_property(mpvHandle!, 0, name, format)
    }

    // MARK: - Event loop

    private func startEventLoop() {
        eventThread = Thread { [weak self] in
            while let self = self, self.eventLoopRunning {
                guard let handle = self.mpvHandle else { break }
                // ponytail: block indefinitely (-1). The loop exits on
                // MPV_EVENT_SHUTDOWN or when shutdown() flips eventLoopRunning
                // and calls mpv_wakeup to unblock this wait. Eliminates the
                // permanent 1Hz idle wakeup the 1s timeout caused.
                guard let event = mpv_wait_event(handle, -1) else { continue }
                let eventID = event.pointee.event_id

                if eventID == MPV_EVENT_SHUTDOWN {
                    NSLog("[MPV] Shutdown event received")
                    break
                }
                if eventID == MPV_EVENT_NONE { continue }

                switch eventID {
                case MPV_EVENT_START_FILE:
                    DispatchQueue.main.async { [weak self] in self?.delegate?.mpvStartFile() }

                case MPV_EVENT_FILE_LOADED:
                    self.fileLoadedAt = CACurrentMediaTime()
                    self.refreshTrackList()
                    self.refreshChapterList()
                    DispatchQueue.main.async { [weak self] in self?.delegate?.mpvFileLoaded() }

                case MPV_EVENT_PLAYBACK_RESTART:
                    DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPlaybackRestarted() }

                case MPV_EVENT_END_FILE:
                    var endError: String? = nil
                    if let endData = event.pointee.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                        if endData.reason == MPV_END_FILE_REASON_ERROR {
                            endError = String(cString: mpv_error_string(endData.error))
                            NSLog("[MPV] Playback ended with error: %@", endError ?? "")
                        }
                    }
                    DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPlaybackEnded(error: endError) }

                case MPV_EVENT_PROPERTY_CHANGE:
                    let prop = event.pointee.data.assumingMemoryBound(
                        to: mpv_event_property.self
                    ).pointee
                    guard let cName = prop.name else { break }  // UnsafePointer<CChar> — no heap allocation

                    if strcmp(cName, "track-list/count") == 0
                        || strcmp(cName, "sid") == 0
                        || strcmp(cName, "aid") == 0 {
                        self.refreshTrackList()
                    }
                    if strcmp(cName, "chapters") == 0
                        || strcmp(cName, "chapter-list/count") == 0
                        || strcmp(cName, "chapter") == 0 {
                        self.refreshChapterList()
                    }

                    switch prop.format {
                    case MPV_FORMAT_DOUBLE:
                        let val = prop.data?.assumingMemoryBound(to: Double.self).pointee
                        // ponytail: dispatch EVERY time-pos to the delegate (was
                        // throttled to ~30Hz with a 33ms floor, which left the
                        // timeline knob / mouse-hover thumbnail up to a frame
                        // behind the video). time-pos is mpv's per-frame reported
                        // time; passing each one through keeps the UI frame-accurate.
                        // Main-thread cost is one async dispatch + a Double write.
                        let name = String(cString: cName)
                        DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPropertyChanged(name, value: val) }
                    case MPV_FORMAT_FLAG:
                        let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee
                        let name = String(cString: cName)
                        DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPropertyChanged(name, value: val) }
                    case MPV_FORMAT_INT64:
                        let val = prop.data?.assumingMemoryBound(to: Int64.self).pointee
                        let name = String(cString: cName)
                        DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPropertyChanged(name, value: val) }
                    case MPV_FORMAT_STRING:
                        if let cstr = prop.data?.assumingMemoryBound(
                            to: UnsafePointer<CChar>?.self
                        ).pointee {
                            let name = String(cString: cName)
                            let val = String(cString: cstr)
                            DispatchQueue.main.async { [weak self] in self?.delegate?.mpvPropertyChanged(name, value: val) }
                        }
                    default:
                        break
                    }

                default:
                    break
                }
            }
            self?.eventLoopExited.signal()
        }
        eventThread?.name = "com.glassplayer.mpv-event"
        eventThread?.qualityOfService = .userInitiated
        eventThread?.start()
    }

    // MARK: - Shutdown

    private let eventLoopExited = DispatchSemaphore(value: 0)

    func shutdown() {
        // 1. Immediately stop playback and abort active network demuxers / stream downloads
        command(["stop"])

        // 2. Signal event loop to exit
        eventLoopRunning = false
        if let handle = mpvHandle {
            mpv_wakeup(handle)  // unblock mpv_wait_event
        }

        // Keep local references for the background block to avoid referencing `self` if it gets freed
        let handleToDestroy = mpvHandle
        let contextToDestroy = mpvRenderContext
        let threadToJoin = eventThread
        let exitedSemaphore = eventLoopExited

        mpvHandle = nil
        mpvRenderContext = nil
        eventThread = nil
        openGLContext = nil

        // 2. Offload the heavy waiting and destruction to the maintenance background queue
        // so the main thread never blocks during window teardown.
        UniversalSiliconQoS.maintenance.async {
            if threadToJoin != nil {
                // ponytail: wait without timeout. The event thread always exits
                // promptly after mpv_wakeup (it receives SHUTDOWN or wakes with
                // NONE, sees eventLoopRunning==false, and signals). The prior
                // 2s timeout could fire while the thread was still inside
                // mpv_wait_event, letting mpv_terminate_destroy free the handle
                // out from under it → use-after-free. No timeout = no race.
                exitedSemaphore.wait()
            }
            if let ctx = contextToDestroy {
                mpv_render_context_set_update_callback(ctx, nil, nil)
                mpv_render_context_free(ctx)
            }
            if let handle = handleToDestroy {
                mpv_terminate_destroy(handle)
            }
            NSLog("[MPV] Background shutdown complete")
        }
    }

    // MARK: - Helpers

    /// Take a screenshot of the current video frame to a file.
    /// Returns true if the command was sent successfully.
    func screenshotToFile(_ path: String) -> Bool {
        guard mpvHandle != nil else { return false }
        let rc = command(["screenshot-to-file", path, "video"])
        if rc < 0 {
            NSLog("[MPV] screenshot-to-file failed: %s", mpv_error_string(rc))
            return false
        }
        return true
    }

    /// Send command to mpv using safe array API (no string escaping needed).
    /// Uses stack-based withCString to avoid heap allocation per argument.
    /// Returns mpv error code (>= 0 = success); callers may discard.
    @discardableResult
    private func command(_ args: [String]) -> Int32 {
        guard let handle = mpvHandle else { return MPV_ERROR_UNINITIALIZED.rawValue }
        // Fast path for common 1-3 argument commands (avoids array heap allocation)
        switch args.count {
        case 1:
            var rc: Int32 = 0
            args[0].withCString { a0 in
                var ptrs: [UnsafePointer<CChar>?] = [a0, nil]
                rc = mpv_command(handle, &ptrs)
            }
            return rc
        case 2:
            var rc: Int32 = 0
            args[0].withCString { a0 in
                args[1].withCString { a1 in
                    var ptrs: [UnsafePointer<CChar>?] = [a0, a1, nil]
                    rc = mpv_command(handle, &ptrs)
                }
            }
            return rc
        case 3:
            var rc: Int32 = 0
            args[0].withCString { a0 in
                args[1].withCString { a1 in
                    args[2].withCString { a2 in
                        var ptrs: [UnsafePointer<CChar>?] = [a0, a1, a2, nil]
                        rc = mpv_command(handle, &ptrs)
                    }
                }
            }
            return rc
        default:
            // Fallback for 4+ args (rare) — heap allocate via strdup.
            // ponytail: strdup returns nil on OOM — guard instead of force-unwrapping
            // (this app actively monitors memory pressure; a storm could OOM here).
            let cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            if cArgs.contains(where: { $0 == nil }) {
                cArgs.forEach { if let p = $0 { free(p) } }
                NSLog("[MPV] command aborted: strdup OOM for %@", args.first ?? "")
                return MPV_ERROR_NOMEM.rawValue
            }
            var cPointers: [UnsafePointer<CChar>?] = cArgs.map { UnsafePointer($0) }
            cPointers.append(nil)
            let rc = mpv_command(handle, &cPointers)
            cArgs.forEach { free($0) }
            return rc
        }
    }

    func setOption(_ name: String, _ value: String) {
        let err = mpv_set_option_string(mpvHandle, name, value)
        if err < 0 {
            NSLog("[MPV] Warning: failed to set %@=%@: %s", name, value,
                  mpv_error_string(err))
        }
    }

    static func normalizeInputURL(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        // Local file paths (absolute / or home ~) are returned as-is
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return trimmed
        }

        // Add scheme if missing (default http:// for localhost / local IPs, https:// for remote hosts)
        if !trimmed.contains("://") {
            if trimmed.hasPrefix("localhost") || trimmed.hasPrefix("127.0.0.1") || trimmed.hasPrefix("192.168.") || trimmed.hasPrefix("10.") {
                trimmed = "http://" + trimmed
            } else {
                trimmed = "https://" + trimmed
            }
        }

        // Handle URL sanitization:
        // Any '%' not followed by 2 hex digits (i.e. not a valid percent escape) is converted to '%25'
        var sanitized = trimmed
        if sanitized.contains("%") {
            if let regex = try? NSRegularExpression(pattern: "%(?![0-9A-Fa-f]{2})", options: []) {
                let range = NSRange(location: 0, length: (sanitized as NSString).length)
                sanitized = regex.stringByReplacingMatches(in: sanitized, options: [], range: range, withTemplate: "%25")
            }
        }

        // Allowed character set includes URL path, query, and fragment allowed characters, PLUS '%'
        // so existing valid '%XX' sequences are preserved and not double-encoded.
        var allowed = CharacterSet.urlFragmentAllowed
            .union(.urlQueryAllowed)
            .union(.urlPathAllowed)
        allowed.insert(charactersIn: "%")

        if let encoded = sanitized.addingPercentEncoding(withAllowedCharacters: allowed) {
            return encoded
        }

        return sanitized
    }

    /// Returns FFmpeg stream options for network vs local playback.
    /// URL streams use reconnect=1,reconnect_at_eof=1,reconnect_delay_max=2 without reconnect_streamed=1
    /// so that HTTP 206 Partial Content Range seeks jump immediately instead of draining linearly.
    static func streamOptionsForURL(isURL: Bool) -> String {
        if isURL {
            return "fflags=+fastseek,reconnect=1,reconnect_at_eof=1,reconnect_delay_max=2"
        } else {
            return "fflags=+fastseek"
        }
    }

    /// Agile sliding-window cache settings for remote streaming.
    /// Caps RAM usage to ~150MB per window (safe for 8GB/16GB unified memory Macs)
    /// while enabling instant seeking via demuxer-seekable-cache.
    static func slidingWindowCacheSettings() -> (maxBytes: String, maxBackBytes: String, readaheadSecs: String, cacheSecs: String, seekableCache: String) {
        return (
            maxBytes: "150MiB",
            maxBackBytes: "50MiB",
            readaheadSecs: "20",
            cacheSecs: "30",
            seekableCache: "yes"
        )
    }

    /// Apply dedicated streaming demuxer parameters for remote URLs vs local files.
    func configureNetworkDemuxer(isURL: Bool) {
        if isURL {
            let config = Self.slidingWindowCacheSettings()
            setPropertyString("demuxer-seekable-cache", config.seekableCache)
            setPropertyString("demuxer-max-bytes", config.maxBytes)
            setPropertyString("demuxer-max-back-bytes", config.maxBackBytes)
            setPropertyString("demuxer-readahead-secs", config.readaheadSecs)
            setPropertyString("cache-secs", config.cacheSecs)
            setPropertyString("cache-on-disk", "no")
            setPropertyString("force-seekable", "yes")
            setPropertyString("stream-lavf-o", Self.streamOptionsForURL(isURL: true))
        } else {
            let ud = UserDefaults.standard
            let cacheMB = (ud.object(forKey: "cacheSizeMB") as? String) ?? "150 MB"
            let backMB = (ud.object(forKey: "cacheBackMB") as? String) ?? "50 MB"
            let readahead = (ud.object(forKey: "readaheadSecs") as? String) ?? "20"
            let cacheSecs = (ud.object(forKey: "cacheSecs") as? String) ?? "30"
            setPropertyString("demuxer-seekable-cache", "yes")
            setPropertyString("demuxer-max-bytes", cacheMB.replacingOccurrences(of: " MB", with: "MiB").replacingOccurrences(of: "MB", with: "MiB"))
            setPropertyString("demuxer-max-back-bytes", backMB.replacingOccurrences(of: " MB", with: "MiB").replacingOccurrences(of: "MB", with: "MiB"))
            setPropertyString("demuxer-readahead-secs", readahead)
            setPropertyString("cache-secs", cacheSecs)
            setPropertyString("cache-on-disk", "no")
            setPropertyString("stream-lavf-o", Self.streamOptionsForURL(isURL: false))
        }
    }

    /// Set an mpv property at runtime (after mpv_initialize).
    /// Use this for live settings changes from the Settings UI.
    func setPropertyString(_ name: String, _ value: String) {
        guard let handle = mpvHandle else { return }
        // Strip trailing '%' — some UI controls store e.g. "200%" but
        // mpv expects a plain number for numeric properties.
        let cleanValue = value.hasSuffix("%") ? String(value.dropLast()) : value
        let err = mpv_set_property_string(handle, name, cleanValue)
        if err < 0 {
            // Silently ignore "property not found" (MPV_ERROR_PROPERTY_NOT_FOUND = -8)
            // — some mpv versions don't support every property (e.g. tone-mapping-mode)
            if err != -8 {
                NSLog("[MPV] Warning: failed to set property %@=%@: %s", name, cleanValue,
                      mpv_error_string(err))
            }
        }
    }

    /// Dynamically update display refresh rate when the active window moves to a different screen.
    func updateDisplayFPS(_ newRefreshRate: Double) {
        guard newRefreshRate > 0 else { return }
        let fpsInt = Int(newRefreshRate.rounded())
        setPropertyString("override-display-fps", "\(fpsInt)")
    }

    /// Apply all user-changed settings from UserDefaults to the mpv instance.
    /// Called once after mpv_initialize so that settings survive restarts.
    private func applyUserDefaultsToMPV() {
        let ud = UserDefaults.standard

        // Map of UserDefaults key → (mpv property, isBool, isMiB)
        let settings: [(key: String, mpv: String, isBool: Bool, isMiB: Bool)] = [
            ("hwdec",               "hwdec",                false, false),
            ("hwdecCodecs",         "hwdec-codecs",         false, false),
            ("screenshotFormat",    "screenshot-format",    false, false),
            ("screenshotJpegQuality","screenshot-jpeg-quality",false,false),
            ("debandEnabled",       "deband",               true,  false),
            ("debandIterations",    "deband-iterations",    false, false),
            ("debandThreshold",     "deband-threshold",     false, false),
            ("debandRange",         "deband-range",         false, false),
            ("debandGrain",         "deband-grain",         false, false),
            ("volumeMax",           "volume-max",           false, false),
            ("audioOutput",         "ao",                   false, false),
            ("audioChannels",       "audio-channels",       false, false),
            ("audioPassthrough",    "audio-spdif",          false, false),
            ("resumePlayback",      "save-position-on-quit",true,  false),
            ("audioDelay",          "audio-delay",          false, false),
            ("audioLang",           "alang",                false, false),
            ("defaultVolume",       "volume",               false, false),
            ("subAutoLoad",         "sub-auto",             false, false),
            ("subLang",             "slang",                false, false),
            ("subFontSize",         "sub-font-size",        false, false),
            ("subFont",             "sub-font",             false, false),
            ("subPosition",         "sub-pos",              false, false),
            ("subBorderSize",       "sub-border-size",      false, false),
            ("subShadowOffset",     "sub-shadow-offset",    false, false),
            ("subAssOverride",      "sub-ass-override",     false, false),
            ("cacheEnabled",        "cache",                true,  false),
            ("cacheSizeMB",         "demuxer-max-bytes",    false, true),
            ("cacheBackMB",         "demuxer-max-back-bytes",false,true),
            ("readaheadSecs",       "demuxer-readahead-secs",false,false),
            ("cacheSecs",           "cache-secs",           false, false),
            ("networkTimeout",      "network-timeout",      false, false),
            ("forceSeekable",       "force-seekable",       true,  false),
            ("reconnect",           "stream-lavf-o",        false, false),
            ("userAgent",           "user-agent",           false, false),
            ("scaleFilter",         "scale",                false, false),
            ("dscaleFilter",        "dscale",               false, false),
            ("cscaleFilter",        "cscale",               false, false),
            ("ditherDepth",         "dither-depth",         false, false),
            ("ditherAlgo",          "dither",               false, false),
            ("correctDownscaling",  "correct-downscaling",  true,  false),
            ("linearDownscaling",   "linear-downscaling",   true,  false),
            ("sigmoidUpscaling",    "sigmoid-upscaling",    true,  false),
            ("toneMapping",         "tone-mapping",         false, false),
            ("toneMappingMode",     "tone-mapping-mode",    false, false),
            ("hdrComputePeak",      "hdr-compute-peak",     true,  false),
            ("targetColorspaceHint","user-data/enable-hdr",true, false),
            ("targetPeak",          "target-peak",          false, false),
            ("gamutMapping",        "gamut-mapping-mode",   false, false),
            ("iccProfile",          "icc-profile",          false, false),
        ]

        for s in settings {
            guard let raw = ud.object(forKey: s.key) else { continue }
            var value: String
            if s.isBool {
                value = (raw as? Bool ?? false) ? "yes" : "no"
            } else {
                let rawStr = "\(raw)"
                if s.isMiB {
                    let digits = rawStr.replacingOccurrences(of: " MB", with: "")
                                       .replacingOccurrences(of: "MB", with: "")
                                       .replacingOccurrences(of: "MiB", with: "")
                                       .trimmingCharacters(in: .whitespaces)
                    value = "\(digits)MiB"
                } else {
                    value = rawStr
                }
            }
            // Special case: reconnect setting drives ffmpeg stream options
            if s.key == "reconnect" {
                let enabled = (raw as? Bool) ?? true
                let streamOpts = enabled
                    ? Self.streamOptionsForURL(isURL: true)
                    : Self.streamOptionsForURL(isURL: false)
                setPropertyString("stream-lavf-o", streamOpts)
                continue
            }
            // Special case: audioPassthrough stores a Bool but drives ao + audio-spdif together
            if s.key == "audioPassthrough" {
                let enabled = raw as? Bool ?? true
                if enabled {
                    setPropertyString("ao", "coreaudio_exclusive")
                    setPropertyString("audio-spdif", "ac3,dts,dts-hd")
                } else {
                    let fallbackAO = ud.string(forKey: "audioOutput") ?? "avfoundation"
                    setPropertyString("ao", fallbackAO)
                    setPropertyString("audio-spdif", "")
                }
                continue
            }
            // Special case: resumePlayback drives mpv's save-position-on-quit
            if s.key == "resumePlayback" {
                setPropertyString("save-position-on-quit", value)
                continue
            }
            setPropertyString(s.mpv, value)
        }

        // Battery-saver video-sync (opt-in, default off). Applies last so the
        // user's explicit toggle wins over the high-quality profile defaults.
        applyBatterySaverMode()
        applySmoothMotion()
        applyMotionInterpolation()
        applyAIDenoise()
    }

    /// Apply battery-saver video-sync mode (opt-in setting, default off).
    /// Only active when the user enabled battery-saver mode AND the Mac is running on battery power.
    /// When plugged into AC power, full high-quality smooth motion is automatically preserved.
    func applyBatterySaverMode() {
        let preference = UserDefaults.standard.bool(forKey: "batterySaverMode")
        let shouldEngage = UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: preference)
        if shouldEngage {
            setPropertyString("video-sync", "audio")
            setPropertyString("interpolation", "no")
            NSLog("[MPV] Battery-saver mode ACTIVE on battery power (video-sync=audio, interpolation=no)")
        } else {
            if preference && !UniversalMetalRuntime.isRunningOnBattery() {
                NSLog("[MPV] Battery-saver setting ON, but connected to AC power — preserving high-quality smooth motion")
            }
            applySmoothMotion()
            applyMotionInterpolation()
        }
    }

    /// Configure judder-free temporal resampling for 60Hz and 120Hz displays.
    /// Operates 100% within the direct zero-copy GPU pipeline (hwdec=videotoolbox).
    func applySmoothMotion() {
        let preference = UserDefaults.standard.bool(forKey: "batterySaverMode")
        if UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: preference) {
            setPropertyString("video-sync", "audio")
            setPropertyString("interpolation", "no")
            return
        }

        // Support both smoothMotion and legacy metalFXFrameInterpolation keys
        let mode = UserDefaults.standard.string(forKey: "smoothMotion")
            ?? UserDefaults.standard.string(forKey: "metalFXFrameInterpolation")
            ?? "match_display"

        let refreshRate = Int(UniversalMetalRuntime.currentDisplayRefreshRate())

        switch mode.lowercased() {
        case "match_display", "auto", "oversample", "2x":
            setPropertyString("video-sync", "display-resample")
            setPropertyString("interpolation", "yes")
            setPropertyString("tscale", "oversample")
            setPropertyString("blend-subtitles", "yes")
            setPropertyString("override-display-fps", "\(refreshRate)")
            NSLog("[MPV] Smooth Motion: Active (oversample %d Hz, zero-copy display-resample)", refreshRate)
        case "mitchell":
            setPropertyString("video-sync", "display-resample")
            setPropertyString("interpolation", "yes")
            setPropertyString("tscale", "mitchell")
            setPropertyString("blend-subtitles", "yes")
            setPropertyString("override-display-fps", "\(refreshRate)")
            NSLog("[MPV] Smooth Motion: Active (mitchell cinematic %d Hz, zero-copy display-resample)", refreshRate)
        case "linear":
            setPropertyString("video-sync", "display-resample")
            setPropertyString("interpolation", "yes")
            setPropertyString("tscale", "linear")
            setPropertyString("blend-subtitles", "yes")
            setPropertyString("override-display-fps", "\(refreshRate)")
            NSLog("[MPV] Smooth Motion: Active (linear %d Hz, zero-copy display-resample)", refreshRate)
        case "off":
            fallthrough
        default:
            setPropertyString("video-sync", "audio")
            setPropertyString("interpolation", "no")
            NSLog("[MPV] Smooth Motion: Off (Native FPS audio sync)")
        }
    }

    /// Configure optical flow / neural motion frame generation (MEMC).
    /// Re-evaluates and combines all active video filters (Frame Generation, AI Denoise, etc.).
    /// Ensures multiple filters coexist without overwriting each other, and maintains zero-copy state.
    func updateVideoFilters() {
        var filters: [String] = []

        let miMode = UserDefaults.standard.string(forKey: "motionInterpolation") ?? "off"
        let batteryPreference = UserDefaults.standard.bool(forKey: "batterySaverMode")
        let isBatterySaver = UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: batteryPreference)

        if !isBatterySaver {
            switch miMode.lowercased() {
            case "anime_mci", "mci":
                setPropertyString("hwdec", "videotoolbox-copy")
                filters.append("minterpolate=fps=60:mi_mode=mci:mc_mode=aobmc:me_mode=bidir:me=epzs:vsbmc=1:scd=fd:scd_threshold=8.0")
                NSLog("[MPV] Frame Generation: Anime Motion-Compensated In-Betweening active (60 FPS, hwdec=videotoolbox-copy)")
            case "anime_flow", "anime_dedup", "dedup":
                setPropertyString("hwdec", "videotoolbox-copy")
                filters.append("mpdecimate=hi=768:lo=320:frac=0.33,framerate=fps=60:interp_start=0:interp_end=255:scene=8.2")
                NSLog("[MPV] Frame Generation: Anime Smooth Flow with Cadence Deduplication active (60 FPS, hwdec=videotoolbox-copy)")
            case "60fps", "framerate_60", "2x":
                setPropertyString("hwdec", "videotoolbox-copy")
                filters.append("framerate=fps=60:interp_start=0:interp_end=255:scene=8.2")
                NSLog("[MPV] Frame Generation: 60 FPS Native Progressive Filter active (hwdec=videotoolbox-copy)")
            case "vapoursynth_60", "vpy":
                setPropertyString("hwdec", "videotoolbox-copy")
                if let scriptPath = findMotionInterpolationScript() {
                    filters.append("vapoursynth=\"\(scriptPath)\"")
                    NSLog("[MPV] Frame Generation: VapourSynth Optical Flow active (%@)", scriptPath)
                } else {
                    filters.append("mpdecimate=hi=768:lo=320:frac=0.33,framerate=fps=60:interp_start=0:interp_end=255:scene=8.2")
                    NSLog("[MPV] Frame Generation: VapourSynth script not found, fallback to Anime Flow")
                }
            case "svp", "ipc":
                setPropertyString("hwdec", "videotoolbox-copy")
                setPropertyString("hr-seek-framedrop", "no")
                unlink("/tmp/mpvsocket")
                setPropertyString("input-ipc-server", "/tmp/mpvsocket")
                NSLog("[MPV] Frame Generation: SVP IPC socket enabled (/tmp/mpvsocket, hwdec=videotoolbox-copy)")
            case "off":
                fallthrough
            default:
                setPropertyString("hwdec", "videotoolbox")
                NSLog("[MPV] Frame Generation: Off (hwdec=videotoolbox zero-copy)")
            }
        } else {
            setPropertyString("hwdec", "videotoolbox")
            NSLog("[MPV] Frame Generation: Gated off by Battery Saver")
        }

        // AI Video Denoise
        if !isBatterySaver {
            let aiMode = UserDefaults.standard.string(forKey: "aiDenoise") ?? "off"
            switch aiMode.lowercased() {
            case "subtle":
                filters.append("hqdn3d=1.5:1.5:3:3")
                NSLog("[MPV] AI Denoise: Subtle (hqdn3d=1.5:1.5:3:3)")
            case "high":
                filters.append("hqdn3d=3.0:3.0:6.0:6.0")
                NSLog("[MPV] AI Denoise: High (hqdn3d=3.0:3.0:6.0:6.0)")
            default:
                break
            }
        }

        let combinedVF = filters.joined(separator: ",")
        setPropertyString("vf", combinedVF)
        NSLog("[MPV] Updated video filter chain (vf): '%@'", combinedVF)
    }

    /// Configure optical flow / neural motion frame generation (MEMC).
    func applyMotionInterpolation() {
        updateVideoFilters()
    }

    /// Configure real-time AI artifact removal and temporal noise reduction.
    func applyAIDenoise() {
        updateVideoFilters()
    }

    /// Locate the bundled or installed VapourSynth motion interpolation script.
    private func findMotionInterpolationScript() -> String? {
        if let path = Bundle.main.path(forResource: "motion_interpolation", ofType: "vpy", inDirectory: "filters"),
           FileManager.default.fileExists(atPath: path) {
            return path
        }
        let candidates = [
            "/Applications/Glass Player.app/Contents/Resources/filters/motion_interpolation.vpy",
            Bundle.main.bundlePath + "/Contents/Resources/filters/motion_interpolation.vpy",
            "filters/motion_interpolation.vpy"
        ]
        for c in candidates {
            if FileManager.default.fileExists(atPath: c) { return c }
        }
        return nil
    }

    /// Backward-compatible bridge for legacy call sites.
    func applyMetalFXFrameInterpolation() {
        applySmoothMotion()
        applyMotionInterpolation()
    }

    /// Flush the current file's playback position to the watch-later dir.
    /// mpv only auto-saves this on shutdown; call explicitly before closing
    /// a window or swapping to a different file so resume stays accurate.
    /// Ensures the watch_later directory exists on disk before writing so POSIX open never fails.
    func writeWatchLaterConfig() {
        Self.ensureWatchLaterDirectoryExists()
        let rc = command(["write-watch-later-config"])
        if rc < 0 {
            NSLog("[MPV] write-watch-later-config returned error: %d (%s)", rc, mpv_error_string(rc))
        }
    }
}
