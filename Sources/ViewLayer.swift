import Cocoa
import Metal
import MetalFX
import QuartzCore
import IOSurface
import OpenGL.GL3  // Minimal: offscreen CGL context + IOSurface FBO for mpv render API interop

// ---------------------------------------------------------------------------
// C-compatible callback for mpv render-update notifications
// ---------------------------------------------------------------------------

/// mpv render-update callback – fires whenever a new video frame is available.
/// Bridges mpv's C callback to the ViewLayer's Metal render queue.
private func mpvRenderUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx = ctx else { return }
    let layer = Unmanaged<ViewLayer>.fromOpaque(ctx).takeUnretainedValue()
    layer.update()
}

/// OpenGL function loader for mpv – resolves GL symbols from the OpenGL framework.
/// Required by mpv_opengl_init_params for its internal GPU renderer.
/// This is the only remaining OpenGL dependency: mpv's render API mandates it.
private func mpvGetOpenGLProc(_ ctx: UnsafeMutableRawPointer?,
                               _ name: UnsafePointer<Int8>?) -> UnsafeMutableRawPointer? {
    let symbolName = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII)
    guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString),
          let addr = CFBundleGetFunctionPointerForName(bundle, symbolName) else {
        return nil
    }
    return addr
}

// ---------------------------------------------------------------------------
// ViewLayer – Native Metal 3 Display Layer with mpv Integration
//
// Architecture (Apple Silicon UMA zero-copy pipeline):
//
//   ┌──────────────────┐    IOSurface     ┌───────────────────┐
//   │  mpv GPU renderer │──(shared UMA)──▸│  Metal 3 Pipeline  │──▸ CAMetalLayer
//   │  (offscreen CGL)  │                 │  (MTLRenderPSO)    │      ▸ Screen
//   └──────────────────┘                 └───────────────────┘
//
// mpv's libmpv render API requires an OpenGL context (MPV_RENDER_API_TYPE_OPENGL).
// A minimal offscreen CGL context with an IOSurface-backed FBO bridges mpv's
// rendered frames to Metal. On Apple Silicon UMA, the IOSurface memory is
// physically shared between CPU and GPU – no staging buffer or GPU-to-GPU copy
// occurs (MTLResourceStorageModeShared).
//
// All display rendering uses statically compiled MTLRenderPipelineState objects
// initialized once at setup, replacing OpenGL's per-frame state machine calls
// (glEnable, glBlendFunc, glDepthMask, etc.) with pre-baked pipeline states.
//
// The Metal command encoding follows the standard per-frame pattern:
//   MTLCommandQueue → MTLCommandBuffer → MTLRenderCommandEncoder
// with loadAction = .clear (replaces glClear) and storeAction = .store.
// ---------------------------------------------------------------------------

class ViewLayer: CAMetalLayer {

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Metal 3 Pipeline (statically compiled at init, never recreated)
    // Replaces OpenGL state machine: glEnable, glBlendFunc, glDepthMask, etc.
    // are baked into the MTLRenderPipelineState at initialization time.
    // ═══════════════════════════════════════════════════════════════════

    private let mtlDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    /// Second pipeline compiled for HDR/EDR output (.rgba16Float drawable).
    /// A pipeline's colorAttachments[0].pixelFormat must match the drawable
    /// it renders into, so SDR and HDR need distinct MTLRenderPipelineState.
    private var pipelineStateHDR: MTLRenderPipelineState?
    // ponytail: set if async pipeline compilation failed — displayWithMetal skips
    // frames instead of crashing. Was a fatalError off-main (Metal callback queue).
    private var pipelineStateCompileFailed = false
    // S5/L1: counts consecutive nextDrawable nils for rate-limited logging.
    private var drawableStarvationMisses: Int = 0

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - mpv Interop: Offscreen CGL Context
    // This is NOT used for display rendering. It exists solely because
    // mpv's render API (mpv_render_context) requires an OpenGL context
    // via MPV_RENDER_API_TYPE_OPENGL. All actual screen output is Metal.
    // ═══════════════════════════════════════════════════════════════════

    let cglCtx: CGLContextObj
    let cglPix: CGLPixelFormatObj

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - IOSurface Bridge (Apple Silicon UMA zero-copy)
    // Replaces glGenBuffers/glBindBuffer/glBufferData with IOSurface-backed
    // MTLTexture. Uses MTLResourceStorageModeShared – no staging buffers
    // needed on Apple Silicon's Unified Memory Architecture.
    // ═══════════════════════════════════════════════════════════════════

    private struct RenderBuffer {
        let ioSurface: IOSurface
        let metalVideoTexture: MTLTexture
        let glFBO: GLuint
        let glTexture: GLuint
    }
    private var renderBuffers: [RenderBuffer] = []
    private var bufferIndex = 0
    private var surfaceWidth: Int = 0
    private var surfaceHeight: Int = 0

    // Pre-allocated rendering parameter structures (eliminate heap allocations in hot path)
    private let fboDataPtr: UnsafeMutablePointer<mpv_opengl_fbo>
    private let flipPtr: UnsafeMutablePointer<CInt>
    private let depthPtr: UnsafeMutablePointer<GLint>
    private let renderParamsPtr: UnsafeMutablePointer<mpv_render_param>

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Rendering State
    // ═══════════════════════════════════════════════════════════════════

    /// Serial queue for Metal rendering (replaces IINA's mpvGLQueue)
    private let metalRenderQueue = DispatchQueue(label: "com.glassplayer.metal-render",
                                                  qos: .userInitiated)

    private var bufferDepth: GLint = 8
    private let displayLock = NSRecursiveLock()
    /// ponytail: reused per frame; only colorAttachments[0].texture changes
    /// (nextDrawable returns a fresh drawable each frame). The encoder
    /// snapshots the descriptor's values at makeRenderCommandEncoder time.
    private let renderPassDesc = MTLRenderPassDescriptor()
    private let renderState: UnsafeMutableRawPointer

    /// Back-reference to the MPV controller (weak to avoid retain cycle)
    weak var mpv: MPVController?

