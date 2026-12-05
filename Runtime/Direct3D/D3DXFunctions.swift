import Foundation

// The C entry points of d3d9 / d3dx9 the game calls directly. Each replaces the weak default in
// the generated code (`n_<symbol>`), so the linker binds the game's calls here.

/// IDirect3D9 has no state of its own.
final class D3D9Object: D3DObject {
    init() { super.init(kind: .direct3D) }
}

extension D3D9Device {
    nonisolated(unsafe) static var direct3D: D3D9Object?
}

@_cdecl("n__Direct3DCreate9")
func nDirect3DCreate9(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let d3d = D3D9Device.direct3D ?? D3D9Object()
    D3D9Device.direct3D = d3d
    coi_log_text("Direct3DCreate9(\(call[0])): Swift device on \(MetalContext.device.name)")
    call.ret(d3d.guest)
}

/// D3DXCreateEffect(device, data, length, defines, include, flags, pool, ID3DXEffect**, ID3DXBuffer** errors)
@_cdecl("n__D3DXCreateEffect")
func nD3DXCreateEffect(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let bytes = Guest.bytes(call[1], Int(call[2]))
    Guest.out(call[8], 0)
    do {
        let effect = D3DXEffect(file: try D3DXEffectFile(bytes: bytes))
        Guest.out(call[7], effect.guest)
        call.ret(D3D_OK)
    } catch {
        coi_log_text("D3DXCreateEffect: \(error)")
        Guest.out(call[7], 0)
        Guest.out(call[8], D3DXBufferObject(bytes: Array("\(error)".utf8) + [0]).guest)
        call.ret(E_FAIL)
    }
}

@_cdecl("n__D3DXMatrixTranspose")
func nD3DXMatrixTranspose(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let m = (0 ..< 16).map { Guest.rf(call[1] + 4 * UInt32($0)) }
    for r in 0 ..< 4 { for c in 0 ..< 4 { Guest.wf(call[0] + UInt32(4 * (4 * r + c)), m[4 * c + r]) } }
    call.ret(call[0])
}

// MARK: - Textures from files in memory

/// D3DXCreateTextureFromFileInMemory(device, data, size, IDirect3DTexture9**)
@_cdecl("n___ZN9IndirectX33D3DXCreateTextureFromFileInMemoryEPNS_16IDirect3DDevice9EPKvjPPNS_17IDirect3DTexture9E")
func nD3DXCreateTextureFromFileInMemory(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let texture = D3DXTextureLoader.load(address: call[1], size: Int(call[2]), levels: 0, info: 0)
    Guest.out(call[3], texture?.guest ?? 0)
    call.ret(texture != nil ? D3D_OK : D3DERR_INVALIDCALL)
}

/// D3DXCreateTextureFromFileInMemoryEx(device, data, size, width, height, mipLevels, usage, format, pool,
/// filter, mipFilter, colorKey, D3DXIMAGE_INFO*, palette, IDirect3DTexture9**)
@_cdecl("n___ZN9IndirectX35D3DXCreateTextureFromFileInMemoryExEPNS_16IDirect3DDevice9EPKvjjjjmNS_10_D3DFORMATENS_8_D3DPOOLEmmmPNS_15_D3DXIMAGE_INFOEPN7MacDoze15tagPALETTEENTRYEPPNS_17IDirect3DTexture9E")
func nD3DXCreateTextureFromFileInMemoryEx(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let levels = call[5] >= 0xFFFF_FFFE ? 0 : Int(call[5])
    let texture = D3DXTextureLoader.load(address: call[1], size: Int(call[2]), levels: levels, info: call[12])
    Guest.out(call[14], texture?.guest ?? 0)
    call.ret(texture != nil ? D3D_OK : D3DERR_INVALIDCALL)
}

/// Decodes the game's texture files: TGA (raw and RLE; colour-mapped, true-colour, grey) and DDS.
/// TGA becomes A8R8G8B8 / X8R8G8B8 top row first, alpha untouched (in this game it is a gloss mask,
/// not coverage, so nothing is premultiplied), with the mip chain generated on the GPU.
enum D3DXTextureLoader {
    nonisolated(unsafe) private static var loaded = 0

    struct Image {
        var width: Int, height: Int, format: UInt32, levels: Int
        var pixels: [UInt8]
    }

    static func load(address: UInt32, size: Int, levels: Int, info: UInt32) -> D3DTexture? {
        let data = UnsafeRawBufferPointer(start: Guest.pointer(address), count: size)
        guard let image = decodeDDS(data) ?? decodeTGA(data) else {
            let head = (0 ..< min(4, size)).map { String(format: "%02X", data[$0]) }.joined(separator: " ")
            coi_log_text("D3DXCreateTextureFromFileInMemory: unknown image (\(size) bytes, starts \(head))")
            return nil
        }
        if info != 0 {
            let fields: [UInt32] = [UInt32(image.width), UInt32(image.height), 1, UInt32(max(image.levels, 1)), image.format, 3,
                                    image.levels > 0 ? 4 : 2]
            for (k, f) in fields.enumerated() { Guest.w32(info + 4 * UInt32(k), f) }
        }
        let requested = levels > 0 ? levels : (image.levels > 1 ? image.levels : 0)
        guard let texture = D3DTexture(kind: .texture, shape: .texture2D, width: image.width, height: image.height, depth: 1,
                                       levels: requested, format: image.format, usage: 0, pool: 1) else { return nil }
        var offset = 0
        for level in 0 ..< texture.levels {
            let w = texture.levelWidth(level), h = texture.levelHeight(level)
            let bytes = texture.info.pitch(width: w) * texture.info.rows(height: h)
            guard offset + bytes <= image.pixels.count else { break }
            image.pixels.withUnsafeBytes { Guest.copy(to: texture.memory(face: 0, level: level), from: $0.baseAddress! + offset, count: bytes) }
            texture.upload(face: 0, level: level)
            offset += bytes
            if image.levels <= 1 { break }
        }
        if image.levels <= 1, texture.levels > 1 {
            texture.generatesMipmaps = true
            texture.mipmapsDirty = true
        }
        loaded += 1
        if loaded % 100 == 1 { coi_log_text("textures loaded: \(loaded)") }
        return texture
    }

