import Foundation

/// Translates a decoded SM 3.0 shader into Metal Shading Language, instruction by instruction.
///
/// The translation is literal: every D3D9 register becomes a `float4` local, every instruction one
/// statement with D3D9's own semantics (`rsq` and `log` take the absolute value, `cmp` is `>= 0`,
/// `mova` rounds to nearest). Nothing is optimised here; the Metal compiler does that.
///
/// Binding layout (also used by the Metal device):
/// - vertex shader: streams in buffers 0–15 through `[[stage_in]]` (`[[attribute(n)]]` = input
///   register `v<n>`), float constants in buffer 16, int constants 17, bool constants 18, and in
///   buffer 19 a `float4` whose `xy` moves the position by D3D9's half pixel.
/// - pixel shader: float constants in buffer 0, int 1, bool 2, the alpha test in buffer 3
///   (`x` = D3DCMPFUNC, `y` = reference 0–1); sampler `s<n>` is texture n and sampler n.
/// - varyings are matched by D3D semantic: `[[user(u<usage>_<index>)]]`, always `float4`.
struct MSLShaderTranslator {
    /// What a vertex attribute register holds, chosen by the vertex declaration: D3D9 converts every
    /// type to float, Metal only normalized and float formats; integer formats arrive as integers.
    enum AttributeKind: Hashable { case float, unsignedInteger, signedInteger }

    struct Options: Hashable {
        /// Vertex shader: input registers the vertex declaration feeds, and their kind. A declared
        /// input that is missing reads (0, 0, 0, 1), as in D3D9. nil = all, as float.
        var vertexAttributes: [Int: AttributeKind]?
        /// Pixel shader: the semantics the vertex shader writes. A missing one reads 0. nil = all.
        var availableVaryings: Set<Semantic>?
        /// Pixel shader: emit the D3D9 alpha test (Metal has none).
        var alphaTest = false
    }

    struct Semantic: Hashable, Comparable {
        var usage: Int
        var index: Int
        var name: String { "u\(usage)_\(index)" }
        static func < (a: Semantic, b: Semantic) -> Bool { (a.usage, a.index) < (b.usage, b.index) }
    }

    struct Result {
        var source: String
        var entryPoint: String
        /// Vertex shader: input register → semantic.
        var vertexInputs: [Int: Semantic] = [:]
        /// Vertex shader outputs / pixel shader inputs other than the position.
        var varyings: Set<Semantic> = []
        /// Sampler register → D3DSAMPLER_TEXTURE_TYPE >> 27 (2 = 2D, 3 = cube, 4 = volume).
        var samplers: [Int: Int] = [:]
        /// Float constant registers the shader reads from the buffer: 0 ..< count.
        var floatConstantCount = 0
        var intConstantCount = 0
        var boolConstantCount = 0
    }

    struct TranslationError: Error, CustomStringConvertible {
        let description: String
    }

    private let shader: D3D9Shader
    private let options: Options
    private let name: String
    private var lines: [String] = []
    private var indent = 1
    private var result: Result

    private var floatDefs: [Int: [UInt32]] = [:]
    private var intDefs: [Int: [UInt32]] = [:]
    private var boolDefs: [Int: UInt32] = [:]
    private var inputDecl: [Int: (D3D9Declaration, D3D9Destination)] = [:]
    private var outputDecl: [Int: (D3D9Declaration, D3D9Destination)] = [:]
    private var temps: Set<Int> = []
    private var colorOutputs: Set<Int> = []
    private var writesDepth = false
    private var usesAddress = false
    private var usesLoopCounter = false
    private var loopStack: [D3D9Opcode] = []
    private var loopCounter = 0

    static func translate(_ shader: D3D9Shader, name: String, options: Options = Options()) throws -> Result {
        var translator = MSLShaderTranslator(shader: shader, options: options, name: name)
        return try translator.run()
    }

    private init(shader: D3D9Shader, options: Options, name: String) {
        self.shader = shader
        self.options = options
        self.name = name
        result = Result(source: "", entryPoint: name)
    }

