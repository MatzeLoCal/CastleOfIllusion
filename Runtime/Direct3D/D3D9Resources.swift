import Foundation
import Metal
import os

/// The Metal device and the frame counters every resource checks before it writes: a resource the
/// GPU may still read (used in a frame that has not completed) is renamed, not overwritten, which
/// is what a D3D9 driver does for a locked resource that is in flight.
enum MetalContext {
    static let device: MTLDevice = {
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
        return device
    }()
    static let queue: MTLCommandQueue = {
        guard let queue = device.makeCommandQueue() else { fatalError("no Metal command queue") }
        return queue
    }()

    /// The frame being recorded (first frame is 1).
    nonisolated(unsafe) static var frame: UInt64 = 1
    private static let completedLock = OSAllocatedUnfairLock(initialState: UInt64(0))
    /// The last frame whose command buffer has completed on the GPU.
    static var completedFrame: UInt64 { completedLock.withLock { $0 } }
    static func complete(_ frame: UInt64) { completedLock.withLock { $0 = max($0, frame) } }

    /// Whether something last used in `frame` may still be read by the GPU.
    static func inFlight(_ lastUsed: UInt64) -> Bool { lastUsed > completedFrame }

    /// Metal samples for a D3DMULTISAMPLE_TYPE: none for 0, the largest count the GPU supports up to
    /// the one asked for (NONMASKABLE, 1, counts as 4).
    static func samples(forMultisampleType type: UInt32) -> Int {
        guard type != 0 else { return 1 }
        let wanted = type == 1 ? 4 : Int(min(type, 16))
        return [8, 4, 2].first { $0 <= wanted && device.supportsTextureSampleCount($0) } ?? 1
    }

    /// Runs GPU work (mipmap generation) at once, ahead of the frame being recorded.
    static func runNow(_ body: (MTLBlitCommandEncoder) -> Void) {
        guard let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return }
        body(blit)
        blit.endEncoding()
        commands.commit()
    }
}

// MARK: - Textures and surfaces

final class D3DTexture: D3DObject {
    enum Shape { case texture2D, cube, volume }

    let shape: Shape
    let width: Int, height: Int, depth: Int, levels: Int
    let format: UInt32, usage: UInt32, pool: UInt32
    /// Metal samples per pixel: more than 1 only for multisampled render targets and depth buffers
    /// (D3D9 never samples those as textures; StretchRect resolves them).
    let samples: Int
    let info: D3DFormatInfo
    private(set) var metal: MTLTexture
    /// The texture as shaders sample it (a swizzled view for render targets that need one).
    private(set) var sampled: MTLTexture
    /// Guest lock memory per face and level, created on first lock and kept: the source of truth
    /// when the texture has to be re-created.
    private var levelMemory: [Int: UInt32] = [:]
    var lastUsedFrame: UInt64 = 0
    /// Levels 1… are made from level 0 on the GPU (D3DX-loaded and AUTOGENMIPMAP textures).
    var generatesMipmaps = false
    var mipmapsDirty = false
    private var surfaces: [Int: D3DSurface] = [:]

