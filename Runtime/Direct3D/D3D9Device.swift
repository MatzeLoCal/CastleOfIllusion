import CoreGraphics
import Foundation
import ImageIO
import Metal
import QuartzCore

/// IDirect3DDevice9 on Metal.
///
/// D3D9 is a state machine and Metal is not, so the device keeps the D3D9 state and turns it into
/// Metal objects at each draw:
/// - **Render passes** open lazily at the first draw after the render targets change; a full-target
///   Clear before that becomes the pass's load action.
/// - **Pipelines** are cached by shaders, vertex layout, formats, blend state and alpha test
///   (`D3DPipelineCache`); depth-stencil and sampler states likewise.
/// - **Uploads** (DrawPrimitiveUP data, re-based index data) go to a per-frame ring.
/// - **Present** draws the swap chain's back buffer into the window's CAMetalLayer (headless: just
///   commits), then starts the next frame. Two frames may be in flight.
final class D3D9Device: D3DObject {
    nonisolated(unsafe) static var current: D3D9Device?
    /// The window's layer; nil when headless (`--boot`).
    nonisolated(unsafe) static var layer: CAMetalLayer?
    /// `COI_SNAPSHOT=frame,frame,…:path-prefix` writes the presented back buffer of those frames to PNGs.
    nonisolated(unsafe) static var snapshotFrames: Set<UInt64> = []
    /// Called about twice a second with the presented frame rate (the window shows it in its title).
    nonisolated(unsafe) static var frameRateHandler: ((Double) -> Void)?
    /// Called (on the game's thread) when the presented back buffer changes size: the game made a
    /// new render window, at start-up or after its Video menu. The window follows it.
    nonisolated(unsafe) static var backBufferSizeHandler: ((Int, Int) -> Void)?
    private var presentedSize = (width: 0, height: 0)
    private var rateFrames = 0
    private var rateStart = Date()
    private var lastPresent = Date()
    private var compiledBefore = 0.0
    private var worstFrame = 0.0
    nonisolated(unsafe) static var snapshotPrefix = ""

    // MARK: State

    var renderStates = [UInt32](repeating: 0, count: 256)
    var samplerStates = [[UInt32]](repeating: D3D9Device.defaultSamplerStates, count: 16)
    var stageStates = [[UInt32]](repeating: [UInt32](repeating: 0, count: 33), count: 8)
    var textures = [D3DTexture?](repeating: nil, count: 16)
    var streams = [(buffer: D3DBuffer?, offset: Int, stride: Int)](repeating: (nil, 0, 0), count: 16)
    var indices: D3DBuffer?
    var declaration: D3DVertexDeclaration?
    var fvf: UInt32 = 0
    private var fvfDeclarations: [UInt32: D3DVertexDeclaration] = [:]
    var vertexShader: D3DShaderObject?
    var pixelShader: D3DShaderObject?
    var vsFloat = [Float](repeating: 0, count: 256 * 4)
    var psFloat = [Float](repeating: 0, count: 224 * 4)
    var vsInt = [Int32](repeating: 0, count: 16 * 4)
    var psInt = [Int32](repeating: 0, count: 16 * 4)
    var vsBool = [Int32](repeating: 0, count: 16)
    var psBool = [Int32](repeating: 0, count: 16)
    /// x, y, width, height, minZ, maxZ.
    var viewport: (x: UInt32, y: UInt32, width: UInt32, height: UInt32, minZ: Float, maxZ: Float) = (0, 0, 1, 1, 0, 1)
    var scissor: (left: Int, top: Int, right: Int, bottom: Int) = (0, 0, 0, 0)
    var renderTargets = [D3DSurface?](repeating: nil, count: 4)
    var depthStencil: D3DSurface?
    var swapChain: D3DSwapChain!
    /// D3DGAMMARAMP (WORD red[256], green[256], blue[256]) from SetGammaRamp. The game's Brightness
    /// slider works through it: `oz::DX9Renderer::Draw` sets pow(i / 255, brightness) whenever the
    /// value changes. Present maps the picture through it (`gammaTexture`); only the game's image
    /// changes, not the display's gamma as the Mac original did.
    var gammaRamp: [UInt8] = [] {
        didSet { gammaTexture = nil }
    }
    private var gammaTexture: MTLTexture?

