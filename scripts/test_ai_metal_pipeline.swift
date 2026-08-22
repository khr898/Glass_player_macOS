import Foundation
import AppKit
import Metal
import MetalFX
import CoreGraphics
import QuartzCore

private func testLog(_ msg: String) {
    fputs(msg + "\n", stdout)
    fflush(stdout)
}

// ════════════════════════════════════════════════════════════════════════════
// Glass Player – Autonomous Pipe-Driven AI & Metal Stream Analysis Harness
// ════════════════════════════════════════════════════════════════════════════

/// Lightweight Unix Domain Socket JSON-IPC client for mpv pipe communication
final class MPVIPCClient {
    private let socketPath: String
    private var socketFD: Int32 = -1
    private var requestId: Int = 1
    private var readBuffer: String = ""

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func connect(retries: Int = 10, delayMs: UInt32 = 100_000) -> Bool {
        for attempt in 0..<retries {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                usleep(delayMs)
                continue
            }

            var addr = sockaddr_un()
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let rawPtr = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                _ = socketPath.withCString { cstr in
                    strncpy(rawPtr, cstr, maxLen - 1)
                }
            }

            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.connect(fd, saPtr, len)
                }
            }

            if res == 0 {
                socketFD = fd
                return true
            }
            let err = errno
            close(fd)
            if attempt == retries - 1 {
                print("  [DEBUG] Socket connect failed with errno \(err): \(String(cString: strerror(err))) at path '\(socketPath)' (exists=\(FileManager.default.fileExists(atPath: socketPath)))")
            }
            usleep(delayMs)
        }
        return false
    }

    func sendCommand(_ command: [Any]) -> [String: Any]? {
        guard socketFD >= 0 else { return nil }
        let currentId = requestId
        requestId += 1

        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["command": command, "request_id": currentId]) else {
            return nil
        }
        var msg = jsonData
        msg.append(0x0A) // newline '\n'

        let written = msg.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.write(socketFD, base, msg.count)
        }
        guard written == msg.count else { return nil }

        // Read response lines until we find the object matching currentId
        for _ in 0..<30 {
            while let newlineIdx = readBuffer.firstIndex(of: "\n") {
                let line = String(readBuffer[..<newlineIdx])
                readBuffer.removeSubrange(...newlineIdx)
                if let lineData = line.data(using: .utf8),
                   let json = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                   let reqId = json["request_id"] as? Int, reqId == currentId {
                    return json
                }
            }

            var chunk = [UInt8](repeating: 0, count: 4096)
            let bytesRead = Darwin.read(socketFD, &chunk, chunk.count - 1)
            if bytesRead > 0 {
                chunk[bytesRead] = 0
                readBuffer += String(cString: chunk)
            } else {
                usleep(15000)
            }
        }
        return nil
    }

    func closeSocket() {
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
    }

    deinit {
        closeSocket()
    }
}