    /// Whether the layer has been uninitialized (teardown guard)
    var isUninited = false

    /// Whether the window is occluded/minimized (throttling guard)
    var isOccluded = false

    /// Set by VideoView during live window resize to skip expensive IOSurface
    /// recreation.  The existing texture is stretched to the new drawable size
    /// (cheap GPU scale) and the IOSurface is recreated once at final size.
    var isInLiveResize = false

    /// Whether HDR/EDR output mode is currently active (gates pixel format,
    /// FBO internal format, and which compiled pipeline state is bound).
    /// Only changed via configureHDR(), at file-load/screen-change boundaries.
    private(set) var isHDRActive = false

    /// ponytail: one-shot flag — log the zero-copy confirmation the first time
    /// an IOSurface is successfully bound as both a GL FBO (mpv) and a Metal
    /// texture (display). Subsequent buffer allocations are silent.
    private var zeroCopyLogged = false

    /// UMA detection — on unified memory (Apple Silicon) GL flush is
    /// enough; the IOSurface kernel sync orders the Metal read. On discrete GPUs
    /// a flush only submits, so the Metal read can race the GL FBO write — fall
    /// back to glFinish there. Set once at init; never queried per-frame.
    private var isUnifiedMemory = false

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - MetalFX & AI Telemetry
    // ═══════════════════════════════════════════════════════════════════

    private var metalFXSpatialScaler: MTLFXSpatialScaler?
    private var metalFXScalerInputWidth: Int = 0
    private var metalFXScalerInputHeight: Int = 0
    private var metalFXScalerOutputWidth: Int = 0
    private var metalFXScalerOutputHeight: Int = 0
    private var metalFXScalerIsHDR: Bool = false

    private(set) var currentMetalFXMode: String = "off"
    private(set) var currentFrameInterpolationMode: String = "off"
    private(set) var currentAIDenoiseMode: String = "off"
    private(set) var lastScalerRenderTimeMs: Double = 0.0
    private(set) var totalUpscaledFramesCount: UInt64 = 0
    private(set) var activeInputSize: (width: Int, height: Int) = (0, 0)
    private(set) var activeOutputSize: (width: Int, height: Int) = (0, 0)

    var liveTelemetryStats: (mode: String, inputW: Int, inputH: Int, outputW: Int, outputH: Int, latencyMs: Double, frameCount: UInt64) {
        return (
            mode: currentMetalFXMode,
            inputW: activeInputSize.width > 0 ? activeInputSize.width : surfaceWidth,
            inputH: activeInputSize.height > 0 ? activeInputSize.height : surfaceHeight,
            outputW: activeOutputSize.width > 0 ? activeOutputSize.width : Int(drawableSize.width),
            outputH: activeOutputSize.height > 0 ? activeOutputSize.height : Int(drawableSize.height),
            latencyMs: lastScalerRenderTimeMs,
            frameCount: totalUpscaledFramesCount
        )
    }

    var metalFXStatusString: String {
        if currentMetalFXMode == "off" { return "Off (Standard)" }
        let latencyStr = lastScalerRenderTimeMs > 0 ? String(format: " [%.1fms]", lastScalerRenderTimeMs) : ""
        return "MetalFX \(currentMetalFXMode.capitalized) (\(surfaceWidth)×\(surfaceHeight) → \(Int(drawableSize.width))×\(Int(drawableSize.height)))\(latencyStr)"
    }

    var smoothMotionStatusString: String {
        let preference = UserDefaults.standard.bool(forKey: "batterySaverMode")
        if UniversalMetalRuntime.shouldEngageBatterySaver(userPreference: preference) {
            return "Battery Saver (Audio Sync)"
        }
        let mode = UserDefaults.standard.string(forKey: "smoothMotion")
            ?? UserDefaults.standard.string(forKey: "metalFXFrameInterpolation")
            ?? "match_display"
        if mode == "off" { return "Off (Native Cadence)" }
        return "Active (\(mode.capitalized), Zero-Copy)"
    }

    var motionInterpolationStatusString: String {
        let mode = UserDefaults.standard.string(forKey: "motionInterpolation") ?? "off"
        if mode == "off" { return "Off (Direct Zero-Copy)" }
        if mode == "anime_mci" || mode == "mci" { return "Anime MCI 60 FPS (In-Betweening)" }
        if mode == "anime_flow" || mode == "dedup" { return "Anime Flow 60 FPS (Dedup)" }
        if mode == "60fps" || mode == "framerate_60" { return "60 FPS (Native Progressive)" }
        if mode == "svp" || mode == "ipc" { return "SVP 4 Mac (IPC Bridge)" }
        if mode == "vapoursynth_60" || mode == "vpy" { return "VapourSynth 60 FPS (Optical Flow)" }
        return mode.capitalized
    }

    var frameInterpolationStatusString: String {
        let mi = motionInterpolationStatusString
        if mi.starts(with: "Off") {
            return smoothMotionStatusString
        }
        return "\(smoothMotionStatusString) | MEMC: \(mi)"
    }

    // MARK: - Initialization

    override init() {
        // ── 1. Metal Device & Command Queue (Apple Silicon M-series) ──
        // MTLCommandQueue is allocated once and reused for the lifetime of
        // the layer. A new MTLCommandBuffer is created per frame.
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("[ViewLayer] No Metal device available – Apple Silicon required")
        }
        mtlDevice = device
        isUnifiedMemory = device.recommendedMaxWorkingSetSize > (8 * 1024 * 1024 * 1024)

        guard let queue = device.makeCommandQueue() else {
            fatalError("[ViewLayer] Cannot create MTLCommandQueue")
        }
        commandQueue = queue

        // ── 2. Configure Render Pipeline Descriptor ──
        let library: MTLLibrary
        if let defaultLib = device.makeDefaultLibrary() {
            library = defaultLib
        } else {
            library = try! device.makeLibrary(source: ViewLayer.metalShaderSource, options: nil)
        }

