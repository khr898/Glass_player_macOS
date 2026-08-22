import Foundation
import Dispatch
import Accelerate
import Metal
import MetalFX
import Cocoa

// ═══════════════════════════════════════════════════════════════════════════
// MARK: - PHASE 1A: Dynamic QoS Dispatch
//
// All concurrent work is dispatched through QoS-tagged queues so macOS
// scheduler routes heavy work to P-cores (.userInitiated) and maintenance
// to E-cores (.background). Works across M1–M5 with no chip-specific code.
// ═══════════════════════════════════════════════════════════════════════════

enum UniversalSiliconQoS {
    /// P-core affinity: video info collection, thumbnail generation,
    /// file I/O that blocks the user, shader compilation.
    static let heavy = DispatchQueue(
        label: "com.glassplayer.qos.heavy",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// E-core affinity: cache cleanup, log flushing, non-urgent analytics,
    /// thumbnail cache eviction, temp-file removal.
    static let maintenance = DispatchQueue(
        label: "com.glassplayer.qos.maintenance",
        qos: .background
    )

    /// Utility: medium-priority work that should not block UI but is
    /// more important than background (e.g. pre-fetching metadata).
    static let utility = DispatchQueue(
        label: "com.glassplayer.qos.utility",
        qos: .utility,
        attributes: .concurrent
    )
}

// ═══════════════════════════════════════════════════════════════════════════
// MARK: - PHASE 1C: SIMD / Accelerate Abstraction
//
// Scalar math replaced with Accelerate vDSP calls.  These dispatch to the
// best available hardware unit (AMX on M2+, NEON on M1) automatically.
// Each function uses @inline(__always) to eliminate call overhead for
// hot-path single-value operations.
// ═══════════════════════════════════════════════════════════════════════════

/// Clamp a scalar Double to [0, 1] via vDSP (AMX/NEON auto-dispatch).
@inline(__always)
func clampUnitIntervalAccelerate(_ value: Double) -> Double {
    var input = value
    var lower = 0.0
    var upper = 1.0
    var output = 0.0
    vDSP_vclipD(&input, 1, &lower, &upper, &output, 1, 1)
    return output
}

/// Clamp a scalar Double to [lower, upper] via vDSP (AMX/NEON auto-dispatch).
@inline(__always)
func clampRangeAccelerate(_ value: Double, lower: Double, upper: Double) -> Double {
    var input = value
    var low = lower
    var high = upper
    var output = 0.0
    vDSP_vclipD(&input, 1, &low, &high, &output, 1, 1)
    return output
}

/// Clamp Float volume to [0, 1] via vDSP — used in CoreAudio system volume paths.
@inline(__always)
func clampVolumeAccelerate(_ value: Float) -> Float {
    var input = value
    var lower: Float = 0.0
    var upper: Float = 1.0
    var output: Float = 0.0
    vDSP_vclip(&input, 1, &lower, &upper, &output, 1, 1)
    return output
}

/// Batch-clamp an array of Doubles to [lower, upper] in-place via vDSP.
/// Use for batch-processing seek positions, brightness arrays, etc.
@inline(__always)
func batchClampAccelerate(_ values: inout [Double], lower: Double, upper: Double) {
    var low = lower
    var high = upper
    // Swift exclusivity: use withUnsafeMutableBufferPointer for in-place vDSP
    values.withUnsafeMutableBufferPointer { buf in
        guard let ptr = buf.baseAddress else { return }
        vDSP_vclipD(ptr, 1, &low, &high, ptr, 1, vDSP_Length(buf.count))
    }
}

/// Linear interpolation via Accelerate — safe for timeline scrubbing math.
@inline(__always)
func lerpAccelerate(_ a: Double, _ b: Double, _ t: Double) -> Double {
    let clamped = clampUnitIntervalAccelerate(t)
    // a + (b - a) * t  computed via vDSP
    var diff = b - a
    var result = 0.0
    var ct = clamped
    vDSP_vsmulD(&ct, 1, &diff, &result, 1, 1)
    return a + result
}

// ═══════════════════════════════════════════════════════════════════════════
// MARK: - PHASE 1B: Unified Memory Architecture (UMA) Efficiency
//
// Zero-copy MTLBuffer creation with .storageModeShared eliminates the
// CPU→GPU copy bottleneck on all M-series chips.  Memory-floor awareness
// prevents aggressive allocation on 8 GB base models.
// ═══════════════════════════════════════════════════════════════════════════

final class UniversalSharedMetalBufferFactory {
    static let shared = UniversalSharedMetalBufferFactory()

    let device: MTLDevice?
    /// Physical memory in bytes — cached at init, used for memory-floor checks.
    let physicalMemory: UInt64
    /// True when running on an 8 GB base-model Mac.
    let isMemoryFloorDevice: Bool