    private func fail(_ message: String) -> TranslationError { TranslationError(description: "\(name): \(message)") }

    // MARK: - Driver

    private mutating func run() throws -> Result {
        // Pass 1: declarations, definitions, used registers.
        for instruction in shader.instructions {
            switch instruction.opcode {
            case .dcl:
                guard let declaration = instruction.declaration, let destination = instruction.destination else { continue }
                switch destination.type {
                case .input: inputDecl[destination.number] = (declaration, destination)
                case .output: outputDecl[destination.number] = (declaration, destination)
                case .sampler: result.samplers[destination.number] = declaration.textureType
                case .misc: throw fail("vPos/vFace inputs are not supported")
                default: throw fail("dcl of register type \(destination.type)")
                }
            case .def:
                floatDefs[instruction.destination!.number] = instruction.literal
            case .defi:
                intDefs[instruction.destination!.number] = instruction.literal
            case .defb:
                boolDefs[instruction.destination!.number] = instruction.literal[0]
            default:
                if let d = instruction.destination {
                    switch d.type {
                    case .temp: temps.insert(d.number)
                    case .colorOut: colorOutputs.insert(d.number)
                    case .depthOut: writesDepth = true
                    case .address: usesAddress = true
                    default: break
                    }
                }
                for s in instruction.sources {
                    if s.type == .temp { temps.insert(s.number) }
                    if s.relative?.type == .loop || s.type == .loop { usesLoopCounter = true }
                    if s.relative?.type == .address { usesAddress = true }
                }
                if instruction.opcode == .loop { usesLoopCounter = true }
            }
        }

        // Pass 2: the body.
        var body: [String] = []
        swap(&body, &lines)
        for (n, instruction) in shader.instructions.enumerated() {
            try emit(instruction, isLast: n == shader.instructions.count - 1)
        }
        guard loopStack.isEmpty else { throw fail("unclosed loop or if") }
        swap(&body, &lines)

        try emitFunction(body: body)
        result.source = lines.joined(separator: "\n") + "\n"
        return result
    }

    private mutating func line(_ text: String) {
        lines.append(String(repeating: "    ", count: indent) + text)
    }

    // MARK: - Function frame

