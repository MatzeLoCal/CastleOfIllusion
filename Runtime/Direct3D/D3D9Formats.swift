import Metal

/// A D3DFORMAT and how it lives in Metal.
struct D3DFormatInfo {
    /// The Metal format of the texture. 16-bit colour formats are converted to BGRA8 on upload.
    let pixelFormat: MTLPixelFormat
    /// Bytes per pixel, or per 4×4 block for block-compressed formats.
    let bytesPerBlock: Int
    /// 1, or 4 for DXT.
    let blockSize: Int
    /// How sampling must read the channels (D3D reads L8 as (l, l, l, 1), R16F as (r, 1, 1, 1), …).
    let swizzle: MTLTextureSwizzleChannels?
    let conversion: Conversion?

    enum Conversion { case r5g6b5, x1r5g5b5, a1r5g5b5, a4r4g4b4 }

    var isDepth: Bool {
        switch pixelFormat {
        case .depth16Unorm, .depth32Float, .depth32Float_stencil8: return true
        default: return false
        }
    }
    var hasStencil: Bool { pixelFormat == .depth32Float_stencil8 }

    /// Bytes from one row (of pixels or of blocks) to the next in the guest's lock memory.
    func pitch(width: Int) -> Int {
        blockSize == 1 ? width * bytesPerBlock : max((width + 3) / 4, 1) * bytesPerBlock
    }

    /// Rows (of pixels or of blocks) in the guest's lock memory.
    func rows(height: Int) -> Int { blockSize == 1 ? height : max((height + 3) / 4, 1) }

    /// Bytes per row of the data handed to Metal (after conversion).
}

enum D3DFormat {
    static let a8r8g8b8: UInt32 = 21, x8r8g8b8: UInt32 = 22
    static let dxt1 = fourCC("DXT1"), dxt2 = fourCC("DXT2"), dxt3 = fourCC("DXT3"), dxt4 = fourCC("DXT4"), dxt5 = fourCC("DXT5")
    static let intz = fourCC("INTZ"), null = fourCC("NULL")
    static let index32: UInt32 = 102

    private static func swizzle(_ r: MTLTextureSwizzle, _ g: MTLTextureSwizzle, _ b: MTLTextureSwizzle,
                                _ a: MTLTextureSwizzle) -> MTLTextureSwizzleChannels {
        MTLTextureSwizzleChannels(red: r, green: g, blue: b, alpha: a)
    }

    static func info(_ format: UInt32) -> D3DFormatInfo? {
        func plain(_ f: MTLPixelFormat, _ bytes: Int, _ s: MTLTextureSwizzleChannels? = nil) -> D3DFormatInfo {
            D3DFormatInfo(pixelFormat: f, bytesPerBlock: bytes, blockSize: 1, swizzle: s, conversion: nil)
        }
        func converted(_ c: D3DFormatInfo.Conversion, opaque: Bool) -> D3DFormatInfo {
            D3DFormatInfo(pixelFormat: .bgra8Unorm, bytesPerBlock: 2, blockSize: 1,
                          swizzle: opaque ? swizzle(.red, .green, .blue, .one) : nil, conversion: c)
        }
        func block(_ f: MTLPixelFormat, _ bytes: Int) -> D3DFormatInfo {
            D3DFormatInfo(pixelFormat: f, bytesPerBlock: bytes, blockSize: 4, swizzle: nil, conversion: nil)
        }
        switch format {
        case 21: return plain(.bgra8Unorm, 4)                                           // A8R8G8B8
        case 22: return plain(.bgra8Unorm, 4, swizzle(.red, .green, .blue, .one))        // X8R8G8B8
        case 32: return plain(.rgba8Unorm, 4)                                           // A8B8G8R8
        case 33: return plain(.rgba8Unorm, 4, swizzle(.red, .green, .blue, .one))        // X8B8G8R8
        case 23: return converted(.r5g6b5, opaque: true)                                 // R5G6B5
        case 24: return converted(.x1r5g5b5, opaque: true)                               // X1R5G5B5
        case 25: return converted(.a1r5g5b5, opaque: false)                              // A1R5G5B5
        case 26: return converted(.a4r4g4b4, opaque: false)                              // A4R4G4B4
        case 28: return plain(.a8Unorm, 1)                                              // A8
        case 31: return plain(.rgb10a2Unorm, 4)                                         // A2B10G10R10
        case 35: return plain(.bgr10a2Unorm, 4)                                         // A2R10G10B10
        case 34: return plain(.rg16Unorm, 4, swizzle(.red, .green, .one, .one))          // G16R16
        case 36: return plain(.rgba16Unorm, 8)                                          // A16B16G16R16
        case 50: return plain(.r8Unorm, 1, swizzle(.red, .red, .red, .one))              // L8
        case 51: return plain(.rg8Unorm, 2, swizzle(.red, .red, .red, .green))           // A8L8
        case 81: return plain(.r16Unorm, 2, swizzle(.red, .red, .red, .one))             // L16
        case 60: return plain(.rg8Snorm, 2, swizzle(.red, .green, .one, .one))           // V8U8
        case 111: return plain(.r16Float, 2, swizzle(.red, .one, .one, .one))            // R16F
        case 112: return plain(.rg16Float, 4, swizzle(.red, .green, .one, .one))         // G16R16F
        case 113: return plain(.rgba16Float, 8)                                         // A16B16G16R16F
        case 114: return plain(.r32Float, 4, swizzle(.red, .one, .one, .one))            // R32F
        case 115: return plain(.rg32Float, 8, swizzle(.red, .green, .one, .one))         // G32R32F
        case 116: return plain(.rgba32Float, 16)                                        // A32B32G32R32F
        case 80: return plain(.depth16Unorm, 2)                                         // D16
        case 71: return plain(.depth32Float, 4)                                         // D32
        case 75, 77, 79, 83, intz: return plain(.depth32Float_stencil8, 4)               // D24S8, D24X8, D24X4S4, D24FS8, INTZ
        case dxt1: return block(.bc1_rgba, 8)
        case dxt2, dxt3: return block(.bc2_rgba, 16)
        case dxt4, dxt5: return block(.bc3_rgba, 16)
        default: return nil
        }
    }

    /// Converts one row of a 16-bit colour format to BGRA8.
    static func convert(_ conversion: D3DFormatInfo.Conversion, from source: UnsafeRawPointer, to target: UnsafeMutablePointer<UInt8>,
                        count: Int) {
        func expand5(_ v: UInt16) -> UInt8 { UInt8((v << 3) | (v >> 2)) }
        func expand6(_ v: UInt16) -> UInt8 { UInt8((v << 2) | (v >> 4)) }
        func expand4(_ v: UInt16) -> UInt8 { UInt8(v * 17) }
        for i in 0 ..< count {
            let v = source.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
            let p = target + 4 * i
            switch conversion {
            case .r5g6b5:
                p[0] = expand5(v & 31); p[1] = expand6((v >> 5) & 63); p[2] = expand5(v >> 11); p[3] = 255
            case .x1r5g5b5, .a1r5g5b5:
                p[0] = expand5(v & 31); p[1] = expand5((v >> 5) & 31); p[2] = expand5((v >> 10) & 31)
                p[3] = conversion == .x1r5g5b5 || v & 0x8000 != 0 ? 255 : 0
            case .a4r4g4b4:
                p[0] = expand4(v & 15); p[1] = expand4((v >> 4) & 15); p[2] = expand4((v >> 8) & 15); p[3] = expand4(v >> 12)
            }
        }
    }
}