    /// The ramp as a 256×1 lookup texture (identity before the game sets one). A new texture per
    /// change, so frames still in flight keep the old one.
    private func currentGammaTexture() -> MTLTexture? {
        if let gammaTexture { return gammaTexture }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: 256, height: 1, mipmapped: false)
        d.storageMode = .shared
        d.usage = [.shaderRead]
        guard let texture = MetalContext.device.makeTexture(descriptor: d) else { return nil }
        var texels = [UInt16](repeating: 0xFFFF, count: 256 * 4)
        gammaRamp.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt16.self)
            for i in 0 ..< 256 {
                for channel in 0 ..< 3 {
                    texels[4 * i + channel] = words.count == 768 ? words[256 * channel + i] : UInt16(i * 257)
                }
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0, withBytes: texels, bytesPerRow: 256 * 8)
        if rampChangesColours(gammaRamp) { LogOnce.log("gamma-applied", "Direct3D: the game's gamma ramp (Brightness) is applied at Present") }
        gammaTexture = texture
        return texture
    }

    /// Whether a ramp differs from identity (for the log).
    private func rampChangesColours(_ ramp: [UInt8]) -> Bool {
        guard ramp.count == 1536 else { return false }
        return ramp.withUnsafeBytes { raw in
            let w = raw.bindMemory(to: UInt16.self)
            return (0 ..< 768).contains { abs(Int(w[$0]) - (($0 % 256) * 257)) > 512 }
        }
    }
    var presentParameters: [UInt32] = []

    static let defaultSamplerStates: [UInt32] = [0, 1, 1, 1, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0]

    // MARK: Metal frame

    private var commands: MTLCommandBuffer?
    private var encoder: MTLRenderCommandEncoder?
    private var encoderTargets: [ObjectIdentifier?] = []
    private var encoderSize = (width: 1, height: 1)
    /// A Clear not done yet. It becomes the clear load action of the next pass that uses the surface,
    /// so a cleared target is never written out only to be read back: that was a whole pass a frame,
    /// and with AntiAlias every sample of the back buffer and the depth buffer. Whatever reads the
    /// surface another way (a shader, StretchRect, Present) does the Clear first.
    private struct PendingClear {
        let surface: D3DSurface
        var color: MTLClearColor?
        var depth: Double?
        var stencil: UInt32?
        var isEmpty: Bool { color == nil && depth == nil && stencil == nil }
    }
    private var pendingClears: [ObjectIdentifier: PendingClear] = [:]
    /// What the open pass decides as it ends: its multisampled colour attachments (always resolved
    /// into their `resolved` texture) and its depth buffer (stored, or dropped at Present).
    private var encoderResolves: [(index: Int, surface: D3DSurface)] = []
    private var encoderDepth: (surface: D3DSurface, stencil: Bool)?
    private let inFlight = DispatchSemaphore(value: 2)
    private var ring = UploadRing()
    private var lastPipeline: MTLRenderPipelineState?
    /// What the open render encoder already holds. Each draw sends only what differs: a level
    /// makes about 800 draws a frame, and re-sending unchanged state cost time (half the frame rate
    /// under Metal API validation, which checks every call).
    private struct Bound {
        struct Viewport: Equatable { var x, y, width, height: Int; var minZ, maxZ: Float }
        struct Scissor: Equatable { var x, y, width, height: Int }
        var depthState: ObjectIdentifier?
        var stencilReference: UInt32 = .max
        var cull: UInt32 = .max
        var fill: UInt32 = .max
        var depthBias: UInt32 = .max, slopeScale: UInt32 = .max
        var blendColor: UInt32?
        var viewport: Viewport?
        var scissor: Scissor?
        var textures = [ObjectIdentifier?](repeating: nil, count: 16)
        var samplers = [ObjectIdentifier?](repeating: nil, count: 16)
        var vertexBuffers = [ObjectIdentifier?](repeating: nil, count: 16)
        var vertexOffsets = [Int](repeating: -1, count: 16)
    }
    private var bound = Bound()
    /// The bytes last given to each setVertexBytes / setFragmentBytes slot in the open encoder
    /// (vs float, int, bool, position fix; ps float, int, bool, alpha test), so identical constants
    /// are not sent again.
    private var sentBytes = [[UInt8]](repeating: [UInt8](repeating: 0, count: 4096), count: 8)
    private var sentLength = [Int](repeating: 0, count: 8)
    private var presentPipeline: MTLRenderPipelineState?
    private var dummyTextures: [MTLTextureType: MTLTexture] = [:]
    var frames: UInt64 = 0
    var draws = 0
    private var presentedDrawables = 0
    private var lastLoggedFrame: UInt64 = 1
    private var lastLogTime = Date()

    init(presentParameters p: UInt32) {
        super.init(kind: .device)
        setDefaultRenderStates()
        swapChain = D3DSwapChain(backBuffer: D3DSurface(width: 1, height: 1, format: 22, usage: 1, pool: 0)!, presentParameters: [])
        apply(presentParameters: p)
        D3D9Device.current = self
        if let spec = ProcessInfo.processInfo.environment["COI_SNAPSHOT"], let colon = spec.firstIndex(of: ":") {
            D3D9Device.snapshotFrames = Set(spec[..<colon].split(separator: ",").compactMap { UInt64($0) })
            D3D9Device.snapshotPrefix = String(spec[spec.index(after: colon)...])
        }
        beginFrame()
    }

    private func setDefaultRenderStates() {
        let defaults: [(Int, UInt32)] = [
            (7, 0), (8, 3), (9, 2), (14, 1), (16, 1), (19, 2), (20, 1), (22, 3), (23, 4), (25, 8), (26, 0), (27, 0),
            (52, 0), (53, 1), (54, 1), (55, 1), (56, 8), (58, 0xFFFF_FFFF), (59, 0xFFFF_FFFF), (168, 0xF), (171, 1),
            (186, 1), (187, 1), (188, 1), (189, 8), (190, 0xF), (191, 0xF), (192, 0xF), (193, 0xFFFF_FFFF),
            (207, 2), (208, 1), (209, 1), (137, 1), (139, 0), (60, 0xFFFF_FFFF),
        ]
        for (state, value) in defaults { renderStates[state] = value }
    }

    /// Reads D3DPRESENT_PARAMETERS and (re)creates the implicit swap chain's back buffer.
    func apply(presentParameters p: UInt32) {
        presentParameters = (0 ..< 14).map { Guest.r32(p + 4 * UInt32($0)) }
        let width = Int(presentParameters[0] == 0 ? 1280 : presentParameters[0])
        let height = Int(presentParameters[1] == 0 ? 720 : presentParameters[1])
        let format = presentParameters[2] == 0 ? 22 : presentParameters[2]
        Guest.w32(p, UInt32(width))
        Guest.w32(p + 4, UInt32(height))
        if let back = D3DSurface(width: width, height: height, format: format, usage: 1, pool: 0, multisample: presentParameters[4]) {
            swapChain.backBuffer = back
        }
        swapChain.presentParameters = presentParameters
        renderTargets = [swapChain.backBuffer, nil, nil, nil]
        depthStencil = nil
        if presentParameters[9] != 0 {
            depthStencil = D3DSurface(width: width, height: height, format: presentParameters[10], usage: 2, pool: 0,
                                      multisample: presentParameters[4])
            depthStencil?.discardsAtPresent = presentParameters[11] & 2 != 0
            renderStates[7] = 1
        }
        resetViewport()
        coi_log_text("Direct3D: device back buffer \(width)×\(height), format \(format), auto depth \(presentParameters[9]), \(swapChain.backBuffer.texture?.samples ?? 0) samples, windowed \(presentParameters[8])")
    }

    func resetViewport() {
        guard let target = renderTargets[0] ?? depthStencil else { return }
        viewport = (0, 0, UInt32(target.width), UInt32(target.height), 0, 1)
        scissor = (0, 0, target.width, target.height)
    }

    // MARK: Frames

    private func beginFrame() {
        inFlight.wait()
        ring.recycle()
        commands = MetalContext.queue.makeCommandBuffer()
        commands?.label = "frame \(MetalContext.frame)"
    }

    /// Ends the open pass. `presenting` is the back buffer about to be shown: with SwapEffect DISCARD
    /// its samples are only resolved, not stored, and a depth buffer created with Discard is not
    /// stored at all (D3D9 leaves both undefined after Present).
    private func endEncoder(presenting: (surface: D3DSurface, discards: Bool)? = nil) {
        if let encoder {
            for (index, surface) in encoderResolves {
                // Samples are stored only for a target that has needed them again (see `restoreSamples`);
                // the presented back buffer with SwapEffect DISCARD never keeps them.
                let presented = presenting.map { $0.discards && $0.surface === surface } ?? false
                let keep = !presented && surface.texture?.keepsSamples == true
                encoder.setColorStoreAction(keep ? .storeAndMultisampleResolve : .multisampleResolve, index: index)
                surface.texture?.samplesDropped = !keep
            }
            if let depth = encoderDepth {
                let drop = presenting != nil && depth.surface.discardsAtPresent
                encoder.setDepthStoreAction(drop ? .dontCare : .store)
                if depth.stencil { encoder.setStencilStoreAction(drop ? .dontCare : .store) }
            }
            encoder.endEncoding()
        }
        encoder = nil
        encoderResolves = []
        encoderDepth = nil
        lastPipeline = nil
        bound = Bound()
        for k in sentLength.indices { sentLength[k] = 0 }
    }

    private func targetIdentity() -> [ObjectIdentifier?] {
        renderTargets.map { $0.map(ObjectIdentifier.init) } + [depthStencil.map(ObjectIdentifier.init)]
    }

    /// Takes a surface's pending colour Clear (it becomes a load action).
    private func takeColorClear(_ surface: D3DSurface) -> MTLClearColor? {
        let id = ObjectIdentifier(surface)
        guard let color = pendingClears[id]?.color else { return nil }
        pendingClears[id]?.color = nil
        if pendingClears[id]?.isEmpty == true { pendingClears[id] = nil }
        return color
    }

    /// Takes a depth buffer's pending depth and stencil Clears.
    private func takeDepthClear(_ surface: D3DSurface) -> (depth: Double?, stencil: UInt32?) {
        let id = ObjectIdentifier(surface)
        guard let pending = pendingClears.removeValue(forKey: id) else { return (nil, nil) }
        return (pending.depth, pending.stencil)
    }

    /// Opens a render pass for the current targets if none is open.
    @discardableResult
    func ensureEncoder() -> MTLRenderCommandEncoder? {
        let targets = targetIdentity()
        if let encoder, targets == encoderTargets { return encoder }
        endEncoder()
        guard let commands else { return nil }
        let pass = MTLRenderPassDescriptor()
        var resolves: [(index: Int, surface: D3DSurface)] = []
        var depthAttachment: (surface: D3DSurface, stencil: Bool)?
        var size = (width: 1, height: 1)
        var any = false
        for (i, surface) in renderTargets.enumerated() {
            guard let surface, let texture = surface.texture, !texture.info.isDepth, inPass(texture) else { continue }
            let a = pass.colorAttachments[i]!
            a.texture = texture.metal
            a.level = surface.level
            a.slice = surface.face
            if texture.samples > 1, let resolved = texture.resolved {
                a.resolveTexture = resolved
                a.storeAction = .unknown   // decided as the pass ends
                resolves.append((i, surface))
            } else {
                a.storeAction = .store
            }
            if let color = takeColorClear(surface) {
                a.loadAction = .clear
                a.clearColor = color
                texture.samplesDropped = false
            } else {
                a.loadAction = .load
                if texture.samples > 1, texture.samplesDropped { restoreSamples(texture, commands: commands) }
            }
            texture.lastUsedFrame = MetalContext.frame
            if !any { size = (surface.width, surface.height); any = true }
        }
        if let ds = depthStencil, let texture = ds.texture, texture.info.isDepth, inPass(texture) {
            let clear = takeDepthClear(ds)
            pass.depthAttachment.texture = texture.metal
            pass.depthAttachment.storeAction = .unknown   // decided as the pass ends
            if let depth = clear.depth {
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.clearDepth = depth
            } else {
                pass.depthAttachment.loadAction = .load
            }
            if texture.info.hasStencil {
                pass.stencilAttachment.texture = texture.metal
                pass.stencilAttachment.storeAction = .unknown
                if let stencil = clear.stencil {
                    pass.stencilAttachment.loadAction = .clear
                    pass.stencilAttachment.clearStencil = stencil & 0xFF
                } else {
                    pass.stencilAttachment.loadAction = .load
                }
            }
            depthAttachment = (ds, texture.info.hasStencil)
            texture.lastUsedFrame = MetalContext.frame
            if !any { size = (ds.width, ds.height); any = true }
        }
        guard any, let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder = e
        encoderTargets = targets
        encoderSize = size
        encoderResolves = resolves
        encoderDepth = depthAttachment
        e.setFrontFacing(.clockwise)
        return e
    }

    /// The current render pass's sample count: render target 0's, else the depth buffer's.
    private var passSamples: Int {
        for surface in renderTargets {
            if let texture = surface?.texture, !texture.info.isDepth { return texture.samples }
        }
        return depthStencil?.texture?.samples ?? 1
    }

    /// D3D9 requires every attachment of a pass to have the same sample count, and Metal enforces
    /// it: an attachment that differs is left out of the pass (and of the pipeline key).
    private func inPass(_ texture: D3DTexture) -> Bool {
        let samples = passSamples
        guard texture.samples != samples else { return true }
        LogOnce.log("mixed-samples-\(texture.samples)-\(samples)",
                    "Direct3D: a \(texture.samples)-sample attachment beside a \(samples)-sample render target is left out of the pass")
        return false
    }

    /// A pass loads a multisampled target whose samples were not stored: they are drawn back from
    /// its resolved image (which holds the antialiased result), in a pass of their own, and from now
    /// on this target's samples are stored. The game's R32F depth target never needs this: it is
    /// cleared every frame. Its samples are never written to memory.
    private func restoreSamples(_ texture: D3DTexture, commands: MTLCommandBuffer) {
        texture.keepsSamples = true
        texture.samplesDropped = false
        LogOnce.log("restore-samples-\(ObjectIdentifier(texture).hashValue)",
                    "Direct3D: the samples of a \(texture.width)×\(texture.height) format \(texture.format) target are needed again: restored from the resolved image, kept from now on")
        guard let resolved = texture.resolved, let pipeline = copyPipeline(texture.metal.pixelFormat, samples: texture.samples) else { return }
        let pass = MTLRenderPassDescriptor()
        let a = pass.colorAttachments[0]!
        a.texture = texture.metal
        a.loadAction = .dontCare
        a.storeAction = .store
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(pipeline)
        var bounds: [Float] = [0, 0, 1, 1, 0, 0, 0, 0]
        e.setVertexBytes(&bounds, length: 32, index: 0)
        e.setFragmentBytes(&bounds, length: 32, index: 0)
        e.setFragmentTexture(resolved, index: 0)
        e.setFragmentSamplerState(copySampler(linear: false), index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.endEncoding()
    }

    /// Does a surface's pending Clear now, in a pass of its own, before something reads the surface.
    private func materializeClear(_ surface: D3DSurface) {
        guard pendingClears[ObjectIdentifier(surface)] != nil, let texture = surface.texture else { return }
        endEncoder()
        let saved = (renderTargets, depthStencil)
        if texture.info.isDepth {
            renderTargets = [nil, nil, nil, nil]
            depthStencil = surface
        } else {
            renderTargets = [surface, nil, nil, nil]
            depthStencil = nil
        }
        ensureEncoder()
        endEncoder()
        (renderTargets, depthStencil) = saved
        pendingClears[ObjectIdentifier(surface)] = nil
    }

    /// Before a shader samples a render-target texture: its surfaces' pending Clears.
    private func materializeClears(of texture: D3DTexture) {
        for pending in Array(pendingClears.values) where pending.surface.texture === texture {
            materializeClear(pending.surface)
        }
    }

    func setRenderTarget(_ index: Int, _ surface: D3DSurface?) {
        renderTargets[index] = surface
        if index == 0 { resetViewport() }
    }

    func setDepthStencil(_ surface: D3DSurface?) {
        depthStencil = surface
    }

    // MARK: Clear

    /// Clear: recorded per surface and done by the next pass that uses it (see `PendingClear`). As in
    /// D3D9, D3DCLEAR_TARGET clears every bound render target.
    func clear(rectCount: UInt32, rects: UInt32, flags: UInt32, color: UInt32, z: Float, stencil: UInt32) {
        let target = renderTargets[0] ?? depthStencil
        let fullViewport = target.map { viewport.x == 0 && viewport.y == 0 && Int(viewport.width) >= $0.width && Int(viewport.height) >= $0.height } ?? true
        let scissorOn = renderStates[174] != 0
        if rectCount != 0 || !fullViewport || scissorOn {
            LogOnce.log("partial-clear", "Direct3D: partial Clear (rects \(rectCount), viewport \(viewport)) is done as a full clear for now")
        }
        if encoder != nil, encoderTargets == targetIdentity() { endEncoder() }   // re-open with clear load actions
        if flags & 1 != 0 {
            let c = { (shift: UInt32) in Double((color >> shift) & 0xFF) / 255 }
            let value = MTLClearColor(red: c(16), green: c(8), blue: c(0), alpha: c(24))
            for case let surface? in renderTargets where surface.texture?.info.isDepth == false {
                pendingClears[ObjectIdentifier(surface), default: PendingClear(surface: surface)].color = value
            }
        }
        if let ds = depthStencil, ds.texture?.info.isDepth == true {
            if flags & 2 != 0 { pendingClears[ObjectIdentifier(ds), default: PendingClear(surface: ds)].depth = Double(z) }
            if flags & 4 != 0, ds.texture?.info.hasStencil == true {
                pendingClears[ObjectIdentifier(ds), default: PendingClear(surface: ds)].stencil = stencil
            }
        }
    }

    // MARK: Copies

    /// StretchRect: copies a rectangle of one surface into a rectangle of another, scaling with
    /// `filter` (D3DTEXF_POINT 1 / LINEAR 2; NONE 0 is point) when the sizes differ.
    ///
    /// The renderer (`oz::DX9RenderPass::Render`) uses it to take the colour buffer, render target 0,
    /// into its X8R8G8B8 texture before drawing the materials that refract it (`@COLOURBUFTEX`:
    /// water, glass, red gems, ghosts). With AntiAlias on it also resolves its 4× R32F target into
    /// the pass's R32F texture every frame.
    /// - A multisampled source is resolved first: straight into the destination when the copy is
    ///   whole and the formats match (the game's cases), else into a temporary texture.
    /// - Same sizes and formats then copy with a blit; anything else is a draw.
    /// - The copy is recorded in the frame's command buffer, between the draws before and after it.
    @discardableResult
    func stretchRect(source: D3DSurface, sourceRect: UInt32, destination: D3DSurface, destinationRect: UInt32, filter: UInt32) -> Bool {
        guard let src = source.texture, let dst = destination.texture else { return false }
        materializeClear(source)   // a Clear of the source not yet drawn must happen first
        endEncoder()
        guard let commands else { return false }
        func rect(_ address: UInt32, _ surface: D3DSurface) -> MTLRegion {
            guard address != 0 else { return MTLRegionMake2D(0, 0, surface.width, surface.height) }
            let value = { (k: UInt32) in Int(Int32(bitPattern: Guest.r32(address + 4 * k))) }
            let left = min(max(value(0), 0), surface.width), top = min(max(value(1), 0), surface.height)
            let right = min(max(value(2), left), surface.width), bottom = min(max(value(3), top), surface.height)
            return MTLRegionMake2D(left, top, right - left, bottom - top)
        }
        let s = rect(sourceRect, source), d = rect(destinationRect, destination)
        guard s.size.width > 0, s.size.height > 0, d.size.width > 0, d.size.height > 0 else { return false }
        src.lastUsedFrame = MetalContext.frame
        dst.lastUsedFrame = MetalContext.frame
        let sameSize = s.size.width == d.size.width && s.size.height == d.size.height
        guard dst.samples == 1 else {
            LogOnce.log("stretch-into-msaa", "Direct3D: StretchRect into a multisampled surface is not supported")
            return false
        }
        if d.size.width == destination.width && d.size.height == destination.height {
            pendingClears[ObjectIdentifier(destination)] = nil   // overwritten whole
        } else {
            materializeClear(destination)
        }
        let describe = "\(s.size.width)×\(s.size.height) format \(source.format), \(src.samples) samples → \(d.size.width)×\(d.size.height) format \(destination.format)"
        let logKey = "stretch-\(source.width)x\(source.height)-\(source.format)-\(src.samples)-\(destination.width)x\(destination.height)-\(destination.format)"

        // What gets copied: the source itself, or, multisampled, its samples as resolved when the
        // last pass on it ended.
        var from = (texture: src.metal, sampled: src.sampled, level: source.level, slice: source.face)
        if src.samples > 1 {
            guard !src.info.isDepth, !dst.info.isDepth, let resolved = src.resolved else {
                LogOnce.log("stretch-msaa-depth", "Direct3D: StretchRect from a multisampled depth buffer is not supported")
                return false
            }
            from = (resolved, resolved, 0, 0)
        }
        let blit = sameSize && from.texture.pixelFormat == dst.metal.pixelFormat
        LogOnce.log(logKey, "Direct3D: StretchRect \(describe) as a \(blit ? "blit" : "draw")\(src.samples > 1 ? " from its resolved samples" : "")")
        if blit {
            guard let e = commands.makeBlitCommandEncoder() else { return false }
            e.copy(from: from.texture, sourceSlice: from.slice, sourceLevel: from.level, sourceOrigin: s.origin, sourceSize: s.size,
                   to: dst.metal, destinationSlice: destination.face, destinationLevel: destination.level, destinationOrigin: d.origin)
            e.endEncoding()
        } else {
            guard !src.info.isDepth, !dst.info.isDepth, src.shape == .texture2D, dst.metal.usage.contains(.renderTarget),
                  let pipeline = copyPipeline(dst.metal.pixelFormat) else {
                LogOnce.log("stretch-unsupported", "Direct3D: StretchRect between these surfaces is not supported (depth, cube source or non-target destination)")
                return false
            }
            let pass = MTLRenderPassDescriptor()
            let a = pass.colorAttachments[0]!
            a.texture = dst.metal
            a.level = destination.level
            a.slice = destination.face
            a.loadAction = d.size.width == destination.width && d.size.height == destination.height ? .dontCare : .load
            a.storeAction = .store
            guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
            e.setViewport(MTLViewport(originX: Double(d.origin.x), originY: Double(d.origin.y), width: Double(d.size.width),
                                      height: Double(d.size.height), znear: 0, zfar: 1))
            e.setRenderPipelineState(pipeline)
            let w = Float(source.width), h = Float(source.height)
            var bounds: [Float] = [Float(s.origin.x) / w, Float(s.origin.y) / h, Float(s.origin.x + s.size.width) / w,
                                   Float(s.origin.y + s.size.height) / h, Float(from.level), 0, 0, 0]
            e.setVertexBytes(&bounds, length: 32, index: 0)
            e.setFragmentBytes(&bounds, length: 32, index: 0)
            e.setFragmentTexture(from.sampled, index: 0)
            e.setFragmentSamplerState(copySampler(linear: filter >= 2), index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            e.endEncoding()
        }
        if dst.levels > 1 {
            LogOnce.log("stretch-mips", "Direct3D: StretchRect into a texture with \(dst.levels) levels: its other levels are not regenerated")
        }
        return true
    }

    private var copyPipelines: [String: MTLRenderPipelineState] = [:]
    private var copySamplers: [Bool: MTLSamplerState] = [:]

    private func copyPipeline(_ format: MTLPixelFormat, samples: Int = 1) -> MTLRenderPipelineState? {
        let key = "\(format.rawValue)-\(samples)"
        if let pipeline = copyPipelines[key] { return pipeline }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 position [[position]]; float2 uv; };
        // bounds: source u0, v0, u1, v1, then the source level.
        vertex V copy_vs(uint id [[vertex_id]], constant float4 *bounds [[buffer(0)]]) {
            float2 p = float2(id & 1, id >> 1);
            V v; v.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1); v.uv = mix(bounds[0].xy, bounds[0].zw, p); return v;
        }
        fragment float4 copy_ps(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],
                                constant float4 *bounds [[buffer(0)]]) {
            return t.sample(s, v.uv, level(bounds[1].x));
        }
        """
        do {
            let library = try MetalContext.device.makeLibrary(source: source, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "copy_vs")
            d.fragmentFunction = library.makeFunction(name: "copy_ps")
            d.colorAttachments[0].pixelFormat = format
            d.rasterSampleCount = samples
            let pipeline = try MetalContext.device.makeRenderPipelineState(descriptor: d)
            copyPipelines[key] = pipeline
            return pipeline
        } catch {
            LogOnce.log("copy-pipeline", "Direct3D: StretchRect pipeline failed: \(error)")
            return nil
        }
    }

    private func copySampler(linear: Bool) -> MTLSamplerState? {
        if let sampler = copySamplers[linear] { return sampler }
        let d = MTLSamplerDescriptor()
        d.minFilter = linear ? .linear : .nearest
        d.magFilter = d.minFilter
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        let sampler = MetalContext.device.makeSamplerState(descriptor: d)
        copySamplers[linear] = sampler
        return sampler
    }

    // MARK: Draws

    enum IndexSource {
        case none
        case buffer(D3DBuffer, startIndex: Int)
        case guest(address: UInt32, format: UInt32)
    }

    /// One draw. `vertices` is the vertex count for non-indexed draws; `primitiveCount` is D3D's.
    func draw(primitive: UInt32, primitiveCount: Int, indices: IndexSource, baseVertex: Int, startVertex: Int,
              userVertices: (address: UInt32, stride: Int, count: Int)?) {
        guard primitiveCount > 0 else { return }
        guard let vs = vertexShader, let ps = pixelShader else {
            LogOnce.log("fixed-function", "Direct3D: a draw without shaders (fixed function) is skipped")
            return
        }
        guard let declaration = declaration ?? fvfDeclaration() else {
            LogOnce.log("no-declaration", "Direct3D: a draw without a vertex declaration is skipped")
            return
        }

        // Vertex layout: each shader input register reads the declaration element of its semantic.
        var attributes: [PipelineKey.Attribute] = []
        var kinds: [Int: MSLShaderTranslator.AttributeKind] = [:]
        var strides: [Int: Int] = [:]
        for (register, semantic) in vs.base.vertexInputs {
            guard let element = declaration.elements.first(where: { $0.usage == semantic.usage && $0.usageIndex == semantic.index }),
                  let (format, kind) = D3DPipelineCache.vertexFormat(element.type) else { continue }
            attributes.append(.init(register: register, format: format.rawValue, offset: element.offset, buffer: element.stream))
            kinds[register] = kind
            strides[element.stream] = userVertices != nil && element.stream == 0 ? userVertices!.stride : streams[element.stream].stride
        }
        attributes.sort { $0.register < $1.register }
        var vertexOptions = MSLShaderTranslator.Options()
        vertexOptions.vertexAttributes = kinds

        var blend = PipelineKey.Blend()
        blend.enabled = renderStates[27] != 0
        blend.sourceRGB = renderStates[19]
        blend.destinationRGB = renderStates[20]
        blend.operationRGB = renderStates[171]
        if renderStates[206] != 0 {
            blend.sourceAlpha = renderStates[207]
            blend.destinationAlpha = renderStates[208]
            blend.operationAlpha = renderStates[209]
        } else {
            (blend.sourceAlpha, blend.destinationAlpha, blend.operationAlpha) = (blend.sourceRGB, blend.destinationRGB, blend.operationRGB)
        }
        blend.writeMask = renderStates[168] & 0xF
        if !blend.enabled {
            (blend.sourceRGB, blend.destinationRGB, blend.operationRGB) = (2, 1, 1)
            (blend.sourceAlpha, blend.destinationAlpha, blend.operationAlpha) = (2, 1, 1)
        }

        let samples = passSamples
        let colorFormats: [UInt] = renderTargets.map { s in
            guard let t = s?.texture, !t.info.isDepth, t.samples == samples else { return MTLPixelFormat.invalid.rawValue }
            return t.metal.pixelFormat.rawValue
        }
        let depthTexture = depthStencil?.texture.flatMap { $0.info.isDepth && $0.samples == samples ? $0 : nil }
        let key = PipelineKey(vertexShader: vs.contentID, pixelShader: ps.contentID, attributes: attributes, vertexOptions: vertexOptions,
                              strides: strides, colorFormats: colorFormats,
                              depthFormat: depthTexture?.metal.pixelFormat.rawValue ?? 0,
                              stencilFormat: depthTexture?.info.hasStencil == true ? depthTexture!.metal.pixelFormat.rawValue : 0,
                              blend: blend, alphaTest: renderStates[15] != 0, sampleCount: samples)
        guard let pipeline = D3DPipelineCache.pipeline(key, vertex: vs, pixel: ps) else { return }
        if !pendingClears.isEmpty {
            for (register, _) in ps.base.samplers where register < textures.count {
                if let t = textures[register], t.isRenderTarget || t.isDepthStencil { materializeClears(of: t) }
            }
        }
        guard let encoder = ensureEncoder() else { return }
        if pipeline !== lastPipeline {
            encoder.setRenderPipelineState(pipeline)
            lastPipeline = pipeline
        }

        // Depth, stencil, rasteriser.
        let depthKey = D3DPipelineCache.DepthKey(
            depthEnabled: depthTexture != nil && renderStates[7] != 0, depthWrite: renderStates[14] != 0,
            depthFunction: renderStates[23], stencilEnabled: depthTexture?.info.hasStencil == true && renderStates[52] != 0,
            front: [renderStates[53], renderStates[54], renderStates[55], renderStates[56]],
            back: renderStates[185] != 0 ? [renderStates[186], renderStates[187], renderStates[188], renderStates[189]]
                : [renderStates[53], renderStates[54], renderStates[55], renderStates[56]],
            readMask: renderStates[58], writeMask: renderStates[59])
        if let depthState = D3DPipelineCache.depthState(depthKey), bound.depthState != ObjectIdentifier(depthState) {
            encoder.setDepthStencilState(depthState)
            bound.depthState = ObjectIdentifier(depthState)
        }
        if bound.stencilReference != renderStates[57] & 0xFF {
            bound.stencilReference = renderStates[57] & 0xFF
            encoder.setStencilReferenceValue(bound.stencilReference)
        }
        if bound.cull != renderStates[22] {
            bound.cull = renderStates[22]
            switch renderStates[22] {
            case 1: encoder.setCullMode(.none)
            case 2: encoder.setCullMode(.front)
            default: encoder.setCullMode(.back)
            }
        }
        if bound.fill != renderStates[8] {
            bound.fill = renderStates[8]
            encoder.setTriangleFillMode(renderStates[8] == 2 ? .lines : .fill)
        }
        if bound.depthBias != renderStates[195] || bound.slopeScale != renderStates[175] {
            (bound.depthBias, bound.slopeScale) = (renderStates[195], renderStates[175])
            encoder.setDepthBias(Float(bitPattern: renderStates[195]) * 16_777_216, slopeScale: Float(bitPattern: renderStates[175]), clamp: 0)
        }
        let b = renderStates[193]
        if blend.enabled, bound.blendColor != b {
            bound.blendColor = b
            encoder.setBlendColor(red: Float((b >> 16) & 0xFF) / 255, green: Float((b >> 8) & 0xFF) / 255,
                                  blue: Float(b & 0xFF) / 255, alpha: Float(b >> 24) / 255)
        }
        let vx = min(Int(viewport.x), encoderSize.width - 1), vy = min(Int(viewport.y), encoderSize.height - 1)
        let vw = max(min(Int(viewport.width), encoderSize.width - vx), 1), vh = max(min(Int(viewport.height), encoderSize.height - vy), 1)
        let wantedViewport = Bound.Viewport(x: vx, y: vy, width: vw, height: vh, minZ: viewport.minZ, maxZ: viewport.maxZ)
        if bound.viewport != wantedViewport {
            bound.viewport = wantedViewport
            encoder.setViewport(MTLViewport(originX: Double(vx), originY: Double(vy), width: Double(vw), height: Double(vh),
                                            znear: Double(viewport.minZ), zfar: Double(viewport.maxZ)))
        }
        var sx = 0, sy = 0, sw = encoderSize.width, sh = encoderSize.height
        if renderStates[174] != 0 {
            sx = max(0, min(scissor.left, encoderSize.width)); sy = max(0, min(scissor.top, encoderSize.height))
            sw = max(0, min(scissor.right, encoderSize.width) - sx); sh = max(0, min(scissor.bottom, encoderSize.height) - sy)
            if sw == 0 || sh == 0 { return }
        }
        let wantedScissor = Bound.Scissor(x: sx, y: sy, width: sw, height: sh)
        if bound.scissor != wantedScissor {
            bound.scissor = wantedScissor
            encoder.setScissorRect(MTLScissorRect(x: sx, y: sy, width: sw, height: sh))
        }

        // Textures and samplers of the pixel shader.
        for (register, type) in ps.base.samplers {
            let texture: MTLTexture
            if register < textures.count, let t = textures[register] {
                t.generateMipmapsIfNeeded()
                t.lastUsedFrame = MetalContext.frame
                texture = t.sampled
            } else {
                texture = dummyTexture(type)
            }
            let slot = min(register, 15)
            if bound.textures[slot] != ObjectIdentifier(texture) {
                bound.textures[slot] = ObjectIdentifier(texture)
                encoder.setFragmentTexture(texture, index: register)
            }
            let s = samplerStates[slot]
            let samplerKey = D3DPipelineCache.SamplerKey(addressU: s[1], addressV: s[2], addressW: s[3], magFilter: s[5],
                                                         minFilter: s[6], mipFilter: s[7], maxAnisotropy: s[10],
                                                         maxMipLevel: s[9], border: s[4])
            if let sampler = D3DPipelineCache.sampler(samplerKey), bound.samplers[slot] != ObjectIdentifier(sampler) {
                bound.samplers[slot] = ObjectIdentifier(sampler)
                encoder.setFragmentSamplerState(sampler, index: register)
            }
        }

        // Constants.
        if vs.base.floatConstantCount > 0 {
            vsFloat.withUnsafeBytes { send(0, $0.baseAddress!, 16 * vs.base.floatConstantCount, vertex: true, index: 16, encoder) }
        }
        if vs.base.intConstantCount > 0 {
            vsInt.withUnsafeBytes { send(1, $0.baseAddress!, 16 * vs.base.intConstantCount, vertex: true, index: 17, encoder) }
        }
        if vs.base.boolConstantCount > 0 {
            vsBool.withUnsafeBytes { send(2, $0.baseAddress!, 4 * vs.base.boolConstantCount, vertex: true, index: 18, encoder) }
        }
        var fix = SIMD4<Float>(-1 / Float(vw), 1 / Float(vh), 0, 0)
        send(3, &fix, 16, vertex: true, index: 19, encoder)
        if ps.base.floatConstantCount > 0 {
            psFloat.withUnsafeBytes { send(4, $0.baseAddress!, 16 * ps.base.floatConstantCount, vertex: false, index: 0, encoder) }
        }
        if ps.base.intConstantCount > 0 {
            psInt.withUnsafeBytes { send(5, $0.baseAddress!, 16 * ps.base.intConstantCount, vertex: false, index: 1, encoder) }
        }
        if ps.base.boolConstantCount > 0 {
            psBool.withUnsafeBytes { send(6, $0.baseAddress!, 4 * ps.base.boolConstantCount, vertex: false, index: 2, encoder) }
        }
        if key.alphaTest {
            var test = SIMD4<Float>(Float(renderStates[25]), Float(renderStates[24] & 0xFF) / 255, 0, 0)
            send(7, &test, 16, vertex: false, index: 3, encoder)
        }

        // Vertex data.
        let vertexCount = D3D9Device.vertexCount(primitive, primitiveCount)
        for stream in Set(attributes.map(\.buffer)) {
            if let user = userVertices, stream == 0 {
                let bytes = user.count * user.stride
                guard let (buffer, offset) = ring.allocate(bytes) else { return }
                memcpy(buffer.contents() + offset, Guest.pointer(user.address), bytes)
                bindVertexBuffer(buffer, offset: offset, index: 0, encoder)
            } else if let source = streams[stream].buffer {
                source.lastUsedFrame = MetalContext.frame
                bindVertexBuffer(source.metal, offset: streams[stream].offset, index: stream, encoder)
            } else {
                LogOnce.log("missing-stream-\(stream)", "Direct3D: a draw reads stream \(stream), which has no buffer")
                return
            }
        }

        guard let type = D3D9Device.primitiveType(primitive) else {
            // Triangle fan: Metal has none, draw it as an indexed list.
            drawFan(encoder, primitiveCount: primitiveCount, indices: indices, baseVertex: baseVertex, startVertex: startVertex)
            return
        }
        draws += 1
        switch indices {
        case .none:
            encoder.drawPrimitives(type: type, vertexStart: startVertex, vertexCount: vertexCount)
        case .buffer(let buffer, let startIndex):
            let size = buffer.format == D3DFormat.index32 ? 4 : 2
            buffer.lastUsedFrame = MetalContext.frame
            let offset = startIndex * size
            if offset % 4 == 0 {
                encoder.drawIndexedPrimitives(type: type, indexCount: vertexCount, indexType: size == 4 ? .uint32 : .uint16,
                                              indexBuffer: buffer.metal, indexBufferOffset: offset, instanceCount: 1,
                                              baseVertex: baseVertex, baseInstance: 0)
            } else {
                // Metal wants index offsets aligned to 4 bytes: copy the indices.
                guard let (ringBuffer, ringOffset) = ring.allocate(vertexCount * size) else { return }
                memcpy(ringBuffer.contents() + ringOffset, buffer.metal.contents() + offset, vertexCount * size)
                encoder.drawIndexedPrimitives(type: type, indexCount: vertexCount, indexType: size == 4 ? .uint32 : .uint16,
                                              indexBuffer: ringBuffer, indexBufferOffset: ringOffset, instanceCount: 1,
                                              baseVertex: baseVertex, baseInstance: 0)
            }
        case .guest(let address, let format):
            let size = format == D3DFormat.index32 ? 4 : 2
            guard let (ringBuffer, ringOffset) = ring.allocate(vertexCount * size) else { return }
            memcpy(ringBuffer.contents() + ringOffset, Guest.pointer(address), vertexCount * size)
            encoder.drawIndexedPrimitives(type: type, indexCount: vertexCount, indexType: size == 4 ? .uint32 : .uint16,
                                          indexBuffer: ringBuffer, indexBufferOffset: ringOffset)
        }
    }

    /// setVertexBytes / setFragmentBytes, skipped when the slot already holds these bytes.
    private func send(_ slot: Int, _ bytes: UnsafeRawPointer, _ length: Int, vertex: Bool, index: Int,
                      _ encoder: MTLRenderCommandEncoder) {
        let same = sentLength[slot] >= length && sentBytes[slot].withUnsafeBytes { memcmp($0.baseAddress!, bytes, length) == 0 }
        if same { return }
        sentBytes[slot].withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, bytes, min(length, 4096)) }
        sentLength[slot] = length
        if vertex { encoder.setVertexBytes(bytes, length: length, index: index) } else { encoder.setFragmentBytes(bytes, length: length, index: index) }
    }

    /// setVertexBuffer, or only its offset when the slot already holds that buffer.
    private func bindVertexBuffer(_ buffer: MTLBuffer, offset: Int, index: Int, _ encoder: MTLRenderCommandEncoder) {
        if bound.vertexBuffers[index] == ObjectIdentifier(buffer) {
            if bound.vertexOffsets[index] != offset { encoder.setVertexBufferOffset(offset, index: index) }
        } else {
            encoder.setVertexBuffer(buffer, offset: offset, index: index)
            bound.vertexBuffers[index] = ObjectIdentifier(buffer)
        }
        bound.vertexOffsets[index] = offset
    }

    private func drawFan(_ encoder: MTLRenderCommandEncoder, primitiveCount: Int, indices: IndexSource, baseVertex: Int, startVertex: Int) {
        func index(_ i: Int) -> UInt32 {
            switch indices {
            case .none: return UInt32(startVertex + i)
            case .buffer(let b, let start):
                let p = b.metal.contents()
                return b.format == D3DFormat.index32 ? p.load(fromByteOffset: 4 * (start + i), as: UInt32.self)
                    : UInt32(p.load(fromByteOffset: 2 * (start + i), as: UInt16.self))
            case .guest(let address, let format):
                return format == D3DFormat.index32 ? Guest.r32(address + UInt32(4 * i)) : UInt32(Guest.r16(address + UInt32(2 * i)))
            }
        }
        let count = 3 * primitiveCount
        guard let (buffer, offset) = ring.allocate(4 * count) else { return }
        let out = (buffer.contents() + offset).assumingMemoryBound(to: UInt32.self)
        for p in 0 ..< primitiveCount {
            out[3 * p] = index(0)
            out[3 * p + 1] = index(p + 1)
            out[3 * p + 2] = index(p + 2)
        }
        draws += 1
        if case .none = indices {
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: count, indexType: .uint32, indexBuffer: buffer, indexBufferOffset: offset)
        } else {
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: count, indexType: .uint32, indexBuffer: buffer,
                                          indexBufferOffset: offset, instanceCount: 1, baseVertex: baseVertex, baseInstance: 0)
        }
    }

    static func vertexCount(_ primitive: UInt32, _ count: Int) -> Int {
        switch primitive {
        case 1: return count
        case 2: return 2 * count
        case 3: return count + 1
        case 4: return 3 * count
        case 5, 6: return count + 2
        default: return 0
        }
    }

    static func primitiveType(_ primitive: UInt32) -> MTLPrimitiveType? {
        switch primitive {
        case 1: return .point
        case 2: return .line
        case 3: return .lineStrip
        case 5: return .triangleStrip
        case 6: return nil
        default: return .triangle
        }
    }

    private func fvfDeclaration() -> D3DVertexDeclaration? {
        guard fvf != 0 else { return nil }
        if let d = fvfDeclarations[fvf] { return d }
        let d = D3DVertexDeclaration(fvf: fvf)
        fvfDeclarations[fvf] = d
        return d
    }

    private func dummyTexture(_ type: Int) -> MTLTexture {
        let textureType: MTLTextureType = type == 3 ? .typeCube : type == 4 ? .type3D : .type2D
        if let t = dummyTextures[textureType] { return t }
        let d = MTLTextureDescriptor()
        d.textureType = textureType
        d.pixelFormat = .rgba8Unorm
        d.width = 1
        d.height = 1
        d.storageMode = .shared
        let texture = MetalContext.device.makeTexture(descriptor: d)!
        var black: [UInt8] = [0, 0, 0, 255]
        for slice in 0 ..< (textureType == .typeCube ? 6 : 1) {
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: slice, withBytes: &black,
                            bytesPerRow: 4, bytesPerImage: 4)
        }
        dummyTextures[textureType] = texture
        return texture
    }

    // MARK: Present

    func present(_ chain: D3DSwapChain) {
        materializeClear(chain.backBuffer)
        // D3DSWAPEFFECT_DISCARD (1): the back buffer's contents are undefined after Present.
        let discards = chain.presentParameters.count > 6 && chain.presentParameters[6] == 1
        LogOnce.log("swap-effect-\(chain.presentParameters.count > 6 ? chain.presentParameters[6] : 0)",
                    "Direct3D: presenting a swap chain with SwapEffect \(chain.presentParameters.count > 6 ? chain.presentParameters[6] : 0)")
        endEncoder(presenting: (chain.backBuffer, discards))
        frames += 1
        ScriptedInput.frame(frames)
        let presentTime = Date()
        let frameTime = presentTime.timeIntervalSince(lastPresent)
        worstFrame = max(worstFrame, frameTime)
        lastPresent = presentTime
        // A long frame says what it spent compiling, so a stall can be told from the game's loading.
        let compiling = ShaderLibraryCache.foregroundSeconds + D3DPipelineCache.pipelineSeconds
        if frameTime > 0.05, frames > 1 {
            coi_log_text(String(format: "Present: long frame %llu: %.0f ms, %.0f ms of it compiling shaders and pipelines, %d draws",
                                frames, frameTime * 1000, (compiling - compiledBefore) * 1000, draws))
        }
        compiledBefore = compiling
        rateFrames += 1
        let elapsed = Date().timeIntervalSince(rateStart)
        if elapsed >= 0.5 {
            D3D9Device.frameRateHandler?(Double(rateFrames) / elapsed)
            rateFrames = 0
            rateStart = Date()
        }
        if frames == 1 || frames % 600 == 0 {
            let now = Date()
            let rate = frames > 1 ? Double(frames - lastLoggedFrame) / now.timeIntervalSince(lastLogTime) : 0
            let window = D3D9Device.layer.map { "window \(Int($0.drawableSize.width))×\(Int($0.drawableSize.height)), \(presentedDrawables) drawables" } ?? "headless"
            coi_log_text(String(format: "Present: frame %llu, %.1f fps, worst frame %.1f ms, %d draws, %@, shaders: %d in background, %d on the game thread in %d ms, pipelines: %d warmed, %d on the game thread in %d ms (%d new in the manifest)",
                                frames, rate, worstFrame * 1000, draws, window, ShaderLibraryCache.backgroundCount,
                                ShaderLibraryCache.foregroundCount, Int(ShaderLibraryCache.foregroundSeconds * 1000),
                                D3DPipelineCache.warmedCount, D3DPipelineCache.pipelineCount,
                                Int(D3DPipelineCache.pipelineSeconds * 1000), PipelineWarmer.recordedCount))
            worstFrame = 0
            lastLoggedFrame = frames
            lastLogTime = now
            GuestAudioUnit.logLevels()
        }
        draws = 0
        guard let commands else { return }
        // A multisampled back buffer (the game's AntiAlias option) shows its resolved samples, written
        // as its last pass ended.
        let back = chain.backBuffer.texture.flatMap { $0.samples > 1 ? $0.resolved : $0.metal }
        if let back, back.width != presentedSize.width || back.height != presentedSize.height {
            presentedSize = (back.width, back.height)
            coi_log_text("Present: the back buffer is now \(back.width)×\(back.height)")
            D3D9Device.backBufferSizeHandler?(back.width, back.height)
        }
        if let layer = D3D9Device.layer, let back, let drawable = layer.nextDrawable() {
            drawPresent(back, into: drawable.texture, commands: commands)
            // Each frame stays on screen for at least one 60 Hz refresh. The game's own limiter
            // (17 ms target, sleep rounded down) makes about 61.4 frames a second, and macOS dropped
            // the surplus: a skipped frame every ~0.7 s. Held this way, the drawable queue fills
            // and paces the game loop to exactly 60.
            commands.present(drawable, afterMinimumDuration: 1.0 / 60.0)
            presentedDrawables += 1
        }
        let frame = MetalContext.frame
        var snapshot: MTLBuffer?
        if D3D9Device.snapshotFrames.contains(frames), let back {
            // What the player sees: the back buffer through the same present pass (gamma included).
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: back.width, height: back.height, mipmapped: false)
            d.storageMode = .private
            d.usage = [.renderTarget, .shaderRead]
            if let shown = MetalContext.device.makeTexture(descriptor: d) {
                drawPresent(back, into: shown, commands: commands)
                snapshot = copyForSnapshot(shown, commands: commands)
            }
        }
        let semaphore = inFlight
        commands.addCompletedHandler { _ in
            MetalContext.complete(frame)
            semaphore.signal()
        }
        commands.commit()
        if let snapshot, let back {
            commands.waitUntilCompleted()
            writeSnapshot(snapshot, width: back.width, height: back.height, format: .bgra8Unorm)
        }
        MetalContext.frame += 1
        beginFrame()
    }

    private func drawPresent(_ source: MTLTexture, into target: MTLTexture, commands: MTLCommandBuffer) {
        if presentPipeline == nil {
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct V { float4 position [[position]]; float2 uv; };
            vertex V present_vs(uint id [[vertex_id]]) {
                float2 p = float2((id << 1) & 2, id & 2);
                V v; v.position = float4(p * float2(2, -2) + float2(-1, 1), 0, 1); v.uv = p; return v;
            }
            // The picture, then each channel through the game's gamma ramp (256 entries).
            fragment float4 present_ps(V v [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> ramp [[texture(1)]]) {
                constexpr sampler s(filter::linear, address::clamp_to_edge);
                float3 c = saturate(t.sample(s, v.uv).rgb) * (255.0 / 256.0) + 0.5 / 256.0;
                return float4(ramp.sample(s, float2(c.r, 0.5)).r, ramp.sample(s, float2(c.g, 0.5)).g, ramp.sample(s, float2(c.b, 0.5)).b, 1);
            }
            """
            do {
                let library = try MetalContext.device.makeLibrary(source: source, options: nil)
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = library.makeFunction(name: "present_vs")
                d.fragmentFunction = library.makeFunction(name: "present_ps")
                d.colorAttachments[0].pixelFormat = target.pixelFormat
                presentPipeline = try MetalContext.device.makeRenderPipelineState(descriptor: d)
            } catch {
                LogOnce.log("present-pipeline", "Direct3D: present pipeline failed: \(error)")
                return
            }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass), let presentPipeline else { return }
        // Fit the back buffer into the drawable, keeping its aspect ratio.
        let scale = min(Double(target.width) / Double(source.width), Double(target.height) / Double(source.height))
        let w = Double(source.width) * scale, h = Double(source.height) * scale
        e.setViewport(MTLViewport(originX: (Double(target.width) - w) / 2, originY: (Double(target.height) - h) / 2,
                                  width: w, height: h, znear: 0, zfar: 1))
        e.setRenderPipelineState(presentPipeline)
        e.setFragmentTexture(source, index: 0)
        e.setFragmentTexture(currentGammaTexture(), index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    private func copyForSnapshot(_ texture: MTLTexture, commands: MTLCommandBuffer) -> MTLBuffer? {
        let bytesPerRow = texture.width * 4
        guard texture.pixelFormat == .bgra8Unorm || texture.pixelFormat == .rgba8Unorm,
              let buffer = MetalContext.device.makeBuffer(length: bytesPerRow * texture.height, options: .storageModeShared),
              let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * texture.height)
        blit.endEncoding()
        return buffer
    }

    private func writeSnapshot(_ buffer: MTLBuffer, width: Int, height: Int, format: MTLPixelFormat) {
        let path = "\(D3D9Device.snapshotPrefix)\(frames).png"
        let info = format == .bgra8Unorm ? CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.contents(), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: info),
              let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { coi_log_text("Direct3D: snapshot of frame \(frames) written to \(path)") }
    }
}