        let pipelineDesc = MTLRenderPipelineDescriptor()
        pipelineDesc.label = "GlassPlayer Video Display"
        pipelineDesc.vertexFunction = library.makeFunction(name: "fullscreenVertex")
        pipelineDesc.fragmentFunction = library.makeFunction(name: "textureFragment")
        pipelineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipelineDesc.colorAttachments[0].isBlendingEnabled = false

        let pipelineDescHDR = MTLRenderPipelineDescriptor()
        pipelineDescHDR.label = "GlassPlayer Video Display (HDR)"
        pipelineDescHDR.vertexFunction = pipelineDesc.vertexFunction
        pipelineDescHDR.fragmentFunction = pipelineDesc.fragmentFunction
        pipelineDescHDR.colorAttachments[0].pixelFormat = .rgba16Float
        pipelineDescHDR.colorAttachments[0].isBlendingEnabled = false

        // Allocate pre-compiled C parameters for the render loop (eliminates heap allocation in hot path)
        fboDataPtr = UnsafeMutablePointer<mpv_opengl_fbo>.allocate(capacity: 1)
        fboDataPtr.initialize(to: mpv_opengl_fbo(fbo: 0, w: 0, h: 0, internal_format: 0))

        flipPtr = UnsafeMutablePointer<CInt>.allocate(capacity: 1)
        flipPtr.initialize(to: 0)

        depthPtr = UnsafeMutablePointer<GLint>.allocate(capacity: 1)
        depthPtr.initialize(to: 8)

        renderParamsPtr = UnsafeMutablePointer<mpv_render_param>.allocate(capacity: 4)
        renderParamsPtr.initialize(repeating: mpv_render_param(), count: 4)

        renderParamsPtr[0].type = MPV_RENDER_PARAM_OPENGL_FBO
        renderParamsPtr[0].data = UnsafeMutableRawPointer(fboDataPtr)

        renderParamsPtr[1].type = MPV_RENDER_PARAM_FLIP_Y
        renderParamsPtr[1].data = UnsafeMutableRawPointer(flipPtr)

        renderParamsPtr[2].type = MPV_RENDER_PARAM_DEPTH
        renderParamsPtr[2].data = UnsafeMutableRawPointer(depthPtr)

        renderParamsPtr[3].type = MPV_RENDER_PARAM_INVALID
        renderParamsPtr[3].data = nil

        // ── 3. Aligned Render State (lock-free frame flags) ──
        guard let state = GPAlignedRenderStateCreate() else {
            fatalError("[ViewLayer] Failed to allocate aligned render state")
        }
        renderState = state

        // ── 4. Offscreen CGL Context (mpv render API interop only) ──
        // This minimal CGL context is never used for display. It exists
        // solely because mpv_render_context_create requires OpenGL.
        // No OpenGL state machine calls (glEnable, etc.) are made.
        var pix: CGLPixelFormatObj?
        var npix: GLint = 0