    /// For a multisampled texture: its samples resolved, written as every render pass on it ends
    /// (`.storeAndMultisampleResolve`). StretchRect and Present read this, so no extra resolve pass
    /// has to load the samples again.
    private(set) lazy var resolved: MTLTexture? = {
        guard samples > 1 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: metal.pixelFormat, width: width, height: height, mipmapped: false)
        d.storageMode = .private
        d.usage = [.renderTarget, .shaderRead]
        return MetalContext.device.makeTexture(descriptor: d)
    }()

    /// Multisampled: whether the last pass on it kept only the resolved image (its samples are then
    /// undefined), and whether a later pass has needed the samples again, so they are stored.
    var samplesDropped = false
    var keepsSamples = false

    var isRenderTarget: Bool { usage & 1 != 0 }
    var isDepthStencil: Bool { usage & 2 != 0 || info.isDepth }
    var autoGenerateMipmaps: Bool { usage & 0x400 != 0 }

    init?(kind: D3DKind, shape: Shape, width: Int, height: Int, depth: Int, levels: Int, format: UInt32, usage: UInt32, pool: UInt32,
          samples: Int = 1) {
        guard let info = D3DFormat.info(format) else {
            coi_log_text(String(format: "Direct3D: texture format %u (0x%08X) is not supported", format, format))
            return nil
        }
        self.shape = shape
        self.width = max(width, 1)
        self.height = max(height, 1)
        self.depth = max(depth, 1)
        self.format = format
        self.usage = usage
        self.pool = pool
        self.info = info
        let multisampled = samples > 1 && shape == .texture2D && usage & 3 != 0
        self.samples = multisampled ? samples : 1
        let full = D3DTexture.fullChain(width, height, shape == .volume ? depth : 1)
        self.levels = multisampled ? 1 : levels == 0 || usage & 0x400 != 0 ? full : min(levels, full)
        (metal, sampled) = D3DTexture.make(shape: shape, width: self.width, height: self.height, depth: self.depth,
                                           levels: self.levels, info: info, renderTarget: usage & 3 != 0 || info.isDepth,
                                           samples: self.samples)
        super.init(kind: kind)
    }

    static func fullChain(_ w: Int, _ h: Int, _ d: Int) -> Int {
        var n = 1, w = w, h = h, d = d
        while w > 1 || h > 1 || d > 1 { w = max(w / 2, 1); h = max(h / 2, 1); d = max(d / 2, 1); n += 1 }
        return n
    }

    private static func make(shape: Shape, width: Int, height: Int, depth: Int, levels: Int, info: D3DFormatInfo,
                             renderTarget: Bool, samples: Int = 1) -> (MTLTexture, MTLTexture) {
        let d = MTLTextureDescriptor()
        switch shape {
        case .texture2D where samples > 1: d.textureType = .type2DMultisample; d.sampleCount = samples
        case .texture2D: d.textureType = .type2D
        case .cube: d.textureType = .typeCube
        case .volume: d.textureType = .type3D; d.depth = depth
        }
        d.pixelFormat = info.pixelFormat
        d.width = width
        d.height = shape == .cube ? width : height
        d.mipmapLevelCount = levels
        if renderTarget {
            d.storageMode = .private
            d.usage = [.renderTarget, .shaderRead]
            if info.swizzle != nil { d.usage.insert(.pixelFormatView) }
        } else {
            d.storageMode = .shared
            d.usage = [.shaderRead]
            if let swizzle = info.swizzle { d.swizzle = swizzle }
        }
        guard let texture = MetalContext.device.makeTexture(descriptor: d) else {
            fatalError("Metal could not create a \(width)×\(height) \(info.pixelFormat) texture")
        }
        if renderTarget, samples == 1, let swizzle = info.swizzle,
           let view = texture.makeTextureView(pixelFormat: info.pixelFormat, textureType: d.textureType,
                                              levels: 0 ..< levels, slices: 0 ..< (shape == .cube ? 6 : 1), swizzle: swizzle) {
            return (texture, view)
        }
        return (texture, texture)
    }

    func levelWidth(_ level: Int) -> Int { max(width >> level, 1) }
    func levelHeight(_ level: Int) -> Int { max((shape == .cube ? width : height) >> level, 1) }
    func levelDepth(_ level: Int) -> Int { shape == .volume ? max(depth >> level, 1) : 1 }

    /// Guest memory of one level, as the game sees it through LockRect / LockBox.
    func memory(face: Int, level: Int) -> UInt32 {
        let key = face * 32 + level
        if let address = levelMemory[key] { return address }
        let bytes = info.pitch(width: levelWidth(level)) * info.rows(height: levelHeight(level)) * levelDepth(level)
        let address = coi_calloc(1, UInt32(bytes + 64))
        levelMemory[key] = address
        return address
    }

    /// LockRect: (pitch, address of the rectangle's first byte).
    func lock(face: Int, level: Int, rect: UInt32) -> (UInt32, UInt32) {
        let pitch = info.pitch(width: levelWidth(level))
        var address = memory(face: face, level: level)
        if rect != 0 {
            let left = Int(Guest.r32(rect)), top = Int(Guest.r32(rect + 4))
            address += UInt32((top / info.blockSize) * pitch + (left / info.blockSize) * info.bytesPerBlock)
        }
        return (UInt32(pitch), address)
    }

    /// UnlockRect / UnlockBox: sends the level to Metal.
    func unlock(face: Int, level: Int) {
        guard !isRenderTarget, !isDepthStencil else { return }
        if MetalContext.inFlight(lastUsedFrame) {
            // The GPU may still read the old contents: give the texture new storage and refill it.
            (metal, sampled) = D3DTexture.make(shape: shape, width: width, height: height, depth: depth, levels: levels,
                                               info: info, renderTarget: false)
            for key in levelMemory.keys.sorted() where key != face * 32 + level {
                upload(face: key / 32, level: key % 32)
            }
        }
        upload(face: face, level: level)
        if level == 0, generatesMipmaps || autoGenerateMipmaps, levels > 1 { mipmapsDirty = true }
    }

    func upload(face: Int, level: Int) {
        guard level < levels, let address = levelMemory[face * 32 + level] else { return }
        let w = levelWidth(level), h = levelHeight(level), d = levelDepth(level)
        let pitch = info.pitch(width: w), rows = info.rows(height: h)
        let region = MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0), size: MTLSize(width: w, height: h, depth: d))
        let source = Guest.pointer(address)
        if let conversion = info.conversion {
            var converted = [UInt8](repeating: 0, count: 4 * w * h * d)
            converted.withUnsafeMutableBufferPointer { out in
                for row in 0 ..< h * d {
                    D3DFormat.convert(conversion, from: source + row * pitch, to: out.baseAddress! + row * 4 * w, count: w)
                }
                metal.replace(region: region, mipmapLevel: level, slice: face, withBytes: out.baseAddress!,
                              bytesPerRow: 4 * w, bytesPerImage: 4 * w * h)
            }
        } else {
            metal.replace(region: region, mipmapLevel: level, slice: face, withBytes: source,
                          bytesPerRow: pitch, bytesPerImage: shape == .volume ? pitch * rows : 0)
        }
    }

    /// Fills levels 1… from level 0 (D3DX loads a full chain; AUTOGENMIPMAP textures likewise).
    func generateMipmapsIfNeeded() {
        guard mipmapsDirty else { return }
        mipmapsDirty = false
        guard levels > 1, info.blockSize == 1, !info.isDepth else { return }
        let texture = metal
        MetalContext.runNow { $0.generateMipmaps(for: texture) }
    }

    /// The surface for one face and level (cached, so its identity is stable).
    func surface(face: Int, level: Int) -> D3DSurface {
        let key = face * 32 + level
        if let s = surfaces[key] { return s }
        let s = D3DSurface(container: self, face: face, level: level)
        surfaces[key] = s
        return s
    }

    override func destroy() {
        for address in levelMemory.values { coi_free(address) }
        levelMemory = [:]
    }
}