    private mutating func emitFunction(body: [String]) throws {
        let isVertex = shader.kind == .vertex
        var parameters: [String] = []
        var prologue: [String] = []
        var structs: [String] = []

        if isVertex {
            // Inputs.
            var members: [String] = []
            for (register, (declaration, _)) in inputDecl.sorted(by: { $0.key < $1.key }) {
                result.vertexInputs[register] = Semantic(usage: declaration.usage, index: declaration.usageIndex)
                let kind = options.vertexAttributes.map { $0[register] } ?? .float
                switch kind {
                case .none:
                    prologue.append("const float4 v\(register) = float4(0.0f, 0.0f, 0.0f, 1.0f);")
                case .float:
                    members.append("    float4 v\(register) [[attribute(\(register))]];")
                    prologue.append("const float4 v\(register) = in.v\(register);")
                case .unsignedInteger:
                    members.append("    uint4 v\(register) [[attribute(\(register))]];")
                    prologue.append("const float4 v\(register) = float4(in.v\(register));")
                case .signedInteger:
                    members.append("    int4 v\(register) [[attribute(\(register))]];")
                    prologue.append("const float4 v\(register) = float4(in.v\(register));")
                }
            }
            if !members.isEmpty {
                structs.append("struct \(name)_in {\n" + members.joined(separator: "\n") + "\n};")
                parameters.append("\(name)_in in [[stage_in]]")
            }
            // Outputs.
            var outputs: [String] = []
            var epilogue: [String] = ["\(name)_out out;"]
            var hasPosition = false
            for (register, (declaration, _)) in outputDecl.sorted(by: { $0.key < $1.key }) {
                prologue.append("float4 o\(register) = float4(0.0f);")
                switch declaration.usage {
                case 0 where declaration.usageIndex == 0:
                    outputs.append("    float4 position [[position]];")
                    epilogue.append("out.position = o\(register);")
                    epilogue.append("out.position.xy += d3dPositionFix.xy * out.position.w;")
                    hasPosition = true
                case 4:
                    outputs.append("    float pointSize [[point_size]];")
                    epilogue.append("out.pointSize = o\(register).x;")
                default:
                    let semantic = Semantic(usage: declaration.usage, index: declaration.usageIndex)
                    result.varyings.insert(semantic)
                    outputs.append("    float4 \(semantic.name) [[user(\(semantic.name))]];")
                    epilogue.append("out.\(semantic.name) = o\(register);")
                }
            }
            guard hasPosition else { throw fail("vertex shader writes no position") }
            parameters.append("constant float4 &d3dPositionFix [[buffer(19)]]")
            structs.append("struct \(name)_out {\n" + outputs.joined(separator: "\n") + "\n};")
            epilogueLines = epilogue + ["return out;"]
        } else {
            var members: [String] = []
            for (register, (declaration, destination)) in inputDecl.sorted(by: { $0.key < $1.key }) {
                let semantic = Semantic(usage: declaration.usage, index: declaration.usageIndex)
                if let available = options.availableVaryings, !available.contains(semantic) {
                    prologue.append("const float4 v\(register) = float4(0.0f);")
                    continue
                }
                result.varyings.insert(semantic)
                let interpolation = destination.centroid ? ", centroid_perspective" : ""
                members.append("    float4 \(semantic.name) [[user(\(semantic.name))\(interpolation)]];")
                prologue.append("const float4 v\(register) = in.\(semantic.name);")
            }
            if !members.isEmpty {
                structs.append("struct \(name)_in {\n" + members.sorted().joined(separator: "\n") + "\n};")
                parameters.append("\(name)_in in [[stage_in]]")
            }
            var outputs: [String] = []
            var epilogue: [String] = []
            for register in colorOutputs.sorted() {
                prologue.append("float4 oC\(register) = float4(0.0f);")
                outputs.append("    float4 color\(register) [[color(\(register))]];")
                epilogue.append("out.color\(register) = oC\(register);")
            }
            if writesDepth {
                prologue.append("float oDepth = 0.0f;")
                outputs.append("    float depth [[depth(any)]];")
                epilogue.append("out.depth = oDepth;")
            }
            if options.alphaTest {
                guard colorOutputs.contains(0) else { throw fail("alpha test without a colour output") }
                parameters.append("constant float4 &d3dAlphaTest [[buffer(3)]]")
                epilogue.insert("if (!d3d_alpha_test(oC0.w, d3dAlphaTest)) discard_fragment();", at: 0)
            }
            if outputs.isEmpty {
                epilogueLines = epilogue + ["return;"]
            } else {
                structs.append("struct \(name)_out {\n" + outputs.joined(separator: "\n") + "\n};")
                epilogueLines = ["\(name)_out out;"] + epilogue + ["return out;"]
            }
            for (register, type) in result.samplers.sorted(by: { $0.key < $1.key }) {
                let texture: String
                switch type {
                case 2: texture = "texture2d<float>"
                case 3: texture = "texturecube<float>"
                case 4: texture = "texture3d<float>"
                default: throw fail("sampler type \(type)")
                }
                parameters.append("\(texture) t\(register) [[texture(\(register))]]")
                parameters.append("sampler s\(register) [[sampler(\(register))]]")
            }
            hasColorOutput = !outputs.isEmpty
        }

        let constantBase = isVertex ? 16 : 0
        if result.floatConstantCount > 0 {
            parameters.append("constant float4 *k [[buffer(\(constantBase))]]")
        }
        if result.intConstantCount > 0 {
            parameters.append("constant int4 *ki [[buffer(\(constantBase + 1))]]")
        }
        if result.boolConstantCount > 0 {
            parameters.append("constant int *kb [[buffer(\(constantBase + 2))]]")
        }

        for (register, value) in floatDefs.sorted(by: { $0.key < $1.key }) {
            prologue.append("const float4 d\(register) = float4(\(value.map { MSLShaderTranslator.float($0) }.joined(separator: ", ")));")
        }
        for (register, value) in intDefs.sorted(by: { $0.key < $1.key }) {
            prologue.append("const int4 di\(register) = int4(\(value.map { String(Int32(bitPattern: $0)) }.joined(separator: ", ")));")
        }
        for (register, value) in boolDefs.sorted(by: { $0.key < $1.key }) {
            prologue.append("const bool db\(register) = \(value != 0);")
        }
        for register in temps.sorted() {
            prologue.append("float4 r\(register) = float4(0.0f);")
        }
        if usesAddress { prologue.append("int4 a0 = int4(0);") }
        if usesLoopCounter { prologue.append("int aL = 0;") }

        lines = ["#include <metal_stdlib>", "using namespace metal;", ""]
        lines.append(contentsOf: MSLShaderTranslator.helpers)
        lines.append("")
        lines.append(contentsOf: structs)
        lines.append("")
        let returnType = isVertex ? "\(name)_out" : (hasColorOutput ? "\(name)_out" : "void")
        lines.append("\(isVertex ? "vertex" : "fragment") \(returnType) \(name)(")
        lines.append(parameters.map { "    " + $0 }.joined(separator: ",\n") + ")")
        lines.append("{")
        lines.append(contentsOf: prologue.map { "    " + $0 })
        lines.append(contentsOf: body)
        lines.append(contentsOf: epilogueLines.map { "    " + $0 })
        lines.append("}")
    }

