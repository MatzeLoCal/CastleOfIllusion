import Foundation

/// Read access to the original binary's file-backed memory by guest address.
struct GuestBytes {
    let file: MachOFile
    private let ranges: [(start: UInt32, end: UInt32, fileOffset: Int)]

    init(file: MachOFile) {
        self.file = file
        ranges = file.segments.filter { $0.fileSize > 0 && $0.name != "__LINKEDIT" }.map {
            ($0.vmAddress, $0.vmAddress + min($0.fileSize, $0.vmSize), Int($0.fileOffset))
        }
    }

    func u8(_ address: UInt32) -> UInt8? {
        for r in ranges where address >= r.start && address < r.end {
            return file.reader.bytes[r.fileOffset + Int(address - r.start)]
        }
        return nil
    }

    func u32(_ address: UInt32) -> UInt32? {
        guard let a = u8(address), let b = u8(address &+ 1), let c = u8(address &+ 2), let d = u8(address &+ 3) else { return nil }
        return UInt32(a) | UInt32(b) << 8 | UInt32(c) << 16 | UInt32(d) << 24
    }
}

/// Decodes one 32-bit x86 instruction: the integer set, x87, MMX, SSE, SSE2 and SSE3 forms that
/// clang emitted for the game. Anything else throws, naming the address and the bytes.
struct X86Decoder {
    let memory: GuestBytes

    func decode(at address: UInt32) throws -> Instruction {
        var state = DecodeState(memory: memory, start: address)
        return try state.run()
    }
}

private struct DecodeState {
    let memory: GuestBytes
    let start: UInt32
    var pc: UInt32
    var instruction: Instruction
    var opsize16 = false
    var segment: UInt8?
    /// Mandatory SSE prefix: 0 none, 0x66, 0xF2 or 0xF3.
    var ssePrefix: UInt8 = 0

    init(memory: GuestBytes, start: UInt32) {
        self.memory = memory
        self.start = start
        pc = start
        instruction = Instruction(address: start)
    }

    // MARK: Byte access

    func fail(_ message: String) -> DecodeError {
        var bytes: [String] = []
        var a = start
        while bytes.count < 8, let b = memory.u8(a) { bytes.append(String(format: "%02X", b)); a &+= 1 }
        return DecodeError(address: start, message: "\(message) [\(bytes.joined(separator: " "))]")
    }

    mutating func u8() throws -> UInt8 {
        guard pc &- start < 15, let b = memory.u8(pc) else { throw fail("instruction runs off the code") }
        pc &+= 1
        return b
    }
    mutating func u16() throws -> UInt16 { UInt16(try u8()) | UInt16(try u8()) << 8 }
    mutating func u32() throws -> UInt32 { UInt32(try u16()) | UInt32(try u16()) << 16 }
    mutating func i8() throws -> Int32 { Int32(Int8(bitPattern: try u8())) }
    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

    var osize: UInt8 { opsize16 ? 2 : 4 }
    func gpClass(_ size: UInt8) -> RegClass { size == 1 ? .gp8 : size == 2 ? .gp16 : .gp32 }

    // MARK: ModRM

    mutating func modRM() throws -> (mod: UInt8, reg: UInt8, rm: UInt8) {
        let b = try u8()
        return (b >> 6, (b >> 3) & 7, b & 7)
    }

    mutating func rmOperand(_ m: (mod: UInt8, reg: UInt8, rm: UInt8), _ cls: RegClass, memSize: UInt8) throws -> Operand {
        if m.mod == 3 { return .reg(cls, m.rm) }
        var mem = MemOperand(size: memSize)
        mem.segment = segment
        if m.rm == 4 {
            let sib = try u8()
            let base = sib & 7
            let index = (sib >> 3) & 7
            if index != 4 {
                mem.index = index
                mem.scale = 1 << (sib >> 6)
            }
            if base == 5 && m.mod == 0 { mem.disp = try i32() } else { mem.base = base }
        } else if m.rm == 5 && m.mod == 0 {
            mem.disp = try i32()
        } else {
            mem.base = m.rm
        }
        if m.mod == 1 { mem.disp = try i8() } else if m.mod == 2 { mem.disp = try i32() }
        return .mem(mem)
    }

    mutating func memoryOnly(_ m: (mod: UInt8, reg: UInt8, rm: UInt8), size: UInt8) throws -> Operand {
        guard m.mod != 3 else { throw fail("register form where memory is required") }
        return try rmOperand(m, .gp32, memSize: size)
    }

    mutating func immediate(_ size: UInt8) throws -> Operand {
        switch size {
        case 1: return .imm(UInt32(try u8()), size: 1, signExtended: false)
        case 2: return .imm(UInt32(try u16()), size: 2, signExtended: false)
        default: return .imm(try u32(), size: 4, signExtended: false)
        }
    }

    mutating func signedImm8() throws -> Operand {
        .imm(UInt32(bitPattern: try i8()), size: 1, signExtended: true)
    }

    mutating func set(_ op: Op, _ operands: [Operand], size: UInt8? = nil) {
        instruction.op = op
        instruction.operands = operands
        if let size { instruction.size = size }
    }

    // MARK: Main decode

