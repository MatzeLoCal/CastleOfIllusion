import Foundation

/// Prints an instruction in the AT&T syntax of Apple's `objdump -d`, so that every decoded
/// instruction can be compared with the system disassembler as an independent check.
enum ATTPrinter {
    static let gp32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
    static let gp16 = ["ax", "cx", "dx", "bx", "sp", "bp", "si", "di"]
    static let gp8 = ["al", "cl", "dl", "bl", "ah", "ch", "dh", "bh"]
    static let segments = ["es", "cs", "ss", "ds", "fs", "gs"]
    static let comparePredicates = ["eq", "lt", "le", "unord", "neq", "nlt", "nle", "ord"]

    static func hex(_ value: UInt32) -> String { "0x" + String(value, radix: 16) }
    static func signedHex(_ value: Int64) -> String { value < 0 ? "-0x" + String(-value, radix: 16) : "0x" + String(value, radix: 16) }

    static func register(_ cls: RegClass, _ n: UInt8) -> String {
        switch cls {
        case .gp32: return "%" + gp32[Int(n)]
        case .gp16: return "%" + gp16[Int(n)]
        case .gp8: return "%" + gp8[Int(n)]
        case .xmm: return "%xmm\(n)"
        case .mmx: return "%mm\(n)"
        case .st: return "%st(\(n))"
        case .seg: return "%" + (n < 6 ? segments[Int(n)] : "seg\(n)")
        }
    }

    static func memory(_ m: MemOperand) -> String {
        var s = m.segment.map { "%" + segments[Int($0)] + ":" } ?? ""
        if m.base == nil && m.index == nil {
            return s + hex(UInt32(bitPattern: m.disp))
        }
        if m.disp != 0 { s += signedHex(Int64(m.disp)) }
        s += "("
        if let base = m.base { s += "%" + gp32[Int(base)] }
        if let index = m.index {
            s += ",%" + gp32[Int(index)]
            if m.scale != 1 { s += ",\(m.scale)" }
        }
        return s + ")"
    }

    /// objdump prints the imm8 of byte-sized integer instructions as signed numbers, and every other
    /// imm8 (shift counts, SSE shuffle masks) as unsigned.
    static func operand(_ o: Operand, signedBytes: Bool = false) -> String? {
        switch o {
        case .reg(let cls, let n): return register(cls, n)
        case .mem(let m): return memory(m)
        case .imm(let value, let size, let signExtended):
            if size == 0 { return nil } // implicit shift count of 1
            if signExtended { return "$" + signedHex(Int64(Int32(bitPattern: value))) }
            if size == 1 && signedBytes { return "$" + signedHex(Int64(Int8(truncatingIfNeeded: value))) }
            return "$" + hex(value)
        case .rel(let target): return hex(target)
        }
    }

    static func sizeSuffix(_ size: UInt8) -> String { size == 1 ? "b" : size == 2 ? "w" : "l" }

    static let suffixedOps: Set<Op> = [
        .add, .or, .adc, .sbb, .and, .sub, .xor, .cmp, .test, .inc, .dec, .not, .neg, .mul, .imul, .div, .idiv,
        .mov, .lea, .push, .pop, .xchg, .xadd, .cmpxchg, .rol, .ror, .rcl, .rcr, .shl, .shr, .sar, .shld, .shrd,
        .bt, .bts, .btr, .btc, .bsf, .bsr, .bswap,
    ]

