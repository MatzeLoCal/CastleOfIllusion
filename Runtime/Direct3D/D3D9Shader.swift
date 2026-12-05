import Foundation

/// A Direct3D 9 shader in its token format (`vs_3_0` / `ps_3_0`), decoded into instructions.
///
/// The token format is Microsoft's documented D3D9 shader binary ("Direct3D Shader Codes"):
/// a version token, then instructions (opcode token, then parameter tokens), comments
/// (`0xFFFE | length << 16`) and the end token `0x0000FFFF`. The game's 268 shaders are all SM 3.0
/// and carry three comments: `CTAB` (constant table), `DBUG` (ignored) and, in 110 of them,
/// `PRES` (a preshader, see `D3DXPreshader`).
struct D3D9Shader {
    enum Kind { case vertex, pixel }

    let kind: Kind
    let major: Int
    let minor: Int
    var instructions: [D3D9Instruction] = []
    var constants: D3DXConstantTable?
    var preshader: D3DXPreshader?

    init(bytes: [UInt8]) throws {
        guard bytes.count >= 8, bytes.count % 4 == 0 else { throw FormatError("shader of \(bytes.count) bytes") }
        let tokens: [UInt32] = stride(from: 0, to: bytes.count, by: 4).map { littleEndian(bytes, $0) }
        switch tokens[0] >> 16 {
        case 0xFFFE: kind = .vertex
        case 0xFFFF: kind = .pixel
        default: throw FormatError(String(format: "shader version token 0x%08X", tokens[0]))
        }
        major = Int((tokens[0] >> 8) & 0xFF)
        minor = Int(tokens[0] & 0xFF)
        guard major == 3, minor == 0 else {
            throw FormatError("shader model \(major).\(minor): only 3.0 occurs in the game and is supported")
        }

        var i = 1
        while i < tokens.count {
            let token = tokens[i]
            if token == 0x0000_FFFF { return }
            if token & 0xFFFF == 0xFFFE {
                let length = Int((token >> 16) & 0x7FFF)
                guard i + 1 + length <= tokens.count else { throw FormatError("shader comment runs past the end") }
                let body = Array(tokens[(i + 1) ..< (i + 1 + length)])
                if let tag = body.first {
                    switch tag {
                    case fourCC("CTAB"): constants = try D3DXConstantTable(tokens: Array(body.dropFirst()))
                    case fourCC("PRES"): preshader = try D3DXPreshader(tokens: Array(body.dropFirst()))
                    default: break
                    }
                }
                i += 1 + length
                continue
            }
            let length = Int((token >> 24) & 0xF)
            guard i + 1 + length <= tokens.count else { throw FormatError("shader instruction runs past the end") }
            instructions.append(try D3D9Instruction(token: token, operands: Array(tokens[(i + 1) ..< (i + 1 + length)])))
            i += 1 + length
        }
        throw FormatError("shader has no end token")
    }
}

func fourCC(_ text: StaticString) -> UInt32 {
    let p = text.utf8Start
    return UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24
}

/// `D3DSHADER_PARAM_REGISTER_TYPE`.
enum D3D9RegisterType: UInt32 {
    case temp = 0, input = 1, const = 2, address = 3, rastOut = 4, attrOut = 5, output = 6, constInt = 7
    case colorOut = 8, depthOut = 9, sampler = 10, const2 = 11, const3 = 12, const4 = 13, constBool = 14
    case loop = 15, tempFloat16 = 16, misc = 17, label = 18, predicate = 19
}

/// `D3DSHADER_INSTRUCTION_OPCODE_TYPE`, the opcodes of shader models 2 and 3.
enum D3D9Opcode: UInt32 {
    case nop = 0, mov, add, sub, mad, mul, rcp, rsq, dp3, dp4, min, max, slt, sge, exp, log, lit, dst, lrp
    case frc, m4x4, m4x3, m3x4, m3x3, m3x2, call, callnz, loop, ret, endloop, label, dcl, pow, crs, sgn
    case abs, nrm, sincos, rep, endrep, `if`, ifc, `else`, endif, `break`, breakc, mova, defb, defi
    case texkill = 65, texld = 66
    case expp = 78, logp = 79, cnd = 80, def = 81
    case cmp = 88, bem = 89, dp2add = 90, dsx = 91, dsy = 92, texldd = 93, setp = 94, texldl = 95, breakp = 96

