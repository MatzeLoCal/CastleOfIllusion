import Foundation
import Metal

/// A vertex or pixel shader: its D3D9 bytecode, decoded, and its Metal translations per variant.
/// Compiling goes through `ShaderLibraryCache`, which effects fill in the background ahead of use.
final class D3DShaderObject: D3DObject {
    let bytes: [UInt8]
    let shader: D3D9Shader
    /// The translation with default options: inputs, varyings, samplers, constant counts.
    let base: MSLShaderTranslator.Result
    let id: Int
    /// FNV-1a of the bytecode: the same shader has the same hash in every run (pipeline manifest).
    let contentHash: UInt64
    /// One number per distinct bytecode, shared by every object that holds it. Effects often carry
    /// identical shaders, each in its own object; pipelines are keyed by this, so they are shared
    /// (keying by object id made warmed pipelines miss: 18 of 67 in a level).
    let contentID: Int
    nonisolated(unsafe) private static var contentIDs: [UInt64: Int] = [:]
    /// For a shader that belongs to an effect: what the effect uploads before each draw.
    var uploadPlan: D3DXUploadPlan?
    private var variants: [MSLShaderTranslator.Options: (MTLFunction, MSLShaderTranslator.Result)] = [:]
    nonisolated(unsafe) private static var nextID = 1

    init(bytes: [UInt8], kind: D3DKind) throws {
        self.bytes = bytes
        shader = try D3D9Shader(bytes: bytes)
        let expected: D3D9Shader.Kind = kind == .vertexShader ? .vertex : .pixel
        guard shader.kind == expected else { throw FormatError("a \(shader.kind) shader given as \(kind)") }
        base = try MSLShaderTranslator.translate(shader, name: kind == .vertexShader ? "vs_main" : "ps_main")
        id = D3DShaderObject.nextID
        D3DShaderObject.nextID += 1
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in bytes { hash = (hash ^ UInt64(b)) &* 0x100_0000_01B3 }
        contentHash = hash
        if let existing = D3DShaderObject.contentIDs[hash] {
            contentID = existing
        } else {
            contentID = D3DShaderObject.contentIDs.count + 1
            D3DShaderObject.contentIDs[hash] = contentID
        }
        super.init(kind: kind)
        PipelineWarmer.shaderCreated(self)
    }

    /// A variant's function for a background job: translates and compiles without touching the
    /// game thread's variant table.
    func backgroundFunction(_ options: MSLShaderTranslator.Options) -> (MTLFunction, MSLShaderTranslator.Result)? {
        guard let result = try? MSLShaderTranslator.translate(shader, name: base.entryPoint, options: options),
              let function = ShaderLibraryCache.function(source: result.source, entryPoint: result.entryPoint, background: true)
        else { return nil }
        return (function, result)
    }

    func function(_ options: MSLShaderTranslator.Options) -> (MTLFunction, MSLShaderTranslator.Result)? {
        if let cached = variants[options] { return cached }
        do {
            let result = try MSLShaderTranslator.translate(shader, name: base.entryPoint, options: options)
            guard let function = ShaderLibraryCache.function(source: result.source, entryPoint: result.entryPoint) else {
                throw FormatError("Metal did not compile it")
            }
            variants[options] = (function, result)
            return (function, result)
        } catch {
            LogOnce.log("shader-\(id)-\(options.hashValue)", "Direct3D: shader \(id) (\(kind)) does not translate: \(error)")
            return nil
        }
    }
}

extension D3DShaderObject {
    /// Queues this variant for compiling in the background (nothing happens if it is compiled or
    /// queued already).
    func precompile(_ options: MSLShaderTranslator.Options) {
        guard variants[options] == nil,
              let result = try? MSLShaderTranslator.translate(shader, name: base.entryPoint, options: options) else { return }
        ShaderLibraryCache.prefetch(source: result.source, entryPoint: result.entryPoint)
    }
}

/// Compiled Metal functions by their MSL source. Effects queue their shaders here when the game
/// creates them (during the logos), so a level does not stop to compile on its first frame: a cold
/// first entry into level 1 used to freeze one frame for about a second, 875 ms of it compiling.
/// A draw that needs a shader still waiting in the queue compiles it itself instead of waiting.
enum ShaderLibraryCache {
    private final class Entry {
        enum State { case queued, compiling, done }
        var state = State.queued
        var function: MTLFunction?
        let finished = DispatchGroup()
        init() { finished.enter() }
    }