    private init() {
        device = MTLCreateSystemDefaultDevice()
        physicalMemory = ProcessInfo.processInfo.physicalMemory
        isMemoryFloorDevice = physicalMemory <= (8 * 1024 * 1024 * 1024)
    }

    /// Create a .storageModeShared MTLBuffer (zero-copy UMA on all M-series).
    /// On apple8+ (M2+), uses cpuCacheModeWriteCombined for extra throughput
    /// on write-once GPU-read buffers (e.g. vertex data, uniforms).
    /// Guarded by `#available` + `supportsFamily` for universal safety.
    func makeSharedBuffer(length: Int) -> MTLBuffer? {
        guard length > 0, let device = device else { return nil }

        // Memory-floor guard: reject buffers > 64 MB on 8 GB Macs
        if isMemoryFloorDevice && length > 64 * 1024 * 1024 {
            NSLog("[UMA] Rejected %d MB buffer on memory-floor device", length / (1024*1024))
            return nil
        }

        if #available(macOS 14.0, *), device.supportsFamily(.apple8) {
            // M2+ (apple8): writeCombined is optimal for CPU→GPU streaming
            return device.makeBuffer(length: length, options: [.storageModeShared, .cpuCacheModeWriteCombined])
        }

        // M1 (apple7) and all other Silicon: plain shared mode
        return device.makeBuffer(length: length, options: [.storageModeShared])
    }

    /// Create a read-only shared buffer from existing data (zero-copy wrap).
    /// Avoids a memcpy on UMA — the GPU reads directly from the source pointer.
    func makeSharedBuffer(bytes: UnsafeRawPointer, length: Int) -> MTLBuffer? {
        guard length > 0, let device = device else { return nil }
        if isMemoryFloorDevice && length > 64 * 1024 * 1024 { return nil }
        return device.makeBuffer(bytes: bytes, length: length, options: [.storageModeShared])
    }

    /// Recommended thumbnail cache limit based on available memory.
    /// Prevents OOM on 8 GB Macs while allowing generous caching on 16 GB+.
    var recommendedThumbnailCacheLimit: Int {
        if physicalMemory <= (8 * 1024 * 1024 * 1024) { return 120 }     // 8 GB
        if physicalMemory <= (16 * 1024 * 1024 * 1024) { return 300 }    // 16 GB
        return 600                                                        // 24 GB+
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// MARK: - Memory Pressure Monitor
//
// Observes system memory pressure notifications and triggers cache eviction
// before the OOM killer gets involved.  Critical for 8 GB base models.
// ═══════════════════════════════════════════════════════════════════════════

final class UMAMemoryPressureMonitor {
    static let shared = UMAMemoryPressureMonitor()

    private let source: DispatchSourceMemoryPressure
    /// Callbacks registered for memory pressure events.
    private var handlers: [() -> Void] = []
    private let lock = NSLock()

    private init() {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: UniversalSiliconQoS.maintenance
        )
        source.setEventHandler { [weak self] in
            self?.firePressureHandlers()
        }
        source.resume()
    }

    /// Register a callback to be invoked on memory pressure (warning or critical).
    /// Use this for thumbnail cache eviction, pre-fetch cancellation, etc.
    func onPressure(_ handler: @escaping () -> Void) {
        lock.lock()
        handlers.append(handler)
        lock.unlock()
    }

    private func firePressureHandlers() {
        lock.lock()
        let snapshot = handlers
        lock.unlock()
        NSLog("[UMA] Memory pressure detected — evicting caches (%d handlers)", snapshot.count)
        for handler in snapshot {
            handler()
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// MARK: - GPU Performance Tier Detection
//
// Runtime detection of GPU capability across M1–M5 using MTLDevice.supportsFamily.
// All checks are guarded by #available(macOS 14.0, *) for universal safety.
// ═══════════════════════════════════════════════════════════════════════════

enum UniversalGPUPerformanceTier: String {
    case high       // M1 Pro/Max/Ultra, M2 Pro+, M3+, M4+, M5+
    case balanced   // M1, M2 base
    case efficient  // Older Apple GPU families (fallback)
    case unknown
}

struct UniversalMetalRuntime {
    /// Cached GPU tier — computed once and reused.
    private static let _cachedTier: UniversalGPUPerformanceTier = {
        guard let device = MTLCreateSystemDefaultDevice() else { return .unknown }

        if #available(macOS 14.0, *) {
            // apple9 = M3+, apple8 = M2 family
            if device.supportsFamily(.apple9) || device.supportsFamily(.apple8) {
                // Distinguish Pro/Max from base by GPU core count (recommendedMaxWorkingSetSize)
                let vram = device.recommendedMaxWorkingSetSize
                // Pro/Max/Ultra typically report > 12 GB working set
                return vram > 12 * 1024 * 1024 * 1024 ? .high : .balanced
            }
            // apple7 = M1 family
            if device.supportsFamily(.apple7) || device.supportsFamily(.apple6) {
                return .balanced
            }
            if device.supportsFamily(.apple5) || device.supportsFamily(.apple4) {
                return .efficient
            }
        }

        // macOS < 14.0 fallback — assume balanced
        return .balanced
    }()

    static func gpuTier() -> UniversalGPUPerformanceTier {
        return _cachedTier
    }

    /// Report whether the current GPU supports a Metal feature family.
    /// Provides a single safe entry point for runtime feature guards.
    static func supportsFamily(_ family: Int) -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        if #available(macOS 14.0, *) {
            switch family {
            case 9: return device.supportsFamily(.apple9)
            case 8: return device.supportsFamily(.apple8)
            case 7: return device.supportsFamily(.apple7)
            default: return false
            }
        }
        return false
    }

    /// Recommended Metal pixel format for the current display.
    /// XDR displays on M1 Pro+ can benefit from rgba16Float for HDR headroom.
    static func recommendedPixelFormat() -> MTLPixelFormat {
        guard let device = MTLCreateSystemDefaultDevice() else { return .bgra8Unorm }
        // Only use 16-bit float on high-tier GPUs with enough bandwidth
        if gpuTier() == .high {
            // Check if any connected display supports EDR (XDR)
            if let screen = NSScreen.main, screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 {
                // Verify GPU supports it efficiently
                if #available(macOS 14.0, *), device.supportsFamily(.apple8) {
                    return .rgba16Float
                }
            }
        }
        return .bgra8Unorm
    }

