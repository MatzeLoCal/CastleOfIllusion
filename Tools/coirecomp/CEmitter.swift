import Foundation

/// Translates one decoded function into C.
///
/// Registers become locals (`eax` … `edi`, `x0` … `x7`); before a call they are written back to
/// `cpu` and re-read after it (COI_SPILL / COI_RELOAD, defined per function). Flags are only computed
/// where something reads them: a branch right after its compare uses the compared values directly
/// (fused), every other reader uses the flag locals `cf pf zf sf of`.
final class FunctionEmitter {
    let program: Program
    let f: DecodedFunction
    let plan: FunctionPlan
    let withComments: Bool

    private var body: [String] = []
    private var usedRegisters: Set<UInt8> = []
    private var usedXmm: Set<UInt8> = []
    private var usedFlags: Set<String> = []
    private var integerCaptures: [UInt32] = []
    private var floatCaptures: [UInt32] = []
    private(set) var untranslated: [(UInt32, String)] = []
    private(set) var unknownTargets: [(UInt32, UInt32)] = []
    private(set) var referencedNative: Set<UInt32> = []
    private(set) var referencedImports: Set<Int> = []

    static let gp32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]

    init(program: Program, function: DecodedFunction, withComments: Bool = false) {
        self.program = program
        self.f = function
        self.plan = FunctionPlan(function)
        self.withComments = withComments
    }

    // MARK: - Output

    func emit() -> String {
        for block in plan.blocks {
            if plan.labels.contains(block.start) { body.append(String(format: "L_%08X:;", block.start)) }
            for address in block.addresses {
                let i = f.instructions[address]!
                if withComments { body.append(String(format: "    /* %08X  %@ */", address, ATTPrinter.text(i))) }
                emit(i)
            }
            // A block that ends without a transfer continues at the next address; if that address
            // was not decoded (after a call that never returns), execution has left the function.
            let last = f.instructions[block.addresses.last!]!
            if !Self.endsBlock(last) && f.instructions[last.end] == nil {
                spillAnd(String(format: "coi_fell_off(cpu, 0x%08Xu); return;", last.end))
            }
        }

        var out: [String] = []
        let name = program.demangled[f.start] ?? f.function.name
        out.append("/* \(name.replacingOccurrences(of: "*/", with: "* /")) */")
        out.append("void \(Program.functionName(f.start))(coi_cpu *cpu)")
        out.append("{")
        let registers = usedRegisters.sorted()
        if !registers.isEmpty {
            out.append("    uint32_t " + registers.map { "\(Self.gp32[Int($0)]) = cpu->\(Self.gp32[Int($0)])" }.joined(separator: ", ") + ";")
        }
        for x in usedXmm.sorted() { out.append("    coi_xmm x\(x) = cpu->xmm[\(x)];") }
        if !usedFlags.isEmpty {
            out.append("    uint32_t " + usedFlags.sorted().map { "\($0) COI_UNUSED = 0" }.joined(separator: ", ") + ";")
        }
        for s in integerCaptures { out.append(String(format: "    uint32_t s%X_a COI_UNUSED = 0, s%X_b COI_UNUSED = 0, s%X_r COI_UNUSED = 0;", s, s, s)) }
        for s in floatCaptures { out.append(String(format: "    double s%X_a COI_UNUSED = 0, s%X_b COI_UNUSED = 0;", s, s)) }
        let spill = registers.map { "cpu->\(Self.gp32[Int($0)]) = \(Self.gp32[Int($0)]);" }
            + usedXmm.sorted().map { "cpu->xmm[\($0)] = x\($0);" }
        let reload = registers.map { "\(Self.gp32[Int($0)]) = cpu->\(Self.gp32[Int($0)]);" }
            + usedXmm.sorted().map { "x\($0) = cpu->xmm[\($0)];" }
        out.append("#define COI_SPILL do { " + spill.joined(separator: " ") + " } while (0)")
        out.append("#define COI_RELOAD do { " + reload.joined(separator: " ") + " } while (0)")
        out.append(contentsOf: body)
        out.append("#undef COI_SPILL")
        out.append("#undef COI_RELOAD")
        out.append("}")
        return out.joined(separator: "\n") + "\n"
    }

    static func endsBlock(_ i: Instruction) -> Bool {
        switch i.op {
        case .jmp, .ret, .ud2, .hlt, .int3: return true
        default: return false
        }
    }

    // MARK: - Helpers

    func line(_ s: String) { body.append("    " + s) }
    func spillAnd(_ s: String) { line("COI_SPILL; " + s) }
    func fail(_ i: Instruction, _ why: String) {
        untranslated.append((i.address, why))
        spillAnd(String(format: "coi_untranslated(cpu, 0x%08Xu); return;", i.address))
    }

    func hex(_ v: UInt32) -> String { String(format: "0x%Xu", v) }

    func reg(_ n: UInt8) -> String {
        usedRegisters.insert(n)
        return Self.gp32[Int(n)]
    }

    func xmm(_ n: UInt8) -> String {
        usedXmm.insert(n)
        return "x\(n)"
    }

    func flag(_ name: String) -> String {
        usedFlags.insert(name)
        return name
    }

    static func uType(_ size: UInt8) -> String { size == 1 ? "uint8_t" : size == 2 ? "uint16_t" : "uint32_t" }
    static func sType(_ size: UInt8) -> String { size == 1 ? "int8_t" : size == 2 ? "int16_t" : "int32_t" }
    static func bits(_ size: UInt8) -> Int { Int(size) * 8 }

    func ea(_ m: MemOperand) -> String {
        var terms: [String] = []
        if let base = m.base { terms.append(reg(base)) }
        if let index = m.index { terms.append(m.scale == 1 ? reg(index) : "\(reg(index)) * \(m.scale)u") }
        if m.disp != 0 || terms.isEmpty { terms.append(hex(UInt32(bitPattern: m.disp))) }
        return terms.count == 1 && m.base == nil && m.index == nil ? terms[0] : "(uint32_t)(" + terms.joined(separator: " + ") + ")"
    }

    /// A value read as an unsigned integer of `size` bytes (in a uint32_t expression).
    func read(_ o: Operand, _ size: UInt8) -> String {
        switch o {
        case .reg(let cls, let n):
            switch cls {
            case .gp32: return reg(n)
            case .gp16: return "(uint16_t)\(reg(n))"
            case .gp8: return n < 4 ? "(uint8_t)\(reg(n))" : "(uint8_t)(\(reg(n - 4)) >> 8)"
            case .seg: return hex([0x23, 0x1B, 0x23, 0x23, 0, 0x0F][Int(min(n, 5))])
            case .xmm: return "\(xmm(n)).u[0]"
            case .mmx: return "(uint32_t)cpu->mm[\(n)]"
            case .st: return "0u"
            }
        case .mem(let m):
            let a = ea(m)
            return size == 1 ? "coi_r8(\(a))" : size == 2 ? "coi_r16(\(a))" : "coi_r32(\(a))"
        case .imm(let v, _, _):
            let mask: UInt32 = size == 1 ? 0xFF : size == 2 ? 0xFFFF : 0xFFFF_FFFF
            return hex(v & mask)
        case .rel(let t):
            return hex(t)
        }
    }

    func write(_ o: Operand, _ size: UInt8, _ value: String) -> String {
        switch o {
        case .reg(let cls, let n):
            switch cls {
            case .gp32: return "\(reg(n)) = \(value);"
            case .gp16: let r = reg(n); return "\(r) = (\(r) & 0xFFFF0000u) | (uint16_t)(\(value));"
            case .gp8:
                if n < 4 { let r = reg(n); return "\(r) = (\(r) & 0xFFFFFF00u) | (uint8_t)(\(value));" }
                let r = reg(n - 4)
                return "\(r) = (\(r) & 0xFFFF00FFu) | ((uint32_t)(uint8_t)(\(value)) << 8);"
            case .seg: return "/* segment register write ignored */"
            case .xmm: let x = xmm(n); return "\(x).u[0] = \(value); \(x).u[1] = 0; \(x).q[1] = 0;"
            case .mmx: return "cpu->mm[\(n)] = (uint32_t)(\(value));"
            case .st: return "/* st write */"
            }
        case .mem(let m):
            let a = ea(m)
            switch size {
            case 1: return "coi_w8(\(a), (uint8_t)(\(value)));"
            case 2: return "coi_w16(\(a), (uint16_t)(\(value)));"
            default: return "coi_w32(\(a), \(value));"
            }
        default:
            return "/* bad destination */"
        }
    }

    func hostPointer(_ m: MemOperand, _ size: UInt8) -> String {
        "(\(Self.uType(size)) *)(coi_guest_base + \(ea(m)))"
    }

    // MARK: - Flags

    struct Names {
        var a = "a", b = "b", r = "r"
    }

    /// The C expression of one flag, as set by an instruction of `kind` and `size`.
    func flagExpression(_ flag: FlagSet, kind: SetterKind, size: UInt8, _ n: Names) -> String {
        let s = Self.sType(size)
        let top = Self.bits(size) - 1
        switch (kind, flag) {
        case (.fcmp, .cf): return "!(\(n.a) >= \(n.b))"
        case (.fcmp, .zf): return "(\(n.a) == \(n.b) || __builtin_isunordered(\(n.a), \(n.b)))"
        case (.fcmp, .pf): return "__builtin_isunordered(\(n.a), \(n.b))"
        case (.fcmp, _): return "0"
        case (_, .pf): return "coi_parity(\(n.r))"
        case (_, .zf): return "(\(n.r) == 0)"
        case (_, .sf): return "((\(s))\(n.r) < 0)"
        case (.add, .cf): return "(\(n.r) < \(n.a))"
        case (.add, .of): return "(((~(\(n.a) ^ \(n.b)) & (\(n.a) ^ \(n.r))) >> \(top)) & 1u)"
        case (.sub, .cf): return "(\(n.a) < \(n.b))"
        case (.sub, .of): return "((((\(n.a) ^ \(n.b)) & (\(n.a) ^ \(n.r))) >> \(top)) & 1u)"
        case (.logic, _): return "0"
        case (.inc, .of): return "(\(n.r) == \(hex(1 << UInt32(top))))"
        case (.dec, .of): return "(\(n.a) == \(hex(1 << UInt32(top))))"
        case (.neg, .cf): return "(\(n.a) != 0)"
        case (.neg, .of): return "(\(n.a) == \(hex(1 << UInt32(top))))"
        default: return "0"
        }
    }

    /// Stores the flags the plan asks for (using names a/b/r of the current scope) and the captures
    /// for fused consumers.
    func finishSetter(_ i: Instruction, kind: SetterKind, size: UInt8, _ n: Names = Names()) -> String {
        var parts: [String] = []
        for (flag, name) in FlagSet.ordered where plan.materialize[i.address]?.contains(flag) == true {
            parts.append("\(self.flag(name)) = \(flagExpression(flag, kind: kind, size: size, n));")
        }
        if plan.capturing.contains(i.address) {
            if kind == .fcmp {
                floatCaptures.append(i.address)
                parts.append(String(format: "s%X_a = %@; s%X_b = %@;", i.address, n.a, i.address, n.b))
            } else {
                integerCaptures.append(i.address)
                parts.append(String(format: "s%X_a = %@; s%X_b = %@; s%X_r = %@;", i.address, n.a, i.address, n.b, i.address, n.r))
            }
        }
        return parts.joined(separator: " ")
    }

    /// Stores explicit flag values (for setters of kind `.other`).
    func storeFlags(_ i: Instruction, _ values: [FlagSet: String]) -> String {
        var parts: [String] = []
        for (flag, name) in FlagSet.ordered where plan.materialize[i.address]?.contains(flag) == true {
            parts.append("\(self.flag(name)) = \(values[flag] ?? "0");")
        }
        return parts.joined(separator: " ")
    }

    /// Standard result flags (ZF SF PF) of `r` at `size`, plus the given others.
    func resultFlags(_ i: Instruction, size: UInt8, r: String, _ others: [FlagSet: String]) -> String {
        var values = others
        values[.zf] = values[.zf] ?? "(\(r) == 0)"
        values[.sf] = values[.sf] ?? "((\(Self.sType(size)))\(r) < 0)"
        values[.pf] = values[.pf] ?? "coi_parity(\(r))"
        return storeFlags(i, values)
    }

    /// The value of a flag at a consumer: the fused setter's expression or the flag local.
    func flagValue(_ flag: FlagSet, at consumer: Instruction) -> String {
        if let setterAddress = plan.fusedSetter[consumer.address], let setter = f.instructions[setterAddress] {
            let e = FlagModel.effect(setter)
            let n = Names(a: String(format: "s%X_a", setterAddress), b: String(format: "s%X_b", setterAddress),
                          r: String(format: "s%X_r", setterAddress))
            return flagExpression(flag, kind: e.kind, size: setterSize(setter), n)
        }
        let name = FlagSet.ordered.first { $0.0 == flag }!.1
        return self.flag(name)
    }

    func setterSize(_ i: Instruction) -> UInt8 {
        switch i.op {
        case .ucomiss, .comiss, .ucomisd, .comisd, .fucomi, .fucomip, .fcomi, .fcomip: return 4
        default: return i.size
        }
    }

    /// The C condition for condition code `cc` at a consumer.
    func condition(_ cc: UInt8, at consumer: Instruction) -> String {
        if let setterAddress = plan.fusedSetter[consumer.address], let setter = f.instructions[setterAddress] {
            let kind = FlagModel.effect(setter).kind
            let a = String(format: "s%X_a", setterAddress), b = String(format: "s%X_b", setterAddress)
            let s = Self.sType(setterSize(setter))
            if kind == .sub {
                switch cc {
                case 2: return "\(a) < \(b)"
                case 3: return "\(a) >= \(b)"
                case 4: return "\(a) == \(b)"
                case 5: return "\(a) != \(b)"
                case 6: return "\(a) <= \(b)"
                case 7: return "\(a) > \(b)"
                case 12: return "(\(s))\(a) < (\(s))\(b)"
                case 13: return "(\(s))\(a) >= (\(s))\(b)"
                case 14: return "(\(s))\(a) <= (\(s))\(b)"
                case 15: return "(\(s))\(a) > (\(s))\(b)"
                default: break
                }
            }
            if kind == .fcmp {
                switch cc {
                case 3: return "\(a) >= \(b)"
                case 7: return "\(a) > \(b)"
                case 2: return "!(\(a) >= \(b))"
                case 6: return "!(\(a) > \(b))"
                default: break
                }
            }
        }
        let v = { (flag: FlagSet) in self.flagValue(flag, at: consumer) }
        switch cc {
        case 0: return v(.of)
        case 1: return "!\(v(.of))"
        case 2: return v(.cf)
        case 3: return "!\(v(.cf))"
        case 4: return v(.zf)
        case 5: return "!\(v(.zf))"
        case 6: return "(\(v(.cf)) || \(v(.zf)))"
        case 7: return "(!\(v(.cf)) && !\(v(.zf)))"
        case 8: return v(.sf)
        case 9: return "!\(v(.sf))"
        case 10: return v(.pf)
        case 11: return "!\(v(.pf))"
        case 12: return "(\(v(.sf)) != \(v(.of)))"
        case 13: return "(\(v(.sf)) == \(v(.of)))"
        case 14: return "(\(v(.zf)) || \(v(.sf)) != \(v(.of)))"
        default: return "(!\(v(.zf)) && \(v(.sf)) == \(v(.of)))"
        }
    }

    /// Removes one pair of parentheses around a whole expression, so `if (...)` does not get `((x == 0))`.
    static func bare(_ expression: String) -> String {
        guard expression.hasPrefix("("), expression.hasSuffix(")") else { return expression }
        var depth = 0
        for (k, c) in expression.enumerated() {
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            if depth == 0 && k < expression.count - 1 { return expression } // the first "(" closes early
        }
        return String(expression.dropFirst().dropLast())
    }

    // MARK: - Calls and jumps

    func callTarget(_ i: Instruction, target: UInt32, isTail: Bool) {
        let t = program.target(target)
        switch t {
        case .native(let a): referencedNative.insert(a)
        case .importStub(let index): referencedImports.insert(index)
        case .unknown: unknownTargets.append((i.address, target))
        case .translated: break
        }
        if let name = program.cName(of: t) {
            if isTail { spillAnd("\(name)(cpu); return;") } else { spillAnd("\(name)(cpu); COI_RELOAD;") }
        } else {
            if isTail { spillAnd("coi_tail_jump(cpu, \(hex(target)), \(hex(f.start)), \(hex(f.end))); return;") }
            else { spillAnd("coi_call(cpu, \(hex(target))); COI_RELOAD;") }
        }
    }

    func pushReturnAddress(_ i: Instruction) -> String {
        "\(reg(4)) -= 4; coi_w32(esp, \(hex(i.end)));"
    }

    // MARK: - Instructions

    func emit(_ i: Instruction) {
        switch i.op {
        case .nop, .pause, .prefetch, .lfence, .sfence, .emms, .wait, .clflush:
            break
        case .mfence:
            line("__atomic_thread_fence(__ATOMIC_SEQ_CST);")
        case .add, .sub, .and, .or, .xor, .cmp, .test, .adc, .sbb:
            emitALU(i)
        case .inc, .dec, .neg, .not:
            emitUnary(i)
        case .mov:
            line(write(i.operands[0], i.size, read(i.operands[1], i.size)))
        case .movzx:
            let srcSize: UInt8 = { if case .reg(.gp8, _) = i.operands[1] { return 1 }; if case .mem(let m) = i.operands[1] { return m.size }; return 2 }()
            line(write(i.operands[0], i.size, read(i.operands[1], srcSize)))
        case .movsx:
            let srcSize: UInt8 = { if case .reg(.gp8, _) = i.operands[1] { return 1 }; if case .mem(let m) = i.operands[1] { return m.size }; return 2 }()
            line(write(i.operands[0], i.size, "(uint32_t)(int32_t)(\(Self.sType(srcSize)))\(read(i.operands[1], srcSize))"))
        case .lea:
            guard case .mem(let m) = i.operands[1] else { return fail(i, "lea without memory") }
            line(write(i.operands[0], i.size, ea(m)))
        case .push:
            line("{ uint32_t v = \(read(i.operands[0], 4)); \(reg(4)) -= 4; coi_w32(esp, v); }")
        case .pop:
            line("{ uint32_t v = coi_r32(\(reg(4))); esp += 4; \(write(i.operands[0], 4, "v")) }")
        case .leave:
            line("\(reg(4)) = \(reg(5)); ebp = coi_r32(esp); esp += 4;")
        case .enter:
            guard case .imm(let frame, _, _) = i.operands[0], case .imm(let level, _, _) = i.operands[1], level == 0 else {
                return fail(i, "enter with nesting level")
            }
            line("\(reg(4)) -= 4; coi_w32(esp, \(reg(5))); ebp = esp; esp -= \(hex(frame));")
        case .xchg: emitXchg(i)
        case .xadd: emitXadd(i)
        case .cmpxchg: emitCmpxchg(i)
        case .cmpxchg8b: emitCmpxchg8b(i)
        case .mul, .imul, .div, .idiv: emitMulDiv(i)
        case .shl, .shr, .sar, .rol, .ror: emitShift(i)
        case .rcl, .rcr: emitRotateCarry(i)
        case .shld, .shrd: emitDoubleShift(i)
        case .bt, .bts, .btr, .btc: emitBitTest(i)
        case .bsf, .bsr:
            let src = read(i.operands[1], i.size)
            let op = i.op == .bsf ? "__builtin_ctz(v)" : "(31 - __builtin_clz(v))"
            line("{ uint32_t v = \(src); if (v) { \(write(i.operands[0], i.size, op)) } \(storeFlags(i, [.zf: "(v == 0)"])) }")
        case .bswap:
            guard case .reg(_, let n) = i.operands[0] else { return fail(i, "bswap operand") }
            line("\(reg(n)) = __builtin_bswap32(\(reg(n)));")
        case .cdq:
            if i.size == 4 { line("\(reg(2)) = (uint32_t)((int32_t)\(reg(0)) >> 31);") }
            else { line("\(write(.reg(.gp16, 2), 2, "(uint16_t)((int16_t)\(reg(0)) >> 15)"))") }
        case .cwde:
            if i.size == 4 { line("\(reg(0)) = (uint32_t)(int32_t)(int16_t)\(reg(0));") }
            else { line("\(write(.reg(.gp16, 0), 2, "(uint16_t)(int16_t)(int8_t)\(reg(0))"))") }
        case .setcc:
            line(write(i.operands[0], 1, "(\(condition(i.cond, at: i))) ? 1u : 0u"))
        case .cmovcc:
            line("if (\(Self.bare(condition(i.cond, at: i)))) { \(write(i.operands[0], i.size, read(i.operands[1], i.size))) }")
        case .jcc:
            guard let t = i.directTarget, f.contains(t) else { return fail(i, "conditional jump out of the function") }
            line("if (\(Self.bare(condition(i.cond, at: i)))) goto \(String(format: "L_%08X", t));")
        case .loop, .loope, .loopne, .jecxz:
            guard let t = i.directTarget, f.contains(t) else { return fail(i, "loop out of the function") }
            let label = String(format: "L_%08X", t)
            switch i.op {
            case .jecxz: line("if (\(reg(1)) == 0) goto \(label);")
            case .loop: line("if (--\(reg(1)) != 0) goto \(label);")
            case .loope: line("if (--\(reg(1)) != 0 && \(flagValue(.zf, at: i))) goto \(label);")
            default: line("if (--\(reg(1)) != 0 && !\(flagValue(.zf, at: i))) goto \(label);")
            }
        case .jmp: emitJump(i)
        case .call: emitCall(i)
        case .ret:
            var pop: UInt32 = 4
            if case .imm(let n, _, _)? = i.operands.first { pop += n }
            line("\(reg(4)) += \(pop)u; COI_SPILL; return;")
        case .int3, .ud2, .hlt, .intN:
            spillAnd(String(format: "coi_trap(cpu, 0x%08Xu); return;", i.address))
        case .cpuid:
            _ = reg(0); _ = reg(1); _ = reg(2); _ = reg(3)
            spillAnd("coi_cpuid(cpu); COI_RELOAD;")
        case .rdtsc:
            line("{ uint64_t t = coi_rdtsc(); \(reg(0)) = (uint32_t)t; \(reg(2)) = (uint32_t)(t >> 32); }")
        case .pushf:
            let v = "(cpu->eflags_rest & ~0xCD5u) | \(flagValue(.cf, at: i)) | (\(flagValue(.pf, at: i)) << 2) | (\(flagValue(.zf, at: i)) << 6) | (\(flagValue(.sf, at: i)) << 7) | (cpu->df << 10) | (\(flagValue(.of, at: i)) << 11)"
            line("{ uint32_t v = \(v); \(reg(4)) -= 4; coi_w32(esp, v); }")
        case .popf:
            line("{ uint32_t v = coi_r32(\(reg(4))); esp += 4; cpu->eflags_rest = v; cpu->df = (v >> 10) & 1u; "
                 + storeFlags(i, [.cf: "(v & 1u)", .pf: "((v >> 2) & 1u)", .zf: "((v >> 6) & 1u)", .sf: "((v >> 7) & 1u)", .of: "((v >> 11) & 1u)"]) + " }")
        case .lahf:
            let v = "\(flagValue(.cf, at: i)) | 2u | (\(flagValue(.pf, at: i)) << 2) | (\(flagValue(.zf, at: i)) << 6) | (\(flagValue(.sf, at: i)) << 7)"
            line(write(.reg(.gp8, 4), 1, v))
        case .sahf:
            line("{ uint32_t v = (uint8_t)(\(reg(0)) >> 8); " + storeFlags(i, [.cf: "(v & 1u)", .pf: "((v >> 2) & 1u)", .zf: "((v >> 6) & 1u)", .sf: "((v >> 7) & 1u)"]) + " }")
        case .clc: line(storeFlags(i, [.cf: "0"]))
        case .stc: line(storeFlags(i, [.cf: "1"]))
        case .cmc: line("{ uint32_t c = \(flagValue(.cf, at: i)); \(storeFlags(i, [.cf: "!c"])) }")
        case .cld: line("cpu->df = 0;")
        case .std: line("cpu->df = 1;")
        case .movs, .stos, .lods, .scas, .cmps: emitString(i)
        case .xlat:
            line(write(.reg(.gp8, 0), 1, "coi_r8((uint32_t)(\(reg(3)) + (uint8_t)\(reg(0))))"))
        case .pusha:
            line("{ uint32_t s = \(reg(4)); uint32_t v[8] = { \(reg(0)), \(reg(1)), \(reg(2)), \(reg(3)), s, \(reg(5)), \(reg(6)), \(reg(7)) }; for (int k = 0; k < 8; k++) { esp -= 4; coi_w32(esp, v[k]); } }")
        case .popa:
            line("\(reg(7)) = coi_r32(\(reg(4))); \(reg(6)) = coi_r32(esp + 4); \(reg(5)) = coi_r32(esp + 8); \(reg(3)) = coi_r32(esp + 16); \(reg(2)) = coi_r32(esp + 20); \(reg(1)) = coi_r32(esp + 24); \(reg(0)) = coi_r32(esp + 28); esp += 32;")
        default:
            if !emitVector(i) && !emitX87(i) { fail(i, "no translation for \(i.op.rawValue)") }
        }
    }

    func emitALU(_ i: Instruction) {
        let size = i.size
        let u = Self.uType(size)
        let dst = i.operands[0], src = i.operands[1]
        let kind = FlagModel.effect(i).kind
        let writes = ![.cmp, .test].contains(i.op)

        if i.lock, writes, case .mem(let m) = dst {
            let fn: String
            switch i.op {
            case .add: fn = "__atomic_fetch_add"
            case .sub: fn = "__atomic_fetch_sub"
            case .and: fn = "__atomic_fetch_and"
            case .or: fn = "__atomic_fetch_or"
            case .xor: fn = "__atomic_fetch_xor"
            default: return fail(i, "locked \(i.op.rawValue)")
            }
            let op = ["add": "+", "sub": "-", "and": "&", "or": "|", "xor": "^"][i.op.rawValue]!
            line("{ uint32_t b = \(read(src, size)); uint32_t a = \(fn)(\(hostPointer(m, size)), (\(u))b, __ATOMIC_SEQ_CST); uint32_t r = (\(u))(a \(op) b); (void)r; \(finishSetter(i, kind: kind, size: size)) }")
            return
        }

        let a = read(dst, size), b = read(src, size)
        switch i.op {
        case .adc, .sbb:
            let c = flagValue(.cf, at: i)
            let bits = Self.bits(size)
            let wide = i.op == .adc ? "(uint64_t)a + b + c" : "(uint64_t)a - b - c"
            let carry = i.op == .adc ? "(uint32_t)((w >> \(bits)) & 1u)" : "(uint32_t)((uint64_t)a < (uint64_t)b + c)"
            let overflow = i.op == .adc
                ? "(((~(a ^ b) & (a ^ r)) >> \(bits - 1)) & 1u)"
                : "((((a ^ b) & (a ^ r)) >> \(bits - 1)) & 1u)"
            line("{ uint32_t a = \(a), b = \(b), c = \(c); uint64_t w = \(wide); uint32_t r = (\(u))w; \(write(dst, size, "r")) "
                 + resultFlags(i, size: size, r: "r", [.cf: carry, .of: overflow]) + " }")
        default:
            let op = ["add": "+", "sub": "-", "cmp": "-", "and": "&", "test": "&", "or": "|", "xor": "^"][i.op.rawValue]!
            let finish = finishSetter(i, kind: kind, size: size)
            let store = writes ? write(dst, size, "r") : ""
            if !writes && finish.isEmpty { return } // a compare nobody reads
            line("{ uint32_t a = \(a), b = \(b), r = (\(u))(a \(op) b); (void)r; \(store) \(finish) }")
        }
    }

    func emitUnary(_ i: Instruction) {
        let size = i.size
        let u = Self.uType(size)
        let dst = i.operands[0]
        if i.op == .not {
            line(write(dst, size, "(\(u))~\(read(dst, size))"))
            return
        }
        let kind = FlagModel.effect(i).kind
        if i.lock, case .mem(let m) = dst {
            let fn = i.op == .inc ? "__atomic_fetch_add" : i.op == .dec ? "__atomic_fetch_sub" : ""
            guard !fn.isEmpty else { return fail(i, "locked neg") }
            line("{ uint32_t b = 1u; uint32_t a = \(fn)(\(hostPointer(m, size)), (\(u))1, __ATOMIC_SEQ_CST); uint32_t r = (\(u))(a \(i.op == .inc ? "+" : "-") 1u); (void)b; (void)r; \(finishSetter(i, kind: kind, size: size)) }")
            return
        }
        let expr = i.op == .inc ? "(\(u))(a + 1u)" : i.op == .dec ? "(\(u))(a - 1u)" : "(\(u))(0u - a)"
        line("{ uint32_t a = \(read(dst, size)), b = 0, r = \(expr); (void)b; \(write(dst, size, "r")) \(finishSetter(i, kind: kind, size: size)) }")
    }

    func emitXchg(_ i: Instruction) {
        let size = i.size
        let x = i.operands[0], y = i.operands[1]
        if x == y { return } // xchg %reg, %reg is a no-op (used as a marker)
        if case .mem(let m) = x {
            line("{ uint32_t v = \(read(y, size)); v = __atomic_exchange_n(\(hostPointer(m, size)), (\(Self.uType(size)))v, __ATOMIC_SEQ_CST); \(write(y, size, "v")) }")
        } else {
            line("{ uint32_t t = \(read(x, size)); \(write(x, size, read(y, size))) \(write(y, size, "t")) }")
        }
    }

    func emitXadd(_ i: Instruction) {
        let size = i.size
        let u = Self.uType(size)
        let dst = i.operands[0], src = i.operands[1]
        let finish = finishSetter(i, kind: .add, size: size)
        if case .mem(let m) = dst, i.lock {
            line("{ uint32_t b = \(read(src, size)); uint32_t a = __atomic_fetch_add(\(hostPointer(m, size)), (\(u))b, __ATOMIC_SEQ_CST); uint32_t r = (\(u))(a + b); (void)r; \(write(src, size, "a")) \(finish) }")
        } else {
            line("{ uint32_t a = \(read(dst, size)), b = \(read(src, size)), r = (\(u))(a + b); \(write(src, size, "a")) \(write(dst, size, "r")) \(finish) }")
        }
    }

    func emitCmpxchg(_ i: Instruction) {
        let size = i.size
        let u = Self.uType(size)
        let dst = i.operands[0], src = i.operands[1]
        let acc = Operand.reg(size == 1 ? .gp8 : size == 2 ? .gp16 : .gp32, 0)
        let flags = resultFlags(i, size: size, r: "r", [.cf: "(a < b)", .of: "((((a ^ b) & (a ^ r)) >> \(Self.bits(size) - 1)) & 1u)"])
        if case .mem(let m) = dst {
            line("{ \(u) expected = (\(u))\(read(acc, size)); uint32_t a = expected; "
                 + "__atomic_compare_exchange_n(\(hostPointer(m, size)), &expected, (\(u))\(read(src, size)), 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); "
                 + "uint32_t b = expected, r = (\(u))(a - b); (void)r; \(write(acc, size, "b")) \(flags) }")
        } else {
            line("{ uint32_t a = \(read(acc, size)), b = \(read(dst, size)), r = (\(u))(a - b); (void)r; if (a == b) { \(write(dst, size, read(src, size))) } else { \(write(acc, size, "b")) } \(flags) }")
        }
    }

    func emitCmpxchg8b(_ i: Instruction) {
        guard case .mem(let m) = i.operands[0] else { return fail(i, "cmpxchg8b operand") }
        line("{ uint64_t expected = ((uint64_t)\(reg(2)) << 32) | \(reg(0)); uint64_t desired = ((uint64_t)\(reg(1)) << 32) | \(reg(3)); "
             + "int ok = __atomic_compare_exchange_n((uint64_t *)(coi_guest_base + \(ea(m))), &expected, desired, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); "
             + "eax = (uint32_t)expected; edx = (uint32_t)(expected >> 32); \(storeFlags(i, [.zf: "(uint32_t)ok"])) }")
    }

    func emitMulDiv(_ i: Instruction) {
        let size = i.size
        if i.op == .imul && i.operands.count >= 2 {
            let dst = i.operands[0]
            let x = i.operands.count == 3 ? i.operands[1] : i.operands[0]
            let y = i.operands.count == 3 ? i.operands[2] : i.operands[1]
            let s = Self.sType(size)
            var yv = read(y, size)
            if case .imm(let v, 1, true) = y { yv = hex(v & (size == 2 ? 0xFFFF : 0xFFFF_FFFF)) }
            let overflow = "(uint32_t)(p != (int64_t)(\(s))r)"
            line("{ int64_t p = (int64_t)(\(s))\(read(x, size)) * (int64_t)(\(s))\(yv); uint32_t r = (\(Self.uType(size)))p; \(write(dst, size, "r")) "
                 + resultFlags(i, size: size, r: "r", [.cf: overflow, .of: overflow]) + " }")
            return
        }
        let src = read(i.operands[0], size)
        let at = String(format: "0x%08Xu", i.address)
        switch (i.op, size) {
        case (.mul, 4):
            line("{ uint64_t p = (uint64_t)\(reg(0)) * \(src); eax = (uint32_t)p; \(reg(2)) = (uint32_t)(p >> 32); \(storeFlags(i, [.cf: "(edx != 0)", .of: "(edx != 0)"])) }")
        case (.imul, 4):
            line("{ int64_t p = (int64_t)(int32_t)\(reg(0)) * (int64_t)(int32_t)\(src); eax = (uint32_t)p; \(reg(2)) = (uint32_t)((uint64_t)p >> 32); \(storeFlags(i, [.cf: "(p != (int64_t)(int32_t)eax)", .of: "(p != (int64_t)(int32_t)eax)"])) }")
        case (.mul, 1):
            line("{ uint32_t p = (uint32_t)(uint8_t)\(reg(0)) * \(src); \(write(.reg(.gp16, 0), 2, "p")) \(storeFlags(i, [.cf: "((p >> 8) != 0)", .of: "((p >> 8) != 0)"])) }")
        case (.imul, 1):
            line("{ int32_t p = (int32_t)(int8_t)\(reg(0)) * (int32_t)(int8_t)\(src); \(write(.reg(.gp16, 0), 2, "(uint32_t)p")) \(storeFlags(i, [.cf: "(p != (int8_t)p)", .of: "(p != (int8_t)p)"])) }")
        case (.mul, 2):
            line("{ uint32_t p = (uint32_t)(uint16_t)\(reg(0)) * \(src); \(write(.reg(.gp16, 0), 2, "p")) \(write(.reg(.gp16, 2), 2, "p >> 16")) \(storeFlags(i, [.cf: "((p >> 16) != 0)", .of: "((p >> 16) != 0)"])) }")
        case (.imul, 2):
            line("{ int32_t p = (int32_t)(int16_t)\(reg(0)) * (int32_t)(int16_t)\(src); \(write(.reg(.gp16, 0), 2, "(uint32_t)p")) \(write(.reg(.gp16, 2), 2, "(uint32_t)p >> 16")) \(storeFlags(i, [.cf: "(p != (int16_t)p)", .of: "(p != (int16_t)p)"])) }")
        case (.div, 4):
            line("{ uint64_t n = ((uint64_t)\(reg(2)) << 32) | \(reg(0)); uint32_t d = \(src); if (d == 0 || n / d > 0xFFFFFFFFull) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } eax = (uint32_t)(n / d); edx = (uint32_t)(n % d); }")
        case (.idiv, 4):
            line("{ int64_t n = (int64_t)(((uint64_t)\(reg(2)) << 32) | \(reg(0))); int32_t d = (int32_t)\(src); if (d == 0 || (n == INT64_MIN && d == -1) || n / d > INT32_MAX || n / d < INT32_MIN) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } eax = (uint32_t)(int32_t)(n / d); edx = (uint32_t)(int32_t)(n % d); }")
        case (.div, 1):
            line("{ uint32_t n = (uint16_t)\(reg(0)); uint32_t d = \(src); if (d == 0 || n / d > 0xFF) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } \(write(.reg(.gp8, 0), 1, "n / d")) \(write(.reg(.gp8, 4), 1, "n % d")) }")
        case (.idiv, 1):
            line("{ int32_t n = (int16_t)\(reg(0)); int32_t d = (int8_t)\(src); if (d == 0 || n / d > 127 || n / d < -128) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } \(write(.reg(.gp8, 0), 1, "(uint32_t)(n / d)")) \(write(.reg(.gp8, 4), 1, "(uint32_t)(n % d)")) }")
        case (.div, 2):
            line("{ uint32_t n = ((uint32_t)(uint16_t)\(reg(2)) << 16) | (uint16_t)\(reg(0)); uint32_t d = \(src); if (d == 0 || n / d > 0xFFFF) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } \(write(.reg(.gp16, 0), 2, "n / d")) \(write(.reg(.gp16, 2), 2, "n % d")) }")
        case (.idiv, 2):
            line("{ int32_t n = (int32_t)(((uint32_t)(uint16_t)\(reg(2)) << 16) | (uint16_t)\(reg(0))); int32_t d = (int16_t)\(src); if (d == 0 || n / d > 32767 || n / d < -32768) { COI_SPILL; coi_divide_error(cpu, \(at)); return; } \(write(.reg(.gp16, 0), 2, "(uint32_t)(n / d)")) \(write(.reg(.gp16, 2), 2, "(uint32_t)(n % d)")) }")
        default:
            fail(i, "mul/div size")
        }
    }

    func emitShift(_ i: Instruction) {
        let size = i.size
        let u = Self.uType(size)
        let bits = Self.bits(size)
        let dst = i.operands[0]
        let count: String
        var constant: UInt32?
        if let c = FlagModel.shiftCount(i) {
            constant = c
            count = "\(c)u"
        } else {
            count = "(\(reg(1)) & 31u)"
        }
        if constant == 0 { return }
        let a = read(dst, size)
        var r: String, cf: String, of: String
        switch i.op {
        case .shl:
            r = "(\(u))(c < \(bits) ? (a << c) : 0u)"
            cf = "(c <= \(bits) ? ((a >> (\(bits) - c)) & 1u) : 0u)"
            of = "(((r >> \(bits - 1)) & 1u) ^ cfv)"
        case .shr:
            r = "(\(u))(c < \(bits) ? (a >> c) : 0u)"
            cf = "(c <= \(bits) ? ((a >> (c - 1)) & 1u) : 0u)"
            of = "((a >> \(bits - 1)) & 1u)"
        case .sar:
            let s = Self.sType(size)
            r = "(\(u))((\(s))a >> (c < \(bits) ? c : \(bits - 1)))"
            cf = "(uint32_t)(((\(s))a >> (c - 1 < \(bits) ? c - 1 : \(bits - 1))) & 1)"
            of = "0u"
        case .rol:
            r = "(\(u))(m ? ((a << m) | (a >> (\(bits) - m))) : a)"
            cf = "(r & 1u)"
            of = "(((r >> \(bits - 1)) & 1u) ^ (r & 1u))"
        default: // ror
            r = "(\(u))(m ? ((a >> m) | (a << (\(bits) - m))) : a)"
            cf = "((r >> \(bits - 1)) & 1u)"
            of = "(((r >> \(bits - 1)) ^ (r >> \(bits - 2))) & 1u)"
        }
        let isRotate = i.op == .rol || i.op == .ror
        let flags: String
        if isRotate {
            flags = storeFlags(i, [.cf: cf, .of: of])
        } else {
            let materialized = plan.materialize[i.address] ?? []
            flags = (materialized.contains(.of) || materialized.contains(.cf) ? "uint32_t cfv = \(cf); (void)cfv; " : "")
                + resultFlags(i, size: size, r: "r", [.cf: "cfv", .of: of])
        }
        let modulus = isRotate ? "uint32_t m = c % \(bits)u; " : ""
        let body = "{ uint32_t c = \(count); \(modulus)uint32_t a = \(a); uint32_t r = \(r); \(write(dst, size, "r")) \(flags) }"
        line(constant != nil ? body : "if (\(count)) \(body)")
    }

    func emitRotateCarry(_ i: Instruction) {
        let size = i.size
        let bits = Self.bits(size)
        let dst = i.operands[0]
        let count = FlagModel.shiftCount(i).map { "\($0)u" } ?? "(\(reg(1)) & 31u)"
        let step = i.op == .rcl
            ? "uint32_t out = (a >> \(bits - 1)) & 1u; a = (\(Self.uType(size)))((a << 1) | c); c = out;"
            : "uint32_t out = a & 1u; a = (a >> 1) | (c << \(bits - 1)); c = out;"
        let of = i.op == .rcl ? "(((a >> \(bits - 1)) & 1u) ^ c)" : "(((a >> \(bits - 1)) ^ (a >> \(bits - 2))) & 1u)"
        line("{ uint32_t n = \(count) % \(bits + 1)u; uint32_t a = \(read(dst, size)); uint32_t c = \(flagValue(.cf, at: i)); if (n) { for (uint32_t k = 0; k < n; k++) { \(step) } \(write(dst, size, "a")) \(storeFlags(i, [.cf: "c", .of: of])) } }")
    }

    func emitDoubleShift(_ i: Instruction) {
        guard i.size == 4 else { return fail(i, "16-bit shld/shrd") }
        let dst = i.operands[0], src = i.operands[1]
        let constant = FlagModel.shiftCount(i)
        if constant == 0 { return }
        let count = constant.map { "\($0)u" } ?? "(\(reg(1)) & 31u)"
        let r = i.op == .shld ? "(a << c) | (b >> (32 - c))" : "(a >> c) | (b << (32 - c))"
        let cf = i.op == .shld ? "((a >> (32 - c)) & 1u)" : "((a >> (c - 1)) & 1u)"
        let body = "{ uint32_t c = \(count); uint32_t a = \(read(dst, 4)), b = \(read(src, 4)); uint32_t r = \(r); \(write(dst, 4, "r")) \(resultFlags(i, size: 4, r: "r", [.cf: cf, .of: "(((r ^ a) >> 31) & 1u)"])) }"
        line(constant != nil ? body : "if (\(count)) \(body)")
    }

    func emitBitTest(_ i: Instruction) {
        let size = i.size
        let target = i.operands[0], bitOperand = i.operands[1]
        let bitMask = UInt32(Self.bits(size) - 1)
        var address: String?
        var bit: String
        if case .mem(let m) = target {
            if case .reg = bitOperand {
                // A register bit offset can reach outside the addressed dword.
                let offset = read(bitOperand, size)
                address = "(uint32_t)(\(ea(m)) + (uint32_t)(((int32_t)\(offset) >> 5) * 4))"
                bit = "(\(offset) & 31u)"
            } else {
                address = ea(m)
                bit = "(\(read(bitOperand, 1)) & \(bitMask)u)"
            }
        } else {
            bit = "(\(read(bitOperand, size)) & \(bitMask)u)"
        }
        let value = address.map { "coi_r32(\($0))" } ?? read(target, size)
        var update = ""
        switch i.op {
        case .bts: update = "v | (1u << n)"
        case .btr: update = "v & ~(1u << n)"
        case .btc: update = "v ^ (1u << n)"
        default: break
        }
        var store = ""
        if !update.isEmpty {
            store = address.map { "coi_w32(\($0), \(update));" } ?? write(target, size, update)
        }
        line("{ uint32_t n = \(bit); uint32_t v = \(value); \(storeFlags(i, [.cf: "((v >> n) & 1u)"])) \(store) }")
    }

    func emitString(_ i: Instruction) {
        let size = UInt32(i.size)
        let acc = Operand.reg(i.size == 1 ? .gp8 : i.size == 2 ? .gp16 : .gp32, 0)
        _ = reg(6); _ = reg(7)
        switch i.op {
        case .movs:
            if i.rep { line("coi_rep_movs(&\(reg(6)), &\(reg(7)), &\(reg(1)), \(size)u, cpu->df);") }
            else { line("coi_movs(&\(reg(6)), &\(reg(7)), \(size)u, cpu->df);") }
        case .stos:
            if i.rep { line("coi_rep_stos(&\(reg(7)), &\(reg(1)), \(read(acc, i.size)), \(size)u, cpu->df);") }
            else { line("coi_stos(&\(reg(7)), \(read(acc, i.size)), \(size)u, cpu->df);") }
        case .lods:
            let one = "\(write(acc, i.size, "coi_rmem(esi, \(size)u)")) esi += cpu->df ? (uint32_t)-\(size) : \(size)u;"
            if i.rep { line("while (\(reg(1))) { \(one) ecx--; }") } else { line(one) }
        case .scas, .cmps:
            let flags = resultFlags(i, size: i.size, r: "r", [.cf: "(a < b)", .of: "((((a ^ b) & (a ^ r)) >> \(Self.bits(i.size) - 1)) & 1u)"])
            let step = "cpu->df ? (uint32_t)-\(size) : \(size)u"
            let compare = i.op == .scas
                ? "a = \(read(acc, i.size)); b = coi_rmem(edi, \(size)u); edi += \(step);"
                : "a = coi_rmem(esi, \(size)u); b = coi_rmem(edi, \(size)u); esi += \(step); edi += \(step);"
            if i.rep || i.repne {
                _ = reg(1)
                let stop = i.repne ? "a == b" : "a != b"
                line("{ uint32_t a = 0, b = 0, ran = 0; while (ecx) { \(compare) ecx--; ran = 1; if (\(stop)) break; } if (ran) { uint32_t r = (\(Self.uType(i.size)))(a - b); (void)r; \(flags) } }")
            } else {
                line("{ uint32_t a, b; \(compare) uint32_t r = (\(Self.uType(i.size)))(a - b); (void)r; \(flags) }")
            }
        default:
            fail(i, "string op")
        }
    }

    func emitJump(_ i: Instruction) {
        if let target = i.directTarget {
            if f.contains(target) {
                line(String(format: "goto L_%08X;", target))
            } else {
                callTarget(i, target: target, isTail: true)
            }
            return
        }
        let value = read(i.operands[0], 4)
        if let table = f.jumpTables[i.address] {
            var cases = Set<UInt32>()
            var text = "{ uint32_t t = \(value); switch (t) {"
            for target in table.targets where !cases.contains(target) {
                cases.insert(target)
                text += String(format: " case 0x%Xu: goto L_%08X;", target, target)
            }
            text += String(format: " default: COI_SPILL; coi_bad_jump(cpu, t, 0x%08Xu); return; } }", i.address)
            line(text)
        } else {
            line("{ uint32_t t = \(value); COI_SPILL; coi_tail_jump(cpu, t, \(hex(f.start)), \(hex(f.end))); return; }")
        }
    }

    func emitCall(_ i: Instruction) {
        if let target = i.directTarget {
            if target == i.end {
                line(pushReturnAddress(i)) // call next / pop: the PIC base idiom
                return
            }
            line(pushReturnAddress(i))
            callTarget(i, target: target, isTail: false)
            return
        }
        let value = read(i.operands[0], 4)
        line("{ uint32_t t = \(value); \(pushReturnAddress(i)) COI_SPILL; coi_call(cpu, t); COI_RELOAD; }")
    }
}
