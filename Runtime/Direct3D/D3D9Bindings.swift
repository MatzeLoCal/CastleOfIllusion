import Foundation
import Metal

/// Binds IndirectX vtable slots to Swift handlers by class and method name. Unbound slots answer
/// S_OK through `coi_com_stub`, which notes the method once (the stub log is the to-do list).
enum D3D9Bindings {
    /// "IndirectX::IdxDirect3DDevice9::Clear(unsigned long, …)" → "Clear".
    static func shortName(_ full: String) -> String {
        let head = full.split(separator: "(", maxSplits: 1).first.map(String.init) ?? full
        return head.components(separatedBy: "::").last ?? head
    }

    static func handler(kind: D3DKind, method full: String) -> coi_fn? {
        let name = shortName(full)
        if name.hasPrefix("~") { return { c in GuestCall(c).retVoid() } }
        if let h = D3D9Bindings.common(name) { return h }
        switch kind {
        case .direct3D: return D3D9Bindings.direct3D(name)
        case .device: return device(name)
        case .texture, .cubeTexture, .volumeTexture: return texture(name, kind)
        case .surface: return surface(name)
        case .vertexBuffer, .indexBuffer: return buffer(name, kind)
        case .vertexDeclaration:
            return name == "GetDeclaration" ? { c in
                let call = GuestCall(c)
                guard let d = D3DRegistry.object(call[0], as: D3DVertexDeclaration.self) else { call.ret(D3DERR_INVALIDCALL); return }
                if call[1] != 0 { d.raw.withUnsafeBytes { Guest.copy(to: call[1], from: $0.baseAddress!, count: d.raw.count) } }
                Guest.out(call[2], UInt32(d.raw.count / 8))
                call.ret(D3D_OK)
            } : nil
        case .vertexShader, .pixelShader:
            return name == "GetFunction" ? { c in
                let call = GuestCall(c)
                guard let s = D3DRegistry.object(call[0], as: D3DShaderObject.self) else { call.ret(D3DERR_INVALIDCALL); return }
                if call[1] != 0 { s.bytes.withUnsafeBytes { Guest.copy(to: call[1], from: $0.baseAddress!, count: s.bytes.count) } }
                Guest.out(call[2], UInt32(s.bytes.count))
                call.ret(D3D_OK)
            } : nil
        case .query: return query(name)
        case .stateBlock: return nil
        case .swapChain: return swapChain(name)
        case .effect: return D3DXEffect.handler(name)
        case .buffer:
            switch name {
            case "GetBufferPointer": return { c in let call = GuestCall(c); call.ret(D3DRegistry.object(call[0], as: D3DXBufferObject.self)?.address ?? 0) }
            case "GetBufferSize": return { c in let call = GuestCall(c); call.ret(D3DRegistry.object(call[0], as: D3DXBufferObject.self)?.size ?? 0) }
            default: return nil
            }
        case .volume, .constantTable: return nil
        }
    }

    private static func common(_ name: String) -> coi_fn? {
        switch name {
        case "AddRef": return { c in let call = GuestCall(c); call.ret(D3DRegistry.object(call[0])?.addRef() ?? 1) }
        case "Release": return { c in let call = GuestCall(c); call.ret(D3DRegistry.object(call[0])?.release() ?? 0) }
        case "QueryInterface": return { c in
            let call = GuestCall(c)
            if let o = D3DRegistry.object(call[0]) { _ = o.addRef(); Guest.out(call[2], o.guest); call.ret(D3D_OK) }
            else { Guest.out(call[2], 0); call.ret(E_NOINTERFACE) } }
        case "GetDevice": return { c in
            let call = GuestCall(c)
            if let d = D3D9Device.current { _ = d.addRef(); Guest.out(call[1], d.guest) }
            call.ret(D3D_OK) }
        case "GetPriority", "SetPriority", "SetPrivateData", "FreePrivateData": return { c in GuestCall(c).ret(0) }
        case "GetPrivateData": return { c in GuestCall(c).ret(D3DERR_NOTFOUND) }
        case "PreLoad": return { c in GuestCall(c).retVoid() }
        default: return nil
        }
    }

    // MARK: IDirect3D9

    /// The main display's modes (`DisplayOptions.modes`): the Video menu's Resolution list.
    static var modes: [(UInt32, UInt32)] { DisplayOptions.modes }
    /// The desktop mode: the main display in pixels.
    static var displayMode: (UInt32, UInt32) { (UInt32(DisplayOptions.nativeSize.width), UInt32(DisplayOptions.nativeSize.height)) }

    private static func writeMode(_ out: UInt32, _ mode: (UInt32, UInt32)) {
        Guest.w32(out, mode.0); Guest.w32(out + 4, mode.1); Guest.w32(out + 8, 60); Guest.w32(out + 12, 22)
    }

