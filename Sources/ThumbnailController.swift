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
    private var currentFile: String?
    private var currentIsURL = false
    // ponytail: set by shutdown() so the load/seek polling loops bail immediately
    // instead of blocking the queue up to 12s waiting for FILE_LOADED that will
    // never come on a dead/unreachable URL. Without this, window close deferred
    // thumbnail-mpv teardown by up to 12s per closing window.
    private var shouldCancel = false

    init() {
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

    /// Construct a resized NSImage directly from raw uncompressed mpv node map.
    private func imageFromRawNode(_ resultNode: mpv_node) -> NSImage? {
        guard resultNode.format == MPV_FORMAT_NODE_MAP, let nodeMap = resultNode.u.list else { return nil }
        let count = Int(nodeMap.pointee.num)
        var width: Int = 0
        var height: Int = 0
        var stride: Int = 0
        var pixelFormat: String = ""
        var rawDataPtr: UnsafeMutableRawPointer? = nil
        var rawDataSize: Int = 0

        for i in 0..<count {
            guard let keyPtr = nodeMap.pointee.keys[i] else { continue }
            let key = String(cString: keyPtr)
            let valNode = nodeMap.pointee.values[i]
            switch key {
            case "w":
                if valNode.format == MPV_FORMAT_INT64 { width = Int(valNode.u.int64) }
            case "h":
                if valNode.format == MPV_FORMAT_INT64 { height = Int(valNode.u.int64) }
            case "stride":
                if valNode.format == MPV_FORMAT_INT64 { stride = Int(valNode.u.int64) }
            case "format":
                if valNode.format == MPV_FORMAT_STRING, let str = valNode.u.string {
                    pixelFormat = String(cString: str)
                }
            case "data":
                if valNode.format == MPV_FORMAT_BYTE_ARRAY, let ba = valNode.u.ba {
                    rawDataPtr = ba.pointee.data
                    rawDataSize = ba.pointee.size
                }
            default:
                break
            }
        }

        guard width > 0, height > 0, stride > 0, let dataPtr = rawDataPtr, rawDataSize > 0 else {
            return nil
        }

        // Determine bitmap info based on pixel format
        let bitmapInfo: CGBitmapInfo
        switch pixelFormat {
        case "bgr0":
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        case "bgra":
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        case "rgba":
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        case "rgb0":
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        default:
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(bytes: dataPtr, count: rawDataSize)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        let thumbSize = NSSize(width: 240, height: 135)
        let finalImage = NSImage(size: thumbSize, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.draw(cgImage, in: rect)
            return true
        }
        return finalImage
    }

    /// Seek to time and extract thumbnail in-memory (zero disk I/O). Thread-safe. Returns resized NSImage or nil.
    func generateThumbnail(at time: Double) -> NSImage? {
        guard let handle = handle else { return nil }

        return queue.sync {
            // For remote URLs, use fast keyframe seeking to avoid heavy network decoding stalls;
            // for local files, use exact seek.
            let seekCmd = currentIsURL ? "seek \(time) absolute+keyframes" : "seek \(time) absolute+exact"
            mpv_command_string(handle, seekCmd)

            // Wait for PLAYBACK_RESTART with a hard wall-clock deadline.
            let deadline = CACurrentMediaTime() + (currentIsURL ? 2.0 : 0.3)
            var restarted = false
            while CACurrentMediaTime() < deadline {
                if self.shouldCancel { return nil }
                guard let event = mpv_wait_event(handle, 0.05) else { break }
                if event.pointee.event_id == MPV_EVENT_PLAYBACK_RESTART { restarted = true; break }
            }
            guard restarted else { return nil }

            // Extract uncompressed frame buffer in-memory via screenshot-raw
            var cmdNode0 = mpv_node()
            cmdNode0.format = MPV_FORMAT_STRING
            cmdNode0.u.string = UnsafeMutablePointer<CChar>(mutating: ("screenshot-raw" as NSString).utf8String)

            var cmdNode1 = mpv_node()
            cmdNode1.format = MPV_FORMAT_STRING
            cmdNode1.u.string = UnsafeMutablePointer<CChar>(mutating: ("video" as NSString).utf8String)

            var cmdArray = [cmdNode0, cmdNode1]
            return cmdArray.withUnsafeMutableBufferPointer { bufPtr in
                var list = mpv_node_list(num: 2, values: bufPtr.baseAddress, keys: nil)
                var inputNode = mpv_node()
                inputNode.format = MPV_FORMAT_NODE_ARRAY
                inputNode.u.list = withUnsafeMutablePointer(to: &list) { $0 }

                var resultNode = mpv_node()
                let status = mpv_command_node(handle, &inputNode, &resultNode)

                var resultImage: NSImage? = nil
                if status >= 0 {
                    resultImage = self.imageFromRawNode(resultNode)
                    mpv_free_node_contents(&resultNode)
                }
                return resultImage
            }
        }
    }

    func shutdown() {
        stop()
        queue.sync {
            if let handle = handle {
                mpv_terminate_destroy(handle)
                self.handle = nil
            }
        }
        currentFile = nil
    }

    private func setOpt(_ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    deinit {
        if let handle = handle {
            mpv_terminate_destroy(handle)
        }
    }
}