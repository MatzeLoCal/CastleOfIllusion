import Foundation

/// ID3DXEffect on the Swift device.
///
/// Parameters keep their current value as bytes in the effect file's layout (numbers row-major,
/// one u32 per object element, a texture element holding the game's texture pointer), all in one
/// buffer. BeginPass sets the pass's render states and shaders; it and CommitChanges then upload
/// what the pass's two shaders read, guided by each shader's constant table:
/// - float registers by the constant's class (a matrix-columns constant gets the transpose),
/// - bool and int registers per element,
/// - samplers: the texture named by the sampler's `Texture` state, and its sampler states,
/// - preshaders: inputs packed like constants, outputs into the listed register ranges.
///
/// What to upload is worked out once per shader when the effect is created (`D3DXUploadPlan`):
/// a list of (destination component ← source byte) copies, the sampler bindings, the preshader.
/// Uploads run before every draw, so they must not allocate.
///
/// Handles are opaque values in 0xFF000000–0xFFDFFFFF, an unmapped guest range, so a handle can be
/// told from a name string: D3DX accepts parameter names wherever it takes a handle.
final class D3DXEffect: D3DObject {
    let file: D3DXEffectFile
    /// Every parameter's value, back to back; parameter p starts at `valueOffsets[p]`.
    private var data: [UInt8]
    private let valueOffsets: [Int]
    private let valueSizes: [Int]
    private var shaders: [UInt32: D3DShaderObject] = [:]

    private struct Binding {
        var parameter: Int
        var constant: D3DXConstantTable.Constant
    }

    private(set) var technique = 0
    private var activePass: Int?
    private var savedState: (render: [UInt32], samplers: [[UInt32]], vs: D3DShaderObject?, ps: D3DShaderObject?)?

    // Handles.
    private enum Storage { case parameter(Int), annotation(Int) }
    private struct View {
        var storage: Storage
        var type: D3DXEffectFile.TypeInfo
        var offset: Int
        var element: Int?
    }
    private var views: [View] = []
    private var elementViews: [Int: Int] = [:]   // (parameter << 16 | element) → view
    private var annotations: [(type: D3DXEffectFile.TypeInfo, value: [UInt8])] = []
    private var parameterAnnotations: [[Int]] = []
    private var techniqueAnnotations: [[Int]] = []
    private var passAnnotations: [[[Int]]] = []
    private var guestNames: [String: UInt32] = [:]

    private static let handleBase: UInt32 = 0xFF00_0000
    private static func handle(_ type: UInt32, _ index: Int) -> UInt32 { D3DXEffect.handleBase | type << 20 | UInt32(index) }

    init(file: D3DXEffectFile) {
        self.file = file
        var data: [UInt8] = [], offsets: [Int] = [], sizes: [Int] = []
        for p in file.parameters {
            // Objects hold one u32 per element; textures start empty (the file holds an object id).
            var bytes = p.type.parameterClass == .object ? [UInt8](repeating: 0, count: 4 * max(p.type.elements, 1)) : p.value
            if bytes.count % 4 != 0 { bytes += [UInt8](repeating: 0, count: 4 - bytes.count % 4) }
            offsets.append(data.count)
            sizes.append(bytes.count)
            data += bytes
        }
        self.data = data
        valueOffsets = offsets
        valueSizes = sizes
        super.init(kind: .effect)
        for (i, p) in file.parameters.enumerated() {
            views.append(View(storage: .parameter(i), type: p.type, offset: 0, element: nil))
            parameterAnnotations.append(p.annotations.map(addAnnotation))
        }
        for t in file.techniques {
            techniqueAnnotations.append(t.annotations.map(addAnnotation))
            passAnnotations.append(t.passes.map { $0.annotations.map(addAnnotation) })
        }
        // Shaders, and what each one reads.
        for (id, object) in file.objects {
            guard case .shader(let bytes) = object else { continue }
            let kind: D3DKind = bytes.count > 3 && bytes[2] == 0xFE && bytes[3] == 0xFF ? .vertexShader : .pixelShader
            do {
                let shader = try D3DShaderObject(bytes: bytes, kind: kind)
                shaders[id] = shader
                shader.uploadPlan = makePlan(shader)
            } catch {
                coi_log_text("D3DXEffect: shader object \(id) does not decode: \(error)")
            }
        }
        precompileShaders()
    }