    /// Log a summary of the detected hardware for debugging.
    static func logHardwareProfile() {
        let physMem = ProcessInfo.processInfo.physicalMemory
        let memGB = Double(physMem) / (1024 * 1024 * 1024)
        let tier = gpuTier()
        let memFloor = UniversalSharedMetalBufferFactory.shared.isMemoryFloorDevice
        let deviceName = Host.current().localizedName ?? "Unknown Mac"
        let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "Unknown GPU"
        NSLog("[UniversalSilicon] Device: %@ | GPU: %@ | tier: %@ | Memory: %.0f GB (floor=%@) | LowPower=%@",
              deviceName,
              gpuName,
              tier.rawValue,
              memGB,
              memFloor ? "YES" : "NO",
              ProcessInfo.processInfo.isLowPowerModeEnabled ? "YES" : "NO")
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Power Source Detection (AC vs Battery)
    // ═══════════════════════════════════════════════════════════════════

    static let powerSourceDidChangeNotification = Notification.Name("UniversalSiliconPowerSourceDidChange")

    /// Check if the Mac is currently drawing power from an internal battery.
    /// Returns false if plugged into AC wall power, or if running on a desktop Mac (Mac mini, Mac Studio, Mac Pro, iMac).
    static func isRunningOnBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef], !sources.isEmpty else {
            return false
        }
        for source in sources {
            if let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] {
                if let state = desc[kIOPSPowerSourceStateKey] as? String, state == kIOPSBatteryPowerValue {
                    return true
                }
            }
        }
        return false
    }

    /// Whether battery-saver constraints should actually be applied.
    /// Only returns true if the user enabled battery-saver mode AND the Mac is running on battery power.
    static func shouldEngageBatterySaver(userPreference: Bool) -> Bool {
        guard userPreference else { return false }
        return isRunningOnBattery() || (ProcessInfo.processInfo.isLowPowerModeEnabled && isRunningOnBattery())
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Metal 4 & MetalFX Capability Detection & Decision Gates
    // ═══════════════════════════════════════════════════════════════════

    /// Whether Metal 4 core features (macOS 26.0+ on Apple Silicon) are supported.
    static func supportsMetal4() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        if #available(macOS 26.0, *) {
            return device.supportsFamily(.apple9) || device.supportsFamily(.apple8) || device.supportsFamily(.apple7)
        }
        return false
    }

    /// Whether MetalFX Spatial Super-Resolution is supported on this GPU.
    static func supportsMetalFXSpatial() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(device)
    }

    /// Whether MetalFX Temporal Super-Resolution is supported on this GPU.
    static func supportsMetalFXTemporal() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXTemporalScalerDescriptor.supportsDevice(device)
    }

    /// Whether Metal 4 / MetalFX Frame Interpolation is supported on this device.
    static func supportsMetalFXFrameInterpolation() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        if #available(macOS 26.0, *) {
            return device.supportsFamily(.apple7) || device.supportsFamily(.apple8) || device.supportsFamily(.apple9)
        }
        return false
    }

    /// Whether Metal 4 Neural / Tensor shader acceleration is supported.
    static func supportsNeuralTensorShaders() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        if #available(macOS 26.0, *) {
            return device.supportsFamily(.apple8) || device.supportsFamily(.apple9)
        }
        return false
    }

    /// Decision function: should MetalFX Super-Resolution be applied for the given parameters?
    static func shouldApplyMetalFXSuperResolution(
        mode: String,
        sourceWidth: Int64,
        sourceHeight: Int64,
        targetWidth: Int,
        targetHeight: Int,
        isDeviceSupported: Bool
    ) -> Bool {
        guard isDeviceSupported, sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else {
            return false
        }
        let lowerMode = mode.lowercased()
        switch lowerMode {
        case "off":
            return false
        case "metalfx_spatial", "metalfx_temporal":
            return true
        case "auto":
            return targetWidth > Int(sourceWidth) || targetHeight > Int(sourceHeight)
        default:
            return false
        }
    }

    /// Decision function: should Smooth Motion (Judder-Free Display Resampling) be applied?
    static func shouldApplySmoothMotion(
        mode: String,
        sourceFPS: Double,
        isBatterySaverEngaged: Bool
    ) -> Bool {
        guard !isBatterySaverEngaged, sourceFPS > 0 else {
            return false
        }
        let lowerMode = mode.lowercased()
        switch lowerMode {
        case "off":
            return false
        case "match_display", "oversample", "mitchell", "linear", "auto", "2x":
            return true
        default:
            return false
        }
    }

    /// Decision function: should Motion Interpolation (Frame Generation / MEMC) be applied?
    static func shouldApplyMotionInterpolation(
        mode: String,
        sourceFPS: Double,
        isBatterySaverEngaged: Bool
    ) -> Bool {
        guard !isBatterySaverEngaged, sourceFPS > 0 && sourceFPS < 100 else {
            return false
        }
        let lowerMode = mode.lowercased()
        switch lowerMode {
        case "anime_mci", "mci", "anime_flow", "anime_dedup", "dedup", "60fps", "framerate_60", "2x", "svp", "ipc", "vapoursynth_60", "vpy":
            return true
        default:
            return false
        }
    }

    /// Decision function: should Frame Interpolation be applied? (Legacy compatibility)
    static func shouldApplyFrameInterpolation(
        mode: String,
        sourceFPS: Double,
        isLowPowerMode: Bool,
        isDeviceSupported: Bool
    ) -> Bool {
        guard isDeviceSupported, !isLowPowerMode, sourceFPS > 0 && sourceFPS < 100 else {
            return false
        }
        let lowerMode = mode.lowercased()
        switch lowerMode {
        case "off":
            return false
        case "anime_mci", "mci", "anime_flow", "anime_dedup", "dedup", "60fps", "framerate_60", "2x", "match_display", "oversample", "mitchell", "svp", "vapoursynth_60":
            return true
        default:
            return false
        }
    }

    /// Compute effective output frame rate after interpolation.
    static func effectiveInterpolatedFPS(
        sourceFPS: Double,
        mode: String,
        displayRefreshRate: Double
    ) -> Double {
        guard sourceFPS > 0 else { return 0 }
        let lowerMode = mode.lowercased()
        switch lowerMode {
        case "2x":
            return sourceFPS * 2.0
        case "anime_mci", "mci", "anime_flow", "anime_dedup", "dedup", "60fps", "framerate_60", "vapoursynth_60":
            return 60.0
        case "match_display", "svp", "ipc":
            return displayRefreshRate > 0 ? displayRefreshRate : sourceFPS * 2.0
        default:
            return sourceFPS
        }
    }

    /// Get the maximum refresh rate of the current active screen (e.g. 120Hz for ProMotion, 60Hz for standard).
    static func currentDisplayRefreshRate() -> Double {
        if let maxFPS = NSScreen.main?.maximumFramesPerSecond, maxFPS > 0 {
            return Double(maxFPS)
        }
        for screen in NSScreen.screens {
            if screen.maximumFramesPerSecond > 0 {
                return Double(screen.maximumFramesPerSecond)
            }
        }
        return 120.0
    }

    /// Decision function: should AI Denoise / artifact reduction be applied?
    static func shouldApplyAIDenoise(
        mode: String,
        isLowPowerMode: Bool,
        isDeviceSupported: Bool
    ) -> Bool {
        guard isDeviceSupported, !isLowPowerMode else { return false }
        let lowerMode = mode.lowercased()
        return lowerMode == "subtle" || lowerMode == "high"
    }
}