    static func mnemonic(_ i: Instruction) -> String {
        let cond = Instruction.conditionNames[Int(i.cond & 0xF)]
        switch i.op {
        case let op where suffixedOps.contains(op):
            return op.rawValue + sizeSuffix(i.size)
        case .movzx, .movsx:
            var sourceSize: UInt8 = 1
            if case .reg(let cls, _) = i.operands[1] { sourceSize = cls == .gp8 ? 1 : 2 }
            if case .mem(let m) = i.operands[1] { sourceSize = m.size }
            return (i.op == .movzx ? "movz" : "movs") + sizeSuffix(sourceSize) + sizeSuffix(i.size)
        case .call: return "calll"
        case .ret: return "retl"
        case .jmp: return i.operands.first.map { if case .rel = $0 { return "jmp" } else { return "jmpl" } } ?? "jmp"
        case .jcc: return "j" + cond
        case .setcc: return "set" + cond
        case .cmovcc: return "cmov" + cond + sizeSuffix(i.size)
        case .cdq: return i.size == 2 ? "cwtd" : "cltd"
        case .cwde: return i.size == 2 ? "cbtw" : "cwtl"
        case .nop: return i.operands.isEmpty ? "nop" : "nop" + sizeSuffix(i.size)
        case .pushf: return "pushfl"
        case .popf: return "popfl"
        case .pusha: return "pushal"
        case .popa: return "popal"
        case .intN: return "int"
        case .xlat: return "xlatb"
        case .movs, .stos, .cmps, .scas, .lods: return i.op.rawValue + sizeSuffix(i.size)
        case .prefetch:
            if i.cond & 0x10 != 0 { return i.cond & 0xF == 1 ? "prefetchw" : "prefetch" }
            return ["prefetchnta", "prefetcht0", "prefetcht1", "prefetcht2"][Int(i.cond & 3)]
        case .cmpss, .cmpsd_sse, .cmpps, .cmppd:
            let form = i.op == .cmpss ? "ss" : i.op == .cmpsd_sse ? "sd" : i.op == .cmpps ? "ps" : "pd"
            return "cmp" + (i.cond < 8 ? comparePredicates[Int(i.cond)] : "?") + form
        case .cvtsi2ss, .cvtsi2sd:
            return i.op.rawValue + (i.operands[1].isMemory ? "l" : "")
        case .fld, .fst, .fstp:
            guard let m = i.operands.first?.memory else { return i.op.rawValue }
            return i.op.rawValue + (m.size == 4 ? "s" : m.size == 8 ? "l" : "t")
        case .fild, .fist, .fistp, .fisttp:
            guard let m = i.operands.first?.memory else { return i.op.rawValue }
            return i.op.rawValue + (m.size == 2 ? "s" : m.size == 4 ? "l" : "ll")
        case .fadd, .fmul, .fcom, .fcomp, .fsub, .fsubr, .fdiv, .fdivr:
            guard let m = i.operands.first?.memory else { return i.op.rawValue }
            return i.op.rawValue + (m.size == 4 ? "s" : "l")
        case .fiadd, .fimul, .ficom, .ficomp, .fisub, .fisubr, .fidiv, .fidivr:
            guard let m = i.operands.first?.memory else { return i.op.rawValue }
            return i.op.rawValue + (m.size == 2 ? "s" : "l")
        default:
            return i.op.rawValue
        }
    }

    /// Operand list for the string instructions, which objdump prints with their implicit operands.
    static func stringOperands(_ i: Instruction) -> [String] {
        let acc = i.size == 1 ? "%al" : i.size == 2 ? "%ax" : "%eax"
        switch i.op {
        case .movs: return ["(%esi)", "%es:(%edi)"]
        case .stos: return [acc, "%es:(%edi)"]
        case .lods: return ["(%esi)", acc]
        case .scas: return ["%es:(%edi)", acc]
        default: return ["%es:(%edi)", "(%esi)"] // cmps
        }
    }

    static func text(_ i: Instruction) -> String {
        var operands: [String]
        switch i.op {
        case .movs, .stos, .lods, .scas, .cmps:
            operands = stringOperands(i)
        default:
            let signedBytes = i.size == 1 && suffixedOps.contains(i.op)
            operands = i.operands.reversed().compactMap { operand($0, signedBytes: signedBytes) }
        }
        if i.op == .call || i.op == .jmp, i.directTarget == nil {
            operands = operands.map { "*" + $0 }
        }
        var prefix = ""
        if i.lock { prefix = "lock " }
        if [.movs, .stos, .lods, .scas, .cmps].contains(i.op) {
            if i.repne { prefix = "repne " } else if i.rep { prefix = "rep " }
        }
        let m = mnemonic(i)
        return prefix + (operands.isEmpty ? m : m + " " + operands.joined(separator: ", "))
    }
}