    private var epilogueLines: [String] = []
    private var hasColorOutput = false

    static let helpers: [String] = [
        "static inline float4 d3d_rcp(float x) { return float4(1.0f / x); }",
        "static inline float4 d3d_rsq(float x) { return float4(rsqrt(fabs(x))); }",
        "static inline float4 d3d_log(float x) { return float4(log2(fabs(x))); }",
        "static inline float4 d3d_exp(float x) { return float4(exp2(x)); }",
        "static inline float4 d3d_pow(float x, float y) { return float4(pow(fabs(x), y)); }",
        "static inline float4 d3d_nrm(float4 v) { return v * rsqrt(dot(v.xyz, v.xyz)); }",
        "static inline float4 d3d_sincos(float x) { return float4(cos(x), sin(x), 0.0f, 0.0f); }",
        "static inline bool d3d_alpha_test(float a, float4 test) {",
        "    float r = test.y;",
        "    switch (int(test.x)) {",
        "    case 1: return false;",
        "    case 2: return a < r;",
        "    case 3: return a == r;",
        "    case 4: return a <= r;",
        "    case 5: return a > r;",
        "    case 6: return a != r;",
        "    case 7: return a >= r;",
        "    default: return true;",
        "    }",
        "}",
    ]

    /// A float literal that reads back to exactly the same bits.
    static func float(_ bits: UInt32) -> String {
        let value = Float(bitPattern: bits)
        if value.isFinite {
            let text = String(format: "%.9g", Double(value))
            return text.contains(".") || text.contains("e") ? text + "f" : text + ".0f"
        }
        return String(format: "as_type<float>(0x%08Xu)", bits)
    }

    // MARK: - Operands

    private static let componentNames = ["x", "y", "z", "w"]

    private mutating func registerExpression(_ s: D3D9Source) throws -> String {
        switch s.type {
        case .temp:
            return "r\(s.number)"
        case .input:
            return "v\(s.number)"
        case .const:
            if let relative = s.relative {
                let index: String
                switch relative.type {
                case .address: index = "a0.\(MSLShaderTranslator.componentNames[relative.component])"
                case .loop: index = "aL"
                default: throw fail("relative addressing through \(relative.type)")
                }
                // D3D9 reads the whole file relatively; size the binding for all of it.
                result.floatConstantCount = max(result.floatConstantCount, shader.kind == .vertex ? 256 : 224)
                return "k[\(index) + \(s.number)]"
            }
            if floatDefs[s.number] != nil { return "d\(s.number)" }
            result.floatConstantCount = max(result.floatConstantCount, s.number + 1)
            return "k[\(s.number)]"
        case .constInt:
            if intDefs[s.number] != nil { return "float4(di\(s.number))" }
            result.intConstantCount = max(result.intConstantCount, s.number + 1)
            return "float4(ki[\(s.number)])"
        case .loop:
            return "float4(float(aL))"
        default:
            throw fail("source register type \(s.type)")
        }
    }