    mutating func run() throws -> Instruction {
        var b: UInt8
        prefixes: while true {
            b = try u8()
            switch b {
            case 0x66: opsize16 = true
            case 0x67: throw fail("16-bit addressing is not supported")
            case 0xF0: instruction.lock = true
            case 0xF2: instruction.repne = true; ssePrefix = 0xF2
            case 0xF3: instruction.rep = true; ssePrefix = 0xF3
            case 0x26: segment = 0
            case 0x2E: segment = 1
            case 0x36: segment = 2
            case 0x3E: segment = 3
            case 0x64: segment = 4
            case 0x65: segment = 5
            default: break prefixes
            }
        }
        if ssePrefix == 0 && opsize16 { ssePrefix = 0x66 }
        instruction.size = osize

        if b == 0x0F {
            try twoByte(try u8())
        } else {
            try oneByte(b)
        }
        instruction.length = UInt8(pc &- start)
        return instruction
    }

    static let aluOps: [Op] = [.add, .or, .adc, .sbb, .and, .sub, .xor, .cmp]
    static let shiftOps: [Op] = [.rol, .ror, .rcl, .rcr, .shl, .shr, .shl, .sar]

    mutating func oneByte(_ b: UInt8) throws {
        let v = osize
        switch b {
        case 0x00 ... 0x3F where b & 7 < 6:
            let op = Self.aluOps[Int(b >> 3)]
            switch b & 7 {
            case 0: let m = try modRM(); set(op, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
            case 1: let m = try modRM(); set(op, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
            case 2: let m = try modRM(); set(op, [.reg(.gp8, m.reg), try rmOperand(m, .gp8, memSize: 1)], size: 1)
            case 3: let m = try modRM(); set(op, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
            case 4: set(op, [.reg(.gp8, 0), try immediate(1)], size: 1)
            default: set(op, [.reg(gpClass(v), 0), try immediate(v)])
            }
        case 0x40 ... 0x47: set(.inc, [.reg(gpClass(v), b & 7)])
        case 0x48 ... 0x4F: set(.dec, [.reg(gpClass(v), b & 7)])
        case 0x50 ... 0x57: set(.push, [.reg(gpClass(v), b & 7)])
        case 0x58 ... 0x5F: set(.pop, [.reg(gpClass(v), b & 7)])
        case 0x60: set(.pusha, [])
        case 0x61: set(.popa, [])
        case 0x68: set(.push, [try immediate(v)])
        case 0x69:
            let m = try modRM()
            set(.imul, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v), try immediate(v)])
        case 0x6A: set(.push, [try signedImm8()])
        case 0x6B:
            let m = try modRM()
            set(.imul, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v), try signedImm8()])
        case 0x70 ... 0x7F:
            let rel = try i8()
            instruction.cond = b & 0xF
            set(.jcc, [.rel(pc &+ UInt32(bitPattern: rel))])
        case 0x80, 0x82:
            let m = try modRM()
            set(Self.aluOps[Int(m.reg)], [try rmOperand(m, .gp8, memSize: 1), try immediate(1)], size: 1)
        case 0x81:
            let m = try modRM()
            set(Self.aluOps[Int(m.reg)], [try rmOperand(m, gpClass(v), memSize: v), try immediate(v)])
        case 0x83:
            let m = try modRM()
            set(Self.aluOps[Int(m.reg)], [try rmOperand(m, gpClass(v), memSize: v), try signedImm8()])
        case 0x84: let m = try modRM(); set(.test, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
        case 0x85: let m = try modRM(); set(.test, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0x86: let m = try modRM(); set(.xchg, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
        case 0x87: let m = try modRM(); set(.xchg, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0x88: let m = try modRM(); set(.mov, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
        case 0x89: let m = try modRM(); set(.mov, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0x8A: let m = try modRM(); set(.mov, [.reg(.gp8, m.reg), try rmOperand(m, .gp8, memSize: 1)], size: 1)
        case 0x8B: let m = try modRM(); set(.mov, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
        case 0x8C:
            // A segment register stored to memory is always 16 bits wide.
            let m = try modRM()
            let size: UInt8 = m.mod == 3 ? v : 2
            set(.mov, [try rmOperand(m, gpClass(size), memSize: 2), .reg(.seg, m.reg)], size: size)
        case 0x8D:
            let m = try modRM()
            set(.lea, [.reg(gpClass(v), m.reg), try memoryOnly(m, size: 0)])
        case 0x8E: let m = try modRM(); set(.mov, [.reg(.seg, m.reg), try rmOperand(m, .gp16, memSize: 2)], size: 2)
        case 0x8F:
            let m = try modRM()
            guard m.reg == 0 else { throw fail("bad 8F group") }
            set(.pop, [try rmOperand(m, gpClass(v), memSize: v)])
        case 0x90: set(instruction.rep ? .pause : .nop, [])
        case 0x91 ... 0x97: set(.xchg, [.reg(gpClass(v), b & 7), .reg(gpClass(v), 0)])
        case 0x98: set(.cwde, [])
        case 0x99: set(.cdq, [])
        case 0x9B: set(.wait, [])
        case 0x9C: set(.pushf, [])
        case 0x9D: set(.popf, [])
        case 0x9E: set(.sahf, [])
        case 0x9F: set(.lahf, [])
        case 0xA0 ... 0xA3:
            let size: UInt8 = b & 1 == 0 ? 1 : v
            var mem = MemOperand(size: size)
            mem.disp = try i32()
            mem.segment = segment
            let reg = Operand.reg(gpClass(size), 0)
            set(.mov, b < 0xA2 ? [reg, .mem(mem)] : [.mem(mem), reg], size: size)
        case 0xA4, 0xA5: set(.movs, [], size: b == 0xA4 ? 1 : v)
        case 0xA6, 0xA7: set(.cmps, [], size: b == 0xA6 ? 1 : v)
        case 0xA8: set(.test, [.reg(.gp8, 0), try immediate(1)], size: 1)
        case 0xA9: set(.test, [.reg(gpClass(v), 0), try immediate(v)])
        case 0xAA, 0xAB: set(.stos, [], size: b == 0xAA ? 1 : v)
        case 0xAC, 0xAD: set(.lods, [], size: b == 0xAC ? 1 : v)
        case 0xAE, 0xAF: set(.scas, [], size: b == 0xAE ? 1 : v)
        case 0xB0 ... 0xB7: set(.mov, [.reg(.gp8, b & 7), try immediate(1)], size: 1)
        case 0xB8 ... 0xBF: set(.mov, [.reg(gpClass(v), b & 7), try immediate(v)])
        case 0xC0, 0xC1, 0xD0 ... 0xD3:
            let m = try modRM()
            let size: UInt8 = b & 1 == 0 ? 1 : v
            let target = try rmOperand(m, gpClass(size), memSize: size)
            let count: Operand
            switch b {
            case 0xC0, 0xC1: count = try immediate(1)
            case 0xD0, 0xD1: count = .imm(1, size: 0, signExtended: false) // implicit 1, not printed
            default: count = .reg(.gp8, 1)
            }
            set(Self.shiftOps[Int(m.reg)], [target, count], size: size)
        case 0xC2: set(.ret, [try immediate(2)])
        case 0xC3: set(.ret, [])
        case 0xC6, 0xC7:
            let m = try modRM()
            guard m.reg == 0 else { throw fail("bad C6/C7 group") }
            let size: UInt8 = b == 0xC6 ? 1 : v
            set(.mov, [try rmOperand(m, gpClass(size), memSize: size), try immediate(size)], size: size)
        case 0xC8: set(.enter, [try immediate(2), try immediate(1)])
        case 0xC9: set(.leave, [])
        case 0xCC: set(.int3, [])
        case 0xCD: set(.intN, [try immediate(1)])
        case 0xD7: set(.xlat, [], size: 1)
        case 0xD8 ... 0xDF: try x87(b)
        case 0xE0: set(.loopne, [.rel(pc &+ 1 &+ UInt32(bitPattern: try i8()))])
        case 0xE1: set(.loope, [.rel(pc &+ 1 &+ UInt32(bitPattern: try i8()))])
        case 0xE2: set(.loop, [.rel(pc &+ 1 &+ UInt32(bitPattern: try i8()))])
        case 0xE3: set(.jecxz, [.rel(pc &+ 1 &+ UInt32(bitPattern: try i8()))])
        case 0xE8: let rel = try i32(); set(.call, [.rel(pc &+ UInt32(bitPattern: rel))])
        case 0xE9: let rel = try i32(); set(.jmp, [.rel(pc &+ UInt32(bitPattern: rel))])
        case 0xEB: let rel = try i8(); set(.jmp, [.rel(pc &+ UInt32(bitPattern: rel))])
        case 0xF4: set(.hlt, [])
        case 0xF5: set(.cmc, [])
        case 0xF6, 0xF7:
            let m = try modRM()
            let size: UInt8 = b == 0xF6 ? 1 : v
            let target = try rmOperand(m, gpClass(size), memSize: size)
            switch m.reg {
            case 0, 1: set(.test, [target, try immediate(size)], size: size)
            case 2: set(.not, [target], size: size)
            case 3: set(.neg, [target], size: size)
            case 4: set(.mul, [target], size: size)
            case 5: set(.imul, [target], size: size)
            case 6: set(.div, [target], size: size)
            default: set(.idiv, [target], size: size)
            }
        case 0xF8: set(.clc, [])
        case 0xF9: set(.stc, [])
        case 0xFC: set(.cld, [])
        case 0xFD: set(.std, [])
        case 0xFE:
            let m = try modRM()
            guard m.reg < 2 else { throw fail("bad FE group") }
            set(m.reg == 0 ? .inc : .dec, [try rmOperand(m, .gp8, memSize: 1)], size: 1)
        case 0xFF:
            let m = try modRM()
            switch m.reg {
            case 0: set(.inc, [try rmOperand(m, gpClass(v), memSize: v)])
            case 1: set(.dec, [try rmOperand(m, gpClass(v), memSize: v)])
            case 2: set(.call, [try rmOperand(m, .gp32, memSize: 4)], size: 4)
            case 4: set(.jmp, [try rmOperand(m, .gp32, memSize: 4)], size: 4)
            case 6: set(.push, [try rmOperand(m, gpClass(v), memSize: v)])
            default: throw fail("far call/jmp is not supported")
            }
        default:
            throw fail(String(format: "unsupported opcode %02X", b))
        }
    }

    // MARK: Two-byte opcodes

    /// xmm register class with 66 prefix, mmx otherwise (for the shared MMX/SSE2 integer opcodes).
    var vectorClass: RegClass { ssePrefix == 0x66 ? .xmm : .mmx }
    mutating func sse(_ op: Op, _ m: (mod: UInt8, reg: UInt8, rm: UInt8), size: UInt8) throws {
        set(op, [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: size)])
    }

    mutating func sseByPrefix(_ m: (mod: UInt8, reg: UInt8, rm: UInt8),
                              ps: Op?, pd: Op?, ss: Op?, sd: Op?) throws {
        switch ssePrefix {
        case 0xF3: guard let ss else { throw fail("no F3 form") }; try sse(ss, m, size: 4)
        case 0xF2: guard let sd else { throw fail("no F2 form") }; try sse(sd, m, size: 8)
        case 0x66: guard let pd else { throw fail("no 66 form") }; try sse(pd, m, size: 16)
        default: guard let ps else { throw fail("no plain form") }; try sse(ps, m, size: 16)
        }
    }

    /// The MMX (no prefix) / SSE2 (66) integer instructions with operands P,Q or V,W.
    mutating func vectorInteger(_ op: Op, _ m: (mod: UInt8, reg: UInt8, rm: UInt8), mmxMemSize: UInt8 = 8) throws {
        let cls = vectorClass
        set(op, [.reg(cls, m.reg), try rmOperand(m, cls, memSize: cls == .xmm ? 16 : mmxMemSize)])
    }

    static let vectorIntegerOps: [UInt8: Op] = [
        0x60: .punpcklbw, 0x61: .punpcklwd, 0x62: .punpckldq, 0x63: .packsswb, 0x64: .pcmpgtb,
        0x65: .pcmpgtw, 0x66: .pcmpgtd, 0x67: .packuswb, 0x68: .punpckhbw, 0x69: .punpckhwd,
        0x6A: .punpckhdq, 0x6B: .packssdw, 0x6C: .punpcklqdq, 0x6D: .punpckhqdq,
        0x74: .pcmpeqb, 0x75: .pcmpeqw, 0x76: .pcmpeqd,
        0xD1: .psrlw, 0xD2: .psrld, 0xD3: .psrlq, 0xD4: .paddq, 0xD5: .pmullw,
        0xD8: .psubusb, 0xD9: .psubusw, 0xDA: .pminub, 0xDB: .pand, 0xDC: .paddusb, 0xDD: .paddusw,
        0xDE: .pmaxub, 0xDF: .pandn, 0xE0: .pavgb, 0xE1: .psraw, 0xE2: .psrad, 0xE3: .pavgw,
        0xE4: .pmulhuw, 0xE5: .pmulhw, 0xE8: .psubsb, 0xE9: .psubsw, 0xEA: .pminsw, 0xEB: .por,
        0xEC: .paddsb, 0xED: .paddsw, 0xEE: .pmaxsw, 0xEF: .pxor, 0xF1: .psllw, 0xF2: .pslld,
        0xF3: .psllq, 0xF4: .pmuludq, 0xF5: .pmaddwd, 0xF6: .psadbw, 0xF8: .psubb, 0xF9: .psubw,
        0xFA: .psubd, 0xFB: .psubq, 0xFC: .paddb, 0xFD: .paddw, 0xFE: .paddd,
    ]

    mutating func twoByte(_ b: UInt8) throws {
        let v = osize
        switch b {
        case 0x0B: set(.ud2, [])
        case 0x0D:
            let m = try modRM()
            instruction.cond = 0x10 | m.reg
            set(.prefetch, [try memoryOnly(m, size: 0)])
        case 0x18:
            let m = try modRM()
            instruction.cond = m.reg
            set(.prefetch, [try memoryOnly(m, size: 0)])
        case 0x1F:
            let m = try modRM()
            set(.nop, [try rmOperand(m, gpClass(v), memSize: 0)])
        case 0x10, 0x11:
            let m = try modRM()
            let (op, size): (Op, UInt8)
            switch ssePrefix {
            case 0xF3: (op, size) = (.movss, 4)
            case 0xF2: (op, size) = (.movsd, 8)
            case 0x66: (op, size) = (.movupd, 16)
            default: (op, size) = (.movups, 16)
            }
            let x = Operand.reg(.xmm, m.reg)
            let rm = try rmOperand(m, .xmm, memSize: size)
            set(op, b == 0x10 ? [x, rm] : [rm, x])
        case 0x12:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: set(.movlpd, [.reg(.xmm, m.reg), try memoryOnly(m, size: 8)])
            case 0xF2: try sse(.movddup, m, size: 8)
            case 0xF3: try sse(.movsldup, m, size: 16)
            default:
                if m.mod == 3 { set(.movhlps, [.reg(.xmm, m.reg), .reg(.xmm, m.rm)]) }
                else { set(.movlps, [.reg(.xmm, m.reg), try memoryOnly(m, size: 8)]) }
            }
        case 0x13, 0x17:
            let m = try modRM()
            let op: Op = b == 0x13 ? (ssePrefix == 0x66 ? .movlpd : .movlps) : (ssePrefix == 0x66 ? .movhpd : .movhps)
            set(op, [try memoryOnly(m, size: 8), .reg(.xmm, m.reg)])
        case 0x14: let m = try modRM(); try sse(ssePrefix == 0x66 ? .unpcklpd : .unpcklps, m, size: 16)
        case 0x15: let m = try modRM(); try sse(ssePrefix == 0x66 ? .unpckhpd : .unpckhps, m, size: 16)
        case 0x16:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: set(.movhpd, [.reg(.xmm, m.reg), try memoryOnly(m, size: 8)])
            case 0xF3: try sse(.movshdup, m, size: 16)
            default:
                if m.mod == 3 { set(.movlhps, [.reg(.xmm, m.reg), .reg(.xmm, m.rm)]) }
                else { set(.movhps, [.reg(.xmm, m.reg), try memoryOnly(m, size: 8)]) }
            }
        case 0x28, 0x29:
            let m = try modRM()
            let op: Op = ssePrefix == 0x66 ? .movapd : .movaps
            let x = Operand.reg(.xmm, m.reg)
            let rm = try rmOperand(m, .xmm, memSize: 16)
            set(op, b == 0x28 ? [x, rm] : [rm, x])
        case 0x2A:
            let m = try modRM()
            switch ssePrefix {
            case 0xF3: set(.cvtsi2ss, [.reg(.xmm, m.reg), try rmOperand(m, .gp32, memSize: 4)])
            case 0xF2: set(.cvtsi2sd, [.reg(.xmm, m.reg), try rmOperand(m, .gp32, memSize: 4)])
            default: set(.cvtpi2ps, [.reg(.xmm, m.reg), try rmOperand(m, .mmx, memSize: 8)])
            }
        case 0x2B:
            let m = try modRM()
            set(.movntps, [try memoryOnly(m, size: 16), .reg(.xmm, m.reg)])
        case 0x2C, 0x2D:
            let m = try modRM()
            let truncate = b == 0x2C
            switch ssePrefix {
            case 0xF3: set(truncate ? .cvttss2si : .cvtss2si, [.reg(.gp32, m.reg), try rmOperand(m, .xmm, memSize: 4)])
            case 0xF2: set(truncate ? .cvttsd2si : .cvtsd2si, [.reg(.gp32, m.reg), try rmOperand(m, .xmm, memSize: 8)])
            default: set(truncate ? .cvttps2pi : .cvtps2pi, [.reg(.mmx, m.reg), try rmOperand(m, .xmm, memSize: 8)])
            }
        case 0x2E: let m = try modRM(); try sse(ssePrefix == 0x66 ? .ucomisd : .ucomiss, m, size: ssePrefix == 0x66 ? 8 : 4)
        case 0x2F: let m = try modRM(); try sse(ssePrefix == 0x66 ? .comisd : .comiss, m, size: ssePrefix == 0x66 ? 8 : 4)
        case 0x31: set(.rdtsc, [])
        case 0x40 ... 0x4F:
            let m = try modRM()
            instruction.cond = b & 0xF
            set(.cmovcc, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
        case 0x50:
            let m = try modRM()
            guard m.mod == 3 else { throw fail("movmsk needs a register") }
            set(ssePrefix == 0x66 ? .movmskpd : .movmskps, [.reg(.gp32, m.reg), .reg(.xmm, m.rm)])
        case 0x51: let m = try modRM(); try sseByPrefix(m, ps: .sqrtps, pd: .sqrtpd, ss: .sqrtss, sd: .sqrtsd)
        case 0x52: let m = try modRM(); try sseByPrefix(m, ps: .rsqrtps, pd: nil, ss: .rsqrtss, sd: nil)
        case 0x53: let m = try modRM(); try sseByPrefix(m, ps: .rcpps, pd: nil, ss: .rcpss, sd: nil)
        case 0x54: let m = try modRM(); try sseByPrefix(m, ps: .andps, pd: .andpd, ss: nil, sd: nil)
        case 0x55: let m = try modRM(); try sseByPrefix(m, ps: .andnps, pd: .andnpd, ss: nil, sd: nil)
        case 0x56: let m = try modRM(); try sseByPrefix(m, ps: .orps, pd: .orpd, ss: nil, sd: nil)
        case 0x57: let m = try modRM(); try sseByPrefix(m, ps: .xorps, pd: .xorpd, ss: nil, sd: nil)
        case 0x58: let m = try modRM(); try sseByPrefix(m, ps: .addps, pd: .addpd, ss: .addss, sd: .addsd)
        case 0x59: let m = try modRM(); try sseByPrefix(m, ps: .mulps, pd: .mulpd, ss: .mulss, sd: .mulsd)
        case 0x5A:
            let m = try modRM()
            switch ssePrefix {
            case 0xF3: try sse(.cvtss2sd, m, size: 4)
            case 0xF2: try sse(.cvtsd2ss, m, size: 8)
            case 0x66: try sse(.cvtpd2ps, m, size: 16)
            default: try sse(.cvtps2pd, m, size: 8)
            }
        case 0x5B:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: try sse(.cvtps2dq, m, size: 16)
            case 0xF3: try sse(.cvttps2dq, m, size: 16)
            default: try sse(.cvtdq2ps, m, size: 16)
            }
        case 0x5C: let m = try modRM(); try sseByPrefix(m, ps: .subps, pd: .subpd, ss: .subss, sd: .subsd)
        case 0x5D: let m = try modRM(); try sseByPrefix(m, ps: .minps, pd: .minpd, ss: .minss, sd: .minsd)
        case 0x5E: let m = try modRM(); try sseByPrefix(m, ps: .divps, pd: .divpd, ss: .divss, sd: .divsd)
        case 0x5F: let m = try modRM(); try sseByPrefix(m, ps: .maxps, pd: .maxpd, ss: .maxss, sd: .maxsd)
        case 0x60 ... 0x62:
            // MMX punpckl* read only 32 bits from memory.
            let m = try modRM(); try vectorInteger(Self.vectorIntegerOps[b]!, m, mmxMemSize: 4)
        case 0x63 ... 0x6D, 0x74 ... 0x76:
            let m = try modRM(); try vectorInteger(Self.vectorIntegerOps[b]!, m)
        case 0x6E:
            let m = try modRM()
            set(.movd, [.reg(vectorClass, m.reg), try rmOperand(m, .gp32, memSize: 4)])
        case 0x6F, 0x7F:
            let m = try modRM()
            let (op, cls, size): (Op, RegClass, UInt8)
            switch ssePrefix {
            case 0x66: (op, cls, size) = (.movdqa, .xmm, 16)
            case 0xF3: (op, cls, size) = (.movdqu, .xmm, 16)
            default: (op, cls, size) = (.movq, .mmx, 8)
            }
            let r = Operand.reg(cls, m.reg)
            let rm = try rmOperand(m, cls, memSize: size)
            set(op, b == 0x6F ? [r, rm] : [rm, r])
        case 0x70:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: set(.pshufd, [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: 16), try immediate(1)])
            case 0xF3: set(.pshufhw, [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: 16), try immediate(1)])
            case 0xF2: set(.pshuflw, [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: 16), try immediate(1)])
            default: set(.pshufw, [.reg(.mmx, m.reg), try rmOperand(m, .mmx, memSize: 8), try immediate(1)])
            }
        case 0x71 ... 0x73:
            let m = try modRM()
            guard m.mod == 3 else { throw fail("shift group needs a register") }
            let op: Op?
            switch (b, m.reg) {
            case (0x71, 2): op = .psrlw
            case (0x71, 4): op = .psraw
            case (0x71, 6): op = .psllw
            case (0x72, 2): op = .psrld
            case (0x72, 4): op = .psrad
            case (0x72, 6): op = .pslld
            case (0x73, 2): op = .psrlq
            case (0x73, 3): op = .psrldq
            case (0x73, 6): op = .psllq
            case (0x73, 7): op = .pslldq
            default: op = nil
            }
            guard let op else { throw fail("bad vector shift group") }
            set(op, [.reg(vectorClass, m.rm), try immediate(1)])
        case 0x77: set(.emms, [])
        case 0x7C, 0x7D:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: try sse(b == 0x7C ? .haddpd : .hsubpd, m, size: 16)
            case 0xF2: try sse(b == 0x7C ? .haddps : .hsubps, m, size: 16)
            default: throw fail("bad 7C/7D form")
            }
        case 0x7E:
            let m = try modRM()
            if ssePrefix == 0xF3 {
                set(.movq, [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: 8)])
            } else {
                set(.movd, [try rmOperand(m, .gp32, memSize: 4), .reg(vectorClass, m.reg)])
            }
        case 0x80 ... 0x8F:
            let rel = try i32()
            instruction.cond = b & 0xF
            set(.jcc, [.rel(pc &+ UInt32(bitPattern: rel))])
        case 0x90 ... 0x9F:
            let m = try modRM()
            instruction.cond = b & 0xF
            set(.setcc, [try rmOperand(m, .gp8, memSize: 1)], size: 1)
        case 0xA2: set(.cpuid, [])
        case 0xA3, 0xAB, 0xB3, 0xBB:
            let m = try modRM()
            let op: Op = b == 0xA3 ? .bt : b == 0xAB ? .bts : b == 0xB3 ? .btr : .btc
            set(op, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0xA4, 0xA5, 0xAC, 0xAD:
            let m = try modRM()
            let op: Op = b < 0xAC ? .shld : .shrd
            let target = try rmOperand(m, gpClass(v), memSize: v)
            let count: Operand = b & 1 == 0 ? try immediate(1) : .reg(.gp8, 1)
            set(op, [target, .reg(gpClass(v), m.reg), count])
        case 0xAE:
            let m = try modRM()
            if m.mod == 3 {
                switch m.reg {
                case 5: set(.lfence, [])
                case 6: set(.mfence, [])
                case 7: set(.sfence, [])
                default: throw fail("bad AE group")
                }
            } else {
                switch m.reg {
                case 2: set(.ldmxcsr, [try memoryOnly(m, size: 4)])
                case 3: set(.stmxcsr, [try memoryOnly(m, size: 4)])
                case 7: set(.clflush, [try memoryOnly(m, size: 1)])
                default: throw fail("unsupported AE group /\(m.reg)")
                }
            }
        case 0xAF:
            let m = try modRM()
            set(.imul, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
        case 0xB0: let m = try modRM(); set(.cmpxchg, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
        case 0xB1: let m = try modRM(); set(.cmpxchg, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0xB6, 0xBE:
            let m = try modRM()
            set(b == 0xB6 ? .movzx : .movsx, [.reg(gpClass(v), m.reg), try rmOperand(m, .gp8, memSize: 1)])
        case 0xB7, 0xBF:
            let m = try modRM()
            set(b == 0xB7 ? .movzx : .movsx, [.reg(gpClass(v), m.reg), try rmOperand(m, .gp16, memSize: 2)])
        case 0xBA:
            let m = try modRM()
            let ops: [Op?] = [nil, nil, nil, nil, .bt, .bts, .btr, .btc]
            guard let op = ops[Int(m.reg)] else { throw fail("bad BA group") }
            set(op, [try rmOperand(m, gpClass(v), memSize: v), try immediate(1)])
        case 0xBC: let m = try modRM(); set(.bsf, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
        case 0xBD: let m = try modRM(); set(.bsr, [.reg(gpClass(v), m.reg), try rmOperand(m, gpClass(v), memSize: v)])
        case 0xC0: let m = try modRM(); set(.xadd, [try rmOperand(m, .gp8, memSize: 1), .reg(.gp8, m.reg)], size: 1)
        case 0xC1: let m = try modRM(); set(.xadd, [try rmOperand(m, gpClass(v), memSize: v), .reg(gpClass(v), m.reg)])
        case 0xC2:
            let m = try modRM()
            let op: Op, size: UInt8
            switch ssePrefix {
            case 0xF3: (op, size) = (.cmpss, 4)
            case 0xF2: (op, size) = (.cmpsd_sse, 8)
            case 0x66: (op, size) = (.cmppd, 16)
            default: (op, size) = (.cmpps, 16)
            }
            let operands = [Operand.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: size)]
            guard case .imm(let predicate, _, _) = try immediate(1) else { throw fail("cmp predicate") }
            instruction.cond = UInt8(predicate)
            set(op, operands)
        case 0xC3:
            let m = try modRM()
            set(.movnti, [try memoryOnly(m, size: 4), .reg(.gp32, m.reg)])
        case 0xC4:
            let m = try modRM()
            set(.pinsrw, [.reg(vectorClass, m.reg), try rmOperand(m, .gp32, memSize: 2), try immediate(1)])
        case 0xC5:
            let m = try modRM()
            guard m.mod == 3 else { throw fail("pextrw needs a register") }
            set(.pextrw, [.reg(.gp32, m.reg), .reg(vectorClass, m.rm), try immediate(1)])
        case 0xC6:
            let m = try modRM()
            set(ssePrefix == 0x66 ? .shufpd : .shufps,
                [.reg(.xmm, m.reg), try rmOperand(m, .xmm, memSize: 16), try immediate(1)])
        case 0xC7:
            let m = try modRM()
            guard m.reg == 1 else { throw fail("bad C7 group") }
            set(.cmpxchg8b, [try memoryOnly(m, size: 8)])
        case 0xC8 ... 0xCF: set(.bswap, [.reg(.gp32, b & 7)])
        case 0xD0:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: try sse(.addsubpd, m, size: 16)
            case 0xF2: try sse(.addsubps, m, size: 16)
            default: throw fail("bad D0 form")
            }
        case 0xD6:
            let m = try modRM()
            guard ssePrefix == 0x66 else { throw fail("bad D6 form") }
            set(.movq, [try rmOperand(m, .xmm, memSize: 8), .reg(.xmm, m.reg)])
        case 0xD7:
            let m = try modRM()
            guard m.mod == 3 else { throw fail("pmovmskb needs a register") }
            set(.pmovmskb, [.reg(.gp32, m.reg), .reg(vectorClass, m.rm)])
        case 0xE6:
            let m = try modRM()
            switch ssePrefix {
            case 0x66: try sse(.cvttpd2dq, m, size: 16)
            case 0xF3: try sse(.cvtdq2pd, m, size: 8)
            case 0xF2: try sse(.cvtpd2dq, m, size: 16)
            default: throw fail("bad E6 form")
            }
        case 0xE7:
            let m = try modRM()
            set(.movntdq, [try memoryOnly(m, size: 16), .reg(.xmm, m.reg)])
        default:
            if let op = Self.vectorIntegerOps[b] {
                let m = try modRM()
                try vectorInteger(op, m)
            } else {
                throw fail(String(format: "unsupported opcode 0F %02X", b))
            }
        }
    }

    // MARK: x87

    static let arithmetic: [Op] = [.fadd, .fmul, .fcom, .fcomp, .fsub, .fsubr, .fdiv, .fdivr]
    static let integerArithmetic: [Op] = [.fiadd, .fimul, .ficom, .ficomp, .fisub, .fisubr, .fidiv, .fidivr]

    mutating func x87(_ b: UInt8) throws {
        let m = try modRM()
        let st0 = Operand.reg(.st, 0)
        let sti = Operand.reg(.st, m.rm)
        if m.mod != 3 {
            func mem(_ size: UInt8) throws -> Operand { try rmOperand(m, .gp32, memSize: size) }
            switch (b, m.reg) {
            case (0xD8, _): set(Self.arithmetic[Int(m.reg)], [try mem(4)])
            case (0xDC, _): set(Self.arithmetic[Int(m.reg)], [try mem(8)])
            case (0xDA, _): set(Self.integerArithmetic[Int(m.reg)], [try mem(4)])
            case (0xDE, _): set(Self.integerArithmetic[Int(m.reg)], [try mem(2)])
            case (0xD9, 0): set(.fld, [try mem(4)])
            case (0xD9, 2): set(.fst, [try mem(4)])
            case (0xD9, 3): set(.fstp, [try mem(4)])
            case (0xD9, 4): set(.fldenv, [try mem(28)])
            case (0xD9, 5): set(.fldcw, [try mem(2)])
            case (0xD9, 6): set(.fnstenv, [try mem(28)])
            case (0xD9, 7): set(.fnstcw, [try mem(2)])
            case (0xDB, 0): set(.fild, [try mem(4)])
            case (0xDB, 1): set(.fisttp, [try mem(4)])
            case (0xDB, 2): set(.fist, [try mem(4)])
            case (0xDB, 3): set(.fistp, [try mem(4)])
            case (0xDB, 5): set(.fld, [try mem(10)])
            case (0xDB, 7): set(.fstp, [try mem(10)])
            case (0xDD, 0): set(.fld, [try mem(8)])
            case (0xDD, 1): set(.fisttp, [try mem(8)])
            case (0xDD, 2): set(.fst, [try mem(8)])
            case (0xDD, 3): set(.fstp, [try mem(8)])
            case (0xDD, 4): set(.frstor, [try mem(108)])
            case (0xDD, 6): set(.fnsave, [try mem(108)])
            case (0xDD, 7): set(.fnstsw, [try mem(2)])
            case (0xDF, 0): set(.fild, [try mem(2)])
            case (0xDF, 1): set(.fisttp, [try mem(2)])
            case (0xDF, 2): set(.fist, [try mem(2)])
            case (0xDF, 3): set(.fistp, [try mem(2)])
            case (0xDF, 4): set(.fbld, [try mem(10)])
            case (0xDF, 5): set(.fild, [try mem(8)])
            case (0xDF, 6): set(.fbstp, [try mem(10)])
            case (0xDF, 7): set(.fistp, [try mem(8)])
            default: throw fail("unsupported x87 memory form")
            }
            return
        }
        let low = m.reg << 3 | m.rm
        switch b {
        case 0xD8: set(Self.arithmetic[Int(m.reg)], [st0, sti])
        case 0xD9:
            switch m.reg {
            case 0: set(.fld, [sti])
            case 1: set(.fxch, [sti])
            default:
                let table: [UInt8: Op] = [
                    0x10: .fnop, 0x20: .fchs, 0x21: .fabs, 0x24: .ftst, 0x25: .fxam, 0x28: .fld1, 0x29: .fldl2t,
                    0x2A: .fldl2e, 0x2B: .fldpi, 0x2C: .fldlg2, 0x2D: .fldln2, 0x2E: .fldz, 0x30: .f2xm1,
                    0x31: .fyl2x, 0x32: .fptan, 0x33: .fpatan, 0x34: .fxtract, 0x35: .fprem1, 0x36: .fdecstp,
                    0x37: .fincstp, 0x38: .fprem, 0x39: .fyl2xp1, 0x3A: .fsqrt, 0x3B: .fsincos, 0x3C: .frndint,
                    0x3D: .fscale, 0x3E: .fsin, 0x3F: .fcos,
                ]
                guard let op = table[low] else { throw fail("unsupported D9 form") }
                set(op, [])
            }
        case 0xDA:
            if low == 0x29 { set(.fucompp, []); return }
            guard m.reg < 4 else { throw fail("unsupported DA form") }
            instruction.cond = [2, 4, 6, 10][Int(m.reg)] // b, e, be, u (p)
            set(.fcmov, [st0, sti])
        case 0xDB:
            switch m.reg {
            case 0 ... 3:
                instruction.cond = [3, 5, 7, 11][Int(m.reg)] // nb, ne, nbe, nu
                set(.fcmov, [st0, sti])
            case 4 where m.rm == 2: set(.fnclex, [])
            case 4 where m.rm == 3: set(.fninit, [])
            case 5: set(.fucomi, [st0, sti])
            case 6: set(.fcomi, [st0, sti])
            default: throw fail("unsupported DB form")
            }
        case 0xDC:
            let ops: [Op?] = [.fadd, .fmul, nil, nil, .fsubr, .fsub, .fdivr, .fdiv]
            guard let op = ops[Int(m.reg)] else { throw fail("unsupported DC form") }
            set(op, [sti, st0])
        case 0xDD:
            switch m.reg {
            case 0: set(.ffree, [sti])
            case 2: set(.fst, [sti])
            case 3: set(.fstp, [sti])
            case 4: set(.fucom, [sti])
            case 5: set(.fucomp, [sti])
            default: throw fail("unsupported DD form")
            }
        case 0xDE:
            if low == 0x19 { set(.fcompp, []); return }
            let ops: [Op?] = [.faddp, .fmulp, nil, nil, .fsubrp, .fsubp, .fdivrp, .fdivp]
            guard let op = ops[Int(m.reg)] else { throw fail("unsupported DE form") }
            set(op, [sti, st0])
        default: // 0xDF
            switch m.reg {
            case 4 where m.rm == 0: set(.fnstsw, [.reg(.gp16, 0)])
            case 5: set(.fucomip, [st0, sti])
            case 6: set(.fcomip, [st0, sti])
            default: throw fail("unsupported DF form")
            }
        }
    }
}