    /// Whether the first parameter token is a destination.
    var hasDestination: Bool {
        switch self {
        case .nop, .call, .callnz, .loop, .ret, .endloop, .label, .rep, .endrep, .if, .ifc, .else, .endif,
             .break, .breakc, .breakp, .texkill:
            return false
        default:
            return true
        }
    }

    /// The number of source parameters (excluding relative-address tokens).
    var sourceCount: Int {
        switch self {
        case .nop, .ret, .endloop, .endrep, .else, .endif, .break, .dcl, .def, .defi, .defb: return 0
        case .mov, .rcp, .rsq, .exp, .log, .lit, .frc, .abs, .nrm, .sincos, .mova, .expp, .logp, .dsx, .dsy,
             .call, .label, .rep, .if, .breakp, .texkill:
            return 1
        case .add, .sub, .mul, .dp3, .dp4, .min, .max, .slt, .sge, .dst, .m4x4, .m4x3, .m3x4, .m3x3, .m3x2,
             .pow, .crs, .texld, .texldl, .setp, .callnz, .loop, .ifc, .breakc, .bem:
            return 2
        case .mad, .lrp, .sgn, .cnd, .cmp, .dp2add: return 3
        case .texldd: return 4
        }
    }
}

/// `D3DSHADER_PARAM_SRCMOD_TYPE`.
enum D3D9SourceModifier: UInt32 {
    case none = 0, negate, bias, biasNegate, sign, signNegate, complement, x2, x2Negate, dz, dw, abs, absNegate, not
}

/// The register an address-relative operand adds: `c[a0.x + n]` or `c[aL + n]`.
struct D3D9RelativeAddress {
    var type: D3D9RegisterType
    var number: Int
    var component: Int
}

struct D3D9Source {
    var type: D3D9RegisterType
    var number: Int
    /// Source component for each of x, y, z, w (0–3).
    var swizzle: [Int]
    var modifier: D3D9SourceModifier
    var relative: D3D9RelativeAddress?
}

struct D3D9Destination {
    var type: D3D9RegisterType
    var number: Int
    /// Bit 0 = x … bit 3 = w.
    var writeMask: Int
    var saturate: Bool
    var partialPrecision: Bool
    var centroid: Bool
    var shift: Int
    var relative: D3D9RelativeAddress?
}

/// A `dcl` instruction's usage token.
struct D3D9Declaration {
    /// `D3DDECLUSAGE`: 0 position, 3 normal, 5 texcoord, 10 color, …
    var usage: Int
    var usageIndex: Int
    /// For samplers, `D3DSAMPLER_TEXTURE_TYPE >> 27`: 2 = 2D, 3 = cube, 4 = volume.
    var textureType: Int
}

struct D3D9Instruction {
    var opcode: D3D9Opcode
    /// Bits 16–23 of the opcode token: the comparison of `ifc`/`breakc`/`setp`, or the `texld` kind
    /// (1 = projected, 2 = biased).
    var control: Int
    var destination: D3D9Destination?
    var sources: [D3D9Source] = []
    var declaration: D3D9Declaration?
    /// The four values of `def` (float bits), `defi` (ints) or the one value of `defb`.
    var literal: [UInt32] = []

