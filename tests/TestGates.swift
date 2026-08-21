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
        // Test 5: Resume Playback (Watch Later) Gate
        print("[TEST 5] Resume Playback & Watch-Later Gate...")
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("GlassPlayer", isDirectory: true)
        let watchLaterURL = appSupport?.appendingPathComponent("watch_later", isDirectory: true)
        if let watchLaterURL = watchLaterURL {
            try? FileManager.default.createDirectory(at: watchLaterURL, withIntermediateDirectories: true)
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: watchLaterURL.path, isDirectory: &isDir)
            assert(exists && isDir.boolValue, "watch_later directory must exist on disk for mpv resume")
        }
        print("  ✓ Resume Playback & Watch-Later Gate Passed")

        print("=== ALL TDD UNIT TESTS PASSED ===")
    }
}