    /// Queues the variants each pass will most likely draw with: the vertex shader with float
    /// inputs (and, when it reads BLENDINDICES, with integer ones, as UBYTE4 arrives), the pixel
    /// shader with the varyings that vertex shader writes, with and without the alpha test.
    private func precompileShaders() {
        for technique in file.techniques {
            for pass in technique.passes {
                func shader(_ op: D3DXEffectStateOperation) -> D3DShaderObject? {
                    pass.states.first { $0.operation == op.rawValue }.flatMap { shaders[$0.objectID] }
                }
                guard let vs = shader(.vertexShader), let ps = shader(.pixelShader) else { continue }
                vs.precompile(MSLShaderTranslator.Options())
                if vs.base.vertexInputs.values.contains(where: { $0.usage == 2 }) {
                    var integer = MSLShaderTranslator.Options()
                    integer.vertexAttributes = vs.base.vertexInputs.mapValues { $0.usage == 2 ? .unsignedInteger : .float }
                    vs.precompile(integer)
                }
                var options = MSLShaderTranslator.Options()
                options.availableVaryings = vs.base.varyings
                ps.precompile(options)
                if pass.states.contains(where: { $0.operation == D3DXEffectStateOperation.alphaTestEnable.rawValue && $0.uintValue != 0 }) {
                    options.alphaTest = true
                    ps.precompile(options)
                }
            }
        }
    }

    private func addAnnotation(_ a: D3DXEffectFile.Annotation) -> Int {
        annotations.append((a.type, a.value))
        views.append(View(storage: .annotation(annotations.count - 1), type: a.type, offset: 0, element: nil))
        return views.count - 1
    }

    private func guestName(_ text: String) -> UInt32 {
        if let a = guestNames[text] { return a }
        let a = Guest.string(text)
        guestNames[text] = a
        return a
    }

    // MARK: Handles

    private func isHandle(_ h: UInt32) -> Bool { h >= D3DXEffect.handleBase && h < 0xFFE0_0000 }

    /// A parameter (or annotation) view from a handle or a name, optionally inside a parent struct.
    private func view(_ h: UInt32) -> Int? {
        if h == 0 { return nil }
        if isHandle(h) {
            let type = (h >> 20) & 0xF, index = Int(h & 0xF_FFFF)
            return (type == 1 || type == 4) && index < views.count ? index : nil
        }
        return parameter(named: String(cString: coi_str(h)))
    }

    private func parameter(named name: String) -> Int? {
        if let open = name.firstIndex(of: "["), name.hasSuffix("]"),
           let element = Int(name[name.index(after: open) ..< name.index(before: name.endIndex)]),
           let p = file.parameterIndex(named: String(name[..<open])) {
            return elementView(parameter: p, element: element)
        }
        return file.parameterIndex(named: name)
    }

    private func elementView(parameter p: Int, element: Int) -> Int? {
        let type = file.parameters[p].type
        guard element < max(type.elements, 1) else { return nil }
        if let v = elementViews[p << 16 | element] { return v }
        var t = type
        t.elements = 0
        views.append(View(storage: .parameter(p), type: t, offset: element * type.elementSize, element: element))
        elementViews[p << 16 | element] = views.count - 1
        return views.count - 1
    }

    private func technique(_ h: UInt32) -> Int? {
        if h == 0 { return nil }
        if isHandle(h) {
            let index = Int(h & 0xF_FFFF)
            return (h >> 20) & 0xF == 2 && index < file.techniques.count ? index : nil
        }
        let name = String(cString: coi_str(h))
        return file.techniques.firstIndex { $0.name == name }
    }

    private func pass(_ h: UInt32) -> (Int, Int)? {
        guard isHandle(h), (h >> 20) & 0xF == 3 else { return nil }
        let t = Int((h >> 8) & 0xFFF), p = Int(h & 0xFF)
        return t < file.techniques.count && p < file.techniques[t].passes.count ? (t, p) : nil
    }

    // MARK: Values

    /// Reads the view's numbers as floats (bools and ints converted).
    private func floats(_ v: View) -> [Float] {
        let count = v.type.parameterClass == .object ? 0 : v.type.totalSize / 4
        return (0 ..< count).map { k -> Float in
            let bits = rawValue(v, k)
            return v.type.type == .float ? Float(bitPattern: bits) : Float(Int32(bitPattern: bits))
        }
    }