    init(token: UInt32, operands: [UInt32]) throws {
        guard let opcode = D3D9Opcode(rawValue: token & 0xFFFF) else {
            throw FormatError("shader opcode \(token & 0xFFFF) is not supported")
        }
        self.opcode = opcode
        control = Int((token >> 16) & 0xFF)
        guard token & (1 << 28) == 0 else { throw FormatError("predicated \(opcode) is not supported") }

        var p = 0
        func take() throws -> UInt32 {
            guard p < operands.count else { throw FormatError("\(opcode) is missing a parameter token") }
            defer { p += 1 }
            return operands[p]
        }
        func registerType(_ t: UInt32) throws -> D3D9RegisterType {
            let raw = ((t >> 28) & 0x7) | ((t >> 8) & 0x18)
            guard let type = D3D9RegisterType(rawValue: raw) else { throw FormatError("register type \(raw)") }
            return type
        }
        func relative() throws -> D3D9RelativeAddress {
            let t = try take()
            return D3D9RelativeAddress(type: try registerType(t), number: Int(t & 0x7FF), component: Int((t >> 16) & 3))
        }
        func readDestination() throws -> D3D9Destination {
            let t = try take()
            let modifier = (t >> 20) & 0xF
            var d = D3D9Destination(type: try registerType(t), number: Int(t & 0x7FF), writeMask: Int((t >> 16) & 0xF),
                                    saturate: modifier & 1 != 0, partialPrecision: modifier & 2 != 0,
                                    centroid: modifier & 4 != 0, shift: Int((t >> 24) & 0xF), relative: nil)
            if t & (1 << 13) != 0 { d.relative = try relative() }
            return d
        }
        func readSource() throws -> D3D9Source {
            let t = try take()
            guard let modifier = D3D9SourceModifier(rawValue: (t >> 24) & 0xF) else {
                throw FormatError("source modifier \((t >> 24) & 0xF)")
            }
            let swizzle = (0 ..< 4).map { Int((t >> (16 + 2 * UInt32($0))) & 3) }
            var s = D3D9Source(type: try registerType(t), number: Int(t & 0x7FF), swizzle: swizzle, modifier: modifier,
                               relative: nil)
            if t & (1 << 13) != 0 { s.relative = try relative() }
            return s
        }

        switch opcode {
        case .dcl:
            let usage = try take()
            declaration = D3D9Declaration(usage: Int(usage & 0x1F), usageIndex: Int((usage >> 16) & 0xF),
                                          textureType: Int((usage >> 27) & 0xF))
            destination = try readDestination()
        case .def, .defi:
            destination = try readDestination()
            literal = [try take(), try take(), try take(), try take()]
        case .defb:
            destination = try readDestination()
            literal = [try take()]
        case .texkill:
            // Encoded as a destination-format token; read it as a source with the identity swizzle.
            let d = try readDestination()
            sources = [D3D9Source(type: d.type, number: d.number, swizzle: [0, 1, 2, 3], modifier: .none, relative: nil)]
        default:
            if opcode.hasDestination { destination = try readDestination() }
            while p < operands.count { sources.append(try readSource()) }
            guard sources.count == opcode.sourceCount else {
                throw FormatError("\(opcode) has \(sources.count) sources, expected \(opcode.sourceCount)")
            }
        }
        guard p == operands.count else { throw FormatError("\(opcode) has \(operands.count - p) unread tokens") }
    }
}

/// A shader's constant table (`CTAB`): which named constant lives in which registers. Its layout is
/// Microsoft's documented `D3DXSHADER_CONSTANTTABLE` / `_CONSTANTINFO` / `_TYPEINFO`; offsets are
/// relative to the start of the table.
struct D3DXConstantTable {
    /// `D3DXREGISTER_SET`.
    enum RegisterSet: Int { case bool = 0, int4 = 1, float4 = 2, sampler = 3 }

    struct TypeInfo {
        var parameterClass: Int
        var type: Int
        var rows: Int
        var columns: Int
        var elements: Int
        var members: [(name: String, type: TypeInfo)]

        var bytes: Int {
            let one = parameterClass == 5 ? members.reduce(0) { $0 + $1.type.bytes } : 4 * rows * columns
            return one * max(elements, 1)
        }
    }

    struct Constant {
        var name: String
        var registerSet: RegisterSet
        var registerIndex: Int
        var registerCount: Int
        var type: TypeInfo
        var defaultValue: [UInt32]?
    }

    var constants: [Constant] = []
    var target = ""