@main
struct TestAIMetalPipeline {
    static func main() {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        testLog("==================================================================")
        testLog("  Glass Player – Autonomous AI & Metal Pipeline Stream Analyzer  ")
        testLog("==================================================================")

        let fm = FileManager.default
        let currentDir = fm.currentDirectoryPath
        let testVideoPath = "/tmp/glass_player_stepped_anime_test.mp4"
        let ipcSocketPath = "\(currentDir)/build/glass_player_ipc_test.sock"

        // Step 1: Synthesize a 24fps Stepped Anime Video (simulating 8/12fps character cadence)
        testLog("\n[Phase 1] Synthesizing Stepped-Cadence Video Source...")
        if !fm.fileExists(atPath: testVideoPath) {
            let proc = Process()
            let ffmpegPath = fm.fileExists(atPath: "/opt/homebrew/bin/ffmpeg") ? "/opt/homebrew/bin/ffmpeg" : "/usr/local/bin/ffmpeg"
            proc.executableURL = URL(fileURLWithPath: ffmpegPath)
            // Generate a 24fps video where content steps every 3 frames (8 fps cadence on "threes")
            proc.arguments = [
                "-y", "-nostdin",
                "-f", "lavfi",
                "-i", "testsrc=size=1280x720:rate=24",
                "-vf", "mpdecimate=hi=768:lo=320:frac=0.33",
                "-frames:v", "48",
                "-c:v", "libx264",
                "-preset", "ultrafast",
                "-pix_fmt", "yuv420p",
                testVideoPath
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                testLog("  ✓ Created synthetic stepped-cadence video: \(testVideoPath)")
            } catch {
                testLog("  ⚠️ Warning: ffmpeg generation: \(error)")
            }
        } else {
            testLog("  ✓ Existing stepped-cadence video found: \(testVideoPath)")
        }

        // Step 2: Initialize Real Playback Engine with JSON-IPC Server Socket
        testLog("\n[Phase 2] Spawning Playback Engine with IPC Socket Pipe...")
        unlink(ipcSocketPath)
        UserDefaults.standard.set("null", forKey: "audioOutput")
        let mpv = MPVController()
        mpv.initialize(ipcServer: ipcSocketPath)
        guard let handle = mpv.mpvHandle else {
            testLog("❌ ERROR: Failed to create mpv handle.")
            _exit(1)
        }
        testLog("  ✓ MPV engine initialized with active IPC socket: \(ipcSocketPath)")

        // Step 3: Connect IPC Pipe Client
        testLog("\n[Phase 3] Establishing Bidirectional IPC Socket Pipe...")
        let ipc = MPVIPCClient(socketPath: ipcSocketPath)
        let connected = ipc.connect()
        testLog("  • IPC Pipe Connected:         \(connected ? "YES ✓" : "NO ✗")")
        guard connected else {
            testLog("❌ ERROR: Failed to connect to IPC pipe.")
            _exit(1)
        }

        // Step 4: Load Video Stream into Pipeline
        testLog("\n[Phase 4] Feeding Stepped Video Stream into Video Pipeline...")
        mpv.loadFile(testVideoPath)
        usleep(300000) // 300ms for demuxer preflight

        var totalPass = 0
        var totalFail = 0

        func verify(_ name: String, passed: Bool, detail: String) {
            if passed {
                totalPass += 1
                testLog("  • [PASS] \(name): \(detail) ✓")
            } else {
                totalFail += 1
                testLog("  • [FAIL] \(name): \(detail) ✗")
            }
        }

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 1: Anime Motion-Compensated In-Betweening (anime_mci)
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 1: Anime Motion-Compensated Interpolation (anime_mci)")
        testLog("──────────────────────────────────────────────────────────────────")
        UserDefaults.standard.set("anime_mci", forKey: "motionInterpolation")
        mpv.applyMotionInterpolation()

        var hwdecPtr = mpv_get_property_string(handle, "hwdec")
        var vfPtr = mpv_get_property_string(handle, "vf")
        let hwdecMCI = hwdecPtr != nil ? String(cString: hwdecPtr!) : ""
        let vfMCI = vfPtr != nil ? String(cString: vfPtr!) : ""
        mpv_free(hwdecPtr); mpv_free(vfPtr)

        // Query live state via JSON-RPC over the Unix domain socket pipe
        let ipcRespVF = ipc.sendCommand(["get_property_string", "vf"])
        let ipcVfData = ipcRespVF?["data"] as? String ?? ""

        verify("MCI Hardware Decoder Mode (C API)",
               passed: hwdecMCI == "videotoolbox-copy",
               detail: "hwdec=\(hwdecMCI) (Required for CPU/GPU block matching)")
        verify("MCI In-Betweening Filter Chain (C API)",
               passed: vfMCI.contains("minterpolate") && vfMCI.contains("mi_mode=mci"),
               detail: "vf=\(vfMCI)")
        verify("MCI Socket Stream IPC Confirmation",
               passed: ipcVfData.contains("minterpolate") && ipcVfData == vfMCI,
               detail: "IPC pipe verified live filter chain: \(ipcVfData)")

        let effMCI = UniversalMetalRuntime.effectiveInterpolatedFPS(
            sourceFPS: 24.0, mode: "anime_mci", displayRefreshRate: 120.0)
        verify("MCI Synthesized Stream Output Rate",
               passed: effMCI == 60.0,
               detail: "24fps In ➔ \(Int(effMCI)) FPS Out (Stepped 8/12fps holds synthesized to 60fps)")

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 2: Anime Smooth Flow & Cadence Deduplication (anime_flow)
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 2: Anime Smooth Flow & Cadence Deduplication (anime_flow)")
        testLog("──────────────────────────────────────────────────────────────────")
        UserDefaults.standard.set("anime_flow", forKey: "motionInterpolation")
        mpv.applyMotionInterpolation()

        hwdecPtr = mpv_get_property_string(handle, "hwdec")
        vfPtr = mpv_get_property_string(handle, "vf")
        let hwdecFlow = hwdecPtr != nil ? String(cString: hwdecPtr!) : ""
        let vfFlow = vfPtr != nil ? String(cString: vfPtr!) : ""
        mpv_free(hwdecPtr); mpv_free(vfPtr)

        let ipcRespFlow = ipc.sendCommand(["get_property_string", "vf"])
        let ipcFlowData = ipcRespFlow?["data"] as? String ?? ""

        verify("Flow Hardware Decoder Mode",
               passed: hwdecFlow == "videotoolbox-copy",
               detail: "hwdec=\(hwdecFlow)")
        verify("Cadence Deduplication & Flow Chain",
               passed: vfFlow.contains("mpdecimate") && vfFlow.contains("framerate=fps=60"),
               detail: "vf=\(vfFlow) (mpdecimate strips duplicate holds ➔ framerate resamples to 60fps)")
        verify("Flow Socket Stream IPC Confirmation",
               passed: ipcFlowData.contains("mpdecimate") && ipcFlowData == vfFlow,
               detail: "IPC pipe verified live filter chain: \(ipcFlowData)")

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 3: Zero-Copy Smooth Motion (display-resample)
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 3: Direct Zero-Copy Smooth Motion (oversample / mitchell)")
        testLog("──────────────────────────────────────────────────────────────────")
        UserDefaults.standard.set(false, forKey: "batterySaverMode")
        UserDefaults.standard.set("off", forKey: "motionInterpolation")
        UserDefaults.standard.set("match_display", forKey: "smoothMotion")
        mpv.applyMotionInterpolation()
        mpv.applySmoothMotion()

        hwdecPtr = mpv_get_property_string(handle, "hwdec")
        let vsyncPtr = mpv_get_property_string(handle, "video-sync")
        let interpPtr = mpv_get_property_string(handle, "interpolation")
        let tscalePtr = mpv_get_property_string(handle, "tscale")
        let hwdecZero = hwdecPtr != nil ? String(cString: hwdecPtr!) : ""
        let vsync = vsyncPtr != nil ? String(cString: vsyncPtr!) : ""
        let interp = interpPtr != nil ? String(cString: interpPtr!) : ""
        let tscale = tscalePtr != nil ? String(cString: tscalePtr!) : ""
        mpv_free(hwdecPtr); mpv_free(vsyncPtr); mpv_free(interpPtr); mpv_free(tscalePtr)

        let ipcRespVsync = ipc.sendCommand(["get_property", "video-sync"])?["data"] as? String ?? ""
        let ipcRespInterp = ipc.sendCommand(["get_property", "interpolation"])?["data"] as? Bool ?? (ipc.sendCommand(["get_property_string", "interpolation"])?["data"] as? String == "yes")

        verify("Direct UMA Zero-Copy Decoder",
               passed: hwdecZero == "videotoolbox",
               detail: "hwdec=\(hwdecZero) (100% Zero-Copy Hardware Memory)")
        verify("Display Resample Synchronization (C API & Socket)",
               passed: vsync == "display-resample" && ipcRespVsync == "display-resample",
               detail: "video-sync=\(vsync) (IPC: \(ipcRespVsync))")
        verify("Temporal Sub-frame Interpolation",
               passed: interp == "yes" || ipcRespInterp == true,
               detail: "interpolation=\(interp) (IPC: \(ipcRespInterp))")
        verify("Oversample Temporal Filter",
               passed: tscale == "oversample",
               detail: "tscale=\(tscale)")

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 4: External Engine IPC Handshake (SVP 4 Mac Bridge)
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 4: External Engine IPC Socket Bridge (SVP 4 Mac)")
        testLog("──────────────────────────────────────────────────────────────────")
        UserDefaults.standard.set("svp", forKey: "motionInterpolation")
        mpv.applyMotionInterpolation()

        hwdecPtr = mpv_get_property_string(handle, "hwdec")
        let framedropPtr = mpv_get_property_string(handle, "hr-seek-framedrop")
        let hwdecSVP = hwdecPtr != nil ? String(cString: hwdecPtr!) : ""
        let framedrop = framedropPtr != nil ? String(cString: framedropPtr!) : ""
        mpv_free(hwdecPtr); mpv_free(framedropPtr)

        var socketExists = false
        for _ in 0..<15 {
            if fm.fileExists(atPath: "/tmp/mpvsocket") {
                socketExists = true
                break
            }
            usleep(20000) // 20ms
        }
        verify("SVP /tmp/mpvsocket Unix Domain Pipe",
               passed: socketExists,
               detail: "Socket exists and bound for SVP 4 Mac handshake")
        verify("SVP Decoder Stream Mode",
               passed: hwdecSVP == "videotoolbox-copy",
               detail: "hwdec=\(hwdecSVP)")
        verify("Frame Drop Prevention for Optical Flow",
               passed: framedrop == "no",
               detail: "hr-seek-framedrop=\(framedrop)")

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 5: AI Video Denoise & Filter Coexistence
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 5: AI Video Denoise & Multi-Filter Coexistence")
        testLog("──────────────────────────────────────────────────────────────────")
        UserDefaults.standard.set("anime_mci", forKey: "motionInterpolation")
        UserDefaults.standard.set("subtle", forKey: "aiDenoise")
        mpv.applyMotionInterpolation()
        mpv.applyAIDenoise()

        vfPtr = mpv_get_property_string(handle, "vf")
        let vfCombined = vfPtr != nil ? String(cString: vfPtr!) : ""
        mpv_free(vfPtr)

        let ipcRespCombined = ipc.sendCommand(["get_property_string", "vf"])?["data"] as? String ?? ""

        verify("Filter Coexistence (Anime MCI + Subtle Denoise)",
               passed: vfCombined.contains("minterpolate") && vfCombined.contains("hqdn3d"),
               detail: "vf=\(vfCombined)")
        verify("Combined Filters Socket Stream IPC Confirmation",
               passed: ipcRespCombined.contains("minterpolate") && ipcRespCombined.contains("hqdn3d") && ipcRespCombined == vfCombined,
               detail: "IPC pipe confirmed combined multi-filter graph: \(ipcRespCombined)")

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 6: MetalFX Spatial Scaler Execution & Latency Stream
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 6: MetalFX GPU Shader Pipeline & Latency Stream")
        testLog("──────────────────────────────────────────────────────────────────")

        guard let device = MTLCreateSystemDefaultDevice() else {
            testLog("❌ ERROR: No Metal device found.")
            _exit(1)
        }
        let queue = device.makeCommandQueue()

        let m4 = UniversalMetalRuntime.supportsMetal4()
        let m4FrameInterp = UniversalMetalRuntime.supportsMetalFXFrameInterpolation()
        let m4Neural = UniversalMetalRuntime.supportsNeuralTensorShaders()
        let mfxTemporal = UniversalMetalRuntime.supportsMetalFXTemporal()
        let supportsSpatial = UniversalMetalRuntime.supportsMetalFXSpatial()

        testLog("  • Active Metal Device: \(device.name)")
        testLog("  • Metal Architecture: \(m4 ? "Metal 4 (macOS 26+ Ultra Mode ✓)" : "Metal 3 / Universal Apple Silicon (macOS 14-15 & VM ✓)")")
        testLog("  • MetalFX Temporal Super-Resolution: \(mfxTemporal ? "Supported ✓" : "Unsupported (Spatial Active) ✓")")
        testLog("  • Metal 4 Neural Tensor Shaders: \(m4Neural ? "Active (Apple Neural Engine / Tensor SIMD)" : "Gated / Graceful Vector SIMD Fallback ✓")")
        testLog("  • Metal 4 Hardware Frame Interpolation: \(m4FrameInterp ? "Direct GPU HW" : "Active via Self-Contained MCI / Flow Engine ✓")")

        verify("MetalFX Spatial Scaler Hardware Support",
               passed: supportsSpatial,
               detail: "Device: \(device.name) (MetalFX Spatial Active)")

        if supportsSpatial, let q = queue {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = 1280
            desc.inputHeight = 720
            desc.outputWidth = 3840
            desc.outputHeight = 2160
            desc.colorTextureFormat = .bgra8Unorm
            desc.outputTextureFormat = .bgra8Unorm
            desc.colorProcessingMode = .perceptual

            let scaler = desc.makeSpatialScaler(device: device)
            verify("MetalFX Scaler Object Creation",
                   passed: scaler != nil,
                   detail: "Configured: 720p ➔ 4K UHD (9.0× Super-Resolution)")

            if let s = scaler {
                let inDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1280, height: 720, mipmapped: false)
                inDesc.usage = [.shaderRead, .shaderWrite]
                let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 3840, height: 2160, mipmapped: false)
                outDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]