    private func rawValue(_ v: View, _ k: Int) -> UInt32 {
        switch v.storage {
        case .parameter(let p):
            let offset = v.offset + 4 * k
            guard offset + 4 <= valueSizes[p] else { return 0 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: valueOffsets[p] + offset, as: UInt32.self) }
        case .annotation(let a): return littleEndian(annotations[a].value, v.offset + 4 * k)
        }
    }

    /// Writes numbers into the view, converting to the parameter's type.
    private func write(_ v: View, at k: Int, float value: Float) {
        guard case .parameter(let p) = v.storage, v.type.parameterClass != .object, 4 * k < v.type.totalSize else { return }
        let bits: UInt32
        switch v.type.type {
        case .float: bits = value.bitPattern
        case .bool: bits = value != 0 ? 1 : 0
        default: bits = UInt32(bitPattern: Int32(value.isFinite ? value : 0))
        }
        store(p, v.offset + 4 * k, bits)
    }

    private func write(_ v: View, at k: Int, int value: Int32) {
        guard case .parameter(let p) = v.storage, v.type.parameterClass != .object, 4 * k < v.type.totalSize else { return }
        let bits: UInt32
        switch v.type.type {
        case .float: bits = Float(value).bitPattern
        case .bool: bits = value != 0 ? 1 : 0
        default: bits = UInt32(bitPattern: value)
        }
        store(p, v.offset + 4 * k, bits)
    }

    private func store(_ p: Int, _ offset: Int, _ bits: UInt32) {
        guard offset + 4 <= valueSizes[p] else { return }
        let at = valueOffsets[p] + offset
        data.withUnsafeMutableBytes { $0.storeBytes(of: bits, toByteOffset: at, as: UInt32.self) }
    }

    // MARK: Uploads to the device

    /// The copies that put a parameter into registers as the constant table describes (also used
    /// for the preshader input table): a matrix-rows constant takes one register per row, a
    /// matrix-columns constant one per column (the transpose), a scalar or vector one per element.
    private func copies(_ b: Binding, registerLimit: Int) -> [D3DXUploadPlan.Copy] {
        let type = file.parameters[b.parameter].type
        guard type.parameterClass != .object else { return [] }
        let integer = type.type != .float
        let count = type.totalSize / 4, base = valueOffsets[b.parameter]
        let rows = max(b.constant.type.rows, 1), columns = max(b.constant.type.columns, 1)
        let perElement = max(type.rows * type.columns, 1)
        var result: [D3DXUploadPlan.Copy] = []
        var register = b.constant.registerIndex
        let end = min(b.constant.registerIndex + b.constant.registerCount, registerLimit)
        func source(_ e: Int, _ r: Int, _ c: Int) -> Int32 {
            let k = e * perElement + r * type.columns + c
            return k < count ? Int32(base + 4 * k) : -1
        }
        func add(_ sources: [Int32]) {
            for (c, s) in sources.prefix(4).enumerated() {
                result.append(.init(destination: Int32(4 * register + c), source: s, integer: integer))
            }
            register += 1
        }
        for e in 0 ..< max(type.elements, 1) {
            switch b.constant.type.parameterClass {
            case 2:
                for r in 0 ..< rows where register < end { add((0 ..< columns).map { source(e, r, $0) }) }
            case 3:
                for c in 0 ..< columns where register < end { add((0 ..< rows).map { source(e, $0, c) }) }
            default:
                if register < end { add((0 ..< min(columns * rows, 4)).map { k in source(e, k / type.columns, k % type.columns) }) }
            }
        }
        return result
    }

    private func makePlan(_ shader: D3DShaderObject) -> D3DXUploadPlan {
        let plan = D3DXUploadPlan()
        let floatRegisters = shader.kind == .vertexShader ? 256 : 224
        for c in shader.shader.constants?.constants ?? [] {
            guard let p = file.parameterIndex(named: c.name) else { continue }
            let b = Binding(parameter: p, constant: c)
            let type = file.parameters[p].type
            switch c.registerSet {
            case .float4:
                plan.floats += copies(b, registerLimit: floatRegisters)
            case .int4:
                plan.ints += copies(b, registerLimit: 16)
            case .bool:
                let perElement = max(type.rows * type.columns, 1), count = type.totalSize / 4
                for e in 0 ..< c.registerCount where c.registerIndex + e < 16 {
                    let k = e * perElement
                    plan.bools.append(.init(destination: Int32(c.registerIndex + e), source: k < count ? Int32(valueOffsets[p] + 4 * k) : -1,
                                            integer: type.type != .float))
                }
            case .sampler:
                for (e, states) in file.parameters[p].samplerStates.enumerated() where e < c.registerCount && c.registerIndex + e < 16 {
                    var sampler = D3DXUploadPlan.Sampler(stage: c.registerIndex + e, texture: -1, states: [])
                    for state in states {
                        guard let op = D3DXEffectStateOperation(rawValue: state.operation) else {
                            LogOnce.log("fx-sampler-op-\(state.operation)", "D3DXEffect: sampler state operation \(state.operation) is not supported")
                            continue
                        }
                        if op == .texture {
                            if case .parameterReference(let name)? = file.objects[state.objectID], let t = file.parameterIndex(named: name) {
                                sampler.texture = valueOffsets[t]
                            }
                        } else if let s = op.samplerState {
                            sampler.states.append((Int(s), state.uintValue))
                        }
                    }
                    plan.samplers.append(sampler)
                }
            }
        }
        if let preshader = shader.shader.preshader {
            let state = D3DXPreshaderState(preshader)
            for c in preshader.inputs.constants where c.registerSet == .float4 {
                guard let p = file.parameterIndex(named: c.name) else { continue }
                plan.preshaderInputs += copies(Binding(parameter: p, constant: c), registerLimit: state.inputCount / 4)
            }
            plan.preshader = state
        }
        return plan
    }

    /// Before a draw: the shader's constants, samplers and preshader outputs into the device.
    private func upload(_ shader: D3DShaderObject, to device: D3D9Device) {
        guard let plan = shader.uploadPlan else { return }
        let vertex = shader.kind == .vertexShader
        data.withUnsafeBytes { source in
            @inline(__always) func float(_ c: D3DXUploadPlan.Copy) -> Float {
                if c.source < 0 { return 0 }
                return c.integer ? Float(source.loadUnaligned(fromByteOffset: Int(c.source), as: Int32.self))
                    : source.loadUnaligned(fromByteOffset: Int(c.source), as: Float.self)
            }
            @inline(__always) func int(_ c: D3DXUploadPlan.Copy) -> Int32 {
                if c.source < 0 { return 0 }
                return c.integer ? source.loadUnaligned(fromByteOffset: Int(c.source), as: Int32.self)
                    : D3DXUploadPlan.int32(source.loadUnaligned(fromByteOffset: Int(c.source), as: Float.self))
            }
            if !plan.floats.isEmpty {
                let write = { (d: inout UnsafeMutableBufferPointer<Float>) in for c in plan.floats { d[Int(c.destination)] = float(c) } }
                if vertex { device.vsFloat.withUnsafeMutableBufferPointer(write) } else { device.psFloat.withUnsafeMutableBufferPointer(write) }
            }
            if !plan.ints.isEmpty {
                let write = { (d: inout UnsafeMutableBufferPointer<Int32>) in for c in plan.ints { d[Int(c.destination)] = int(c) } }
                if vertex { device.vsInt.withUnsafeMutableBufferPointer(write) } else { device.psInt.withUnsafeMutableBufferPointer(write) }
            }
            if !plan.bools.isEmpty {
                let write = { (d: inout UnsafeMutableBufferPointer<Int32>) in
                    for c in plan.bools { d[Int(c.destination)] = (c.integer ? int(c) != 0 : float(c) != 0) ? 1 : 0 }
                }
                if vertex { device.vsBool.withUnsafeMutableBufferPointer(write) } else { device.psBool.withUnsafeMutableBufferPointer(write) }
            }
            if !plan.preshaderInputs.isEmpty {
                plan.preshader?.withInput { input in
                    for c in plan.preshaderInputs where Int(c.destination) < input.count { input[Int(c.destination)] = float(c) }
                }
            }
            for sampler in plan.samplers {
                if sampler.texture >= 0 {
                    let pointer = source.loadUnaligned(fromByteOffset: sampler.texture, as: UInt32.self)
                    device.textures[sampler.stage] = D3DRegistry.object(pointer, as: D3DTexture.self)
                }
                for (state, value) in sampler.states { device.samplerStates[sampler.stage][state] = value }
            }
        }
        guard plan.preshader != nil else { return }
        plan.preshader!.run()
        if vertex {
            device.vsFloat.withUnsafeMutableBufferPointer { f in device.vsInt.withUnsafeMutableBufferPointer { i in
                device.vsBool.withUnsafeMutableBufferPointer { b in plan.preshader!.copyOutputs(floats: f, ints: i, bools: b) } } }
        } else {
            device.psFloat.withUnsafeMutableBufferPointer { f in device.psInt.withUnsafeMutableBufferPointer { i in
                device.psBool.withUnsafeMutableBufferPointer { b in plan.preshader!.copyOutputs(floats: f, ints: i, bools: b) } } }
        }
    }

    // MARK: Passes

    func begin(flags: UInt32) -> Int {
        if flags & 1 == 0, let device = D3D9Device.current {
            savedState = (device.renderStates, device.samplerStates, device.vertexShader, device.pixelShader)
        }
        return file.techniques.isEmpty ? 0 : file.techniques[technique].passes.count
    }

    func beginPass(_ index: Int) -> Bool {
        guard let device = D3D9Device.current, technique < file.techniques.count,
              index < file.techniques[technique].passes.count else { return false }
        activePass = index
        for state in file.techniques[technique].passes[index].states {
            guard let op = D3DXEffectStateOperation(rawValue: state.operation) else {
                LogOnce.log("fx-pass-op-\(state.operation)", "D3DXEffect: pass state operation \(state.operation) is not supported")
                continue
            }
            switch op {
            case .vertexShader: device.vertexShader = shaders[state.objectID]
            case .pixelShader: device.pixelShader = shaders[state.objectID]
            default:
                if let rs = op.renderState { device.renderStates[Int(rs)] = state.uintValue }
            }
        }
        commitChanges()
        return true
    }

    func commitChanges() {
        guard let device = D3D9Device.current, activePass != nil else { return }
        if let vs = device.vertexShader { upload(vs, to: device) }
        if let ps = device.pixelShader { upload(ps, to: device) }
    }

    func endPass() { activePass = nil }

    func end() {
        activePass = nil
        guard let saved = savedState, let device = D3D9Device.current else { return }
        device.renderStates = saved.render
        device.samplerStates = saved.samplers
        device.vertexShader = saved.vs
        device.pixelShader = saved.ps
        savedState = nil
    }

    // MARK: COM handlers

    static func handler(_ method: String) -> coi_fn? {
        switch method {
        case "GetDesc": return { c in D3DXEffect.fx(c) { e, c in
            Guest.w32(c[1], e.guestName("Castle of Illusion port (fx_2_0)"))
            Guest.w32(c[1] + 4, UInt32(e.file.parameters.count))
            Guest.w32(c[1] + 8, UInt32(e.file.techniques.count))
            Guest.w32(c[1] + 12, 0)
            c.ret(D3D_OK) } }
        case "GetParameterDesc": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.parameterDesc(c[1], c[2])) } }
        case "GetTechniqueDesc": return { c in D3DXEffect.fx(c) { e, c in
            guard let t = e.technique(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            Guest.w32(c[2], e.guestName(e.file.techniques[t].name))
            Guest.w32(c[2] + 4, UInt32(e.file.techniques[t].passes.count))
            Guest.w32(c[2] + 8, UInt32(e.file.techniques[t].annotations.count))
            c.ret(D3D_OK) } }
        case "GetPassDesc": return { c in D3DXEffect.fx(c) { e, c in
            guard let (t, p) = e.pass(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            let pass = e.file.techniques[t].passes[p]
            Guest.w32(c[2], e.guestName(pass.name))
            Guest.w32(c[2] + 4, UInt32(pass.annotations.count))
            Guest.w32(c[2] + 8, 0)
            Guest.w32(c[2] + 12, 0)
            c.ret(D3D_OK) } }
        case "GetParameter": return { c in D3DXEffect.fx(c) { e, c in
            if c[1] == 0 { c.ret(Int(c[2]) < e.file.parameters.count ? D3DXEffect.handle(1, Int(c[2])) : 0) }
            else { c.ret(0) } } }
        case "GetParameterByName": return { c in D3DXEffect.fx(c) { e, c in
            let name = c.string(2) ?? ""
            c.ret(c[1] == 0 ? e.parameter(named: name).map { D3DXEffect.handle(1, $0) } ?? 0 : 0) } }
        case "GetParameterBySemantic": return { c in D3DXEffect.fx(c) { e, c in
            let semantic = (c.string(2) ?? "").uppercased()
            c.ret(e.file.parameters.firstIndex { $0.type.semantic.uppercased() == semantic }.map { D3DXEffect.handle(1, $0) } ?? 0) } }
        case "GetParameterElement": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]), case .parameter(let p) = e.views[v].storage, e.views[v].element == nil else { c.ret(0); return }
            c.ret(e.elementView(parameter: p, element: Int(c[2])).map { D3DXEffect.handle(1, $0) } ?? 0) } }
        case "GetTechnique": return { c in D3DXEffect.fx(c) { e, c in c.ret(Int(c[1]) < e.file.techniques.count ? D3DXEffect.handle(2, Int(c[1])) : 0) } }
        case "GetTechniqueByName": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.technique(c[1]).map { D3DXEffect.handle(2, $0) } ?? 0) } }
        case "GetPass": return { c in D3DXEffect.fx(c) { e, c in
            guard let t = e.technique(c[1]), Int(c[2]) < e.file.techniques[t].passes.count else { c.ret(0); return }
            c.ret(D3DXEffect.handleBase | 3 << 20 | UInt32(t) << 8 | c[2]) } }
        case "GetPassByName": return { c in D3DXEffect.fx(c) { e, c in
            guard let t = e.technique(c[1]), let name = c.string(2),
                  let p = e.file.techniques[t].passes.firstIndex(where: { $0.name == name }) else { c.ret(0); return }
            c.ret(D3DXEffect.handleBase | 3 << 20 | UInt32(t) << 8 | UInt32(p)) } }
        case "GetAnnotation": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.annotation(of: c[1], index: Int(c[2]), name: nil)) } }
        case "GetAnnotationByName": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.annotation(of: c[1], index: nil, name: c.string(2))) } }
        case "SetTechnique": return { c in D3DXEffect.fx(c) { e, c in
            guard let t = e.technique(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            e.technique = t
            c.ret(D3D_OK) } }
        case "GetCurrentTechnique": return { c in D3DXEffect.fx(c) { e, c in c.ret(D3DXEffect.handle(2, e.technique)) } }
        case "ValidateTechnique": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.technique(c[1]) != nil ? D3D_OK : D3DERR_INVALIDCALL) } }
        case "FindNextValidTechnique": return { c in D3DXEffect.fx(c) { e, c in
            let next = c[1] == 0 ? 0 : (e.technique(c[1]).map { $0 + 1 } ?? e.file.techniques.count)
            Guest.out(c[2], next < e.file.techniques.count ? D3DXEffect.handle(2, next) : 0)
            c.ret(D3D_OK) } }
        case "IsParameterUsed": return { c in D3DXEffect.fx(c) { _, c in c.ret(1) } }
        case "Begin": return { c in D3DXEffect.fx(c) { e, c in Guest.out(c[1], UInt32(e.begin(flags: c[2]))); c.ret(D3D_OK) } }
        case "BeginPass": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.beginPass(Int(c[1])) ? D3D_OK : D3DERR_INVALIDCALL) } }
        case "CommitChanges": return { c in D3DXEffect.fx(c) { e, c in e.commitChanges(); c.ret(D3D_OK) } }
        case "EndPass": return { c in D3DXEffect.fx(c) { e, c in e.endPass(); c.ret(D3D_OK) } }
        case "End": return { c in D3DXEffect.fx(c) { e, c in e.end(); c.ret(D3D_OK) } }
        case "GetDevice": return { c in
            let call = GuestCall(c)
            if let d = D3D9Device.current { _ = d.addRef(); Guest.out(call[1], d.guest) }
            call.ret(D3D_OK) }
        case "OnLostDevice", "OnResetDevice", "SetStateManager", "BeginParameterBlock", "SetArrayRange":
            return { c in GuestCall(c).ret(D3D_OK) }
        case "GetStateManager", "GetPool": return { c in let call = GuestCall(c); Guest.out(call[1], 0); call.ret(D3D_OK) }
        case "EndParameterBlock": return { c in GuestCall(c).ret(0) }
        case "SetValue": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setValue(c[1], c[2], Int(c[3]))) } }
        case "SetRawValue": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setValue(c[1], c[2], Int(c[4]), at: Int(c[3]))) } }
        case "GetValue": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.getValue(c[1], c[2], Int(c[3]))) } }
        case "SetBool", "SetInt": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setInts(c[1], [c.int(2)])) } }
        case "SetFloat": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setFloats(c[1], [c.float(2)], stride: 1, width: 1)) } }
        case "SetBoolArray", "SetIntArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setInts(c[1], (0 ..< Int(c[3])).map { Int32(bitPattern: Guest.r32(c[2] + 4 * UInt32($0))) })) } }
        case "SetFloatArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setFloats(c[1], (0 ..< Int(c[3])).map { Guest.rf(c[2] + 4 * UInt32($0)) }, stride: 1, width: 1)) } }
        case "SetVector": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setFloats(c[1], (0 ..< 4).map { Guest.rf(c[2] + 4 * UInt32($0)) }, stride: 4, width: 4)) } }
        case "SetVectorArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setFloats(c[1], (0 ..< 4 * Int(c[3])).map { Guest.rf(c[2] + 4 * UInt32($0)) }, stride: 4, width: 4)) } }
        case "SetMatrix": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setMatrices(c[1], [c[2]], transpose: false)) } }
        case "SetMatrixTranspose": return { c in D3DXEffect.fx(c) { e, c in c.ret(e.setMatrices(c[1], [c[2]], transpose: true)) } }
        case "SetMatrixArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setMatrices(c[1], (0 ..< c[3]).map { c[2] + 64 * $0 }, transpose: false)) } }
        case "SetMatrixTransposeArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setMatrices(c[1], (0 ..< c[3]).map { c[2] + 64 * $0 }, transpose: true)) } }
        case "SetMatrixPointerArray": return { c in D3DXEffect.fx(c) { e, c in
            c.ret(e.setMatrices(c[1], (0 ..< c[3]).map { Guest.r32(c[2] + 4 * $0) }, transpose: false)) } }
        case "SetTexture": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]), case .parameter(let p) = e.views[v].storage, e.file.parameters[p].type.type.isTexture else {
                c.ret(D3DERR_INVALIDCALL); return
            }
            e.store(p, e.views[v].offset, c[2])
            c.ret(D3D_OK) } }
        case "GetTexture": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            let t = e.rawValue(e.views[v], 0)
            if let o = D3DRegistry.object(t) { _ = o.addRef() }
            Guest.out(c[2], t)
            c.ret(D3D_OK) } }
        case "SetString": return { c in GuestCall(c).ret(D3D_OK) }
        case "GetString": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]), case .string(let s)? = e.file.objects[e.rawValue(e.views[v], 0)] else {
                Guest.out(c[2], e.guestName("")); c.ret(D3DERR_INVALIDCALL); return
            }
            Guest.out(c[2], e.guestName(s))
            c.ret(D3D_OK) } }
        case "GetFloat": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            Guest.wf(c[2], e.floats(e.views[v]).first ?? 0); c.ret(D3D_OK) } }
        case "GetBool", "GetInt": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            Guest.w32(c[2], UInt32(bitPattern: Int32(e.floats(e.views[v]).first ?? 0))); c.ret(D3D_OK) } }
        case "GetVector": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            let f = e.floats(e.views[v])
            for k in 0 ..< 4 { Guest.wf(c[2] + 4 * UInt32(k), k < f.count ? f[k] : 0) }
            c.ret(D3D_OK) } }
        case "GetMatrix": return { c in D3DXEffect.fx(c) { e, c in
            guard let v = e.view(c[1]) else { c.ret(D3DERR_INVALIDCALL); return }
            let view = e.views[v], f = e.floats(view)
            for r in 0 ..< 4 { for col in 0 ..< 4 {
                let k = r * view.type.columns + col
                let inside = r < view.type.rows && col < view.type.columns && k < f.count
                Guest.wf(c[2] + UInt32(4 * (4 * r + col)), inside ? f[k] : (r == col ? 1 : 0))
            } }
            c.ret(D3D_OK) } }
        case "GetVertexShader", "GetPixelShader": return { c in let call = GuestCall(c); Guest.out(call[2], 0); call.ret(D3D_OK) }
        case "CloneEffect": return { c in D3DXEffect.fx(c) { e, c in
            let clone = D3DXEffect(file: e.file)
            Guest.out(c[2], clone.guest)
            c.ret(D3D_OK) } }
        default:
            return nil
        }
    }

    /// Runs `body` with the effect `this` points to.
    private static func fx(_ cpu: UnsafeMutablePointer<coi_cpu>?, _ body: (D3DXEffect, GuestCall) -> Void) {
        let call = GuestCall(cpu)
        guard let effect = D3DRegistry.object(call[0], as: D3DXEffect.self) else { call.ret(D3DERR_INVALIDCALL); return }
        body(effect, call)
    }

    private func parameterDesc(_ h: UInt32, _ out: UInt32) -> UInt32 {
        guard let v = view(h), out != 0 else { return D3DERR_INVALIDCALL }
        let view = views[v], t = view.type
        let annotationCount: Int
        if case .parameter(let p) = view.storage { annotationCount = parameterAnnotations[p].count } else { annotationCount = 0 }
        let fields: [UInt32] = [guestName(t.name), t.semantic.isEmpty ? 0 : guestName(t.semantic), t.parameterClass.rawValue, t.type.rawValue,
                                UInt32(t.rows), UInt32(t.columns), UInt32(t.elements), UInt32(annotationCount), UInt32(t.members.count),
                                0, UInt32(t.totalSize)]
        for (k, f) in fields.enumerated() { Guest.w32(out + 4 * UInt32(k), f) }
        return D3D_OK
    }

    private func annotation(of h: UInt32, index: Int?, name: String?) -> UInt32 {
        let list: [Int]
        if let (t, p) = pass(h) { list = passAnnotations[t][p] }
        else if isHandle(h), (h >> 20) & 0xF == 2, let t = technique(h) { list = techniqueAnnotations[t] }
        else if let v = view(h), case .parameter(let p) = views[v].storage { list = parameterAnnotations[p] }
        else { return 0 }
        if let index { return index < list.count ? D3DXEffect.handle(4, list[index]) : 0 }
        return list.first { views[$0].type.name == name }.map { D3DXEffect.handle(4, $0) } ?? 0
    }

    private func setValue(_ h: UInt32, _ address: UInt32, _ bytes: Int, at offset: Int = 0) -> UInt32 {
        guard let v = view(h), case .parameter(let p) = views[v].storage, address != 0 else { return D3DERR_INVALIDCALL }
        let start = views[v].offset + offset
        let count = max(0, min(bytes, valueSizes[p] - start))
        let at = valueOffsets[p] + start
        if count > 0 { data.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + at, Guest.pointer(address), count) } }
        return D3D_OK
    }

    private func getValue(_ h: UInt32, _ data: UInt32, _ bytes: Int) -> UInt32 {
        guard let v = view(h), data != 0 else { return D3DERR_INVALIDCALL }
        let view = views[v]
        let size = min(bytes, view.type.totalSize)
        for k in 0 ..< size / 4 { Guest.w32(data + 4 * UInt32(k), rawValue(view, k)) }
        return D3D_OK
    }

    private func setInts(_ h: UInt32, _ ints: [Int32]) -> UInt32 {
        guard let v = view(h) else { return D3DERR_INVALIDCALL }
        for (k, x) in ints.enumerated() { write(views[v], at: k, int: x) }
        return D3D_OK
    }

    /// Writes `width` of every `stride` floats per element (SetVector writes min(4, size) of one).
    private func setFloats(_ h: UInt32, _ numbers: [Float], stride: Int, width: Int) -> UInt32 {
        guard let v = view(h) else { return D3DERR_INVALIDCALL }
        let view = views[v]
        if stride == 1 {
            for (k, x) in numbers.enumerated() { write(view, at: k, float: x) }
            return D3D_OK
        }
        let perElement = max(view.type.rows * view.type.columns, 1)
        let elements = max(view.type.elements, 1)
        for e in 0 ..< min(numbers.count / stride, elements) {
            for k in 0 ..< min(width, perElement) { write(view, at: e * perElement + k, float: numbers[e * stride + k]) }
        }
        return D3D_OK
    }

    private func setMatrices(_ h: UInt32, _ addresses: [UInt32], transpose: Bool) -> UInt32 {
        guard let v = view(h) else { return D3DERR_INVALIDCALL }
        let view = views[v]
        let rows = view.type.rows, columns = view.type.columns, perElement = max(rows * columns, 1)
        for (e, m) in addresses.prefix(max(view.type.elements, 1)).enumerated() {
            for r in 0 ..< min(rows, 4) {
                for c in 0 ..< min(columns, 4) {
                    let source = transpose ? 4 * c + r : 4 * r + c
                    write(view, at: e * perElement + r * columns + c, float: Guest.rf(m + 4 * UInt32(source)))
                }
            }
        }
        return D3D_OK
    }
}

/// What one shader of an effect reads, resolved to byte offsets in the effect's value buffer.
final class D3DXUploadPlan {
    /// One register component: `destination` (4 × register + component, or the bool register) ←
    /// the value at byte `source` (-1: zero). `integer` = the parameter holds ints or bools.
    struct Copy {
        var destination: Int32
        var source: Int32
        var integer: Bool
    }

    struct Sampler {
        var stage: Int
        /// Byte offset of the texture parameter's pointer, or -1.
        var texture: Int
        var states: [(Int, UInt32)]
    }

    var floats: [Copy] = []
    var ints: [Copy] = []
    var bools: [Copy] = []
    var samplers: [Sampler] = []
    var preshader: D3DXPreshaderState?
    var preshaderInputs: [Copy] = []

    /// Float → int as a register needs it, without trapping on NaN or infinity.
    static func int32(_ x: Float) -> Int32 {
        guard x.isFinite else { return 0 }
        return Int32(max(-2_147_483_648, min(2_147_483_520, x)))
    }
}