    init(tokens: [UInt32]) throws {
        let bytes = tokens.flatMap { [UInt8($0 & 0xFF), UInt8(($0 >> 8) & 0xFF), UInt8(($0 >> 16) & 0xFF), UInt8($0 >> 24)] }
        let r = ByteReader(bytes)
        let count = Int(try r.u32(12))
        let info = Int(try r.u32(16))
        target = try r.cString(Int(try r.u32(24)))
        func type(_ at: Int) throws -> TypeInfo {
            var t = TypeInfo(parameterClass: Int(try r.u16(at)), type: Int(try r.u16(at + 2)), rows: Int(try r.u16(at + 4)),
                             columns: Int(try r.u16(at + 6)), elements: Int(try r.u16(at + 8)), members: [])
            let memberCount = Int(try r.u16(at + 10))
            let memberInfo = Int(try r.u32(at + 12))
            for m in 0 ..< memberCount {
                let entry = memberInfo + 8 * m
                t.members.append((try r.cString(Int(try r.u32(entry))), try type(Int(try r.u32(entry + 4)))))
            }
            return t
        }
        for k in 0 ..< count {
            let at = info + 20 * k
            guard let set = RegisterSet(rawValue: Int(try r.u16(at + 4))) else {
                throw FormatError("constant table register set \(try r.u16(at + 4))")
            }
            let typeInfo = try type(Int(try r.u32(at + 12)))
            var constant = Constant(name: try r.cString(Int(try r.u32(at))), registerSet: set,
                                    registerIndex: Int(try r.u16(at + 6)), registerCount: Int(try r.u16(at + 8)),
                                    type: typeInfo, defaultValue: nil)
            let defaultOffset = Int(try r.u32(at + 16))
            if defaultOffset != 0 {
                try r.check(defaultOffset, typeInfo.bytes, "default value of \(constant.name)")
                constant.defaultValue = (0 ..< typeInfo.bytes / 4).map { littleEndian(bytes, defaultOffset + 4 * $0) }
            }
            constants.append(constant)
        }
    }
}

/// A D3DX preshader (`PRES` comment): a small program the effect runs on the CPU to compute shader
/// constants from effect parameters, so the GPU does not recompute them per vertex or pixel.
///
/// Microsoft does not document it; the layout is measured on the game's 110 preshaders and checked
/// against Feral's own evaluator in the binary (`IdxFXLCObject::ParseShaderExpression`,
/// `IdxFXShaderBlob::RunPreshader`):
/// - version token `0x46580201`, then comments `CTAB` (inputs: effect parameters → input table),
///   `CLIT` (literals: count, then doubles), `FXLC` (the program) and `PRSI` (outputs), then `0xFFFF`.
/// - `FXLC`: instruction count, then per instruction `u32 token, u32 inputs`, and `inputs + 1`
///   operands `{u32 relative flag (always 0), u32 table, u32 component offset}`; the last is the
///   destination. Opcode = `token >> 20`, component count = `token & 0xFF`. Tables: 1 literal,
///   2 input, 4 float output, 5 bool output, 6 int output, 7 temporary.
/// - `PRSI`: `float, bool, int` first registers, their counts, then for each kind a list of
///   `(first, count)` ranges actually written. Output tables index absolute shader registers.
struct D3DXPreshader {
    enum Table: Int { case literal = 1, input = 2, floatOut = 4, boolOut = 5, intOut = 6, temp = 7 }

    struct Operand {
        var table: Table
        var offset: Int
    }

    /// The operations the game's preshaders use, by `token >> 20`.
    enum Operation: Int {
        case mov = 0x100, neg = 0x101, rcp = 0x103, frc = 0x104, exp = 0x105, log = 0x106, rsq = 0x107
        case sin = 0x108, cos = 0x109
        case min = 0x200, max = 0x201, lt = 0x202, ge = 0x203, add = 0x204, mul = 0x205
        case cmp = 0x300, dot = 0x500
        /// The `0xA0x` forms take a scalar first operand, broadcast over the components.
        case minScalar = 0xA00, maxScalar = 0xA01, ltScalar = 0xA02, geScalar = 0xA03, addScalar = 0xA04
        case mulScalar = 0xA05
    }

    struct Instruction {
        var operation: Operation
        var components: Int
        var inputs: [Operand]
        var output: Operand
    }

    struct Range {
        var first: Int
        var count: Int
    }

    var inputs: D3DXConstantTable
    var literals: [Float]
    var program: [Instruction]
    var floatRanges: [Range] = []
    var boolRanges: [Range] = []
    var intRanges: [Range] = []
    /// Size of the temporary table, in components.
    var tempCount = 0

