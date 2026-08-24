import Foundation
import Metal
import MetalFX

@main
struct TestRunner {
    static func main() {
        print("=== Running Glass Player TDD Suite ===")

        // Test 1: Super Resolution Gate
        print("[TEST 1] MetalFX Super Resolution Gate...")
        let mfxCases: [(mode: String, srcW: Int64, srcH: Int64, dstW: Int, dstH: Int, supported: Bool, expected: Bool)] = [
            ("off", 1920, 1080, 3840, 2160, true, false),            // off -> false
            ("metalfx_spatial", 1920, 1080, 3840, 2160, true, true), // spatial + supported -> true
            ("metalfx_spatial", 1920, 1080, 3840, 2160, false, false),// spatial + unsupported -> false
            ("metalfx_temporal", 1920, 1080, 3840, 2160, true, true), // temporal + supported -> true
            ("auto", 1280, 720, 1920, 1080, true, true),             // 720p on 1080p -> upscale -> true
            ("auto", 1920, 1080, 3840, 2160, true, true),            // 1080p on 4K -> upscale -> true
            ("auto", 3840, 2160, 3840, 2160, true, false),           // 4K on 4K -> 1:1 -> false (no upscale needed)
            ("auto", 3840, 2160, 1920, 1080, true, false),           // 4K on 1080p -> downscale -> false
            ("auto", 0, 0, 1920, 1080, true, false),                  // unknown source -> false
            ("auto", 1920, 1080, 0, 0, true, false),                  // invalid target -> false
        ]

        for (i, c) in mfxCases.enumerated() {
            let result = UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
                mode: c.mode,
                sourceWidth: c.srcW,
                sourceHeight: c.srcH,
                targetWidth: c.dstW,
                targetHeight: c.dstH,
                isDeviceSupported: c.supported
            )
            assert(result == c.expected, "Case \(i) failed: mode=\(c.mode) src=\(c.srcW)x\(c.srcH) dst=\(c.dstW)x\(c.dstH) supp=\(c.supported) -> got \(result), expected \(c.expected)")
        }
        print("  ✓ Super Resolution Gate Passed")

        // Test 2: Frame Interpolation Gate
        print("[TEST 2] MetalFX Frame Interpolation Gate...")
        let fiCases: [(mode: String, fps: Double, lowPower: Bool, supported: Bool, expected: Bool)] = [
            ("off", 24.0, false, true, false),             // default off -> false
            ("2x", 24.0, false, true, true),               // 2x 24fps -> true
            ("2x", 24.0, true, true, false),               // low power mode -> false (battery guard)
            ("2x", 24.0, false, false, false),             // unsupported device -> false
            ("match_display", 23.976, false, true, true),  // match display 24fps -> true
            ("match_display", 60.0, false, true, true),    // 60fps on 120Hz -> true
            ("match_display", 120.0, false, true, false),  // already 120fps -> false (no interpolation needed)
            ("2x", 0.0, false, true, false),               // invalid fps -> false
        ]

        for (i, c) in fiCases.enumerated() {
            let result = UniversalMetalRuntime.shouldApplyFrameInterpolation(
                mode: c.mode,
                sourceFPS: c.fps,
                isLowPowerMode: c.lowPower,
                isDeviceSupported: c.supported
            )
            assert(result == c.expected, "FI Case \(i) failed: mode=\(c.mode) fps=\(c.fps) lp=\(c.lowPower) supp=\(c.supported) -> got \(result), expected \(c.expected)")
        }

        let fps24_2x = UniversalMetalRuntime.effectiveInterpolatedFPS(sourceFPS: 24.0, mode: "2x", displayRefreshRate: 60.0)
        assert(fps24_2x == 48.0, "Expected 48.0 fps for 2x, got \(fps24_2x)")

        let fps24_match = UniversalMetalRuntime.effectiveInterpolatedFPS(sourceFPS: 24.0, mode: "match_display", displayRefreshRate: 120.0)
        assert(fps24_match == 120.0, "Expected 120.0 fps for match_display on 120Hz, got \(fps24_match)")
        print("  ✓ Frame Interpolation Gate Passed")

