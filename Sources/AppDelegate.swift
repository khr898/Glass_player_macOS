import Cocoa
import UniformTypeIdentifiers

// ---------------------------------------------------------------------------
// AppDelegate – application lifecycle, menu bar, file opening
// ---------------------------------------------------------------------------

class AppDelegate: NSObject, NSApplicationDelegate {

    var playerWindow: PlayerWindow?           // most-recently active player
    var playerWindows: [PlayerWindow] = []    // all open player windows
    var rcloneBrowser: RcloneBrowser?
    var welcomeWindow: WelcomeWindow?
    var settingsWindow: SettingsWindow?
    private var fileOpenedExternally = false

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Disable automatic window state restoration – eliminates
        // "Unable to find className=(null)" errors in system log
        NSApplication.shared.disableRelaunchOnLogin()
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")

        // ponytail: seed the registration domain with every setting's default.
        // Without this, `UserDefaults.standard.bool(forKey:"enableHDR")` returns
        // false on a fresh install (bool(forKey) defaults to false, and
        // makeToggleRow only uses defaultValue for the UI control state — it
        // never writes). The result: HDR never activated for HDR files even
        // though the toggle showed ON, and MPVController's settings-sync loop
        // (`guard ud.object(forKey:) else { continue }`) skipped every key with
        // no saved value, so mpv fell back to its own/mpv.conf defaults instead
        // of the app's intended defaults. register() populates the registration
        // domain — bool(forKey:) AND object(forKey:) return these values
        // without writing, so the UI is truthful AND mpv gets synced on first
        // launch. Color defaults (the user's "proper color settings on by
        // default"): enableHDR=true, tone-mapping=spline, tone-mapping-mode=
        // auto, gamut-mapping=auto, hdr-compute-peak=true, target-peak=auto.
        // HDR auto-switches: shouldEnableHDR also requires contentIsHDR
        // (video-params/gamma pq/hlg), so SDR files stay SDR regardless.
        UserDefaults.standard.register(defaults: [
            // Behavior
            "resumePlayback": true,
            "pauseOnFocusLoss": false,
            "showWelcome": true,
            "quitWhenAllClosed": false,
            "keepOnTop": false,
            "windowResize": "Fit to video",
            "cursorAutohide": "800",
            // Decode / playback
            "hwdec": "videotoolbox",
            "hwdecCodecs": "all",
            "defaultSpeed": "1x",
            "screenshotFormat": "png",
            "screenshotJpegQuality": "85",
            // Deband
            "debandEnabled": false,
            "debandIterations": "4",
            "debandThreshold": "35",
            "debandRange": "16",
            "debandGrain": "4",
            // Audio
            "volumeMax": "200%",
            "audioOutput": "avfoundation",
            "audioChannels": "auto",
            "audioPassthrough": false,
            "audioLang": "eng,en,jpn,jp",
            "audioDelay": "0",
            "defaultVolume": "100",
            // Subtitles
            "subAutoLoad": true,
            "subLang": "eng,en,enUS",
            "subFontSize": "36",
            "subFont": "(Default)",
            "subPosition": "Bottom",
            "subBorderSize": "3",
            "subShadowOffset": "0",
            "subAssOverride": false,
            // Network / cache
            "cacheEnabled": true,
            "cacheSizeMB": "150 MB",
            "cacheBackMB": "50 MB",
            "readaheadSecs": "20",
            "cacheSecs": "30",
            "networkTimeout": "60",
            "forceSeekable": true,
            "reconnect": true,
            "userAgent": "(Default)",
            // Video quality
            "videoProfile": "high-quality",
            "scaleFilter": "ewa_lanczossharp",
            "dscaleFilter": "mitchell",
            "cscaleFilter": "mitchell",
            "ditherDepth": "auto",
            "ditherAlgo": "fruit",
            "correctDownscaling": true,
            "linearDownscaling": true,
            "sigmoidUpscaling": true,
            // Color / HDR (on by default — app auto-switches HDR for HDR content,
            // SDR for SDR content via the contentIsHDR gate in shouldEnableHDR)
            "toneMapping": "spline",
            "toneMappingMode": "auto",
            "hdrComputePeak": true,
            "enableHDR": true,
            "targetColorspaceHint": true,
            "targetPeak": "auto",
            "gamutMapping": "auto",
            "iccProfile": "(None)",
            // Shaders
            "defaultShaderPreset": "Off",
            "autoApplyShaders": false,
            // Metal 4 & AI Processing
            "metalFXSuperResolution": "auto",
            "smoothMotion": "match_display",
            "motionInterpolation": "off",
            "metalFXFrameInterpolation": "match_display",
            "aiDenoise": "off",
        ])

        // Log hardware profile for diagnostics (Phase 1: Universal Silicon)
        UniversalMetalRuntime.logHardwareProfile()

        // Ensure app-data and watch_later directories are created and self-healed on startup
        _ = MPVController.ensureWatchLaterDirectoryExists()

        #if DEBUG
        AppDelegate.selfCheckHDRGate()
        AppDelegate.selfCheckUpscaleGate()
        AppDelegate.selfCheckOpenWindowGate()
        AppDelegate.selfCheckMetal4Gates()
        AppDelegate.selfCheckNetworkStreamGates()
        ViewLayer.selfCheckEDRGate()
        #endif

