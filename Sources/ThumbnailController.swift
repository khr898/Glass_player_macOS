import Cocoa
// BridgingHeader: mpv/client.h, mpv/render.h, mpv/render_gl.h (via build.sh)

// ---------------------------------------------------------------------------
// ThumbnailMPV – lightweight headless mpv instance for thumbnail generation
// Seeks independently without disrupting the main player's playback.
//
// Extracted from PlayerWindow.swift (X1): this is the only self-contained
// thumbnail subsystem — own mpv handle, own queue, own tmp file. The cache
// dict + generator methods stay in PlayerWindow because they are coupled to
// its timeline / current-file / duration state.
// ---------------------------------------------------------------------------

class ThumbnailMPV {
    private var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "com.glassplayer.thumbnail-mpv", qos: .utility)
    private let tmpPath: String
    private var currentFile: String?
    private var currentIsURL = false
    // ponytail: set by shutdown() so the load/seek polling loops bail immediately
    // instead of blocking the queue up to 12s waiting for FILE_LOADED that will
    // never come on a dead/unreachable URL. Without this, window close deferred
    // thumbnail-mpv teardown by up to 12s per closing window.
    private var shouldCancel = false

    init() {
        tmpPath = NSTemporaryDirectory() + "glassplayer_thumb_\(ProcessInfo.processInfo.processIdentifier).jpg"
        setupMPV()
    }

    private func setupMPV() {
        handle = mpv_create()
        guard handle != nil else {
            print("[ThumbnailMPV] Failed to create mpv instance")
            return
        }

        // Headless: no video/audio output
        setOpt("vo", "null")
        setOpt("ao", "null")
        setOpt("aid", "no")          // disable audio decoding
        setOpt("sid", "no")          // disable subtitle decoding
        setOpt("hwdec", "videotoolbox")
        setOpt("keep-open", "yes")
        setOpt("idle", "yes")
        setOpt("osc", "no")
        setOpt("osd-level", "0")
        setOpt("terminal", "no")
        setOpt("msg-level", "all=no")
        // Fast decode for thumbnails
        setOpt("vd-lavc-threads", "4")
        setOpt("hr-seek-framedrop", "yes")
        setOpt("cache", "no")
        setOpt("cache-on-disk", "no")
        setOpt("demuxer-cache-dir", "")
        setOpt("demuxer-max-bytes", "5MiB")
        setOpt("demuxer-max-back-bytes", "1MiB")
        setOpt("stream-lavf-o", "fflags=+fastseek,reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
        // JPEG output for speed
        setOpt("screenshot-format", "jpg")
        setOpt("screenshot-jpeg-quality", "50")

        let err = mpv_initialize(handle!)
        if err < 0 {
            print("[ThumbnailMPV] Failed to initialize: \(String(cString: mpv_error_string(err)))")
            mpv_destroy(handle)
            handle = nil
        }
    }

    func stop() {
        shouldCancel = true
        if let handle = handle {
            mpv_command_string(handle, "stop")
            mpv_wakeup(handle)
        }
    }

    func loadSource(_ source: String, isURL: Bool) {
        queue.async { [weak self] in
            guard let self = self, let handle = self.handle else { return }
            guard source != self.currentFile else { return }
            self.currentFile = source
            self.currentIsURL = isURL

            // Load file paused so it doesn't play
            mpv_command_string(handle, "set pause yes")
            let mode = isURL ? "replace" : "replace"
            "loadfile".withCString { a0 in
                source.withCString { a1 in
                    mode.withCString { a2 in
                        var cPtrs: [UnsafePointer<CChar>?] = [a0, a1, a2, nil]
                        mpv_command(handle, &cPtrs)
                    }
                }
            }

            // Wait for file load. Network sources (rclone/http) need far longer
            // to fetch headers + cache the first chunk than local disk. 2s local,
            // up to 12s for URL — otherwise the thumb mpv never loads and EVERY
            // generateThumbnail returns nil (the "thumbnails don't load on
            // rclone" symptom).
            let waitCount = isURL ? 240 : 40   // 240*0.05 = 12s, 40*0.05 = 2s
            for _ in 0..<waitCount {
                if self.shouldCancel { return }
                guard let event = mpv_wait_event(handle, 0.05) else { continue }
                let eid = event.pointee.event_id
                if eid == MPV_EVENT_FILE_LOADED { break }
                // ponytail: break on END_FILE too — a load that immediately fails
                // (404/unsupported) used to wait the full 12s budget for nothing.
                if eid == MPV_EVENT_END_FILE { return }
            }
        }
    }

    /// Seek to time and take screenshot. Thread-safe. Returns resized NSImage or nil.
    func generateThumbnail(at time: Double) -> NSImage? {
        guard let handle = handle else { return nil }

        return queue.sync {
            // For remote URLs, use fast keyframe seeking to avoid heavy network decoding stalls;
            // for local files, use exact seek.
            let seekCmd = currentIsURL ? "seek \(time) absolute+keyframes" : "seek \(time) absolute+exact"
            mpv_command_string(handle, seekCmd)

            // Wait for PLAYBACK_RESTART with a hard wall-clock deadline.
            // Do NOT break on MPV_EVENT_NONE — that event fires when the queue is
            // momentarily empty, NOT when the seek is done. Network seek (rclone)
            // can take >1s fetching the relevant chunk, so URL sources get a 2s budget; local 300ms.
            let deadline = CACurrentMediaTime() + (currentIsURL ? 2.0 : 0.3)
            var restarted = false
            while CACurrentMediaTime() < deadline {
                if self.shouldCancel { return nil }
                guard let event = mpv_wait_event(handle, 0.05) else { break }
                if event.pointee.event_id == MPV_EVENT_PLAYBACK_RESTART { restarted = true; break }
            }
            // ponytail: if the seek never restarted (slow network stall), return
            // nil rather than screenshotting a stale/wrong frame. A wrong frame
            // cached here IS the "thumbnail ≠ frame" mismatch on click, and a
            // stuck cached frame is why thumbnails "stay stuck" on rclone.
            guard restarted else { return nil }

            // Take screenshot — stack-based withCString to avoid heap alloc
            "screenshot-to-file".withCString { a0 in
                self.tmpPath.withCString { a1 in
                    "video".withCString { a2 in
                        var cPtrs: [UnsafePointer<CChar>?] = [a0, a1, a2, nil]
                        mpv_command(handle, &cPtrs)
                    }
                }
            }

            // Give mpv time to flush the JPEG write to disk before we read it.
            Thread.sleep(forTimeInterval: 0.015)

            // Load the image
            var result: NSImage? = nil
            for attempt in 0..<4 {
                if let img = NSImage(contentsOfFile: tmpPath) {
                    let thumbSize = NSSize(width: 240, height: 135)
                    result = NSImage(size: thumbSize, flipped: false) { rect in
                        img.draw(in: rect,
                                 from: NSRect(origin: .zero, size: img.size),
                                 operation: .copy, fraction: 1.0)
                        return true
                    }
                    break
                }
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.01) }
            }
            try? FileManager.default.removeItem(atPath: tmpPath)
            return result
        }
    }

    func shutdown() {
        // ponytail: flip the cancel flag and wake mpv before sync-blocking on the
        // queue, so any in-flight loadSource/generateThumbnail polling loop exits
        // now instead of running out its 2–12s budget before we get to destroy.
        stop()
        queue.sync {
            if let handle = handle {
                mpv_terminate_destroy(handle)
                self.handle = nil
            }
        }
        try? FileManager.default.removeItem(atPath: tmpPath)
        currentFile = nil
    }

    private func setOpt(_ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    deinit {
        if let handle = handle {
            mpv_terminate_destroy(handle)
        }
        try? FileManager.default.removeItem(atPath: tmpPath)
    }
}