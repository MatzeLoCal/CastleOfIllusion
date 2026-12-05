import Foundation
import os

// The Direct3D 9 / D3DX objects the game uses, implemented in Swift on Metal.
//
// Every COM object the game holds is a 16-byte guest wrapper {vptr, index, kind, tag}. The vtable
// is built by GuestRuntime from Feral's IndirectX class layout, each slot bound by method name to a
// handler in `D3D9Bindings`. The handler reads its arguments from the guest stack (i386 cdecl,
// `this` first) through `GuestCall`.

let D3D_OK: UInt32 = 0
let D3DERR_INVALIDCALL: UInt32 = 0x8876_086C
let D3DERR_NOTFOUND: UInt32 = 0x8876_0866
let D3DERR_NOTAVAILABLE: UInt32 = 0x8876_086A
let E_NOINTERFACE: UInt32 = 0x8000_4002
let E_FAIL: UInt32 = 0x8000_4005

/// One native call: its arguments on the guest stack and its result.
struct GuestCall {
    let cpu: UnsafeMutablePointer<coi_cpu>

    @inline(__always) init(_ cpu: UnsafeMutablePointer<coi_cpu>?) { self.cpu = cpu! }

    /// Argument n (0 = `this` for methods).
    @inline(__always) subscript(_ n: UInt32) -> UInt32 { coi_arg(cpu, n) }
    @inline(__always) func int(_ n: UInt32) -> Int32 { Int32(bitPattern: coi_arg(cpu, n)) }
    @inline(__always) func float(_ n: UInt32) -> Float { coi_argf(cpu, n) }
    @inline(__always) func string(_ n: UInt32) -> String? {
        let a = coi_arg(cpu, n)
        return a == 0 ? nil : String(cString: coi_str(a))
    }

    @inline(__always) func ret(_ value: UInt32) { coi_return(cpu, value) }
    @inline(__always) func retVoid() { coi_return_void(cpu) }
}

/// Guest memory, by guest address.
enum Guest {
    @inline(__always) static func r8(_ a: UInt32) -> UInt8 { coi_r8(a) }
    @inline(__always) static func r16(_ a: UInt32) -> UInt16 { coi_r16(a) }
    @inline(__always) static func r32(_ a: UInt32) -> UInt32 { coi_r32(a) }
    @inline(__always) static func rf(_ a: UInt32) -> Float { coi_rf32(a) }
    @inline(__always) static func w16(_ a: UInt32, _ v: UInt16) { coi_w16(a, v) }
    @inline(__always) static func w32(_ a: UInt32, _ v: UInt32) { coi_w32(a, v) }
    @inline(__always) static func wf(_ a: UInt32, _ v: Float) { coi_wf32(a, v) }
    @inline(__always) static func pointer(_ a: UInt32) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(coi_ptr(a)!) }

    static func zero(_ a: UInt32, _ count: Int) { if a != 0 { memset(coi_ptr(a), 0, count) } }
    static func copy(to a: UInt32, from p: UnsafeRawPointer, count: Int) { memcpy(coi_ptr(a), p, count) }
    static func bytes(_ a: UInt32, _ count: Int) -> [UInt8] {
        [UInt8](UnsafeRawBufferPointer(start: coi_ptr(a), count: count))
    }

    /// A NUL-terminated copy of `text` on the guest heap (never freed: names live as long as the game).
    static func string(_ text: String) -> UInt32 { text.withCString { coi_strdup_guest($0) } }

    /// Writes an out-parameter if the pointer is not null.
    @inline(__always) static func out(_ a: UInt32, _ v: UInt32) { if a != 0 { coi_w32(a, v) } }
}

/// The classes the port implements in Swift, named after Feral's IndirectX classes whose vtable
/// layouts the game was compiled against.
enum D3DKind: UInt32, CaseIterable {
    case direct3D, device, texture, cubeTexture, volumeTexture, surface, volume, vertexBuffer, indexBuffer
    case vertexDeclaration, vertexShader, pixelShader, query, stateBlock, swapChain, effect, buffer, constantTable