    /// The swizzled, modified source as a float4 expression.
    private mutating func source(_ s: D3D9Source) throws -> String {
        var e = try registerExpression(s)
        if s.swizzle != [0, 1, 2, 3] {
            e += "." + s.swizzle.map { MSLShaderTranslator.componentNames[$0] }.joined()
        }
        switch s.modifier {
        case .none: return e
        case .negate: return "(-\(e))"
        case .abs: return "abs(\(e))"
        case .absNegate: return "(-abs(\(e)))"
        case .bias: return "(\(e) - 0.5f)"
        case .biasNegate: return "(-(\(e) - 0.5f))"
        case .sign: return "(\(e) * 2.0f - 1.0f)"
        case .signNegate: return "(-(\(e) * 2.0f - 1.0f))"
        case .complement: return "(1.0f - \(e))"
        case .x2: return "(\(e) * 2.0f)"
        case .x2Negate: return "(-(\(e) * 2.0f))"
        default: throw fail("source modifier \(s.modifier)")
        }
    }

    /// The first component of a source (scalar operations use a replicate swizzle).
    private mutating func scalar(_ s: D3D9Source) throws -> String {
        "(\(try source(s))).x"
    }

    private mutating func destination(_ d: D3D9Destination) throws -> String {
        guard d.relative == nil else { throw fail("relative destination") }
        guard d.shift == 0 else { throw fail("destination shift") }
        switch d.type {
        case .temp: return "r\(d.number)"
        case .output: return "o\(d.number)"
        case .colorOut: return "oC\(d.number)"
        case .address: return "a0"
        default: throw fail("destination register type \(d.type)")
        }
    }

    private static func mask(_ writeMask: Int) -> String {
        (0 ..< 4).filter { writeMask & (1 << $0) != 0 }.map { componentNames[$0] }.joined()
    }

    private mutating func assign(_ d: D3D9Destination, _ value: String) throws {
        if d.type == .depthOut {
            line("oDepth = \(d.saturate ? "saturate" : "")((\(value)).x);")
            return
        }
        let target = try destination(d)
        let v = d.saturate ? "saturate(\(value))" : value
        if d.writeMask == 0xF {
            line("\(target) = \(v);")
        } else {
            let m = MSLShaderTranslator.mask(d.writeMask)
            line("\(target).\(m) = (\(v)).\(m);")
        }
    }

    private static let comparisons = [1: ">", 2: "==", 3: ">=", 4: "<", 5: "!=", 6: "<="]

    // MARK: - Instructions