    private static func direct3D(_ name: String) -> coi_fn? {
        switch name {
        case "GetAdapterCount": return { c in GuestCall(c).ret(1) }
        case "GetAdapterIdentifier": return { c in
            let call = GuestCall(c), p = call[3]
            Guest.zero(p, 1100)
            _ = "metal".withCString { strlcpy(coi_str(p), $0, 512) }
            _ = "Apple Metal (Castle of Illusion port)".withCString { strlcpy(coi_str(p + 512), $0, 512) }
            _ = "\\\\.\\DISPLAY1".withCString { strlcpy(coi_str(p + 1024), $0, 32) }
            Guest.w32(p + 1064, 0x106B)
            call.ret(D3D_OK) }
        case "GetAdapterModeCount": return { c in GuestCall(c).ret(UInt32(D3D9Bindings.modes.count)) }
        case "EnumAdapterModes": return { c in
            let call = GuestCall(c)
            guard Int(call[3]) < D3D9Bindings.modes.count else { call.ret(D3DERR_INVALIDCALL); return }
            D3D9Bindings.writeMode(call[4], D3D9Bindings.modes[Int(call[3])])
            call.ret(D3D_OK) }
        case "GetAdapterDisplayMode": return { c in let call = GuestCall(c); D3D9Bindings.writeMode(call[2], D3D9Bindings.displayMode); call.ret(D3D_OK) }
        case "GetDeviceCaps": return { c in let call = GuestCall(c); D3D9Bindings.writeCaps(call[3]); call.ret(D3D_OK) }
        case "GetAdapterMonitor": return { c in GuestCall(c).ret(1) }
        case "CheckDeviceType", "CheckDepthStencilMatch", "CheckDeviceFormatConversion": return { c in GuestCall(c).ret(D3D_OK) }
        case "CheckDeviceFormat": return { c in
            let call = GuestCall(c)
            // (adapter, type, adapter format, usage, resource type, format)
            call.ret(D3DFormat.info(call[6]) != nil ? D3D_OK : D3DERR_NOTAVAILABLE) }
        case "CheckDeviceMultiSampleType": return { c in
            // (adapter, type, format, windowed, multisample, *quality)
            let call = GuestCall(c)
            // Counts the GPU has (2, 4; 8 where supported); one quality level each.
            let available = call[5] == 0 || MetalContext.samples(forMultisampleType: call[5]) >= Int(min(call[5] == 1 ? 4 : call[5], 16))
            Guest.out(call[6], 1)
            call.ret(available ? D3D_OK : D3DERR_NOTAVAILABLE) }
        case "CreateDevice": return { c in
            // (adapter, type, window, flags, D3DPRESENT_PARAMETERS*, IDirect3DDevice9**)
            let call = GuestCall(c)
            let device: D3D9Device
            if let existing = D3D9Device.current { existing.apply(presentParameters: call[5]); device = existing; _ = device.addRef() }
            else { device = D3D9Device(presentParameters: call[5]) }
            Guest.out(call[6], device.guest)
            call.ret(D3D_OK) }
        default: return nil
        }
    }

    static func writeCaps(_ p: UInt32) {
        Guest.zero(p, 304)
        let words: [(UInt32, UInt32)] = [
            (0, 1), (8, 0x0002_0000), (12, 0xE002_0000), (20, 0x8000_000F), (28, 0x001B_BEF0), (32, 0x000E_FEF2),
            (36, 0x0773_2191), (40, 0xFF), (44, 0x3FFF), (48, 0x3FFF), (52, 0xFF), (56, 0x0008_4208), (60, 0x0001_EC45),
            (64, 0x0703_0700), (68, 0x0703_0700), (72, 0x0703_0700), (76, 0x3F), (80, 0x3F), (84, 0x1F),
            (88, 8192), (92, 8192), (96, 2048), (100, 8192), (104, 8192), (108, 16), (136, 0x1FF), (140, 0x0018_0008),
            (144, 0x03FE_FFFF), (148, 8), (152, 8), (156, 0x17B), (160, 8), (164, 8), (168, 4), (172, 0),
            (180, 0x00FF_FFFF), (184, 0x00FF_FFFF), (188, 16), (192, 255), (196, 0xFFFE_0300), (200, 256), (204, 0xFFFF_0300),
            (212, 0x51), (232, 1), (236, 0x30F), (240, 4), (244, 0x0300_0300), (248, 1), (252, 24), (256, 32), (260, 4),
            (264, 0x1F), (268, 24), (272, 32), (276, 4), (280, 512), (284, 0x0300_0300), (288, 65535), (292, 65535),
            (296, 32768), (300, 32768),
        ]
        for (offset, value) in words { Guest.w32(p + offset, value) }
        let floats: [(UInt32, Float)] = [(112, 1e10), (116, -1e8), (120, -1e8), (124, 1e8), (128, 1e8), (176, 8192), (208, 65504)]
        for (offset, value) in floats { Guest.wf(p + offset, value) }
    }

    // MARK: IDirect3DDevice9