    var className: String {
        switch self {
        case .direct3D: return "IdxDirect3D9"
        case .device: return "IdxDirect3DDevice9"
        case .texture: return "IdxDirect3DTexture9"
        case .cubeTexture: return "IdxDirect3DCubeTexture9"
        case .volumeTexture: return "IdxDirect3DVolumeTexture9"
        case .surface: return "IdxDirect3DSurface9"
        case .volume: return "IdxDirect3DVolume9"
        case .vertexBuffer: return "IdxDirect3DVertexBuffer9"
        case .indexBuffer: return "IdxDirect3DIndexBuffer9"
        case .vertexDeclaration: return "IdxDirect3DVertexDeclaration9"
        case .vertexShader: return "IdxDirect3DVertexShader9"
        case .pixelShader: return "IdxDirect3DPixelShader9"
        case .query: return "IdxDirect3DQuery9"
        case .stateBlock: return "IdxDirect3DStateBlock9"
        case .swapChain: return "IdxDirect3DSwapChain9"
        case .effect: return "IdxD3DXEffect"
        case .buffer: return "IdxDirect3DXBuffer9"
        case .constantTable: return "IdxD3DXConstantTable"
        }
    }
}

/// A COM object the game can hold.
class D3DObject {
    let kind: D3DKind
    private(set) var guest: UInt32 = 0
    private(set) var index: UInt32 = 0
    var refcount: Int32 = 1

    init(kind: D3DKind) {
        self.kind = kind
        (guest, index) = D3DRegistry.register(self)
    }

    func addRef() -> UInt32 {
        refcount += 1
        return UInt32(bitPattern: refcount)
    }

    func release() -> UInt32 {
        if refcount > 0 { refcount -= 1 }
        if refcount == 0 { destroy() }
        return UInt32(bitPattern: refcount)
    }

    /// Called when the last reference goes. Subclasses free their Metal resources. The wrapper and
    /// its index are never reused, so a stale pointer still finds a (dead) object.
    func destroy() {}
}

enum D3DRegistry {
    static let tag: UInt32 = 0xD3D9_5EF7
    nonisolated(unsafe) private static var objects: [D3DObject?] = [nil]
    nonisolated(unsafe) static var vtables = [UInt32](repeating: 0, count: D3DKind.allCases.count)
    private static let lock = OSAllocatedUnfairLock()

    fileprivate static func register(_ object: D3DObject) -> (UInt32, UInt32) {
        let wrapper = coi_calloc(1, 16)
        lock.lock()
        let index = UInt32(objects.count)
        objects.append(object)
        lock.unlock()
        let vptr = vtables[Int(object.kind.rawValue)]
        if vptr == 0 { coi_log_text("Direct3D: class \(object.kind.className) has no vtable") }
        Guest.w32(wrapper, vptr)
        Guest.w32(wrapper + 4, index)
        Guest.w32(wrapper + 8, object.kind.rawValue)
        Guest.w32(wrapper + 12, tag)
        return (wrapper, index)
    }

    static func object(_ guest: UInt32) -> D3DObject? {
        guard guest != 0, Guest.r32(guest + 12) == tag else { return nil }
        let index = Int(Guest.r32(guest + 4))
        lock.lock()
        defer { lock.unlock() }
        return index < objects.count ? objects[index] : nil
    }

    static func object<T: D3DObject>(_ guest: UInt32, as type: T.Type) -> T? {
        object(guest) as? T
    }
}

/// Logs a message once per key (for "not implemented" paths hit every frame).
enum LogOnce {
    nonisolated(unsafe) private static var seen: Set<String> = []
    static func log(_ key: String, _ message: @autoclosure () -> String) {
        guard !seen.contains(key) else { return }
        seen.insert(key)
        coi_log_text(message())
    }
}