    private mutating func emit(_ instruction: D3D9Instruction, isLast: Bool) throws {
        let s = instruction.sources
        func dst() throws -> D3D9Destination {
            guard let d = instruction.destination else { throw fail("\(instruction.opcode) without destination") }
            return d
        }
        switch instruction.opcode {
        case .nop, .dcl, .def, .defi, .defb:
            return
        case .mov:
            try assign(dst(), try source(s[0]))
        case .add:
            try assign(dst(), "\(try source(s[0])) + \(try source(s[1]))")
        case .sub:
            try assign(dst(), "\(try source(s[0])) - \(try source(s[1]))")
        case .mul:
            try assign(dst(), "\(try source(s[0])) * \(try source(s[1]))")
        case .mad:
            try assign(dst(), "\(try source(s[0])) * \(try source(s[1])) + \(try source(s[2]))")
        case .rcp:
            try assign(dst(), "d3d_rcp(\(try scalar(s[0])))")
        case .rsq:
            try assign(dst(), "d3d_rsq(\(try scalar(s[0])))")
        case .exp, .expp:
            try assign(dst(), "d3d_exp(\(try scalar(s[0])))")
        case .log, .logp:
            try assign(dst(), "d3d_log(\(try scalar(s[0])))")
        case .pow:
            try assign(dst(), "d3d_pow(\(try scalar(s[0])), \(try scalar(s[1])))")
        case .dp3:
            try assign(dst(), "float4(dot((\(try source(s[0]))).xyz, (\(try source(s[1]))).xyz))")
        case .dp4:
            try assign(dst(), "float4(dot(\(try source(s[0])), \(try source(s[1]))))")
        case .dp2add:
            try assign(dst(), "float4(dot((\(try source(s[0]))).xy, (\(try source(s[1]))).xy) + \(try scalar(s[2])))")
        case .min:
            try assign(dst(), "min(\(try source(s[0])), \(try source(s[1])))")
        case .max:
            try assign(dst(), "max(\(try source(s[0])), \(try source(s[1])))")
        case .slt:
            try assign(dst(), "select(float4(0.0f), float4(1.0f), \(try source(s[0])) < \(try source(s[1])))")
        case .sge:
            try assign(dst(), "select(float4(0.0f), float4(1.0f), \(try source(s[0])) >= \(try source(s[1])))")
        case .lrp:
            try assign(dst(), "mix(\(try source(s[2])), \(try source(s[1])), \(try source(s[0])))")
        case .frc:
            try assign(dst(), "fract(\(try source(s[0])))")
        case .abs:
            try assign(dst(), "abs(\(try source(s[0])))")
        case .sgn:
            try assign(dst(), "sign(\(try source(s[0])))")
        case .nrm:
            try assign(dst(), "d3d_nrm(\(try source(s[0])))")
        case .crs:
            try assign(dst(), "float4(cross((\(try source(s[0]))).xyz, (\(try source(s[1]))).xyz), 0.0f)")
        case .sincos:
            try assign(dst(), "d3d_sincos(\(try scalar(s[0])))")
        case .cmp:
            try assign(dst(), "select(\(try source(s[2])), \(try source(s[1])), \(try source(s[0])) >= 0.0f)")
        case .cnd:
            try assign(dst(), "select(\(try source(s[2])), \(try source(s[1])), \(try source(s[0])) > 0.5f)")
        case .dsx:
            try assign(dst(), "dfdx(\(try source(s[0])))")
        case .dsy:
            try assign(dst(), "dfdy(\(try source(s[0])))")
        case .m4x4, .m4x3, .m3x4, .m3x3, .m3x2:
            let (width, rows): (Int, Int) = {
                switch instruction.opcode {
                case .m4x4: return (4, 4)
                case .m4x3: return (4, 3)
                case .m3x4: return (3, 4)
                case .m3x3: return (3, 3)
                default: return (3, 2)
                }
            }()
            let a = try source(s[0])
            var parts: [String] = []
            for k in 0 ..< rows {
                var row = s[1]
                row.number += k
                let b = try source(row)
                parts.append(width == 4 ? "dot(\(a), \(b))" : "dot((\(a)).xyz, (\(b)).xyz)")
            }
            while parts.count < 4 { parts.append("0.0f") }
            try assign(dst(), "float4(\(parts.joined(separator: ", ")))")
        case .mova:
            let d = try dst()
            let m = MSLShaderTranslator.mask(d.writeMask)
            line("a0.\(m) = int4(floor(\(try source(s[0])) + 0.5f)).\(m);")
        case .texld, .texldl, .texldd:
            try emitSample(instruction)
        case .texkill:
            let mask = MSLShaderTranslator.mask(instruction.destination?.writeMask ?? 0xF)
            let expression = "\(try registerExpression(s[0])).\(mask.isEmpty ? "xyzw" : mask)"
            line("if (any(\(expression) < 0.0f)) discard_fragment();")
        case .if:
            line("if (\(try boolean(s[0]))) {")
            indent += 1
            loopStack.append(.if)
        case .ifc:
            guard let op = MSLShaderTranslator.comparisons[instruction.control] else { throw fail("ifc comparison \(instruction.control)") }
            line("if (\(try scalar(s[0])) \(op) \(try scalar(s[1]))) {")
            indent += 1
            loopStack.append(.if)
        case .else:
            guard loopStack.last == .if else { throw fail("else outside if") }
            indent -= 1
            line("} else {")
            indent += 1
        case .endif:
            guard loopStack.popLast() == .if else { throw fail("endif outside if") }
            indent -= 1
            line("}")
        case .rep:
            let counter = "rep\(loopCounter)"
            loopCounter += 1
            line("for (int \(counter) = 0; \(counter) < \(try integer(s[0])).x; ++\(counter)) {")
            indent += 1
            loopStack.append(.rep)
        case .endrep:
            guard loopStack.popLast() == .rep else { throw fail("endrep outside rep") }
            indent -= 1
            line("}")
        case .loop:
            let counter = "loop\(loopCounter)"
            loopCounter += 1
            let i = try integer(s[1])
            line("aL = \(i).y;")
            line("for (int \(counter) = 0; \(counter) < \(i).x; ++\(counter), aL += \(i).z) {")
            indent += 1
            loopStack.append(.loop)
        case .endloop:
            guard loopStack.popLast() == .loop else { throw fail("endloop outside loop") }
            indent -= 1
            line("}")
        case .break:
            line("break;")
        case .breakc:
            guard let op = MSLShaderTranslator.comparisons[instruction.control] else { throw fail("breakc comparison \(instruction.control)") }
            line("if (\(try scalar(s[0])) \(op) \(try scalar(s[1]))) break;")
        case .ret:
            guard isLast else { throw fail("ret before the end (subroutines are not supported)") }
        default:
            throw fail("instruction \(instruction.opcode) is not supported")
        }
    }