    static func decodeDDS(_ d: UnsafeRawBufferPointer) -> Image? {
        guard d.count >= 128, d[0] == 0x44, d[1] == 0x44, d[2] == 0x53, d[3] == 0x20 else { return nil }
        func u32(_ o: Int) -> UInt32 { d.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
        let flags = u32(80), fourcc = u32(84)
        let format: UInt32
        if flags & 4 != 0 {
            format = fourcc
        } else {
            let bits = u32(88), alpha = flags & 1 != 0
            guard bits == 32 else { coi_log_text("DDS: \(bits)-bit uncompressed is not supported"); return nil }
            format = alpha ? D3DFormat.a8r8g8b8 : D3DFormat.x8r8g8b8
        }
        guard D3DFormat.info(format) != nil else { coi_log_text(String(format: "DDS: format 0x%08X is not supported", format)); return nil }
        return Image(width: Int(u32(16)), height: Int(u32(12)), format: format, levels: max(Int(u32(28)), 1),
                     pixels: Array(d[128...]))
    }

    /// The pixel loop uses raw pointers and `while` loops: it runs for every pixel of 300+ textures and
    /// must stay fast in unoptimised Debug builds too.
    static func decodeTGA(_ data: UnsafeRawBufferPointer) -> Image? {
        let size = data.count
        guard size >= 18, let d = data.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let idLength = Int(d[0]), mapType = d[1], type = d[2]
        let mapFirst = Int(d[3]) | Int(d[4]) << 8, mapLength = Int(d[5]) | Int(d[6]) << 8, mapBits = Int(d[7])
        let w = Int(d[12]) | Int(d[13]) << 8, h = Int(d[14]) | Int(d[15]) << 8, bpp = Int(d[16]), descriptor = d[17]
        guard w > 0, h > 0, w <= 16384, h <= 16384, type == 1 || type == 2 || type == 3 || type == 9 || type == 10 || type == 11
        else { return nil }
        var p = 18 + idLength
        let mapBytes = (mapBits + 7) / 8
        var palette = 0
        if mapType == 1 { palette = p; p += mapLength * mapBytes }
        let pixelBytes = (bpp + 7) / 8
        guard pixelBytes > 0, pixelBytes <= 4 else { return nil }
        let rle = type >= 9, mapped = type == 1 || type == 9, grey = type == 3 || type == 11
        let flipY = descriptor & 0x20 == 0, flipX = descriptor & 0x10 != 0
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        var written = 0
        pixels.withUnsafeMutableBufferPointer { buffer in
            let out = buffer.baseAddress!
            var raw: UInt32 = 0          // the current source pixel, little-endian bytes
            var run = 0, repeating = false
            var i = 0
            let total = w * h
            while i < total {
                if rle && run == 0 {
                    if p >= size { break }
                    let header = d[p]
                    p += 1
                    run = Int(header & 0x7F) + 1
                    repeating = header & 0x80 != 0
                    if repeating {
                        if p + pixelBytes > size { break }
                        raw = 0
                        var k = 0
                        while k < pixelBytes { raw |= UInt32(d[p + k]) << UInt32(8 * k); k += 1 }
                        p += pixelBytes
                    }
                }
                if !(rle && repeating) {
                    if p + pixelBytes > size { break }
                    raw = 0
                    var k = 0
                    while k < pixelBytes { raw |= UInt32(d[p + k]) << UInt32(8 * k); k += 1 }
                    p += pixelBytes
                }
                if rle { run -= 1 }
                var b = UInt8(raw & 0xFF), g = UInt8((raw >> 8) & 0xFF), r = UInt8((raw >> 16) & 0xFF), a: UInt8 = 255
                if mapped {
                    let c = palette + (Int(raw & (pixelBytes > 1 ? 0xFFFF : 0xFF)) - mapFirst) * mapBytes
                    if palette == 0 || c < 0 || c + mapBytes > size { break }
                    b = d[c]; g = mapBytes > 1 ? d[c + 1] : d[c]; r = mapBytes > 2 ? d[c + 2] : d[c]; a = mapBytes > 3 ? d[c + 3] : 255
                } else if grey {
                    g = b; r = b; a = pixelBytes > 1 ? UInt8((raw >> 8) & 0xFF) : 255
                } else if pixelBytes == 2 {
                    let v = raw & 0xFFFF
                    b = UInt8((v & 31) << 3); g = UInt8(((v >> 5) & 31) << 3); r = UInt8(((v >> 10) & 31) << 3); a = v & 0x8000 != 0 ? 255 : 0
                } else if pixelBytes == 4 {
                    a = UInt8(raw >> 24)
                }
                let x = flipX ? w - 1 - i % w : i % w
                let y = flipY ? h - 1 - i / w : i / w
                let o = (y * w + x) * 4
                out[o] = b; out[o + 1] = g; out[o + 2] = r; out[o + 3] = a
                written += 1
                i += 1
            }
        }
        guard written > 0 else { return nil }
        let format = bpp == 32 || descriptor & 0xF != 0 ? D3DFormat.a8r8g8b8 : D3DFormat.x8r8g8b8
        return Image(width: w, height: h, format: format, levels: 0, pixels: pixels)
    }
}