    nonisolated(unsafe) private static var entries: [String: Entry] = [:]
    private static let lock = NSLock()
    /// A level creates its effects while it loads, about a second before its first frame. One
    /// compile at a time left 8 of 48 shaders for the game thread; four at utility QoS (efficiency
    /// cores) left the first frame waiting 315 ms for warming. Six at user-initiated QoS keep up.
    private static let queue = DispatchQueue(label: "castleofillusion.shader-precompile", qos: .userInitiated, attributes: .concurrent)
    private static let slots = DispatchSemaphore(value: 6)

    /// Compiles done on the game thread (each one is a stall) and in the background.
    nonisolated(unsafe) static var foregroundCount = 0
    nonisolated(unsafe) static var foregroundSeconds = 0.0
    nonisolated(unsafe) static var backgroundCount = 0

    static let compileOptions: MTLCompileOptions = {
        let options = MTLCompileOptions()
        options.mathMode = .safe
        options.languageVersion = .version3_2
        return options
    }()

    private static func compile(_ source: String, _ entryPoint: String) -> MTLFunction? {
        do {
            return try MetalContext.device.makeLibrary(source: source, options: compileOptions).makeFunction(name: entryPoint)
        } catch {
            LogOnce.log("compile-\(entryPoint)-\(source.hashValue)", "Direct3D: Metal could not compile a shader: \(error)")
            return nil
        }
    }

    static func prefetch(source: String, entryPoint: String) {
        lock.lock()
        guard entries[source] == nil else { lock.unlock(); return }
        let entry = Entry()
        entries[source] = entry
        lock.unlock()
        queue.async {
            slots.wait()
            defer { slots.signal() }
            lock.lock()
            guard entry.state == .queued else { lock.unlock(); return }   // the game thread took it
            entry.state = .compiling
            lock.unlock()
            entry.function = compile(source, entryPoint)
            lock.lock()
            entry.state = .done
            backgroundCount += 1
            lock.unlock()
            entry.finished.leave()
        }
    }

    /// Runs `work` on the precompile queue, sharing its four slots (pipeline warming uses it).
    static func background(_ work: @escaping () -> Void) {
        queue.async {
            slots.wait()
            defer { slots.signal() }
            work()
        }
    }

    static func function(source: String, entryPoint: String, background: Bool = false) -> MTLFunction? {
        lock.lock()
        if let entry = entries[source] {
            switch entry.state {
            case .done:
                lock.unlock()
                return entry.function
            case .compiling:
                lock.unlock()
                entry.finished.wait()
                return entry.function
            case .queued:
                entry.state = .compiling      // take it from the queue: compiling now beats waiting
                lock.unlock()
                return compileHere(entry, source, entryPoint, background: background)
            }
        }
        let entry = Entry()
        entry.state = .compiling
        entries[source] = entry
        lock.unlock()
        return compileHere(entry, source, entryPoint, background: background)
    }

    private static func compileHere(_ entry: Entry, _ source: String, _ entryPoint: String, background: Bool) -> MTLFunction? {
        let started = Date()
        entry.function = compile(source, entryPoint)
        lock.lock()
        entry.state = .done
        if background {
            backgroundCount += 1
        } else {
            foregroundCount += 1
            foregroundSeconds += Date().timeIntervalSince(started)
        }
        lock.unlock()
        entry.finished.leave()
        return entry.function
    }
}

/// Everything a Metal render pipeline bakes in that D3D9 sets as state.
struct PipelineKey: Hashable {
    struct Attribute: Hashable {
        var register: Int
        var format: UInt
        var offset: Int
        var buffer: Int
    }

    struct Blend: Hashable {
        var enabled = false
        var sourceRGB: UInt32 = 2, destinationRGB: UInt32 = 1, operationRGB: UInt32 = 1
        var sourceAlpha: UInt32 = 2, destinationAlpha: UInt32 = 1, operationAlpha: UInt32 = 1
        var writeMask: UInt32 = 0xF
    }