    private mutating func boolean(_ s: D3D9Source) throws -> String {
        guard s.type == .constBool else { throw fail("if on register type \(s.type)") }
        if boolDefs[s.number] != nil { return "db\(s.number)" }
        result.boolConstantCount = max(result.boolConstantCount, s.number + 1)
        return "kb[\(s.number)] != 0"
    }

    private mutating func integer(_ s: D3D9Source) throws -> String {
        guard s.type == .constInt else { throw fail("loop count in register type \(s.type)") }
        if intDefs[s.number] != nil { return "di\(s.number)" }
        result.intConstantCount = max(result.intConstantCount, s.number + 1)
        return "ki[\(s.number)]"
    }

    private mutating func emitSample(_ instruction: D3D9Instruction) throws {
        let s = instruction.sources
        guard s[1].type == .sampler, let type = result.samplers[s[1].number] else {
            throw fail("\(instruction.opcode) from an undeclared sampler")
        }
        let uv = try source(s[0])
        let coordinate: String
        switch type {
        case 2: coordinate = "(\(uv)).xy"
        case 3, 4: coordinate = "(\(uv)).xyz"
        default: throw fail("sampler type \(type)")
        }
        let texture = "t\(s[1].number)", sampler = "s\(s[1].number)"
        var call: String
        switch instruction.opcode {
        case .texld:
            switch instruction.control {
            case 0: call = "\(texture).sample(\(sampler), \(coordinate))"
            case 1:
                guard type == 2 else { throw fail("projected sample from a cube or volume") }
                call = "\(texture).sample(\(sampler), (\(uv)).xy / (\(uv)).w)"
            case 2: call = "\(texture).sample(\(sampler), \(coordinate), bias((\(uv)).w))"
            default: throw fail("texld control \(instruction.control)")
            }
        case .texldl:
            call = "\(texture).sample(\(sampler), \(coordinate), level((\(uv)).w))"
        default:
            guard type == 2 else { throw fail("texldd from a cube or volume") }
            call = "\(texture).sample(\(sampler), \(coordinate), gradient2d((\(try source(s[2]))).xy, (\(try source(s[3]))).xy))"
        }
        if s[1].swizzle != [0, 1, 2, 3] {
            call += "." + s[1].swizzle.map { MSLShaderTranslator.componentNames[$0] }.joined()
        }
        try assign(instruction.destination!, call)
    }
}