    private static func dev(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3D9Device, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let device = D3DRegistry.object(call[0], as: D3D9Device.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(device, call)
    }

    private static func give(_ out: UInt32, _ object: D3DObject?) {
        if let object { _ = object.addRef() }
        Guest.out(out, object?.guest ?? 0)
    }

    private static func device(_ name: String) -> coi_fn? {
        switch name {
        case "TestCooperativeLevel", "EvictManagedResources", "BeginScene", "EndScene", "SetDialogBoxMode",
             "SetSoftwareVertexProcessing", "SetNPatchMode", "SetClipPlane", "SetTransform", "MultiplyTransform", "SetMaterial",
             "SetLight", "LightEnable", "SetClipStatus", "SetPaletteEntries", "SetCurrentTexturePalette", "SetCursorProperties":
            return { c in GuestCall(c).ret(D3D_OK) }
        case "SetCursorPosition": return { c in GuestCall(c).retVoid() }
        case "ShowCursor": return { c in GuestCall(c).ret(0) }
        case "GetAvailableTextureMem": return { c in GuestCall(c).ret(1024 << 20) }
        case "GetDirect3D": return { c in let call = GuestCall(c); D3D9Bindings.give(call[1], D3D9Device.direct3D); call.ret(D3D_OK) }
        case "GetDeviceCaps": return { c in let call = GuestCall(c); D3D9Bindings.writeCaps(call[1]); call.ret(D3D_OK) }
        case "GetDisplayMode": return { c in let call = GuestCall(c); D3D9Bindings.writeMode(call[2], D3D9Bindings.displayMode); call.ret(D3D_OK) }
        case "GetCreationParameters": return { c in
            let call = GuestCall(c)
            Guest.w32(call[1], 0); Guest.w32(call[1] + 4, 1); Guest.w32(call[1] + 8, 0x0001_0010); Guest.w32(call[1] + 12, 0x40)
            call.ret(D3D_OK) }
        case "CreateAdditionalSwapChain": return { c in D3D9Bindings.dev(c) { d, call in
            let p = call[1]
            let width = Int(Guest.r32(p) == 0 ? 1280 : Guest.r32(p)), height = Int(Guest.r32(p + 4) == 0 ? 720 : Guest.r32(p + 4))
            let format = Guest.r32(p + 8) == 0 ? 22 : Guest.r32(p + 8)
            guard let back = D3DSurface(width: width, height: height, format: format, usage: 1, pool: 0, multisample: Guest.r32(p + 16))
            else { call.ret(D3DERR_INVALIDCALL); return }
            let chain = D3DSwapChain(backBuffer: back, presentParameters: (0 ..< 14).map { Guest.r32(p + 4 * UInt32($0)) })
            coi_log_text("Direct3D: additional swap chain \(width)×\(height), format \(format), \(back.texture?.samples ?? 0) samples")
            Guest.out(call[2], chain.guest)
            _ = d
            call.ret(D3D_OK) } }
        case "GetSwapChain": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[2], d.swapChain); call.ret(D3D_OK) } }
        case "GetNumberOfSwapChains": return { c in GuestCall(c).ret(1) }
        case "Reset": return { c in D3D9Bindings.dev(c) { d, call in d.apply(presentParameters: call[1]); call.ret(D3D_OK) } }
        case "Present": return { c in D3D9Bindings.dev(c) { d, call in d.present(d.swapChain); call.ret(D3D_OK) } }
        case "GetBackBuffer": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[4], d.swapChain.backBuffer); call.ret(D3D_OK) } }
        case "GetRasterStatus": return { c in let call = GuestCall(c); Guest.w32(call[2], 0); Guest.w32(call[2] + 4, 0); call.ret(D3D_OK) }
        case "SetGammaRamp": return { c in D3D9Bindings.dev(c) { d, call in d.gammaRamp = Guest.bytes(call[3], 1536); call.retVoid() } }
        case "GetGammaRamp": return { c in D3D9Bindings.dev(c) { d, call in
            if d.gammaRamp.count == 1536 { d.gammaRamp.withUnsafeBytes { Guest.copy(to: call[2], from: $0.baseAddress!, count: 1536) } }
            else { for k in 0 ..< 768 { Guest.w16(call[2] + 2 * UInt32(k), UInt16((k % 256) * 257)) } }
            call.retVoid() } }
        case "CreateTexture": return { c in
            let call = GuestCall(c)
            let t = D3DTexture(kind: .texture, shape: .texture2D, width: Int(call[1]), height: Int(call[2]), depth: 1, levels: Int(call[3]),
                               format: call[5], usage: call[4], pool: call[6])
            Guest.out(call[7], t?.guest ?? 0)
            call.ret(t != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "CreateVolumeTexture": return { c in
            let call = GuestCall(c)
            let t = D3DTexture(kind: .volumeTexture, shape: .volume, width: Int(call[1]), height: Int(call[2]), depth: Int(call[3]),
                               levels: Int(call[4]), format: call[6], usage: call[5], pool: call[7])
            Guest.out(call[8], t?.guest ?? 0)
            call.ret(t != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "CreateCubeTexture": return { c in
            let call = GuestCall(c)
            let t = D3DTexture(kind: .cubeTexture, shape: .cube, width: Int(call[1]), height: Int(call[1]), depth: 1, levels: Int(call[2]),
                               format: call[4], usage: call[3], pool: call[5])
            Guest.out(call[6], t?.guest ?? 0)
            call.ret(t != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "CreateVertexBuffer": return { c in
            let call = GuestCall(c)
            Guest.out(call[5], D3DBuffer(kind: .vertexBuffer, size: Int(call[1]), usage: call[2], format: call[3], pool: call[4]).guest)
            call.ret(D3D_OK) }
        case "CreateIndexBuffer": return { c in
            let call = GuestCall(c)
            Guest.out(call[5], D3DBuffer(kind: .indexBuffer, size: Int(call[1]), usage: call[2], format: call[3], pool: call[4]).guest)
            call.ret(D3D_OK) }
        case "CreateRenderTarget": return { c in
            let call = GuestCall(c)
            // (width, height, format, multisample, quality, lockable, surface**, shared)
            let s = D3DSurface(width: Int(call[1]), height: Int(call[2]), format: call[3], usage: 1, pool: 0, multisample: call[4])
            if call[4] != 0 { coi_log_text("Direct3D: render target \(call[1])×\(call[2]), format \(call[3]), \(s?.texture?.samples ?? 0) samples") }
            Guest.out(call[7], s?.guest ?? 0)
            call.ret(s != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "CreateDepthStencilSurface": return { c in
            let call = GuestCall(c)
            // (width, height, format, multisample, quality, discard, surface**, shared)
            let s = D3DSurface(width: Int(call[1]), height: Int(call[2]), format: call[3], usage: 2, pool: 0, multisample: call[4])
            s?.discardsAtPresent = call[6] != 0
            coi_log_text("Direct3D: depth-stencil \(call[1])×\(call[2]), format \(call[3]), \(s?.texture?.samples ?? 0) samples")
            Guest.out(call[7], s?.guest ?? 0)
            call.ret(s != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "CreateOffscreenPlainSurface": return { c in
            let call = GuestCall(c)
            let s = D3DSurface(width: Int(call[1]), height: Int(call[2]), format: call[3], usage: 0, pool: call[4])
            Guest.out(call[5], s?.guest ?? 0)
            call.ret(s != nil ? D3D_OK : D3DERR_INVALIDCALL) }
        case "GetRenderTarget": return { c in D3D9Bindings.dev(c) { d, call in
            let i = Int(call[1] & 3)
            D3D9Bindings.give(call[2], d.renderTargets[i])
            call.ret(d.renderTargets[i] != nil ? D3D_OK : D3DERR_NOTFOUND) } }
        case "SetRenderTarget": return { c in D3D9Bindings.dev(c) { d, call in
            d.setRenderTarget(Int(call[1] & 3), D3DRegistry.object(call[2], as: D3DSurface.self))
            call.ret(D3D_OK) } }
        case "GetDepthStencilSurface": return { c in D3D9Bindings.dev(c) { d, call in
            D3D9Bindings.give(call[1], d.depthStencil)
            call.ret(d.depthStencil != nil ? D3D_OK : D3DERR_NOTFOUND) } }
        case "SetDepthStencilSurface": return { c in D3D9Bindings.dev(c) { d, call in d.setDepthStencil(D3DRegistry.object(call[1], as: D3DSurface.self)); call.ret(D3D_OK) } }
        case "Clear": return { c in D3D9Bindings.dev(c) { d, call in
            d.clear(rectCount: call[1], rects: call[2], flags: call[3], color: call[4], z: call.float(5), stencil: call[6])
            call.ret(D3D_OK) } }
        case "SetViewport": return { c in D3D9Bindings.dev(c) { d, call in
            let p = call[1]
            d.viewport = (Guest.r32(p), Guest.r32(p + 4), Guest.r32(p + 8), Guest.r32(p + 12), Guest.rf(p + 16), Guest.rf(p + 20))
            call.ret(D3D_OK) } }
        case "GetViewport": return { c in D3D9Bindings.dev(c) { d, call in
            let p = call[1], v = d.viewport
            Guest.w32(p, v.x); Guest.w32(p + 4, v.y); Guest.w32(p + 8, v.width); Guest.w32(p + 12, v.height)
            Guest.wf(p + 16, v.minZ); Guest.wf(p + 20, v.maxZ)
            call.ret(D3D_OK) } }
        case "SetScissorRect": return { c in D3D9Bindings.dev(c) { d, call in
            let p = call[1]
            d.scissor = (Int(Int32(bitPattern: Guest.r32(p))), Int(Int32(bitPattern: Guest.r32(p + 4))),
                         Int(Int32(bitPattern: Guest.r32(p + 8))), Int(Int32(bitPattern: Guest.r32(p + 12))))
            call.ret(D3D_OK) } }
        case "GetScissorRect": return { c in D3D9Bindings.dev(c) { d, call in
            let p = call[1], s = d.scissor
            Guest.w32(p, UInt32(truncatingIfNeeded: s.left)); Guest.w32(p + 4, UInt32(truncatingIfNeeded: s.top))
            Guest.w32(p + 8, UInt32(truncatingIfNeeded: s.right)); Guest.w32(p + 12, UInt32(truncatingIfNeeded: s.bottom))
            call.ret(D3D_OK) } }
        case "GetTransform": return { c in
            let call = GuestCall(c)
            for k in 0 ..< 16 { Guest.wf(call[2] + 4 * UInt32(k), k % 5 == 0 ? 1 : 0) }
            call.ret(D3D_OK) }
        case "SetRenderState": return { c in D3D9Bindings.dev(c) { d, call in if call[1] < 256 { d.renderStates[Int(call[1])] = call[2] }; call.ret(D3D_OK) } }
        case "GetRenderState": return { c in D3D9Bindings.dev(c) { d, call in Guest.out(call[2], call[1] < 256 ? d.renderStates[Int(call[1])] : 0); call.ret(D3D_OK) } }
        case "SetSamplerState": return { c in D3D9Bindings.dev(c) { d, call in
            if call[1] < 16, call[2] < 14 { d.samplerStates[Int(call[1])][Int(call[2])] = call[3] }
            call.ret(D3D_OK) } }
        case "GetSamplerState": return { c in D3D9Bindings.dev(c) { d, call in
            Guest.out(call[3], call[1] < 16 && call[2] < 14 ? d.samplerStates[Int(call[1])][Int(call[2])] : 0)
            call.ret(D3D_OK) } }
        case "SetTextureStageState": return { c in D3D9Bindings.dev(c) { d, call in
            if call[1] < 8, call[2] < 33 { d.stageStates[Int(call[1])][Int(call[2])] = call[3] }
            call.ret(D3D_OK) } }
        case "GetTextureStageState": return { c in D3D9Bindings.dev(c) { d, call in
            Guest.out(call[3], call[1] < 8 && call[2] < 33 ? d.stageStates[Int(call[1])][Int(call[2])] : 0)
            call.ret(D3D_OK) } }
        case "SetTexture": return { c in D3D9Bindings.dev(c) { d, call in
            if call[1] < 16 { d.textures[Int(call[1])] = D3DRegistry.object(call[2], as: D3DTexture.self) }
            call.ret(D3D_OK) } }
        case "GetTexture": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[2], call[1] < 16 ? d.textures[Int(call[1])] : nil); call.ret(D3D_OK) } }
        case "ValidateDevice": return { c in let call = GuestCall(c); Guest.out(call[1], 1); call.ret(D3D_OK) }
        case "SetStreamSource": return { c in D3D9Bindings.dev(c) { d, call in
            if call[1] < 16 { d.streams[Int(call[1])] = (D3DRegistry.object(call[2], as: D3DBuffer.self), Int(call[3]), Int(call[4])) }
            call.ret(D3D_OK) } }
        case "GetStreamSource": return { c in D3D9Bindings.dev(c) { d, call in
            let s = d.streams[Int(call[1] & 15)]
            D3D9Bindings.give(call[2], s.buffer); Guest.out(call[3], UInt32(s.offset)); Guest.out(call[4], UInt32(s.stride))
            call.ret(D3D_OK) } }
        case "SetStreamSourceFreq": return { c in
            let call = GuestCall(c)
            if call[2] != 1 { LogOnce.log("stream-frequency", "Direct3D: SetStreamSourceFreq(\(call[1]), 0x\(String(call[2], radix: 16))) (instancing) is not implemented") }
            call.ret(D3D_OK) }
        case "SetIndices": return { c in D3D9Bindings.dev(c) { d, call in d.indices = D3DRegistry.object(call[1], as: D3DBuffer.self); call.ret(D3D_OK) } }
        case "GetIndices": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[1], d.indices); call.ret(D3D_OK) } }
        case "CreateVertexDeclaration": return { c in
            let call = GuestCall(c)
            Guest.out(call[2], D3DVertexDeclaration(address: call[1]).guest)
            call.ret(D3D_OK) }
        case "SetVertexDeclaration": return { c in D3D9Bindings.dev(c) { d, call in d.declaration = D3DRegistry.object(call[1], as: D3DVertexDeclaration.self); call.ret(D3D_OK) } }
        case "GetVertexDeclaration": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[1], d.declaration); call.ret(D3D_OK) } }
        case "SetFVF": return { c in D3D9Bindings.dev(c) { d, call in d.fvf = call[1]; if call[1] != 0 { d.declaration = nil }; call.ret(D3D_OK) } }
        case "GetFVF": return { c in D3D9Bindings.dev(c) { d, call in Guest.out(call[1], d.fvf); call.ret(D3D_OK) } }
        case "CreateVertexShader", "CreatePixelShader": return { c in
            let call = GuestCall(c)
            let kind: D3DKind = Guest.r32(call[1]) >> 16 == 0xFFFE ? .vertexShader : .pixelShader
            do {
                let shader = try D3DShaderObject(bytes: D3D9Bindings.shaderBytes(call[1]), kind: kind)
                Guest.out(call[2], shader.guest)
                call.ret(D3D_OK)
            } catch {
                coi_log_text("Direct3D: Create\(kind == .vertexShader ? "Vertex" : "Pixel")Shader failed: \(error)")
                Guest.out(call[2], 0)
                call.ret(D3DERR_INVALIDCALL)
            } }
        case "SetVertexShader": return { c in D3D9Bindings.dev(c) { d, call in d.vertexShader = D3DRegistry.object(call[1], as: D3DShaderObject.self); call.ret(D3D_OK) } }
        case "GetVertexShader": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[1], d.vertexShader); call.ret(D3D_OK) } }
        case "SetPixelShader": return { c in D3D9Bindings.dev(c) { d, call in d.pixelShader = D3DRegistry.object(call[1], as: D3DShaderObject.self); call.ret(D3D_OK) } }
        case "GetPixelShader": return { c in D3D9Bindings.dev(c) { d, call in D3D9Bindings.give(call[1], d.pixelShader); call.ret(D3D_OK) } }
        case "SetVertexShaderConstantF": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(4 * call[3]) where 4 * Int(call[1]) + k < d.vsFloat.count { d.vsFloat[4 * Int(call[1]) + k] = Guest.rf(call[2] + 4 * UInt32(k)) }
            call.ret(D3D_OK) } }
        case "SetPixelShaderConstantF": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(4 * call[3]) where 4 * Int(call[1]) + k < d.psFloat.count { d.psFloat[4 * Int(call[1]) + k] = Guest.rf(call[2] + 4 * UInt32(k)) }
            call.ret(D3D_OK) } }
        case "SetVertexShaderConstantI": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(4 * call[3]) where 4 * Int(call[1]) + k < d.vsInt.count { d.vsInt[4 * Int(call[1]) + k] = Int32(bitPattern: Guest.r32(call[2] + 4 * UInt32(k))) }
            call.ret(D3D_OK) } }
        case "SetPixelShaderConstantI": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(4 * call[3]) where 4 * Int(call[1]) + k < d.psInt.count { d.psInt[4 * Int(call[1]) + k] = Int32(bitPattern: Guest.r32(call[2] + 4 * UInt32(k))) }
            call.ret(D3D_OK) } }
        case "SetVertexShaderConstantB": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(call[3]) where Int(call[1]) + k < 16 { d.vsBool[Int(call[1]) + k] = Int32(bitPattern: Guest.r32(call[2] + 4 * UInt32(k))) }
            call.ret(D3D_OK) } }
        case "SetPixelShaderConstantB": return { c in D3D9Bindings.dev(c) { d, call in
            for k in 0 ..< Int(call[3]) where Int(call[1]) + k < 16 { d.psBool[Int(call[1]) + k] = Int32(bitPattern: Guest.r32(call[2] + 4 * UInt32(k))) }
            call.ret(D3D_OK) } }
        case "DrawPrimitive": return { c in D3D9Bindings.dev(c) { d, call in
            d.draw(primitive: call[1], primitiveCount: Int(call[3]), indices: .none, baseVertex: 0, startVertex: Int(call[2]), userVertices: nil)
            call.ret(D3D_OK) } }
        case "DrawIndexedPrimitive": return { c in D3D9Bindings.dev(c) { d, call in
            // (type, baseVertexIndex, minIndex, numVertices, startIndex, primitiveCount)
            guard let ib = d.indices else { call.ret(D3DERR_INVALIDCALL); return }
            d.draw(primitive: call[1], primitiveCount: Int(call[6]), indices: .buffer(ib, startIndex: Int(call[5])),
                   baseVertex: Int(call.int(2)), startVertex: 0, userVertices: nil)
            call.ret(D3D_OK) } }
        case "DrawPrimitiveUP": return { c in D3D9Bindings.dev(c) { d, call in
            // (type, primitiveCount, data, stride)
            let count = D3D9Device.vertexCount(call[1], Int(call[2]))
            d.draw(primitive: call[1], primitiveCount: Int(call[2]), indices: .none, baseVertex: 0, startVertex: 0,
                   userVertices: (call[3], Int(call[4]), count))
            d.streams[0] = (nil, 0, 0)
            call.ret(D3D_OK) } }
        case "DrawIndexedPrimitiveUP": return { c in D3D9Bindings.dev(c) { d, call in
            // (type, minIndex, numVertices, primitiveCount, indexData, indexFormat, vertexData, stride)
            d.draw(primitive: call[1], primitiveCount: Int(call[4]), indices: .guest(address: call[5], format: call[6]), baseVertex: 0,
                   startVertex: 0, userVertices: (call[7], Int(call[8]), Int(call[2] + call[3])))
            d.streams[0] = (nil, 0, 0)
            d.indices = nil
            call.ret(D3D_OK) } }
        case "CreateQuery": return { c in
            let call = GuestCall(c)
            if call[2] != 0 { Guest.w32(call[2], D3DQuery(type: call[1]).guest) }
            call.ret(D3D_OK) }
        case "CreateStateBlock": return { c in let call = GuestCall(c); Guest.out(call[2], D3DStateBlock().guest); call.ret(D3D_OK) }
        case "BeginStateBlock": return { c in GuestCall(c).ret(D3D_OK) }
        case "EndStateBlock": return { c in let call = GuestCall(c); Guest.out(call[1], D3DStateBlock().guest); call.ret(D3D_OK) }
        case "StretchRect": return { c in D3D9Bindings.dev(c) { d, call in
            // (source, sourceRect, destination, destinationRect, filter)
            guard let source = D3DRegistry.object(call[1], as: D3DSurface.self),
                  let destination = D3DRegistry.object(call[3], as: D3DSurface.self) else { call.ret(D3DERR_INVALIDCALL); return }
            let done = d.stretchRect(source: source, sourceRect: call[2], destination: destination, destinationRect: call[4], filter: call[5])
            call.ret(done ? D3D_OK : D3DERR_INVALIDCALL) } }
        case "UpdateSurface", "UpdateTexture", "GetRenderTargetData", "GetFrontBufferData", "ColorFill":
            return { c in
                LogOnce.log("device-\(coi_native_name().map { String(cString: $0) } ?? "")",
                            "Direct3D: \(coi_native_name().map { String(cString: $0) } ?? "a copy") is not implemented yet")
                GuestCall(c).ret(D3D_OK) }
        default: return nil
        }
    }

    /// Copies a shader's token stream (to its end token) out of guest memory.
    static func shaderBytes(_ address: UInt32) -> [UInt8] {
        var n: UInt32 = 1
        while n < 65536 {
            let token = Guest.r32(address + 4 * n)
            if token == 0x0000_FFFF { break }
            n += token & 0xFFFF == 0xFFFE ? (token >> 16) + 1 : 1
        }
        return Guest.bytes(address, Int(4 * (n + 1)))
    }

    // MARK: Resources

    private static func chain(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3DSwapChain, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let s = D3DRegistry.object(call[0], as: D3DSwapChain.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(s, call)
    }


    private static func buf(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3DBuffer, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let b = D3DRegistry.object(call[0], as: D3DBuffer.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(b, call)
    }


    private static func surf(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3DSurface, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let s = D3DRegistry.object(call[0], as: D3DSurface.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(s, call)
    }


    private static func tex(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3DTexture, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let t = D3DRegistry.object(call[0], as: D3DTexture.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(t, call)
    }


    private static func texture(_ name: String, _ kind: D3DKind) -> coi_fn? {
        switch (name, kind) {
        case ("GetLevelCount", _): return { c in D3D9Bindings.tex(c) { t, call in call.ret(UInt32(t.levels)) } }
        case ("GetType", _): return { c in D3D9Bindings.tex(c) { t, call in call.ret(t.shape == .cube ? 5 : t.shape == .volume ? 4 : 3) } }
        case ("GetLOD", _), ("SetLOD", _): return { c in GuestCall(c).ret(0) }
        case ("AddDirtyRect", _), ("AddDirtyBox", _), ("SetAutoGenFilterType", _): return { c in GuestCall(c).ret(D3D_OK) }
        case ("GetAutoGenFilterType", _): return { c in GuestCall(c).ret(2) }
        case ("GenerateMipSubLevels", _): return { c in D3D9Bindings.tex(c) { t, call in t.mipmapsDirty = true; call.retVoid() } }
        case ("GetLevelDesc", .volumeTexture): return { c in D3D9Bindings.tex(c) { t, call in
            let l = Int(call[1]), out = call[2]
            let fields: [UInt32] = [t.format, 2, t.usage, t.pool, UInt32(t.levelWidth(l)), UInt32(t.levelHeight(l)), UInt32(t.levelDepth(l))]
            for (k, f) in fields.enumerated() { Guest.w32(out + 4 * UInt32(k), f) }
            call.ret(D3D_OK) } }
        case ("GetLevelDesc", _): return { c in D3D9Bindings.tex(c) { t, call in
            let l = Int(call[1])
            D3D9Bindings.writeSurfaceDesc(call[2], format: t.format, usage: t.usage, pool: t.pool, width: t.levelWidth(l), height: t.levelHeight(l))
            call.ret(D3D_OK) } }
        case ("LockRect", .texture): return { c in D3D9Bindings.tex(c) { t, call in
            let (pitch, bits) = t.lock(face: 0, level: Int(call[1]), rect: call[3])
            Guest.w32(call[2], pitch); Guest.w32(call[2] + 4, bits)
            call.ret(D3D_OK) } }
        case ("UnlockRect", .texture): return { c in D3D9Bindings.tex(c) { t, call in t.unlock(face: 0, level: Int(call[1])); call.ret(D3D_OK) } }
        case ("LockRect", .cubeTexture): return { c in D3D9Bindings.tex(c) { t, call in
            let (pitch, bits) = t.lock(face: Int(call[1] % 6), level: Int(call[2]), rect: call[4])
            Guest.w32(call[3], pitch); Guest.w32(call[3] + 4, bits)
            call.ret(D3D_OK) } }
        case ("UnlockRect", .cubeTexture): return { c in D3D9Bindings.tex(c) { t, call in t.unlock(face: Int(call[1] % 6), level: Int(call[2])); call.ret(D3D_OK) } }
        case ("LockBox", _): return { c in D3D9Bindings.tex(c) { t, call in
            let l = Int(call[1]), pitch = t.info.pitch(width: t.levelWidth(l))
            Guest.w32(call[2], UInt32(pitch)); Guest.w32(call[2] + 4, UInt32(pitch * t.info.rows(height: t.levelHeight(l))))
            Guest.w32(call[2] + 8, t.memory(face: 0, level: l))
            call.ret(D3D_OK) } }
        case ("UnlockBox", _): return { c in D3D9Bindings.tex(c) { t, call in t.unlock(face: 0, level: Int(call[1])); call.ret(D3D_OK) } }
        case ("GetSurfaceLevel", _): return { c in D3D9Bindings.tex(c) { t, call in
            let s = t.surface(face: 0, level: Int(call[1]))
            _ = s.addRef()
            Guest.out(call[2], s.guest)
            call.ret(D3D_OK) } }
        case ("GetCubeMapSurface", _): return { c in D3D9Bindings.tex(c) { t, call in
            let s = t.surface(face: Int(call[1] % 6), level: Int(call[2]))
            _ = s.addRef()
            Guest.out(call[3], s.guest)
            call.ret(D3D_OK) } }
        default: return nil
        }
    }

    static func writeSurfaceDesc(_ out: UInt32, format: UInt32, usage: UInt32, pool: UInt32, width: Int, height: Int) {
        let fields: [UInt32] = [format, 1, usage, pool, 0, 0, UInt32(width), UInt32(height)]
        for (k, f) in fields.enumerated() { Guest.w32(out + 4 * UInt32(k), f) }
    }

    private static func surface(_ name: String) -> coi_fn? {
        switch name {
        case "GetType": return { c in GuestCall(c).ret(1) }
        case "GetDesc": return { c in D3D9Bindings.surf(c) { s, call in
            let t = s.texture
            D3D9Bindings.writeSurfaceDesc(call[1], format: s.format, usage: t?.usage ?? 0, pool: t?.pool ?? 0, width: s.width, height: s.height)
            call.ret(D3D_OK) } }
        case "LockRect": return { c in D3D9Bindings.surf(c) { s, call in
            guard let t = s.texture else { call.ret(D3DERR_INVALIDCALL); return }
            let (pitch, bits) = t.lock(face: s.face, level: s.level, rect: call[2])
            Guest.w32(call[1], pitch); Guest.w32(call[1] + 4, bits)
            call.ret(D3D_OK) } }
        case "UnlockRect": return { c in D3D9Bindings.surf(c) { s, call in s.texture?.unlock(face: s.face, level: s.level); call.ret(D3D_OK) } }
        case "GetContainer": return { c in D3D9Bindings.surf(c) { s, call in
            D3D9Bindings.give(call[2], s.container ?? D3D9Device.current)
            call.ret(D3D_OK) } }
        case "GetDC": return { c in GuestCall(c).ret(D3DERR_INVALIDCALL) }
        case "ReleaseDC": return { c in GuestCall(c).ret(D3D_OK) }
        default: return nil
        }
    }

    private static func buffer(_ name: String, _ kind: D3DKind) -> coi_fn? {
        switch name {
        case "GetType": return { c in
            let call = GuestCall(c)
            call.ret(D3DRegistry.object(call[0])?.kind == .vertexBuffer ? 6 : 7) }
        case "Lock": return { c in D3D9Bindings.buf(c) { b, call in
            Guest.w32(call[3], b.lock(offset: Int(call[1]), size: Int(call[2]), flags: call[4]))
            call.ret(D3D_OK) } }
        case "Unlock": return { c in D3D9Bindings.buf(c) { b, call in b.unlock(); call.ret(D3D_OK) } }
        case "GetDesc": return { c in D3D9Bindings.buf(c) { b, call in
            let fields: [UInt32] = b.kind == .vertexBuffer ? [1, 6, b.usage, b.pool, UInt32(b.size), b.format]
                : [b.format, 7, b.usage, b.pool, UInt32(b.size)]
            for (k, f) in fields.enumerated() { Guest.w32(call[1] + 4 * UInt32(k), f) }
            call.ret(D3D_OK) } }
        default: return nil
        }
    }

    private static func query(_ name: String) -> coi_fn? {
        switch name {
        case "Issue": return { c in GuestCall(c).ret(D3D_OK) }
        case "GetDataSize": return { c in GuestCall(c).ret(4) }
        case "GetType": return { c in let call = GuestCall(c); call.ret(D3DRegistry.object(call[0], as: D3DQuery.self)?.type ?? 0) }
        case "GetData": return { c in
            // Events report done; occlusion queries report pixels drawn.
            let call = GuestCall(c)
            let q = D3DRegistry.object(call[0], as: D3DQuery.self)
            if call[1] != 0, call[2] >= 4 { Guest.w32(call[1], q?.type == 9 ? 1000 : 1) }
            call.ret(D3D_OK) }
        default: return nil
        }
    }

    private static func swapChain(_ name: String) -> coi_fn? {
        switch name {
        case "Present": return { c in D3D9Bindings.chain(c) { s, call in D3D9Device.current?.present(s); call.ret(D3D_OK) } }
        case "GetBackBuffer": return { c in D3D9Bindings.chain(c) { s, call in D3D9Bindings.give(call[3], s.backBuffer); call.ret(D3D_OK) } }
        case "GetPresentParameters": return { c in D3D9Bindings.chain(c) { s, call in
            for (k, v) in s.presentParameters.enumerated() { Guest.w32(call[1] + 4 * UInt32(k), v) }
            call.ret(D3D_OK) } }
        case "GetDisplayMode": return { c in let call = GuestCall(c); D3D9Bindings.writeMode(call[1], D3D9Bindings.displayMode); call.ret(D3D_OK) }
        case "GetRasterStatus": return { c in let call = GuestCall(c); Guest.w32(call[1], 0); Guest.w32(call[1] + 4, 0); call.ret(D3D_OK) }
        default: return nil
        }
    }
}