    var vertexShader: Int
    var pixelShader: Int
    var attributes: [Attribute]
    var vertexOptions: MSLShaderTranslator.Options
    /// (buffer index, stride) for every stream an attribute reads.
    var strides: [Int: Int]
    var colorFormats: [UInt]
    var depthFormat: UInt
    var stencilFormat: UInt
    var blend: Blend
    var alphaTest: Bool
    /// Samples per pixel of the pass (more than 1 with the game's AntiAlias option).
    var sampleCount = 1
}

enum D3DPipelineCache {
    /// Pipelines by key. The game thread and background warming both fill it, under `lock`; a key
    /// being built in the background is waited for rather than built twice.
    nonisolated(unsafe) private static var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]
    nonisolated(unsafe) private static var building: [PipelineKey: DispatchGroup] = [:]
    private static let lock = NSLock()
    nonisolated(unsafe) static var warmedCount = 0
    nonisolated(unsafe) private static var depthStates: [DepthKey: MTLDepthStencilState] = [:]
    nonisolated(unsafe) private static var samplers: [SamplerKey: MTLSamplerState] = [:]
    nonisolated(unsafe) static var pipelineSeconds = 0.0
    nonisolated(unsafe) static var pipelineCount = 0

    /// The game thread's lookup before a draw: cached, or built in the background (wait), or built
    /// here, in which case its key goes into the manifest for later runs.
    static func pipeline(_ key: PipelineKey, vertex: D3DShaderObject, pixel: D3DShaderObject) -> MTLRenderPipelineState? {
        lock.lock()
        if let cached = pipelines[key] { lock.unlock(); return cached }
        if let group = building[key] {
            lock.unlock()
            group.wait()
            lock.lock()
            defer { lock.unlock() }
            return pipelines[key]
        }
        lock.unlock()
        guard let (vs, vsResult) = vertex.function(key.vertexOptions) else { return nil }
        var psOptions = MSLShaderTranslator.Options()
        psOptions.availableVaryings = vsResult.varyings
        psOptions.alphaTest = key.alphaTest
        guard let (ps, _) = pixel.function(psOptions) else { return nil }
        do {
            let started = Date()
            let state = try MetalContext.device.makeRenderPipelineState(descriptor: descriptor(key, vs, ps))
            pipelineSeconds += Date().timeIntervalSince(started)
            pipelineCount += 1
            lock.lock()
            pipelines[key] = state
            lock.unlock()
            PipelineWarmer.record(key, vertex: vertex, pixel: pixel)
            return state
        } catch {
            LogOnce.log("pipeline-\(key.hashValue)", "Direct3D: pipeline for shaders \(key.vertexShader)/\(key.pixelShader) failed: \(error)")
            return nil
        }
    }

    /// Builds a pipeline on the background queue (pipeline warming), unless it exists or is being built.
    static func warm(_ key: PipelineKey, vertex: D3DShaderObject, pixel: D3DShaderObject) {
        lock.lock()
        guard pipelines[key] == nil, building[key] == nil else { lock.unlock(); return }
        let group = DispatchGroup()
        group.enter()
        building[key] = group
        lock.unlock()
        ShaderLibraryCache.background {
            var state: MTLRenderPipelineState?
            if let (vs, vsResult) = vertex.backgroundFunction(key.vertexOptions) {
                var psOptions = MSLShaderTranslator.Options()
                psOptions.availableVaryings = vsResult.varyings
                psOptions.alphaTest = key.alphaTest
                if let (ps, _) = pixel.backgroundFunction(psOptions) {
                    state = try? MetalContext.device.makeRenderPipelineState(descriptor: descriptor(key, vs, ps))
                }
            }
            if state == nil { LogOnce.log("warm-failed-\(key.hashValue)", "Direct3D: warming pipeline \(key.vertexShader)/\(key.pixelShader) failed") }
            lock.lock()
            if let state { pipelines[key] = state; warmedCount += 1 }
            building[key] = nil
            lock.unlock()
            group.leave()
        }
    }

    private static func descriptor(_ key: PipelineKey, _ vs: MTLFunction, _ ps: MTLFunction) -> MTLRenderPipelineDescriptor {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vs
        descriptor.fragmentFunction = ps
        let vertexDescriptor = MTLVertexDescriptor()
        for a in key.attributes {
            vertexDescriptor.attributes[a.register].format = MTLVertexFormat(rawValue: a.format) ?? .float4
            vertexDescriptor.attributes[a.register].offset = a.offset
            vertexDescriptor.attributes[a.register].bufferIndex = a.buffer
        }
        for (buffer, stride) in key.strides {
            if stride == 0 {
                vertexDescriptor.layouts[buffer].stepFunction = .constant
                vertexDescriptor.layouts[buffer].stepRate = 0
                vertexDescriptor.layouts[buffer].stride = 16
            } else {
                vertexDescriptor.layouts[buffer].stride = stride
            }
        }
        descriptor.vertexDescriptor = vertexDescriptor
        for (i, raw) in key.colorFormats.enumerated() {
            guard let format = MTLPixelFormat(rawValue: raw), format != .invalid else { continue }
            let attachment = descriptor.colorAttachments[i]!
            attachment.pixelFormat = format
            var mask: MTLColorWriteMask = []
            if key.blend.writeMask & 1 != 0 { mask.insert(.red) }
            if key.blend.writeMask & 2 != 0 { mask.insert(.green) }
            if key.blend.writeMask & 4 != 0 { mask.insert(.blue) }
            if key.blend.writeMask & 8 != 0 { mask.insert(.alpha) }
            attachment.writeMask = mask
            if key.blend.enabled {
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = blendFactor(key.blend.sourceRGB)
                attachment.destinationRGBBlendFactor = blendFactor(key.blend.destinationRGB)
                attachment.rgbBlendOperation = blendOperation(key.blend.operationRGB)
                attachment.sourceAlphaBlendFactor = blendFactor(key.blend.sourceAlpha)
                attachment.destinationAlphaBlendFactor = blendFactor(key.blend.destinationAlpha)
                attachment.alphaBlendOperation = blendOperation(key.blend.operationAlpha)
            }
        }
        descriptor.depthAttachmentPixelFormat = MTLPixelFormat(rawValue: key.depthFormat) ?? .invalid
        descriptor.stencilAttachmentPixelFormat = MTLPixelFormat(rawValue: key.stencilFormat) ?? .invalid
        descriptor.rasterSampleCount = key.sampleCount
        return descriptor
    }

    static func blendFactor(_ d3d: UInt32) -> MTLBlendFactor {
        switch d3d {
        case 1: return .zero
        case 2: return .one
        case 3: return .sourceColor
        case 4: return .oneMinusSourceColor
        case 5, 12: return .sourceAlpha
        case 6, 13: return .oneMinusSourceAlpha
        case 7: return .destinationAlpha
        case 8: return .oneMinusDestinationAlpha
        case 9: return .destinationColor
        case 10: return .oneMinusDestinationColor
        case 11: return .sourceAlphaSaturated
        case 14: return .blendColor
        case 15: return .oneMinusBlendColor
        default: return .one
        }
    }

    static func blendOperation(_ d3d: UInt32) -> MTLBlendOperation {
        switch d3d {
        case 2: return .subtract
        case 3: return .reverseSubtract
        case 4: return .min
        case 5: return .max
        default: return .add
        }
    }

    static func compare(_ d3d: UInt32) -> MTLCompareFunction {
        switch d3d {
        case 1: return .never
        case 2: return .less
        case 3: return .equal
        case 4: return .lessEqual
        case 5: return .greater
        case 6: return .notEqual
        case 7: return .greaterEqual
        default: return .always
        }
    }

    // MARK: Depth and stencil

    struct DepthKey: Hashable {
        var depthEnabled: Bool
        var depthWrite: Bool
        var depthFunction: UInt32
        var stencilEnabled: Bool
        var front: [UInt32]   // fail, depth fail, pass, function
        var back: [UInt32]
        var readMask: UInt32
        var writeMask: UInt32
    }

    static func depthState(_ key: DepthKey) -> MTLDepthStencilState? {
        if let cached = depthStates[key] { return cached }
        let d = MTLDepthStencilDescriptor()
        if key.depthEnabled {
            d.depthCompareFunction = compare(key.depthFunction)
            d.isDepthWriteEnabled = key.depthWrite
        } else {
            d.depthCompareFunction = .always
            d.isDepthWriteEnabled = false
        }
        if key.stencilEnabled {
            func stencil(_ s: [UInt32]) -> MTLStencilDescriptor {
                let descriptor = MTLStencilDescriptor()
                descriptor.stencilFailureOperation = stencilOperation(s[0])
                descriptor.depthFailureOperation = stencilOperation(s[1])
                descriptor.depthStencilPassOperation = stencilOperation(s[2])
                descriptor.stencilCompareFunction = compare(s[3])
                descriptor.readMask = key.readMask & 0xFF
                descriptor.writeMask = key.writeMask & 0xFF
                return descriptor
            }
            d.frontFaceStencil = stencil(key.front)
            d.backFaceStencil = stencil(key.back)
        }
        let state = MetalContext.device.makeDepthStencilState(descriptor: d)
        depthStates[key] = state
        return state
    }

    static func stencilOperation(_ d3d: UInt32) -> MTLStencilOperation {
        switch d3d {
        case 2: return .zero
        case 3: return .replace
        case 4: return .incrementClamp
        case 5: return .decrementClamp
        case 6: return .invert
        case 7: return .incrementWrap
        case 8: return .decrementWrap
        default: return .keep
        }
    }

    // MARK: Samplers

    struct SamplerKey: Hashable {
        var addressU: UInt32, addressV: UInt32, addressW: UInt32
        var magFilter: UInt32, minFilter: UInt32, mipFilter: UInt32
        var maxAnisotropy: UInt32
        var maxMipLevel: UInt32
        var border: UInt32
    }

    static func sampler(_ key: SamplerKey) -> MTLSamplerState? {
        if let cached = samplers[key] { return cached }
        let d = MTLSamplerDescriptor()
        func address(_ v: UInt32) -> MTLSamplerAddressMode {
            switch v {
            case 2: return .mirrorRepeat
            case 3: return .clampToEdge
            case 4: return .clampToBorderColor
            case 5: return .mirrorClampToEdge
            default: return .repeat
            }
        }
        d.sAddressMode = address(key.addressU)
        d.tAddressMode = address(key.addressV)
        d.rAddressMode = address(key.addressW)
        d.magFilter = key.magFilter >= 2 ? .linear : .nearest
        d.minFilter = key.minFilter >= 2 ? .linear : .nearest
        switch key.mipFilter {
        case 0: d.mipFilter = .notMipmapped
        case 1: d.mipFilter = .nearest
        default: d.mipFilter = .linear
        }
        if key.minFilter == 3 || key.magFilter == 3 { d.maxAnisotropy = Int(min(max(key.maxAnisotropy, 1), 16)) }
        d.lodMinClamp = Float(key.maxMipLevel)
        let alpha = key.border >> 24, luminance = key.border & 0xFFFFFF
        d.borderColor = alpha < 128 ? .transparentBlack : (luminance > 0x7F7F7F ? .opaqueWhite : .opaqueBlack)
        let state = MetalContext.device.makeSamplerState(descriptor: d)
        samplers[key] = state
        return state
    }

    /// D3DDECLTYPE → Metal vertex format, and what the shader receives.
    static func vertexFormat(_ type: Int) -> (MTLVertexFormat, MSLShaderTranslator.AttributeKind)? {
        switch type {
        case 0: return (.float, .float)
        case 1: return (.float2, .float)
        case 2: return (.float3, .float)
        case 3: return (.float4, .float)
        case 4: return (.uchar4Normalized_bgra, .float)   // D3DCOLOR
        case 5: return (.uchar4, .unsignedInteger)        // UBYTE4
        case 6: return (.short2, .signedInteger)
        case 7: return (.short4, .signedInteger)
        case 8: return (.uchar4Normalized, .float)
        case 9: return (.short2Normalized, .float)
        case 10: return (.short4Normalized, .float)
        case 11: return (.ushort2Normalized, .float)
        case 12: return (.ushort4Normalized, .float)
        case 14: return (.int1010102Normalized, .float)
        case 15: return (.half2, .float)
        case 16: return (.half4, .float)
        default: return nil
        }
    }
}