/// A surface: one level of a texture, or a standalone render target, depth buffer or plain
/// offscreen surface (which is a one-level texture underneath).
final class D3DSurface: D3DObject {
    /// For a texture level: the texture. Its references count for the surface too, as in D3D9.
    private(set) weak var container: D3DTexture?
    /// For a standalone surface: its own one-level texture.
    let own: D3DTexture?
    let face: Int, level: Int
    /// A depth buffer created with Discard (or a swap chain's with D3DPRESENTFLAG_DISCARD_DEPTHSTENCIL):
    /// D3D9 leaves its contents undefined after Present, so the last pass of a frame need not store it.
    var discardsAtPresent = false

    init(container: D3DTexture, face: Int, level: Int) {
        self.container = container
        own = nil
        self.face = face
        self.level = level
        super.init(kind: .surface)
    }

    /// `multisample` is the D3DMULTISAMPLE_TYPE of a render target or depth buffer.
    init?(width: Int, height: Int, format: UInt32, usage: UInt32, pool: UInt32, multisample: UInt32 = 0) {
        guard let texture = D3DTexture(kind: .texture, shape: .texture2D, width: width, height: height, depth: 1, levels: 1,
                                       format: format, usage: usage, pool: pool,
                                       samples: MetalContext.samples(forMultisampleType: multisample)) else { return nil }
        own = texture
        container = nil
        face = 0
        level = 0
        super.init(kind: .surface)
    }