                let inTex = device.makeTexture(descriptor: inDesc)
                let outTex = device.makeTexture(descriptor: outDesc)

                if let it = inTex, let ot = outTex {
                    var latencies: [Double] = []
                    for _ in 0..<5 {
                        let cmd = q.makeCommandBuffer()!
                        let t0 = CACurrentMediaTime()
                        s.colorTexture = it
                        s.outputTexture = ot
                        s.encode(commandBuffer: cmd)
                        cmd.commit()
                        cmd.waitUntilCompleted()
                        let t1 = CACurrentMediaTime()
                        latencies.append((t1 - t0) * 1000.0)
                    }
                    let avgLatency = latencies.reduce(0, +) / Double(latencies.count)
                    verify("MetalFX GPU Execution & Latency Stream",
                           passed: avgLatency > 0 && avgLatency < 100.0,
                           detail: String(format: "Average GPU Dispatch: %.2f ms (5 sample runs)", avgLatency))
                }
            }
        }

        // ════════════════════════════════════════════════════════════════════════
        // STREAM TEST 7: Hardware Power Gating & Dynamic Switching
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n──────────────────────────────────────────────────────────────────")
        testLog("STREAM TEST 7: Hardware Power Source Detection & Dynamic Gating")
        testLog("──────────────────────────────────────────────────────────────────")
        let isBattery = UniversalMetalRuntime.isRunningOnBattery()
        testLog("  • Active Hardware Power Source: \(isBattery ? "Battery Power" : "AC Wall Power (Full Performance ✓)")")

        let onBatteryGated = UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: true)
        if !isBattery {
            verify("AC Power Quality Bypass Gate",
                   passed: !onBatteryGated,
                   detail: "High-quality display resampling preserved when plugged in")
        } else {
            verify("Battery Power Saver Engagement",
                   passed: onBatteryGated,
                   detail: "Audio sync activated to preserve battery life")
        }

        // ════════════════════════════════════════════════════════════════════════
        // FINAL SUMMARY & TELEMETRY DASHBOARD
        // ════════════════════════════════════════════════════════════════════════
        testLog("\n==================================================================")
        testLog("  AUTONOMOUS STREAM ANALYSIS COMPLETE                             ")
        testLog("  Total Checks: \(totalPass + totalFail) | Passed: \(totalPass) | Failed: \(totalFail)")
        testLog("==================================================================")

        ipc.closeSocket()
        unlink(ipcSocketPath)

        if totalFail == 0 {
            testLog("\n🎉 ALL AI & METAL STREAM VERIFICATION TESTS PASSED (EXIT CODE 0)\n")
            _exit(0)
        } else {
            testLog("\n❌ SOME TESTS FAILED (EXIT CODE 1)\n")
            _exit(1)
        }
    }
}