        setupMenu()
        generateAppIcon()

        UMAMemoryPressureMonitor.shared.onPressure { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.playerWindows.count > 1 {
                    NSLog("[AppDelegate] Critical memory pressure detected. Closing oldest non-focused player windows.")
                    let activeWin = NSApp.keyWindow
                    let windowsToClose = self.playerWindows.filter { $0.window !== activeWin }
                    for pw in windowsToClose {
                        // Privacy: never log the media path/URL.
                        NSLog("[AppDelegate] Closing background player window")
                        pw.window?.close()
                    }
                    NSLog("[AppDelegate] Closed \(windowsToClose.count) background window(s)")
                }
            }
        }

        // If launched with a file argument, open it
        let args = CommandLine.arguments
        if args.count > 1 {
            let path = args[1]
            if FileManager.default.fileExists(atPath: path) {
                openFile(path)
                return
            }
        }

        // Defer showing welcome to allow application(_:open:) to fire first
        // when launched via file association from Finder
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            if !self.fileOpenedExternally && self.playerWindow == nil {
                // Respect the "Show welcome window on launch" setting (default: true).
                let show = (UserDefaults.standard.object(forKey: "showWelcome") as? Bool) ?? true
                if show { self.showWelcome() }
            }
        }
    }


    #if DEBUG
    /// Truth-table check for PlayerWindow.shouldEnableHDR (Phase M2 HDR gate).
    /// Fails fast if the gate logic regresses; no test target exists on
    /// macOS yet, so this is the minimal runnable check.
    private static func selfCheckHDRGate() {
        for edr in [false, true] {
            for hdr in [false, true] {
                for user in [false, true] {
                    let expected = edr && hdr && user
                    let actual = PlayerWindow.shouldEnableHDR(
                        screenSupportsEDR: edr, contentIsHDR: hdr, userToggleOn: user)
                    assert(actual == expected,
                           "shouldEnableHDR(edr:\(edr), hdr:\(hdr), user:\(user)) = \(actual), expected \(expected)")
                }
            }
        }
    }

    /// Verifies the Anime4K upscale gate: upscale when the source is smaller
    /// than the screen (×2 intermediate is bounded by the window-sized FBO on
    /// output, so it never overshoots the screen); halt when source already
    /// meets/exceeds the screen (×2 would add no visible detail, only GPU cost).
    /// Runs in DEBUG.
    private static func selfCheckUpscaleGate() {
        // (sourceMax, displayMax, expected)
        let cases: [(Int64, Int64, Bool)] = [
            (1920, 3840, true),   // 1080p on 4K   → source < screen, upscale
            (1920, 2560, true),   // 1080p on 1440p → source < screen, upscale (was wrongly halted)
            (1280, 3840, true),   // 720p on 4K    → source < screen, upscale
            (2560, 3840, true),   // 1440p on 4K   → source < screen, upscale (was wrongly halted)
            (3840, 3840, false),  // 4K on 4K      → source == screen, halt (no benefit)
            (4096, 3840, false),  // >4K on 4K     → source > screen, halt
            (1920, 1920, false),  // 1080p on 1080p → source == screen, halt
            (0,    3840, false),  // unknown source → halt
            (1920, 0,    false),  // unknown screen → halt
        ]
        for (src, disp, expected) in cases {
            let actual = MPVController.shouldUpscale(sourceMax: src, displayMax: disp)
            assert(actual == expected,
                   "shouldUpscale(src:\(src), disp:\(disp)) = \(actual), expected \(expected)")
        }
    }
    #endif

    #if DEBUG
    /// Verifies the "always open in a new window, never replace a playing
    /// video" invariant. The fullscreen special-case used to replace the
    /// file in-place — this assert fires if that regression returns.
    /// Runs in DEBUG.
    private static func selfCheckOpenWindowGate() {
        // (hasMedia, isFullscreen, expectedNewWindow)
        let cases: [(Bool, Bool, Bool)] = [
            (true,  false, true),   // playing, windowed  → new window
            (true,  true,  true),   // playing, fullscreen → new window (REGRESSION GUARD)
            (false, false, false),  // empty windowed  → reuse empty window
            (false, true,  false),  // empty fullscreen → reuse empty window
        ]
        for (hasMedia, isFs, expected) in cases {
            let actual = AppDelegate.shouldOpenInNewWindow(
                existingHasMedia: hasMedia, existingIsFullscreen: isFs)
            assert(actual == expected,
                   "shouldOpenInNewWindow(hasMedia:\(hasMedia), fs:\(isFs)) = \(actual), expected \(expected)")
        }
    }

    /// Verifies Metal 4, MetalFX, Frame Interpolation, AI Denoise, and ProRes RAW decision gates.
    /// Runs in DEBUG.
    private static func selfCheckMetal4Gates() {
        // Super Resolution Gate
        assert(UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: "auto", sourceWidth: 1920, sourceHeight: 1080, targetWidth: 3840, targetHeight: 2160, isDeviceSupported: true) == true)
        assert(UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: "auto", sourceWidth: 3840, sourceHeight: 2160, targetWidth: 3840, targetHeight: 2160, isDeviceSupported: true) == false)
        assert(UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: "off", sourceWidth: 1920, sourceHeight: 1080, targetWidth: 3840, targetHeight: 2160, isDeviceSupported: true) == false)
        assert(UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: "auto", sourceWidth: 1920, sourceHeight: 1080, targetWidth: 3840, targetHeight: 2160, isDeviceSupported: false) == false)

        // Smooth Motion Gate (Zero-Copy Judder Removal)
        assert(UniversalMetalRuntime.shouldApplySmoothMotion(
            mode: "match_display", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplySmoothMotion(
            mode: "oversample", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplySmoothMotion(
            mode: "off", sourceFPS: 24.0, isBatterySaverEngaged: false) == false)
        assert(UniversalMetalRuntime.shouldApplySmoothMotion(
            mode: "match_display", sourceFPS: 24.0, isBatterySaverEngaged: true) == false)

        // Motion Interpolation Gate (Frame Generation / MEMC)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "anime_mci", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "anime_flow", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "60fps", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "svp", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "vapoursynth_60", sourceFPS: 24.0, isBatterySaverEngaged: false) == true)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "off", sourceFPS: 24.0, isBatterySaverEngaged: false) == false)
        assert(UniversalMetalRuntime.shouldApplyMotionInterpolation(
            mode: "anime_mci", sourceFPS: 24.0, isBatterySaverEngaged: true) == false)

        // Frame Interpolation Gate (Legacy compatibility)
        assert(UniversalMetalRuntime.shouldApplyFrameInterpolation(
            mode: "2x", sourceFPS: 24.0, isLowPowerMode: false, isDeviceSupported: true) == true)
        assert(UniversalMetalRuntime.shouldApplyFrameInterpolation(
            mode: "off", sourceFPS: 24.0, isLowPowerMode: false, isDeviceSupported: true) == false)
        assert(UniversalMetalRuntime.shouldApplyFrameInterpolation(
            mode: "2x", sourceFPS: 24.0, isLowPowerMode: true, isDeviceSupported: true) == false)
        assert(UniversalMetalRuntime.shouldApplyFrameInterpolation(
            mode: "2x", sourceFPS: 60.0, isLowPowerMode: false, isDeviceSupported: true) == false)

        // Effective FPS Calculation
        assert(UniversalMetalRuntime.effectiveInterpolatedFPS(
            sourceFPS: 24.0, mode: "off", displayRefreshRate: 120.0) == 24.0)
        assert(UniversalMetalRuntime.effectiveInterpolatedFPS(
            sourceFPS: 24.0, mode: "2x", displayRefreshRate: 120.0) == 48.0)
        assert(UniversalMetalRuntime.effectiveInterpolatedFPS(
            sourceFPS: 24.0, mode: "match_display", displayRefreshRate: 120.0) == 120.0)
        assert(UniversalMetalRuntime.effectiveInterpolatedFPS(
            sourceFPS: 24.0, mode: "vapoursynth_60", displayRefreshRate: 120.0) == 60.0)

        // AI Denoise Gate
        assert(UniversalMetalRuntime.shouldApplyAIDenoise(
            mode: "subtle", isLowPowerMode: false, isDeviceSupported: true) == true)
        assert(UniversalMetalRuntime.shouldApplyAIDenoise(
            mode: "off", isLowPowerMode: false, isDeviceSupported: true) == false)
        assert(UniversalMetalRuntime.shouldApplyAIDenoise(
            mode: "subtle", isLowPowerMode: true, isDeviceSupported: true) == false)

        // ProRes RAW Gate
        assert(MPVController.detectProResRAW(codec: "prores_raw", pixelFormat: "yuv422p10le") == true)
        assert(MPVController.detectProResRAW(codec: "h264", pixelFormat: "yuv420p") == false)
    }

    /// Verifies remote network stream options, sliding-window cache bounds, and thumbnail generator isolation.
    /// Runs in DEBUG.
    private static func selfCheckNetworkStreamGates() {
        let streamOptsURL = MPVController.streamOptionsForURL(isURL: true)
        assert(!streamOptsURL.contains("reconnect_streamed=1"), "stream-lavf-o MUST NOT contain reconnect_streamed=1")
        assert(streamOptsURL.contains("reconnect=1"), "stream-lavf-o must contain reconnect=1")
        assert(streamOptsURL.contains("reconnect_at_eof=1"), "stream-lavf-o must contain reconnect_at_eof=1")
        assert(streamOptsURL.contains("fflags=+fastseek"), "stream-lavf-o must contain fflags=+fastseek")

        let cache = MPVController.slidingWindowCacheSettings()
        assert(cache.seekableCache == "yes", "demuxer-seekable-cache must be 'yes'")
        assert(cache.maxBytes == "150MiB", "demuxer-max-bytes for URLs must be 150MiB")
        assert(cache.maxBackBytes == "50MiB", "demuxer-max-back-bytes for URLs must be 50MiB")
        assert(cache.readaheadSecs == "20", "demuxer-readahead-secs for URLs must be 20")
        assert(cache.cacheSecs == "30", "cache-secs for URLs must be 30")

        assert(PlayerWindow.shouldSpawnBackgroundThumbnailMPV(isURL: true) == false, "ThumbnailMPV must not spawn on remote URLs")
        assert(PlayerWindow.shouldSpawnBackgroundThumbnailMPV(isURL: false) == true, "ThumbnailMPV should spawn on local files")
    }
    #endif

    func application(_ application: NSApplication, open urls: [URL]) {
        fileOpenedExternally = true
        if let url = urls.first {
            openFile(url.path)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Respect the "Quit when all windows are closed" setting (default: false).
        return (UserDefaults.standard.object(forKey: "quitWhenAllClosed") as? Bool) ?? false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showWelcome()
        }
        return true
    }

    // ponytail: pause every player's mpv core while the app is in the background
    // and resume on return. Saves decode/demux/audio/read-ahead CPU + GPU for
    // hidden windows the user isn't watching. setVisible(true) only restores
    // windows that are actually visible on screen.
    func applicationDidResignActive(_ notification: Notification) {
        for pw in playerWindows {
            if pw.window?.occlusionState.contains(.visible) == false {
                pw.setVisible(false)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        for pw in playerWindows {
            if pw.window?.occlusionState.contains(.visible) == true {
                pw.setVisible(true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSCursor.unhide()
        for pw in playerWindows {
            pw.mpv.writeWatchLaterConfig()
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open Video…", action: #selector(openFileAction), keyEquivalent: "")
        let url = NSMenuItem(title: "Open URL…", action: #selector(openURLAction), keyEquivalent: "")
        let remote = NSMenuItem(title: "Remote Browser…", action: #selector(openRcloneBrowser), keyEquivalent: "")
        for item in [open, url, remote] { item.target = self; menu.addItem(item) }
        return menu
    }

    // MARK: - File Opening

    /// Pure decision: should opening a file spawn a new player window, or
    /// reuse the existing (empty) one? Extracted so the invariant
    /// "never stop an already-playing video" is testable.
    /// - existingHasMedia: current playerWindow has a media source loaded.
    /// - existingIsFullscreen: current playerWindow's window is in fullscreen.
    /// Desired: new window whenever the existing window is playing — even
    /// fullscreen. Reuse only when the existing window is empty.
    static func shouldOpenInNewWindow(existingHasMedia: Bool,
                                       existingIsFullscreen: Bool) -> Bool {
        // New window whenever the existing window is already playing — even
        // fullscreen. Reuse only the empty existing window. The fullscreen
        // special-case that replaced the file in-place was removed: it stopped
        // an already-playing video, which the "always new window" invariant
        // forbids. `existingIsFullscreen` is kept on the signature so a future
        // regression is caught by selfCheckOpenWindowGate.
        _ = existingIsFullscreen
        return existingHasMedia
    }

    func openFile(_ path: String) {
        welcomeWindow?.close()
        let existing = playerWindow
        let hasMedia = existing?.currentMediaSource != nil
        let isFs = existing?.window?.styleMask.contains(.fullScreen) ?? false
        if AppDelegate.shouldOpenInNewWindow(existingHasMedia: hasMedia,
                                              existingIsFullscreen: isFs) {
            if playerWindows.count >= 10 {
                let alert = NSAlert()
                alert.messageText = "Window Limit Exceeded"
                alert.informativeText = "Maximum window limit (10) reached. Cannot open another video window."
                alert.alertStyle = .critical
                alert.runModal()
                return
            } else if playerWindows.count >= 5 {
                let alert = NSAlert()
                alert.messageText = "Resource Warning"
                alert.informativeText = "You have \(playerWindows.count) windows open. Opening more may affect performance. Do you want to proceed?"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Yes")
                alert.addButton(withTitle: "No")
                if alert.runModal() == .alertSecondButtonReturn {
                    return
                }
            }
            let newPlayer = PlayerWindow()
            newPlayer.loadFile(path)
            playerWindows.append(newPlayer)
            playerWindow = newPlayer
        } else {
            if playerWindow == nil {
                let newPlayer = PlayerWindow()
                playerWindows.append(newPlayer)
                playerWindow = newPlayer
            }
            playerWindow?.loadFile(path)
        }
    }

    func openURL(_ url: String) {
        welcomeWindow?.close()
        // If the current player already has a video loaded, open a new window
        if let existing = playerWindow, existing.currentMediaSource != nil {
            if playerWindows.count >= 10 {
                let alert = NSAlert()
                alert.messageText = "Window Limit Exceeded"
                alert.informativeText = "Maximum window limit (10) reached. Cannot open another video window."
                alert.alertStyle = .critical
                alert.runModal()
                return
            } else if playerWindows.count >= 5 {
                let alert = NSAlert()
                alert.messageText = "Resource Warning"
                alert.informativeText = "You have \(playerWindows.count) windows open. Opening more may affect performance. Do you want to proceed?"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Yes")
                alert.addButton(withTitle: "No")
                if alert.runModal() == .alertSecondButtonReturn {
                    return
                }
            }
            let newPlayer = PlayerWindow()
            newPlayer.loadUrl(url)
            playerWindows.append(newPlayer)
            playerWindow = newPlayer
        } else {
            if playerWindow == nil {
                let newPlayer = PlayerWindow()
                playerWindows.append(newPlayer)
                playerWindow = newPlayer
            }
            playerWindow?.loadUrl(url)
        }
    }

    /// Remove a closed player window from tracking
    func removePlayerWindow(_ pw: PlayerWindow) {
        playerWindows.removeAll { $0 === pw }
        if playerWindow === pw {
            playerWindow = playerWindows.last
        }
    }

    func showWelcome() {
        if welcomeWindow == nil {
            welcomeWindow = WelcomeWindow(
                onOpenFile: { [weak self] in
                    self?.showOpenPanel()
                },
                onRclone: { [weak self] in
                    self?.openRcloneBrowser()
                },
                onDrop: { [weak self] path in
                    self?.openFile(path)
                }
            )
        }
        welcomeWindow?.showWelcome()
    }

    func showOpenPanel() {
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Open Video"
        panel.message = "Choose a video file to play"

        if #available(macOS 12.0, *) {
            var types: [UTType] = [.movie, .video, .audio, .mpeg4Movie, .quickTimeMovie, .avi]
            if let mkv = UTType(filenameExtension: "mkv") { types.append(mkv) }
            if let wmv = UTType(filenameExtension: "wmv") { types.append(wmv) }
            if let webm = UTType(filenameExtension: "webm") { types.append(webm) }
            if let flv = UTType(filenameExtension: "flv") { types.append(flv) }
            if let ts = UTType(filenameExtension: "ts") { types.append(ts) }
            panel.allowedContentTypes = types
        }

        let response = panel.runModal()
        if response == .OK, let url = panel.url {
            openFile(url.path)
        } else if playerWindow == nil {
            showWelcome()
        }
    }

    // MARK: - App Icon (runtime)

    private func generateAppIcon() {
        let s: CGFloat = 512
        let icon = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
            let inset = s * 0.02
            let rr = r.insetBy(dx: inset, dy: inset)
            let cr = s * 0.22
            let path = NSBezierPath(roundedRect: rr, xRadius: cr, yRadius: cr)
            NSGradient(colors: [
                NSColor(red: 0.06, green: 0.06, blue: 0.12, alpha: 1),
                NSColor(red: 0.12, green: 0.10, blue: 0.22, alpha: 1),
            ])!.draw(in: path, angle: -45)
            NSColor.white.withAlphaComponent(0.12).setStroke()
            path.lineWidth = 2
            path.stroke()
            let cy = s / 2, th = s * 0.34
            let tw = th * 0.866
            let leftX = s / 2 - tw / 3
            let rightX = s / 2 + 2 * tw / 3
            let tri = NSBezierPath()
            tri.move(to: NSPoint(x: leftX, y: cy + th / 2))
            tri.line(to: NSPoint(x: leftX, y: cy - th / 2))
            tri.line(to: NSPoint(x: rightX, y: cy))
            tri.close()
            NSColor.white.withAlphaComponent(0.9).setFill()
            tri.fill()
            return true
        }
        NSApp.applicationIconImage = icon
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Menu Bar (IINA-style)
    // ═══════════════════════════════════════════════════════════════════

    func setupMenu() {
        let mainMenu = NSMenu()

        // ── App menu ──
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Glass Player",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings...",
                        action: #selector(showSettings),
                        keyEquivalent: ",")
        appMenu.addItem(.separator())
        let hideItem = appMenu.addItem(withTitle: "Hide Glass Player",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        hideItem.target = NSApp
        let hideOthersItem = appMenu.addItem(withTitle: "Hide Others",
                        action: #selector(NSApplication.hideOtherApplications(_:)),
                        keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Glass Player",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // ── File menu ──
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open File...",
                         action: #selector(openFileAction),
                         keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Open URL...",
                         action: #selector(openURLAction),
                         keyEquivalent: "u")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Add External Subtitle...",
                         action: #selector(addExternalSubtitleAction),
                         keyEquivalent: "")
        fileMenu.addItem(withTitle: "Add External Audio...",
                         action: #selector(addExternalAudioAction),
                         keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Remote Browser...",
                         action: #selector(openRcloneBrowser),
                         keyEquivalent: "r")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window",
                         action: #selector(closeWindowAction),
                         keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu

        // ── Edit menu ──
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // ── Playback menu ──
        let playbackMenuItem = NSMenuItem()
        mainMenu.addItem(playbackMenuItem)
        let playbackMenu = NSMenu(title: "Playback")
        playbackMenu.addItem(withTitle: "Play / Pause",
                             action: #selector(togglePlayPauseAction),
                             keyEquivalent: " ")
        playbackMenu.addItem(withTitle: "Stop",
                             action: #selector(stopAction),
                             keyEquivalent: ".")
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(withTitle: "Step Forward (1 frame)",
                             action: #selector(frameStepAction),
                             keyEquivalent: "")
        playbackMenu.addItem(withTitle: "Step Backward (1 frame)",
                             action: #selector(frameBackStepAction),
                             keyEquivalent: "")
        playbackMenu.addItem(.separator())
        let seekFwd5 = playbackMenu.addItem(withTitle: "Seek Forward 5s",
                             action: #selector(seekForwardAction),
                             keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!))
        seekFwd5.keyEquivalentModifierMask = []
        let seekBwd5 = playbackMenu.addItem(withTitle: "Seek Backward 5s",
                             action: #selector(seekBackwardAction),
                             keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!))
        seekBwd5.keyEquivalentModifierMask = []
        playbackMenu.addItem(withTitle: "Seek Forward 30s",
                             action: #selector(seekForward30Action),
                             keyEquivalent: "")
        playbackMenu.addItem(withTitle: "Seek Backward 30s",
                             action: #selector(seekBackward30Action),
                             keyEquivalent: "")
        playbackMenu.addItem(.separator())

        // Speed submenu
        let speedSubMenuItem = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
        let speedSubMenu = NSMenu(title: "Speed")
        speedSubMenu.addItem(withTitle: "Speed Up",
                             action: #selector(speedUpAction),
                             keyEquivalent: "]")
        speedSubMenu.addItem(withTitle: "Speed Down",
                             action: #selector(speedDownAction),
                             keyEquivalent: "[")
        speedSubMenu.addItem(withTitle: "Reset Speed",
                             action: #selector(resetSpeedAction),
                             keyEquivalent: "")
        speedSubMenu.addItem(.separator())
        for s in ["0.5x", "0.75x", "1x", "1.25x", "1.5x", "2x"] {
            let item = speedSubMenu.addItem(withTitle: s,
                                            action: #selector(setSpeedFromMenu(_:)),
                                            keyEquivalent: "")
            item.representedObject = s
        }
        speedSubMenuItem.submenu = speedSubMenu
        playbackMenu.addItem(speedSubMenuItem)

        // A-B loop
        playbackMenu.addItem(withTitle: "Set / Clear A-B Loop",
                             action: #selector(setABLoopAction),
                             keyEquivalent: "l")
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(withTitle: "Previous",
                             action: #selector(prevFileAction),
                             keyEquivalent: "")
        playbackMenu.addItem(withTitle: "Next",
                             action: #selector(nextFileAction),
                             keyEquivalent: "")
        playbackMenuItem.submenu = playbackMenu

        // ── Video menu ──
        let videoMenuItem = NSMenuItem()
        mainMenu.addItem(videoMenuItem)
        let videoMenu = NSMenu(title: "Video")
        videoMenu.addItem(withTitle: "Toggle Full Screen",
                         action: #selector(toggleFullScreenAction),
                         keyEquivalent: "f")
        let halfSizeItem = videoMenu.addItem(withTitle: "Half Size",
                         action: #selector(halfSizeAction),
                         keyEquivalent: "0")
        halfSizeItem.keyEquivalentModifierMask = [.command]
        let normalSizeItem = videoMenu.addItem(withTitle: "Normal Size",
                         action: #selector(normalSizeAction),
                         keyEquivalent: "1")
        normalSizeItem.keyEquivalentModifierMask = [.command]
        let doubleSizeItem = videoMenu.addItem(withTitle: "Double Size",
                         action: #selector(doubleSizeAction),
                         keyEquivalent: "2")
        doubleSizeItem.keyEquivalentModifierMask = [.command]
        videoMenu.addItem(.separator())
        videoMenu.addItem(withTitle: "Video Information",
                         action: #selector(toggleVideoInfoAction),
                         keyEquivalent: "i")
        videoMenu.addItem(.separator())

        // Aspect ratio submenu
        let aspectSubMenuItem = NSMenuItem(title: "Aspect Ratio", action: nil, keyEquivalent: "")
        let aspectSubMenu = NSMenu(title: "Aspect Ratio")
        for (title, _) in [("Auto", "auto"), ("16:9", "16:9"), ("4:3", "4:3"),
                            ("21:9", "21:9"), ("1:1", "1:1"), ("2.35:1", "2.35:1")] {
            let item = aspectSubMenu.addItem(withTitle: title,
                                             action: #selector(setAspectFromMenu(_:)),
                                             keyEquivalent: "")
            item.representedObject = title == "Auto" ? "auto" : title
        }
        aspectSubMenuItem.submenu = aspectSubMenu
        videoMenu.addItem(aspectSubMenuItem)

        // Deinterlace
        videoMenu.addItem(withTitle: "Toggle Deinterlace",
                         action: #selector(toggleDeinterlaceAction),
                         keyEquivalent: "d")
        videoMenu.addItem(.separator())
        videoMenu.addItem(withTitle: "Take Screenshot",
                         action: #selector(screenshotAction),
                         keyEquivalent: "s")
        videoMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        videoMenuItem.submenu = videoMenu

        // ── Audio menu ──
        let audioMenuItem = NSMenuItem()
        mainMenu.addItem(audioMenuItem)
        let audioMenu = NSMenu(title: "Audio")
        let volUp = audioMenu.addItem(withTitle: "Volume Up",
                             action: #selector(volumeUpAction),
                             keyEquivalent: String(UnicodeScalar(NSUpArrowFunctionKey)!))
        volUp.keyEquivalentModifierMask = []
        let volDown = audioMenu.addItem(withTitle: "Volume Down",
                             action: #selector(volumeDownAction),
                             keyEquivalent: String(UnicodeScalar(NSDownArrowFunctionKey)!))
        volDown.keyEquivalentModifierMask = []
        audioMenu.addItem(withTitle: "Mute / Unmute",
                             action: #selector(toggleMuteAction),
                             keyEquivalent: "m")
        audioMenu.items.last?.keyEquivalentModifierMask = []
        audioMenu.addItem(.separator())
        audioMenu.addItem(withTitle: "Cycle Audio Track",
                           action: #selector(cycleAudioAction),
                           keyEquivalent: "")
        audioMenu.addItem(.separator())
        audioMenu.addItem(withTitle: "Audio Delay +0.1s",
                           action: #selector(audioDelayUpAction),
                   keyEquivalent: ";")
        audioMenu.addItem(withTitle: "Audio Delay -0.1s",
                           action: #selector(audioDelayDownAction),
                   keyEquivalent: "'")
        audioMenu.addItem(withTitle: "Reset Audio Delay",
                           action: #selector(resetAudioDelayAction),
                   keyEquivalent: "\\")
        audioMenuItem.submenu = audioMenu

        // ── Subtitle menu ──
        let subtitleMenuItem = NSMenuItem()
        mainMenu.addItem(subtitleMenuItem)
        let subtitleMenu = NSMenu(title: "Subtitle")
        subtitleMenu.addItem(withTitle: "Cycle Subtitles",
                           action: #selector(cycleSubtitleAction),
                           keyEquivalent: "s")
        subtitleMenu.items.last?.keyEquivalentModifierMask = []
        subtitleMenu.addItem(withTitle: "Toggle Subtitle Visibility",
                           action: #selector(toggleSubVisibilityAction),
                           keyEquivalent: "v")
        subtitleMenu.items.last?.keyEquivalentModifierMask = []
        subtitleMenu.addItem(.separator())
        subtitleMenu.addItem(withTitle: "Subtitle Delay +0.1s",
                           action: #selector(subDelayUpAction),
                           keyEquivalent: "")
        subtitleMenu.addItem(withTitle: "Subtitle Delay -0.1s",
                           action: #selector(subDelayDownAction),
                           keyEquivalent: "")
        subtitleMenu.addItem(withTitle: "Reset Subtitle Delay",
                           action: #selector(resetSubDelayAction),
                           keyEquivalent: "")
        subtitleMenu.addItem(.separator())
        subtitleMenu.addItem(withTitle: "Increase Font Size",
                           action: #selector(subFontSizeUpAction),
                           keyEquivalent: "")
        subtitleMenu.addItem(withTitle: "Decrease Font Size",
                           action: #selector(subFontSizeDownAction),
                           keyEquivalent: "")
        subtitleMenuItem.submenu = subtitleMenu

        // ── Window menu ──
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom",
                           action: #selector(NSWindow.performZoom(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Float on Top",
                           action: #selector(toggleFloatOnTopAction),
                           keyEquivalent: "t")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Welcome Screen",
                           action: #selector(showWelcomeAction),
                           keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        // ── Help menu ──
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Glass Player Help",
                         action: nil,
                         keyEquivalent: "")
        helpMenuItem.submenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Menu Actions
    // ═══════════════════════════════════════════════════════════════════

    /// Returns the active (key) player window, or the most recent one
    private var activePlayer: PlayerWindow? {
        // Prefer the key window's player
        if let keyWin = NSApp.keyWindow,
           let pw = playerWindows.first(where: { $0.window === keyWin }) {
            return pw
        }
        return playerWindow
    }

    @objc func openFileAction() {
        showOpenPanel()
    }

    @objc func openRcloneBrowser() {
        rcloneBrowser = RcloneBrowser()
        rcloneBrowser?.playerWindow = playerWindow
        rcloneBrowser?.onFileSelected = { [weak self] url in
            guard let self = self else { return }
            // If current player already has a video, open in new window
            if let existing = self.playerWindow, existing.currentMediaSource != nil {
                let newPlayer = PlayerWindow()
                self.playerWindows.append(newPlayer)
                self.playerWindow = newPlayer
                self.rcloneBrowser?.playerWindow = newPlayer
                newPlayer.loadUrl(url)
            } else {
                if self.playerWindow == nil {
                    let newPlayer = PlayerWindow()
                    self.playerWindows.append(newPlayer)
                    self.playerWindow = newPlayer
                    self.rcloneBrowser?.playerWindow = newPlayer
                }
                self.playerWindow?.loadUrl(url)
            }
        }
        rcloneBrowser?.showBrowser()
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindow()
        }
        settingsWindow?.showSettings()
    }

    @objc func showWelcomeAction() {
        showWelcome()
    }

    @objc func toggleFullScreenAction() {
        activePlayer?.window?.toggleFullScreen(nil)
    }

    @objc func togglePlayPauseAction() {
        activePlayer?.mpv.togglePause()
    }

    @objc func seekForwardAction() {
        activePlayer?.mpv.seek(by: 5)
    }

    @objc func seekBackwardAction() {
        activePlayer?.mpv.seek(by: -5)
    }

    @objc func volumeUpAction() {
        guard let pw = activePlayer else { return }
        let vol = min(200, pw.mpv.getVolume() + 5)
        pw.mpv.setVolume(vol)
    }

    @objc func volumeDownAction() {
        guard let pw = activePlayer else { return }
        let vol = max(0, pw.mpv.getVolume() - 5)
        pw.mpv.setVolume(vol)
    }

    @objc func toggleMuteAction() {
        activePlayer?.mpv.toggleMute()
    }

    @objc func cycleSubtitleAction() {
        activePlayer?.mpv.cycleSubtitle()
    }

    @objc func cycleAudioAction() {
        activePlayer?.mpv.cycleAudio()
    }

    @objc func addExternalSubtitleAction() {
        activePlayer?.addExternalSubtitle()
    }

    @objc func addExternalAudioAction() {
        activePlayer?.addExternalAudio()
    }

    @objc func toggleVideoInfoAction() {
        if let pw = activePlayer, let win = pw.window, win.isVisible {
            let event = NSEvent.keyEvent(with: .keyDown,
                                         location: .zero,
                                         modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber,
                                         context: nil,
                                         characters: "i",
                                         charactersIgnoringModifiers: "i",
                                         isARepeat: false,
                                         keyCode: 34)
            if let event = event {
                win.sendEvent(event)
            }
        }
    }

    // ── New menu actions ──

    @objc func openURLAction() {
        // Focus URL field in active player (or create new player + show URL input)
        if let pw = activePlayer, let win = pw.window, win.isVisible {
            let event = NSEvent.keyEvent(with: .keyDown,
                                         location: .zero,
                                         modifierFlags: [.command],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber,
                                         context: nil,
                                         characters: "u",
                                         charactersIgnoringModifiers: "u",
                                         isARepeat: false,
                                         keyCode: 32)
            if let event = event {
                win.sendEvent(event)
            }
        } else {
            // No player open — show welcome with URL focus
            showWelcome()
        }
    }

    @objc func closeWindowAction() {
        NSApp.keyWindow?.close()
    }

    @objc func stopAction() {
        activePlayer?.mpv.stop()
    }

    @objc func frameStepAction() {
        activePlayer?.mpv.frameStep()
    }

    @objc func frameBackStepAction() {
        activePlayer?.mpv.frameBackStep()
    }

    @objc func seekForward30Action() {
        activePlayer?.mpv.seek(by: 30)
    }

    @objc func seekBackward30Action() {
        activePlayer?.mpv.seek(by: -30)
    }

    @objc func speedUpAction() {
        guard let pw = activePlayer else { return }
        let speed = min(4.0, pw.mpv.getSpeed() + 0.25)
        pw.mpv.setSpeed(speed)
    }

    @objc func speedDownAction() {
        guard let pw = activePlayer else { return }
        let speed = max(0.25, pw.mpv.getSpeed() - 0.25)
        pw.mpv.setSpeed(speed)
    }

    @objc func resetSpeedAction() {
        activePlayer?.mpv.setSpeed(1.0)
    }

    @objc func setSpeedFromMenu(_ sender: NSMenuItem) {
        guard let label = sender.representedObject as? String,
              let pw = activePlayer else { return }
        let s = Double(label.replacingOccurrences(of: "x", with: "")) ?? 1.0
        pw.mpv.setSpeed(s)
    }

    @objc func setABLoopAction() {
        guard let pw = activePlayer, let handle = pw.mpv.mpvHandle else { return }
        mpv_command_string(handle, "ab-loop")
    }

    @objc func prevFileAction() {
        activePlayer?.mpv.prevFile()
    }

    @objc func nextFileAction() {
        activePlayer?.mpv.nextFile()
    }

    @objc func halfSizeAction() {
        resizeActivePlayer(scale: 0.5)
    }

    @objc func normalSizeAction() {
        resizeActivePlayer(scale: 1.0)
    }

    @objc func doubleSizeAction() {
        resizeActivePlayer(scale: 2.0)
    }

    private func resizeActivePlayer(scale: Double) {
        guard let pw = activePlayer, let win = pw.window,
              !win.styleMask.contains(.fullScreen) else { return }
        let info = pw.mpv.getVideoInfo()
        guard info.width > 0, info.height > 0 else { return }
        let newW = Double(info.width) * scale
        let newH = Double(info.height) * scale
        var frame = win.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: newW, height: newH)
        frame.origin = NSPoint(x: center.x - newW / 2, y: center.y - newH / 2)
        win.setFrame(frame, display: true, animate: true)
    }

    @objc func setAspectFromMenu(_ sender: NSMenuItem) {
        guard let aspect = sender.representedObject as? String,
              let pw = activePlayer else { return }
        pw.mpv.setAspectOverride(aspect)
    }

    @objc func toggleDeinterlaceAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "cycle deinterlace")
    }

    @objc func screenshotAction() {
        guard let pw = activePlayer else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "screenshot.png"
        if panel.runModal() == .OK, let url = panel.url {
            _ = pw.mpv.screenshotToFile(url.path)
        }
    }

    @objc func audioDelayUpAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add audio-delay 0.1")
    }

    @objc func audioDelayDownAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add audio-delay -0.1")
    }

    @objc func resetAudioDelayAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "set audio-delay 0")
    }

    @objc func toggleSubVisibilityAction() {
        activePlayer?.mpv.toggleSubVisibility()
    }

    @objc func subDelayUpAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add sub-delay 0.1")
    }

    @objc func subDelayDownAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add sub-delay -0.1")
    }

    @objc func resetSubDelayAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "set sub-delay 0")
    }

    @objc func subFontSizeUpAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add sub-font-size 2")
    }

    @objc func subFontSizeDownAction() {
        guard let handle = activePlayer?.mpv.mpvHandle else { return }
        mpv_command_string(handle, "add sub-font-size -2")
    }

    @objc func toggleFloatOnTopAction() {
        guard let win = activePlayer?.window else { return }
        if win.level == .floating {
            win.level = .normal
        } else {
            win.level = .floating
        }
    }
}