    var texture: D3DTexture? { own ?? container }
    var width: Int { texture.map { $0.levelWidth(level) } ?? 1 }
    var height: Int { texture.map { $0.levelHeight(level) } ?? 1 }
    var format: UInt32 { texture?.format ?? 0 }

    override func addRef() -> UInt32 { container?.addRef() ?? super.addRef() }
    override func release() -> UInt32 { container?.release() ?? super.release() }
}

// MARK: - Buffers

final class D3DBuffer: D3DObject {
    let size: Int, usage: UInt32, pool: UInt32
    /// Index buffers: D3DFMT_INDEX16 / INDEX32. Vertex buffers: the FVF.
    let format: UInt32
    let memory: UInt32
    private(set) var metal: MTLBuffer
    var lastUsedFrame: UInt64 = 0
    private var retired: [(MTLBuffer, UInt64)] = []
    private var lockOffset = 0, lockSize = 0, lockFlags: UInt32 = 0

    init(kind: D3DKind, size: Int, usage: UInt32, format: UInt32, pool: UInt32) {
        self.size = max(size, 4)
        self.usage = usage
        self.format = format
        self.pool = pool
        memory = coi_calloc(1, UInt32(self.size + 16))
        metal = D3DBuffer.makeMetal(self.size)
        super.init(kind: kind)
    }

    private static func makeMetal(_ size: Int) -> MTLBuffer {
        guard let buffer = MetalContext.device.makeBuffer(length: size, options: .storageModeShared) else {
            fatalError("Metal could not create a buffer of \(size) bytes")
        }
        return buffer
    }

    func lock(offset: Int, size: Int, flags: UInt32) -> UInt32 {
        lockOffset = min(offset, self.size)
        lockSize = size == 0 ? self.size - lockOffset : min(size, self.size - lockOffset)
        lockFlags = flags
        return memory + UInt32(lockOffset)
    }

    /// Unlock: D3DLOCK_NOOVERWRITE promises the GPU does not read the range, so it is written in
    /// place; otherwise a buffer the GPU may still read is renamed and refilled from guest memory.
    func unlock() {
        let source = Guest.pointer(memory)
        if lockFlags & 0x1000 == 0, MetalContext.inFlight(lastUsedFrame) {
            retired.append((metal, lastUsedFrame))
            if let reusable = retired.firstIndex(where: { !MetalContext.inFlight($0.1) && $0.0 !== metal }) {
                metal = retired.remove(at: reusable).0
            } else {
                metal = D3DBuffer.makeMetal(size)
            }
            retired.removeAll { $0.0 === metal }
            if retired.count > 4 { retired.removeFirst(retired.count - 4) }
            memcpy(metal.contents(), source, size)
        } else {
            memcpy(metal.contents() + lockOffset, source + lockOffset, lockSize)
        }
    }

    override func destroy() {
        coi_free(memory)
        retired = []
    }
}

// MARK: - Declarations, queries, state blocks, swap chains, D3DX buffers

final class D3DVertexDeclaration: D3DObject {
    struct Element: Hashable {
        var stream: Int, offset: Int, type: Int, method: Int, usage: Int, usageIndex: Int
    }