/// Per-frame upload memory: 4 MiB chunks, reused once the frame that filled them has completed.
struct UploadRing {
    private struct Chunk { let buffer: MTLBuffer; var used: Int; var frame: UInt64 }
    private var chunks: [Chunk] = []
    private var current = -1
    private static let chunkSize = 4 << 20

    mutating func recycle() {
        current = -1
    }

    mutating func allocate(_ bytes: Int) -> (MTLBuffer, Int)? {
        let size = (bytes + 255) & ~255
        if current >= 0, chunks[current].used + size <= chunks[current].buffer.length {
            let offset = chunks[current].used
            chunks[current].used += size
            return (chunks[current].buffer, offset)
        }
        // Find a free chunk (its frame has completed) big enough, else make one.
        if let i = chunks.indices.first(where: { $0 != current && !MetalContext.inFlight(chunks[$0].frame) && chunks[$0].buffer.length >= size }) {
            current = i
        } else {
            guard let buffer = MetalContext.device.makeBuffer(length: max(UploadRing.chunkSize, size), options: .storageModeShared) else { return nil }
            chunks.append(Chunk(buffer: buffer, used: 0, frame: 0))
            current = chunks.count - 1
        }
        chunks[current].used = size
        chunks[current].frame = MetalContext.frame
        return (chunks[current].buffer, 0)
    }
}