    init(tokens: [UInt32]) throws {
        guard tokens.first == 0x4658_0201 else {
            throw FormatError(String(format: "preshader version 0x%08X", tokens.first ?? 0))
        }
        var table: D3DXConstantTable?
        var literals: [Float] = []
        var program: [Instruction] = []
        var prsi: [UInt32] = []
        var i = 1
        while i < tokens.count, tokens[i] != 0x0000_FFFF {
            guard tokens[i] & 0xFFFF == 0xFFFE else { throw FormatError(String(format: "preshader token 0x%08X", tokens[i])) }
            let length = Int((tokens[i] >> 16) & 0x7FFF)
            guard length >= 1, i + 1 + length <= tokens.count else { throw FormatError("preshader comment runs past the end") }
            let body = Array(tokens[(i + 2) ..< (i + 1 + length)])
            switch tokens[i + 1] {
            case fourCC("CTAB"):
                table = try D3DXConstantTable(tokens: body)
            case fourCC("CLIT"):
                let count = Int(body.first ?? 0)
                guard body.count >= 1 + 2 * count else { throw FormatError("preshader literal table is short") }
                literals = (0 ..< count).map { k in
                    Float(Double(bitPattern: UInt64(body[1 + 2 * k]) | UInt64(body[2 + 2 * k]) << 32))
                }
            case fourCC("FXLC"):
                program = try D3DXPreshader.decode(body)
            case fourCC("PRSI"):
                prsi = body
            default:
                break
            }
            i += 1 + length
        }
        guard let table else { throw FormatError("preshader has no constant table") }
        inputs = table
        self.literals = literals
        self.program = program

        // PRSI: 6 header words, then three range lists.
        guard prsi.count >= 9 else { throw FormatError("preshader output table has \(prsi.count) words") }
        var p = 6
        func ranges() throws -> [Range] {
            guard p < prsi.count else { throw FormatError("preshader output table is short") }
            let count = Int(prsi[p])
            p += 1
            guard p + 2 * count <= prsi.count else { throw FormatError("preshader output ranges are short") }
            defer { p += 2 * count }
            return (0 ..< count).map { Range(first: Int(prsi[p + 2 * $0]), count: Int(prsi[p + 2 * $0 + 1])) }
        }
        floatRanges = try ranges()
        boolRanges = try ranges()
        intRanges = try ranges()
        guard p == prsi.count else { throw FormatError("preshader output table has \(prsi.count - p) extra words") }
        tempCount = program.flatMap { $0.inputs + [$0.output] }.filter { $0.table == .temp }
            .map { $0.offset + 4 }.max() ?? 0

        // Every operand must stay inside its table; outputs inside the declared ranges.
        for instruction in program {
            for operand in instruction.inputs + [instruction.output] {
                switch operand.table {
                case .literal:
                    guard operand.offset + 1 <= literals.count else {
                        throw FormatError("preshader literal \(operand.offset) of \(literals.count)")
                    }
                case .floatOut, .boolOut, .intOut:
                    let list = operand.table == .floatOut ? floatRanges : operand.table == .boolOut ? boolRanges : intRanges
                    let register = operand.offset / 4
                    guard list.contains(where: { register >= $0.first && register < $0.first + $0.count }) else {
                        throw FormatError("preshader writes \(operand.table) register \(register) outside its ranges")
                    }
                default:
                    break
                }
            }
        }
    }

    private static func decode(_ body: [UInt32]) throws -> [Instruction] {
        guard let count = body.first else { throw FormatError("empty preshader program") }
        var result: [Instruction] = []
        var p = 1
        for _ in 0 ..< Int(count) {
            guard p + 2 <= body.count else { throw FormatError("preshader program is short") }
            let token = body[p]
            let inputCount = Int(body[p + 1])
            p += 2
            guard let operation = Operation(rawValue: Int(token >> 20)) else {
                throw FormatError(String(format: "preshader operation 0x%03X is not supported", token >> 20))
            }
            var operands: [Operand] = []
            for _ in 0 ... inputCount {
                guard p + 3 <= body.count else { throw FormatError("preshader operand is short") }
                guard body[p] == 0 else { throw FormatError("relative preshader operands are not supported") }
                guard let table = Table(rawValue: Int(body[p + 1])) else {
                    throw FormatError("preshader table \(body[p + 1])")
                }
                operands.append(Operand(table: table, offset: Int(body[p + 2])))
                p += 3
            }
            result.append(Instruction(operation: operation, components: Int(token & 0xFF),
                                      inputs: Array(operands.dropLast()), output: operands[operands.count - 1]))
        }
        // Every program ends with the marker pair F0F0F0F0 0F0F0F0F (seen in all 110).
        let tail = Array(body[p...])
        guard tail.isEmpty || tail == [0xF0F0_F0F0, 0x0F0F_0F0F] else {
            throw FormatError("preshader program has \(tail.count) extra words")
        }
        return result
    }
}