    let elements: [Element]
    let raw: [UInt8]
    /// Stable identity for pipeline keys.
    let id: Int
    nonisolated(unsafe) private static var nextID = 1

    init(address: UInt32) {
        var elements: [Element] = []
        var n = 0
        while n < 64, Guest.r16(address + UInt32(8 * n)) != 0xFF {
            let a = address + UInt32(8 * n)
            elements.append(Element(stream: Int(Guest.r16(a)), offset: Int(Guest.r16(a + 2)), type: Int(Guest.r8(a + 4)),
                                    method: Int(Guest.r8(a + 5)), usage: Int(Guest.r8(a + 6)), usageIndex: Int(Guest.r8(a + 7))))
            n += 1
        }
        self.elements = elements
        raw = Guest.bytes(address, 8 * (n + 1))
        id = D3DVertexDeclaration.nextID
        D3DVertexDeclaration.nextID += 1
        super.init(kind: .vertexDeclaration)
    }

    /// The declaration an FVF code stands for (position, normal, colours, texture coordinates).
    convenience init(fvf: UInt32) {
        var bytes: [UInt8] = []
        var offset = 0
        func add(_ type: Int, _ usage: Int, _ index: Int, _ size: Int) {
            bytes += [0, 0, UInt8(offset & 0xFF), UInt8(offset >> 8), UInt8(type), 0, UInt8(usage), UInt8(index)]
            offset += size
        }
        switch fvf & 0x400E {
        case 0x002: add(2, 0, 0, 12)                         // XYZ
        case 0x004: add(3, 9, 0, 16)                         // XYZRHW
        case 0x4002: add(3, 0, 0, 16)                        // XYZW
        default: break
        }
        if fvf & 0x010 != 0 { add(2, 3, 0, 12) }             // NORMAL
        if fvf & 0x020 != 0 { add(0, 4, 0, 4) }              // PSIZE
        if fvf & 0x040 != 0 { add(4, 10, 0, 4) }             // DIFFUSE
        if fvf & 0x080 != 0 { add(4, 10, 1, 4) }             // SPECULAR
        let count = Int((fvf >> 8) & 0xF)
        for t in 0 ..< count {
            let sizeCode = (fvf >> (16 + 2 * UInt32(t))) & 3 // 0 = 2 floats, 1 = 3, 2 = 4, 3 = 1
            let (type, size) = [(1, 8), (2, 12), (3, 16), (0, 4)][Int(sizeCode)]
            add(type, 5, t, size)
        }
        bytes += [0xFF, 0, 0, 0, 17, 0, 0, 0]
        let address = coi_malloc(UInt32(bytes.count))
        bytes.withUnsafeBytes { Guest.copy(to: address, from: $0.baseAddress!, count: bytes.count) }
        self.init(address: address)
    }
}

final class D3DQuery: D3DObject {
    let type: UInt32
    init(type: UInt32) {
        self.type = type
        super.init(kind: .query)
    }
}

final class D3DStateBlock: D3DObject {
    init() { super.init(kind: .stateBlock) }
}

final class D3DSwapChain: D3DObject {
    var backBuffer: D3DSurface
    var presentParameters: [UInt32]

    init(backBuffer: D3DSurface, presentParameters: [UInt32]) {
        self.backBuffer = backBuffer
        self.presentParameters = presentParameters
        super.init(kind: .swapChain)
    }
}

/// ID3DXBuffer: bytes on the guest heap.
final class D3DXBufferObject: D3DObject {
    let address: UInt32
    let size: UInt32
    init(bytes: [UInt8]) {
        let size = UInt32(bytes.count), address = coi_malloc(max(UInt32(bytes.count), 1))
        bytes.withUnsafeBytes { if let p = $0.baseAddress { Guest.copy(to: address, from: p, count: bytes.count) } }
        self.size = size
        self.address = address
        super.init(kind: .buffer)
    }
}