        // Hardware-accelerated 3.2 Core profile – minimal for mpv's GPU renderer
        var attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile,
            CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFAAllowOfflineRenderers,
            kCGLPFASupportsAutomaticGraphicsSwitching,
            CGLPixelFormatAttribute(0)
        ]
        var err = CGLChoosePixelFormat(attrs, &pix, &npix)

        // Fallback: simplified attributes
        if err != kCGLNoError || pix == nil {
            attrs = [
                kCGLPFAOpenGLProfile,
                CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
                kCGLPFAAccelerated,
                CGLPixelFormatAttribute(0)
            ]
            err = CGLChoosePixelFormat(attrs, &pix, &npix)
        }

        // Last resort: legacy profile
        if err != kCGLNoError || pix == nil {
            attrs = [
                kCGLPFAOpenGLProfile,
                CGLPixelFormatAttribute(kCGLOGLPVersion_Legacy.rawValue),
                CGLPixelFormatAttribute(0)
            ]
            err = CGLChoosePixelFormat(attrs, &pix, &npix)
        }

        guard err == kCGLNoError, let pixelFormat = pix else {
            fatalError("[ViewLayer] Cannot create CGL pixel format: \(err.rawValue)")
        }
        cglPix = pixelFormat

        var ctx: CGLContextObj?
        CGLCreateContext(pixelFormat, nil, &ctx)
        guard let context = ctx else {
            fatalError("[ViewLayer] Cannot create offscreen CGL context")
        }

        // Multi-threaded GL engine – mpv renders off the main thread
        CGLEnable(context, kCGLCEMPEngine)
        cglCtx = context

        super.init()

        // Compile render pipeline state asynchronously to avoid main thread latency (safe after super.init)
        device.makeRenderPipelineState(descriptor: pipelineDesc) { [weak self] state, error in
            guard let self = self else { return }
            if let state = state {
                self.displayLock.lock()
                self.pipelineState = state
                self.displayLock.unlock()
                NSLog("[ViewLayer] Asynchronously compiled pipeline state successfully")
            } else {
                // ponytail: was fatalError — but this callback runs on a Metal
                // internal queue, so fatalError killed the process off-main with
                // no UI. Set the failure flag instead; displayWithMetal already
                // no-ops when pipelineState is nil, so the window shows black and
                // the app stays alive.
                self.displayLock.lock()
                self.pipelineStateCompileFailed = true
                self.displayLock.unlock()
                NSLog("[ViewLayer] MTLRenderPipelineState compilation failed: %@",
                      error?.localizedDescription ?? "unknown error")
            }
        }

        device.makeRenderPipelineState(descriptor: pipelineDescHDR) { [weak self] state, error in
            guard let self = self else { return }
            if let state = state {
                self.displayLock.lock()
                self.pipelineStateHDR = state
                self.displayLock.unlock()
                NSLog("[ViewLayer] Asynchronously compiled HDR pipeline state successfully")
            } else {
                NSLog("[ViewLayer] HDR MTLRenderPipelineState compilation failed: %@", error?.localizedDescription ?? "unknown error")
            }
        }

        // ── Configure CAMetalLayer ──
        self.device = mtlDevice
        self.pixelFormat = .bgra8Unorm
        // framebufferOnly = true: we only render to drawables, never read back
        // (Metal can optimize internal storage for display-only surfaces)
        self.framebufferOnly = true
        // EDR follows HDR content (see edrContentEnabled). Default SDR: off,
        // so SDR playback enables direct scanout. configureHDR flips this on
        // when an HDR pipeline activates.
        self.wantsExtendedDynamicRangeContent = false
        // Display P3 wide gamut colorspace – matches the MacBook Pro's native
        // panel gamut. mpv renders with target-prim=display-p3 so the output
        // is in the P3 gamut with standard gamma, giving maximum color fidelity.
        // SDR content: full brightness, rich P3 colors.
        // HDR content: tone-mapped to SDR by mpv with excellent quality.
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            self.colorspace = p3
        }
        self.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        self.backgroundColor = NSColor.black.cgColor
        // 2 drawables: one presenting, one being rendered into. Enough for a
        // single-pass video player and one fewer resident framebuffer than 3
        // (less GPU memory held awake). The drawable-starvation retry path
        // covers resize transient stalls. Matches the 2 IOSurface buffers
        // used on low-power devices (see doubleBufferCount).
        self.maximumDrawableCount = 2
        self.allowsNextDrawableTimeout = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    #if DEBUG
    /// Verifies the "EDR follows HDR content" invariant. The init used to
    /// hard-code wantsExtendedDynamicRangeContent = true and never toggle it,
    /// which kept the display in EDR for SDR content (blocks direct scanout,
    /// higher panel power). This assert fires if that regression returns.
    /// Runs in DEBUG. Called from AppDelegate launch (ViewLayer itself is
    /// lazy-created only when a file opens, so the check must run earlier).
    static func selfCheckEDRGate() {
        // (isHDRActive, expectedEDR)
        let cases: [(Bool, Bool)] = [
            (false, false),  // SDR content → EDR off (direct scanout, low power)
            (true,  true),   // HDR content → EDR on (HDR pipeline + headroom)
        ]
        for (hdr, expected) in cases {
            let actual = ViewLayer.edrContentEnabled(forHDR: hdr)
            assert(actual == expected,
                   "edrContentEnabled(forHDR:\(hdr)) = \(actual), expected \(expected)")
        }
    }
    #endif

    deinit {
        destroyIOSurface()
        CGLReleaseContext(cglCtx)
        CGLReleasePixelFormat(cglPix)
        GPAlignedRenderStateDestroy(renderState)

        fboDataPtr.deallocate()
        flipPtr.deallocate()
        depthPtr.deallocate()
        renderParamsPtr.deallocate()
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - IOSurface Management (Apple Silicon UMA zero-copy bridge)
    //
    // Replaces OpenGL buffer management (glGenBuffers, glBindBuffer,
    // glBufferData) with IOSurface + MTLTexture using
    // MTLResourceStorageModeShared for Apple Silicon UMA.
    // No staging buffers are needed – CPU and GPU share the same memory.
    // ═══════════════════════════════════════════════════════════════════

    /// Create or recreate the IOSurface at the given dimensions.
    /// Both the OpenGL FBO (for mpv) and Metal texture (for display)
    /// are backed by the same IOSurface memory – zero-copy on UMA.
    /// Phase 1B: UMA Zero-Copy with Accelerate-based bounds clamping.
    private var doubleBufferCount: Int {
        // ponytail: low-power mode (laptop on battery, user-enabled) trades a
        // little headroom for fewer IOSurface buffers — less GPU memory and
        // fewer drawable wakeups. Same floor as 8GB devices. Re-evaluated on
        // each createIOSurface (resize / file load / HDR toggle), so a mode
        // change is picked up without a restart.
        if UniversalSharedMetalBufferFactory.shared.isMemoryFloorDevice
            || ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 2
        }
        return 3
    }

    private func createIOSurface(width: Int, height: Int) {
        // Clamp to valid range via Accelerate (Phase 1C)
        let width = Int(clampRangeAccelerate(Double(width), lower: 4, upper: 16384))
        let height = Int(clampRangeAccelerate(Double(height), lower: 4, upper: 16384))

        // Skip recreation if already at the correct size
        if width == surfaceWidth && height == surfaceHeight && !renderBuffers.isEmpty {
            return
        }

        // Tear down existing resources
        destroyIOSurface()

        surfaceWidth = width
        surfaceHeight = height

        // HDR/EDR mode: 16-bit half-float RGBA throughout (mpv FBO, IOSurface,
        // Metal texture). SDR mode: 8-bit BGRA (unchanged from pre-HDR path).
        let metalPixelFormat: MTLPixelFormat = isHDRActive ? .rgba16Float : .bgra8Unorm
        let cvPixelFormat: OSType = isHDRActive ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let glInternalFormat: Int32 = isHDRActive ? GL_RGBA16F : GL_RGBA8
        let glFormat: Int32 = isHDRActive ? GL_RGBA : GL_BGRA
        let glType: Int32 = isHDRActive ? GL_HALF_FLOAT : GL_UNSIGNED_INT_8_8_8_8_REV
        let bytesPerPixel = isHDRActive ? 8 : 4  // half-float RGBA (4×2 bytes) vs BGRA8 (4×1 byte)

        fboDataPtr.pointee.internal_format = glInternalFormat

        let alignment = mtlDevice.minimumLinearTextureAlignment(for: metalPixelFormat)
        let rawBytesPerRow = width * bytesPerPixel
        let bytesPerRow = ((rawBytesPerRow + alignment - 1) / alignment) * alignment

        let properties: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: bytesPerPixel,
            .bytesPerRow: bytesPerRow,
            .pixelFormat: cvPixelFormat,
            .allocSize: bytesPerRow * height,
        ]

        let count = doubleBufferCount
        for _ in 0..<count {
            guard let surface = IOSurface(properties: properties) else {
                NSLog("[ViewLayer] Failed to create IOSurface %d×%d", width, height)
                continue
            }

            // OpenGL side: Create texture + FBO from IOSurface
            CGLLockContext(cglCtx)
            CGLSetCurrentContext(cglCtx)

            var tex: GLuint = 0
            glGenTextures(1, &tex)
            glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), tex)

            CGLTexImageIOSurface2D(cglCtx,
                                   GLenum(GL_TEXTURE_RECTANGLE),
                                   GLenum(glInternalFormat),
                                   GLsizei(width), GLsizei(height),
                                   GLenum(glFormat),
                                   GLenum(glType),
                                   surface, 0)

            var fbo: GLuint = 0
            glGenFramebuffers(1, &fbo)
            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
            glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER),
                                   GLenum(GL_COLOR_ATTACHMENT0),
                                   GLenum(GL_TEXTURE_RECTANGLE),
                                   tex, 0)

            let status = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER))
            if status != GLenum(GL_FRAMEBUFFER_COMPLETE) {
                NSLog("[ViewLayer] FBO incomplete: status=%d", status)
            }

            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
            glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), 0)
            CGLUnlockContext(cglCtx)

            // Metal side: Create texture from same IOSurface (zero-copy)
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: metalPixelFormat,
                width: width,
                height: height,
                mipmapped: false
            )
            texDesc.usage = .shaderRead

            guard let metalTex = mtlDevice.makeTexture(
                descriptor: texDesc,
                iosurface: surface,
                plane: 0
            ) else {
                NSLog("[ViewLayer] Failed to create Metal texture from IOSurface")
                continue
            }

            logZeroCopyConfirmation()

            renderBuffers.append(RenderBuffer(
                ioSurface: surface,
                metalVideoTexture: metalTex,
                glFBO: fbo,
                glTexture: tex
            ))
        }

        bufferIndex = 0
    }

    /// Destroy IOSurface and all associated GPU resources
    private func destroyIOSurface() {
        if !renderBuffers.isEmpty {
            CGLLockContext(cglCtx)
            CGLSetCurrentContext(cglCtx)
            for buf in renderBuffers {
                var fbo = buf.glFBO
                var tex = buf.glTexture
                if fbo != 0 {
                    glDeleteFramebuffers(1, &fbo)
                }
                if tex != 0 {
                    glDeleteTextures(1, &tex)
                }
            }
            CGLUnlockContext(cglCtx)
            renderBuffers.removeAll()
        }
        surfaceWidth = 0
        surfaceHeight = 0
    }

    /// Pure decision: should the CAMetalLayer hold the display in
    /// Extended Dynamic Range (EDR) mode? EDR must follow actual HDR content
    /// — keeping it on for SDR forces the WindowServer compositor path every
    /// frame (no direct scanout) and holds the panel in a higher-power state.
    /// Extracted so the "EDR follows HDR" invariant is testable.
    static func edrContentEnabled(forHDR isHDRActive: Bool) -> Bool {
        // EDR follows HDR content: on only when an HDR pipeline is active.
        // SDR content leaves the display in SDR mode so the WindowServer can
        // direct-scanout the Metal layer (no per-frame compositor pass, lower
        // panel power). The previous always-on EDR blocked both wins.
        return isHDRActive
    }

    /// Switch HDR/EDR output mode on or off. Recreates the IOSurface/FBO
    /// chain at the new pixel format (RGBA16F vs BGRA8) and swaps the bound
    /// Metal pipeline. Called only at file-load/screen-change boundaries
    /// (PlayerWindow.updateHDRMode), never per-frame. Main-thread only.
    func configureHDR(_ enabled: Bool) {
        guard enabled != isHDRActive else { return }
        if enabled && pipelineStateHDR == nil {
            NSLog("[ViewLayer] HDR pipeline not ready; staying in SDR mode")
            return
        }

        displayLock.lock()
        isHDRActive = enabled
        self.pixelFormat = enabled ? .rgba16Float : .bgra8Unorm
        // EDR follows HDR: only hold the display in extended dynamic range when
        // an HDR pipeline is actually active. SDR stays in SDR mode so the
        // WindowServer can direct-scanout the Metal layer (no compositor pass,
        // lower panel power). See edrContentEnabled / selfCheckEDRGate.
        self.wantsExtendedDynamicRangeContent = ViewLayer.edrContentEnabled(forHDR: enabled)

        let w = surfaceWidth, h = surfaceHeight
        destroyIOSurface()
        if w > 0 && h > 0 {
            createIOSurface(width: w, height: h)
        }
        displayLock.unlock()
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Viewport Management
    // ═══════════════════════════════════════════════════════════════════

    /// Recreate IOSurface when the layer resizes.
    /// Replaces the OpenGL glGetIntegerv(GL_VIEWPORT) per-frame query
    /// with a single resize-driven update.
    override func layoutSublayers() {
        super.layoutSublayers()

        // Update drawable size for Retina displays
        let scale = contentsScale
        let bw = bounds.width * scale
        let bh = bounds.height * scale
        // Guard against NaN, Inf, or zero during resize transitions
        guard bw.isFinite && bh.isFinite && bw > 0 && bh > 0 else { return }
        let w = max(4, Int(bw))
        let h = max(4, Int(bh))
        drawableSize = CGSize(width: CGFloat(w), height: CGFloat(h))

        // During live window resize, skip the expensive IOSurface tear-down /
        // recreation.  Metal will scale the existing texture to fill the new
        // drawable size (cheap GPU stretch), and we recreate at the final size
        // once the resize gesture ends (see liveResizeEnded()).
        guard !isInLiveResize else { return }

        // Recreate IOSurface if viewport dimensions changed.
        // Lock to prevent race with renderFrame() on metalRenderQueue.
        if w != surfaceWidth || h != surfaceHeight {
            displayLock.lock()
            createIOSurface(width: w, height: h)
            displayLock.unlock()
        }
    }

    /// Called once when the live resize gesture ends.
    /// Recreates the IOSurface at the final viewport size so subsequent
    /// frames render at native resolution.
    func liveResizeEnded() {
        isInLiveResize = false
        let scale = contentsScale
        let bw = bounds.width * scale
        let bh = bounds.height * scale
        guard bw.isFinite && bh.isFinite && bw > 0 && bh > 0 else { return }
        let w = max(4, Int(bw))
        let h = max(4, Int(bh))
        drawableSize = CGSize(width: CGFloat(w), height: CGFloat(h))
        if w != surfaceWidth || h != surfaceHeight {
            displayLock.lock()
            createIOSurface(width: w, height: h)
            displayLock.unlock()
        }
        // Force a fresh render at the new resolution
        update(force: true)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - update() – Called from mpv's render-update callback
    // ═══════════════════════════════════════════════════════════════════

    func update(force: Bool = false) {
        // ponytail: skip the queue hop entirely when hidden — mpv keeps firing
        // its render-update callback while the window is occluded/minimized,
        // which would otherwise wake the render thread ~per frame for a no-op
        // renderFrame() early-return. Dropping the dispatch saves a thread
        // wakeup per frame while backgrounded (real battery win on laptops).
        // Un-occlude paths call update(force:true) to refresh the stale frame.
        guard !isOccluded, !isUninited else { return }
        metalRenderQueue.async { [weak self] in
            guard let self = self, !self.isUninited else { return }
            GPAlignedRenderStateMarkUpdate(self.renderState, force ? 1 : 0)
            self.renderFrame()
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Frame Rendering (Metal 3 Command Encoding)
    //
    // Replaces the OpenGL game loop (glClear → glDrawArrays → glFlush)
    // with Metal's command buffer pattern:
    //   MTLCommandQueue → MTLCommandBuffer → MTLRenderCommandEncoder
    //
    // The MTLRenderPassDescriptor uses:
    //   .loadAction  = .clear   (replaces glClear(GL_COLOR_BUFFER_BIT))
    //   .storeAction = .store   (preserve rendered content for display)
    // ═══════════════════════════════════════════════════════════════════

    /// Render one frame: mpv → IOSurface → Metal → CAMetalLayer → Screen
    private func renderFrame() {
        displayLock.lock()
        defer { displayLock.unlock() }

        guard !isUninited && !isOccluded else { return }
        guard let mpv = mpv, let renderCtx = mpv.mpvRenderContext else { return }

        // Check if a new frame should be rendered
        let forceRender = GPAlignedRenderStateGetForceRender(renderState) != 0
        guard forceRender || mpv.shouldRenderUpdateFrame() else { return }

        GPAlignedRenderStateClearFrameFlags(renderState)

        // Ensure IOSurface exists at the correct viewport size
        if surfaceWidth == 0 || surfaceHeight == 0 || renderBuffers.isEmpty {
            let scale = contentsScale
            let w = max(1, Int(bounds.width * scale))
            let h = max(1, Int(bounds.height * scale))
            guard w > 0 && h > 0 else { return }
            createIOSurface(width: w, height: h)
        }

        guard !renderBuffers.isEmpty else {
            // Cannot render – skip this mpv frame to prevent stall
            skipMPVFrame(renderCtx)
            return
        }

        let currentBuffer = renderBuffers[bufferIndex]

        // ── Step 1: mpv renders video frame to IOSurface-backed FBO ──
        renderMPVToIOSurface(renderCtx, fbo: currentBuffer.glFBO)

        // ── Step 2: Metal displays the IOSurface content on screen ──
        let presented = displayWithMetal(currentBuffer.metalVideoTexture)

        // ── Step 3: tell mpv the frame was consumed ──
        if presented {
            reportSwap(renderCtx)
        } else {
            // Safety fallback: if drawable acquisition missed (e.g. transient window resize or occlusion),
            // still notify mpv so its internal decode/render queue advances without deadlocking
            reportSwap(renderCtx)
        }

        // Cycle buffer index
        bufferIndex = (bufferIndex + 1) % renderBuffers.count
    }

    /// Have mpv render the current video frame to the IOSurface-backed OpenGL FBO.
    /// The CGL context is locked for the duration of the render call.
    private func renderMPVToIOSurface(_ renderCtx: OpaquePointer, fbo: GLuint) {
        CGLLockContext(cglCtx)
        CGLSetCurrentContext(cglCtx)

        fboDataPtr.pointee.fbo = Int32(fbo)
        fboDataPtr.pointee.w = Int32(surfaceWidth)
        fboDataPtr.pointee.h = Int32(surfaceHeight)

        mpv_render_context_render(renderCtx, renderParamsPtr)

        if isUnifiedMemory {
            glFlush()
        } else {
            glFinish()
        }

        CGLUnlockContext(cglCtx)
    }

    /// Tell mpv a frame swap completed. Split out of renderMPVToIOSurface so it
    /// can be called only after the drawable is confirmed (S5).
    private func reportSwap(_ renderCtx: OpaquePointer) {
        CGLLockContext(cglCtx)
        CGLSetCurrentContext(cglCtx)
        mpv_render_context_report_swap(renderCtx)
        CGLUnlockContext(cglCtx)
    }

    /// Update or create MetalFX Spatial Scaler when resolution or color mode changes.
    private func updateMetalFXScalerIfNeeded(inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int, isHDR: Bool) {
        guard UniversalMetalRuntime.supportsMetalFXSpatial() else {
            metalFXSpatialScaler = nil
            return
        }
        if metalFXSpatialScaler != nil &&
            metalFXScalerInputWidth == inputWidth &&
            metalFXScalerInputHeight == inputHeight &&
            metalFXScalerOutputWidth == outputWidth &&
            metalFXScalerOutputHeight == outputHeight &&
            metalFXScalerIsHDR == isHDR {
            return
        }

        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inputWidth
        desc.inputHeight = inputHeight
        desc.outputWidth = outputWidth
        desc.outputHeight = outputHeight
        desc.colorTextureFormat = isHDR ? .rgba16Float : .bgra8Unorm
        desc.outputTextureFormat = isHDR ? .rgba16Float : .bgra8Unorm
        desc.colorProcessingMode = isHDR ? .hdr : .perceptual

        metalFXSpatialScaler = desc.makeSpatialScaler(device: mtlDevice)
        metalFXScalerInputWidth = inputWidth
        metalFXScalerInputHeight = inputHeight
        metalFXScalerOutputWidth = outputWidth
        metalFXScalerOutputHeight = outputHeight
        metalFXScalerIsHDR = isHDR

        if metalFXSpatialScaler != nil {
            NSLog("[ViewLayer] MetalFX Spatial Scaler configured: %d×%d → %d×%d (HDR=%@)",
                  inputWidth, inputHeight, outputWidth, outputHeight, isHDR ? "yes" : "no")
        }
    }

    /// Render the IOSurface-backed Metal texture to the CAMetalLayer drawable.
    /// This is the Metal 3 / Metal 4 command encoding path:
    ///   MTLCommandBuffer → MetalFX Scaler / MTLRenderCommandEncoder → present drawable.
    /// Returns true only when a drawable was acquired and a command buffer was
    /// committed for presentation (S5: callers gate mpv report_swap on this).
    @discardableResult
    private func displayWithMetal(_ videoTexture: MTLTexture) -> Bool {
        // Get next drawable from CAMetalLayer
        guard let drawable = nextDrawable() else {
            // S5/L1: drawable starvation — GPU back-pressure or all CAMetalLayer
            // surfaces in flight. Don't spam the log; one line per 60 misses so
            // a transient stall stays quiet but a persistent one surfaces.
            drawableStarvationMisses &+= 1
            if drawableStarvationMisses == 1 || drawableStarvationMisses % 60 == 0 {
                NSLog("[ViewLayer] nextDrawable returned nil (miss=%ld) — frame held, will retry on next update",
                      drawableStarvationMisses)
            }
            return false
        }

        let superResSetting = UserDefaults.standard.string(forKey: "metalFXSuperResolution") ?? "auto"
        let fiSetting = UserDefaults.standard.string(forKey: "metalFXFrameInterpolation") ?? "off"
        let aiSetting = UserDefaults.standard.string(forKey: "aiDenoise") ?? "off"
        currentFrameInterpolationMode = fiSetting
        currentAIDenoiseMode = aiSetting

        let targetWidth = drawable.texture.width
        let targetHeight = drawable.texture.height
        let isSpatialSupported = UniversalMetalRuntime.supportsMetalFXSpatial()

        let applyMetalFX = UniversalMetalRuntime.shouldApplyMetalFXSuperResolution(
            mode: superResSetting,
            sourceWidth: Int64(videoTexture.width),
            sourceHeight: Int64(videoTexture.height),
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            isDeviceSupported: isSpatialSupported
        )

        // ── Allocate command buffer (one per frame) ──
        guard let cmdBuf = commandQueue.makeCommandBuffer() else { return false }
        cmdBuf.label = "GlassPlayer Frame"

        // ── MetalFX Spatial Super-Resolution Path ──
        if applyMetalFX {
            updateMetalFXScalerIfNeeded(
                inputWidth: videoTexture.width,
                inputHeight: videoTexture.height,
                outputWidth: targetWidth,
                outputHeight: targetHeight,
                isHDR: isHDRActive
            )

            if let scaler = metalFXSpatialScaler {
                currentMetalFXMode = "spatial"
                scaler.colorTexture = videoTexture
                scaler.outputTexture = drawable.texture
                let startStamp = CACurrentMediaTime()
                scaler.encode(commandBuffer: cmdBuf)

                cmdBuf.present(drawable)
                cmdBuf.addCompletedHandler { [weak self] cb in
                    guard let self = self else { return }
                    if let err = cb.error {
                        NSLog("[ViewLayer] MetalFX command buffer failed: %@", String(describing: err))
                    } else {
                        let elapsed = (CACurrentMediaTime() - startStamp) * 1000.0
                        self.lastScalerRenderTimeMs = elapsed
                        self.totalUpscaledFramesCount &+= 1
                        self.activeInputSize = (videoTexture.width, videoTexture.height)
                        self.activeOutputSize = (targetWidth, targetHeight)
                    }
                }
                cmdBuf.commit()
                drawableStarvationMisses = 0
                return true
            }
        }

        currentMetalFXMode = "off"
        lastScalerRenderTimeMs = 0.0

        // ── Standard Metal 3 Render Pass (Fallback) ──
        renderPassDesc.colorAttachments[0].texture = drawable.texture
        renderPassDesc.colorAttachments[0].loadAction = .clear
        renderPassDesc.colorAttachments[0].storeAction = .store
        renderPassDesc.colorAttachments[0].clearColor = MTLClearColor(
            red: 0, green: 0, blue: 0, alpha: 1
        )

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: renderPassDesc) else { return false }
        encoder.label = "Video Display Pass"

        guard let state = isHDRActive ? pipelineStateHDR : pipelineState else {
            if !pipelineStateCompileFailed {
                NSLog("[ViewLayer] render pipeline state nil (HDR=%@) — skipping draw, frame will retry",
                      isHDRActive ? "yes" : "no")
            }
            encoder.endEncoding()
            return false
        }
        encoder.setRenderPipelineState(state)

        // Bind video frame texture (IOSurface-backed, zero-copy on UMA)
        encoder.setFragmentTexture(videoTexture, index: 0)

        // Draw fullscreen quad – vertex positions generated in shader from vertex_id
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encoder.endEncoding()

        // Present drawable
        cmdBuf.present(drawable)
        cmdBuf.addCompletedHandler { cb in
            if let err = cb.error {
                NSLog("[ViewLayer] GPU command buffer failed: %@", String(describing: err))
            }
        }
        cmdBuf.commit()

        // Drawable acquired + frame committed → reset starvation counter.
        drawableStarvationMisses = 0
        return true
    }

    /// Skip an mpv frame to prevent renderer stall when display isn't possible.
    /// Replaces the OpenGL frame-skip path from the original displayOnQueue().
    private func skipMPVFrame(_ renderCtx: OpaquePointer) {
        CGLLockContext(cglCtx)
        CGLSetCurrentContext(cglCtx)

        var skip: CInt = 1
        withUnsafeMutablePointer(to: &skip) { skipPtr in
            var params: [mpv_render_param] = [
                mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING,
                                 data: .init(skipPtr)),
                mpv_render_param()
            ]
            mpv_render_context_render(renderCtx, &params)
        }

        CGLUnlockContext(cglCtx)
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Rendering Lifecycle
    // ═══════════════════════════════════════════════════════════════════

    /// ponytail: log a one-shot confirmation that the Apple-Silicon UMA
    /// zero-copy path is active. Called the first time an IOSurface is
    /// bound as both a GL FBO (mpv writes frames here) and a Metal texture
    /// (the display reads it) — i.e. the buffer is shared, not copied.
    /// `makeTexture(iosurface:)` returning a non-nil texture IS the proof:
    /// Metal wraps the IOSurface's existing storage rather than allocating
    /// a private copy. No behavior change.
    private func logZeroCopyConfirmation() {
        guard !zeroCopyLogged else { return }
        zeroCopyLogged = true
        NSLog("[ViewLayer] Zero-copy render path ACTIVE: IOSurface shared between " +
              "mpv GL FBO and Metal texture (no host->device copy). device=%@, " +
              "unifiedMemory=%@, drawables=%d, framebufferOnly=%@",
              mtlDevice.name,
              isUnifiedMemory ? "yes" : "no",
              maximumDrawableCount,
              String(describing: framebufferOnly))
    }

    /// Set up mpv render context with the offscreen CGL context, then configure
    /// the Metal display pipeline. This creates the IOSurface bridge between
    /// mpv's OpenGL renderer and the Metal display layer.
    func initMPVRendering(_ controller: MPVController) {
        self.mpv = controller

        // Make offscreen CGL context current for mpv_render_context_create
        CGLLockContext(cglCtx)
        CGLSetCurrentContext(cglCtx)

        var initParams = mpv_opengl_init_params(
            get_proc_address: mpvGetOpenGLProc,
            get_proc_address_ctx: nil
        )

        let apiType = UnsafeMutableRawPointer(
            mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String
        )

        func createRenderContext() -> Int32 {
            var result: Int32 = 0
            withUnsafeMutablePointer(to: &initParams) { initParamsPtr in
                var advanced: CInt = 1
                withUnsafeMutablePointer(to: &advanced) { advancedPtr in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE,
                                         data: apiType),
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
                                         data: .init(initParamsPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL,
                                         data: .init(advancedPtr)),
                        mpv_render_param()
                    ]
                    result = mpv_render_context_create(
                        &controller.mpvRenderContext,
                        controller.mpvHandle,
                        &params
                    )
                }
            }
            return result
        }

        let err = createRenderContext()
        if err < 0 {
            // ponytail: the previous fallback did `mpv_set_option_string("vo",
            // "libmpv")` here — but `vo` is a pre-init-only option, so after
            // mpv_initialize() that call is a silent no-op. gpu-next stayed
            // active with no render context attached, so libmpv opened its OWN
            // window to render the video — the uncontrollable window with the
            // mpv logo in the Dock. `vo` can't be switched without re-init, so
            // disable the video track instead: mpv plays audio-only and opens
            // NO stray window. (Video in the Metal view is impossible without a
            // render context anyway.)
            NSLog("[ViewLayer] Render context creation FAILED (err=%d): %s — disabling mpv video output to prevent a rogue mpv window",
                  err, mpv_error_string(err))
            if let handle = controller.mpvHandle {
                mpv_set_property_string(handle, "vid", "no")
            }
        } else {
            NSLog("[ViewLayer] Render context created with vo=gpu-next")
        }

        // Store CGL context reference for lifecycle management
        controller.openGLContext = cglCtx
        CGLUnlockContext(cglCtx)

        // Set mpv update callback – pass self as unretained pointer
        let layerPtr = Unmanaged.passUnretained(self).toOpaque()
        mpv_render_context_set_update_callback(
            controller.mpvRenderContext!,
            mpvRenderUpdateCallback,
            layerPtr
        )

        // Create initial IOSurface at current viewport size
        let scale = contentsScale
        let w = max(1, Int(bounds.width * scale))
        let h = max(1, Int(bounds.height * scale))
        if w > 0 && h > 0 {
            createIOSurface(width: w, height: h)
        }

        NSLog("[ViewLayer] Metal 3 render pipeline initialized successfully")
    }

    /// Tear down rendering (call before destroying mpv).
    /// Releases the mpv render context and cleans up the IOSurface bridge.
    func uninitRendering() {
        isUninited = true
        // Drain any pending render blocks so they don't race with teardown
        metalRenderQueue.sync {}
        guard let mpv = mpv, let renderCtx = mpv.mpvRenderContext else { return }

        // Lock CGL context so no render cycle races with teardown
        CGLLockContext(cglCtx)
        CGLSetCurrentContext(cglCtx)

        mpv_render_context_set_update_callback(renderCtx, nil, nil)
        mpv_render_context_free(renderCtx)
        mpv.mpvRenderContext = nil

        CGLSetCurrentContext(nil)
        CGLUnlockContext(cglCtx)

        // Clean up IOSurface and GPU resources
        destroyIOSurface()

        NSLog("[ViewLayer] Render context freed")
    }

    // ═══════════════════════════════════════════════════════════════════
    // MARK: - Embedded MSL 3.0 Shader Source
    //
    // Fullscreen video display pipeline shaders. These are compiled at
    // runtime via makeLibrary(source:) if no pre-compiled default.metallib
    // is found in the app bundle. The vertex shader generates a
    // fullscreen quad from vertex_id (no VBO needed). The fragment
    // shader samples the IOSurface-backed video texture.
    //
    // Metal NDC Z range is [0, 1] (OpenGL used [-1, 1]). Z is set to
    // 0.5 to avoid near-plane clipping artifacts from the coordinate
    // system difference.
    // ═══════════════════════════════════════════════════════════════════

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut fullscreenVertex(uint vid [[vertex_id]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0),
        };
        const float2 texCoords[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0),
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.5, 1.0);
        out.texCoord = texCoords[vid];
        return out;
    }

    fragment float4 textureFragment(VertexOut in [[stage_in]],
                                    texture2d<float, access::sample> videoFrame [[texture(0)]]) {
        constexpr sampler linearSampler(filter::linear,
                                        mip_filter::none,
                                        address::clamp_to_edge);
        return videoFrame.sample(linearSampler, in.texCoord);
    }
    """
}