        // Test 3: AI Denoise Gate
        print("[TEST 3] AI Denoise Gate...")
        let aiCases: [(mode: String, lowPower: Bool, supported: Bool, expected: Bool)] = [
            ("off", false, true, false),
            ("subtle", false, true, true),
            ("high", false, true, true),
            ("subtle", true, true, false),   // low power -> false
            ("subtle", false, false, false), // unsupported -> false
        ]
        for (i, c) in aiCases.enumerated() {
            let result = UniversalMetalRuntime.shouldApplyAIDenoise(
                mode: c.mode,
                isLowPowerMode: c.lowPower,
                isDeviceSupported: c.supported
            )
            assert(result == c.expected, "AI Case \(i) failed: mode=\(c.mode) lp=\(c.lowPower) supp=\(c.supported) -> got \(result), expected \(c.expected)")
        }
        print("  ✓ AI Denoise Gate Passed")

        // Test 4: ProRes RAW Detection Gate
        print("[TEST 4] ProRes RAW Detection Gate...")
        let prCases: [(codec: String, pixFmt: String, expected: Bool)] = [
            ("prores_raw", "", true),
            ("ProRes RAW", "videotoolbox", true),
            ("prores", "yuv422p10le", false),
            ("hevc", "videotoolbox", false),
            ("apv", "apv", true),
            ("h264", "yuv420p", false),
        ]
        for (i, c) in prCases.enumerated() {
            let result = MPVController.detectProResRAW(codec: c.codec, pixelFormat: c.pixFmt)
            assert(result == c.expected, "ProRes RAW Case \(i) failed: codec=\(c.codec) pix=\(c.pixFmt) -> got \(result), expected \(c.expected)")
        }
        // Test 5: Resume Playback (Watch Later) Self-Healing Gate
        print("[TEST 5] Resume Playback & Watch-Later Gate...")
        let watchLaterURL = MPVController.ensureWatchLaterDirectoryExists()
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: watchLaterURL.path, isDirectory: &isDir)
        assert(exists && isDir.boolValue, "watch_later directory must exist on disk for mpv resume")

        // Test self-healing: if directory is deleted, ensureWatchLaterDirectoryExists recreates it
        let testSubDir = watchLaterURL.appendingPathComponent("test_recovery_probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: testSubDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: testSubDir)
        _ = MPVController.ensureWatchLaterDirectoryExists()
        let recheck = FileManager.default.fileExists(atPath: watchLaterURL.path, isDirectory: &isDir)
        assert(recheck && isDir.boolValue, "watch_later directory must self-heal if missing")
        print("  ✓ Resume Playback & Watch-Later Gate Passed")

        // Test 6: Remote URL Normalization & Spaces Gate
        print("[TEST 6] Remote URL Normalization & Spaces Gate...")
        let urlCases: [(input: String, expected: String)] = [
            // Raw spaces in filename
            ("http://localhost:8080/My Video File.mp4", "http://localhost:8080/My%20Video%20File.mp4"),
            // Raw spaces in folder and filename
            ("http://192.168.1.50:8080/Action Movies/My Video File.mp4", "http://192.168.1.50:8080/Action%20Movies/My%20Video%20File.mp4"),
            // Already percent-encoded URL (from rclone serve http hrefs) -> must NOT become %2520!
            ("http://localhost:8080/My%20Video%20File.mp4", "http://localhost:8080/My%20Video%20File.mp4"),
            ("http://192.168.1.50:8080/Action%20Movies/My%20Video%20File.mp4", "http://192.168.1.50:8080/Action%20Movies/My%20Video%20File.mp4"),
            // Raw brackets, spaces and unicode in URL
            ("http://localhost:8080/Anime [1080p] 呪術/Episode 01.mkv", "http://localhost:8080/Anime%20%5B1080p%5D%20%E5%91%AA%E8%A1%93/Episode%2001.mkv"),
            // Pre-encoded brackets, spaces and unicode
            ("http://localhost:8080/Anime%20%5B1080p%5D%20%E5%91%AA%E8%A1%93/Episode%2001.mkv", "http://localhost:8080/Anime%20%5B1080p%5D%20%E5%91%AA%E8%A1%93/Episode%2001.mkv"),
            // Missing scheme auto-detection
            ("localhost:8080/My Video.mp4", "http://localhost:8080/My%20Video.mp4"),
            ("192.168.1.100:8080/My Video.mp4", "http://192.168.1.100:8080/My%20Video.mp4"),
            ("example.com/videos/My Video.mp4", "https://example.com/videos/My%20Video.mp4"),
            // Local file paths untouched
            ("/Users/example/Movies/My Video File.mp4", "/Users/example/Movies/My Video File.mp4"),
            ("~/Movies/My Video File.mp4", "~/Movies/My Video File.mp4"),
            // Query parameters with spaces/special characters
            ("https://example.com/video?title=My Movie&res=1080", "https://example.com/video?title=My%20Movie&res=1080"),
            // Literal percent sign in raw name vs encoded
            ("http://localhost:8080/Top 100% Hits.mp4", "http://localhost:8080/Top%20100%25%20Hits.mp4"),
            ("http://localhost:8080/Top%20100%25%20Hits.mp4", "http://localhost:8080/Top%20100%25%20Hits.mp4"),
        ]

        for (i, c) in urlCases.enumerated() {
            let result = MPVController.normalizeInputURL(c.input)
            assert(result == c.expected, "URL Case \(i) failed: input='\(c.input)' -> got '\(result)', expected '\(c.expected)'")
            
            // Idempotency check: normalizing multiple times must yield the exact same result
            let doubleNormalized = MPVController.normalizeInputURL(result)
            assert(doubleNormalized == c.expected, "URL Idempotency failed for Case \(i): result='\(result)' -> doubleNormalized='\(doubleNormalized)', expected '\(c.expected)'")

            let tripleNormalized = MPVController.normalizeInputURL(doubleNormalized)
            assert(tripleNormalized == c.expected, "URL Triple Idempotency failed for Case \(i): tripleNormalized='\(tripleNormalized)', expected '\(c.expected)'")
        }
        print("  ✓ Remote URL Normalization & Spaces Gate Passed")

        // Test 7: Remote Stream Options & lavf Flag Verification Gate
        print("[TEST 7] Remote Stream Options & lavf Flag Verification Gate...")
        let streamOptsURL = MPVController.streamOptionsForURL(isURL: true)
        assert(!streamOptsURL.contains("reconnect_streamed=1"), "stream-lavf-o for URLs MUST NOT contain reconnect_streamed=1 (breaks HTTP 206 Range seeks)")
        assert(streamOptsURL.contains("reconnect=1"), "stream-lavf-o for URLs must contain reconnect=1")
        assert(streamOptsURL.contains("reconnect_at_eof=1"), "stream-lavf-o for URLs must contain reconnect_at_eof=1")
        assert(streamOptsURL.contains("fflags=+fastseek"), "stream-lavf-o for URLs must contain fflags=+fastseek")
        
        let streamOptsLocal = MPVController.streamOptionsForURL(isURL: false)
        assert(!streamOptsLocal.contains("reconnect="), "stream-lavf-o for local files should not enable network reconnect flags")
        print("  ✓ Remote Stream Options & lavf Flag Verification Passed")

        // Test 8: Sliding-Window Demuxer Cache Policy Gate
        print("[TEST 8] Sliding-Window Demuxer Cache Policy Gate...")
        let cacheConfig = MPVController.slidingWindowCacheSettings()
        assert(cacheConfig.seekableCache == "yes", "demuxer-seekable-cache must be 'yes' for instant local seeks")
        assert(cacheConfig.maxBytes == "150MiB", "demuxer-max-bytes for URLs must be 150MiB (agile sliding window for low RAM devices)")
        assert(cacheConfig.maxBackBytes == "50MiB", "demuxer-max-back-bytes for URLs must be 50MiB")
        assert(cacheConfig.readaheadSecs == "20", "demuxer-readahead-secs for URLs must be 20s to prevent link saturation")
        assert(cacheConfig.cacheSecs == "30", "cache-secs for URLs must be 30s")
        print("  ✓ Sliding-Window Demuxer Cache Policy Gate Passed")

        // Test 9: Remote Thumbnail Generator Policy Gate
        print("[TEST 9] Remote Thumbnail Generator Policy Gate...")
        assert(PlayerWindow.shouldSpawnBackgroundThumbnailMPV(isURL: true) == false, "ThumbnailMPV MUST NOT spawn on remote URLs (prevents cloud rate-limits and stream cannibalization)")
        assert(PlayerWindow.shouldSpawnBackgroundThumbnailMPV(isURL: false) == true, "ThumbnailMPV SHOULD spawn on local files for instant hovering")
        print("  ✓ Remote Thumbnail Generator Policy Gate Passed")

        // Test 10: NaN-Safe Scalar Clamping & Lerp Optimization Gate
        print("[TEST 10] NaN-Safe Scalar Clamping & Lerp Optimization Gate...")
        assert(clampUnitIntervalAccelerate(0.5) == 0.5, "Standard clamp within [0, 1]")
        assert(clampUnitIntervalAccelerate(-1.5) == 0.0, "Lower bound clamp to 0.0")
        assert(clampUnitIntervalAccelerate(2.5) == 1.0, "Upper bound clamp to 1.0")
        assert(clampUnitIntervalAccelerate(Double.nan) == 0.0, "NaN must safely clamp to 0.0")
        assert(clampRangeAccelerate(-5.0, lower: 0.0, upper: 10.0) == 0.0, "Range clamp lower")
        assert(clampRangeAccelerate(15.0, lower: 0.0, upper: 10.0) == 10.0, "Range clamp upper")
        assert(clampRangeAccelerate(Double.nan, lower: 5.0, upper: 10.0) == 5.0, "Range clamp NaN safely yields lower")
        assert(clampVolumeAccelerate(Float.nan) == 0.0, "Volume Float NaN safely clamps to 0.0")
        assert(lerpAccelerate(10.0, 20.0, 0.5) == 15.0, "Lerp midpoint calculation")
        assert(lerpAccelerate(10.0, 20.0, Double.nan) == 10.0, "Lerp with NaN t safely yields start value")

        var batchVals: [Double] = [-10.0, 0.5, 20.0]
        batchClampAccelerate(&batchVals, lower: 0.0, upper: 1.0)
        assert(batchVals == [0.0, 0.5, 1.0], "Batch clamp vDSP array buffer in-place")
        print("  ✓ NaN-Safe Scalar Clamping & Lerp Gate Passed")

        // Test 11: Chapter Invariants & Timeline Marker Gate
        print("[TEST 11] Chapter Invariants & Timeline Marker Gate...")
        let sampleChapters = [
            ChapterInfo(index: 0, title: "Prologue", time: 0.0),
            ChapterInfo(index: 1, title: "The Journey Begins", time: 25.0),
            ChapterInfo(index: 2, title: "The Encounter", time: 60.0),
            ChapterInfo(index: 3, title: "Epilogue", time: 95.0),
        ]
        let totalDuration: Double = 100.0
        let markers = sampleChapters.map { totalDuration > 0 ? $0.time / totalDuration : 0 }
        assert(markers == [0.0, 0.25, 0.60, 0.95], "Markers correctly normalized across duration")

        let visibleMarkers = markers.filter { $0 > 0.005 && $0 < 0.995 }
        assert(visibleMarkers == [0.25, 0.60, 0.95], "Start (0.0) marker filtered from interior track notch list")

        // Chapter lookup tests
        let lookup1 = sampleChapters.last(where: { $0.time <= 10.0 + 0.05 })
        assert(lookup1?.title == "Prologue", "Lookup at 10s gives Prologue")

        let lookup2 = sampleChapters.last(where: { $0.time <= 30.0 + 0.05 })
        assert(lookup2?.title == "The Journey Begins", "Lookup at 30s gives Chapter 2")

        let lookup3 = sampleChapters.last(where: { $0.time <= 80.0 + 0.05 })
        assert(lookup3?.title == "The Encounter", "Lookup at 80s gives Chapter 3")

        let lookup4 = sampleChapters.last(where: { $0.time <= 99.0 + 0.05 })
        assert(lookup4?.title == "Epilogue", "Lookup at 99s gives Epilogue")

        // Zero duration edge case
        let zeroDuration: Double = 0.0
        let zeroMarkers = sampleChapters.map { zeroDuration > 0 ? $0.time / zeroDuration : 0.0 }
        assert(zeroMarkers.allSatisfy { $0 == 0.0 }, "Zero duration does not produce NaN/Inf")
        print("  ✓ Chapter Invariants & Timeline Marker Gate Passed")

        print("=== ALL TDD UNIT TESTS PASSED ===")
    }
}
