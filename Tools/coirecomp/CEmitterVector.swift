import Foundation

/// SSE / SSE2 / SSE3 / MMX and x87 translation for `FunctionEmitter`.
extension FunctionEmitter {

    // MARK: Vector operands

    func isMMX(_ o: Operand) -> Bool { if case .reg(.mmx, _) = o { return true }; return false }

    /// A 128-bit value (`coi_xmm`). MMX registers and 8-byte memory fill only the low half.
    func vec(_ o: Operand) -> String {
        switch o {
        case .reg(.xmm, let n): return xmm(n)
        case .reg(.mmx, let n): return "coi_mm64(cpu->mm[\(n)])"
        case .mem(let m):
            switch m.size {
            case 16: return "coi_rx(\(ea(m)))"
            case 8: return "coi_rx64(\(ea(m)))"
            default: return "coi_rx32(\(ea(m)))"
            }
        case .reg(.gp32, let n): return "coi_rx32v(\(reg(n)))"
        default: return "coi_rx32v(0)"
        }
    }

    func vecStore(_ o: Operand, _ v: String) -> String {
        switch o {
        case .reg(.xmm, let n): return "\(xmm(n)) = \(v);"
        case .reg(.mmx, let n): return "cpu->mm[\(n)] = (\(v)).q[0];"
        case .mem(let m):
            if m.size == 16 { return "coi_wx(\(ea(m)), \(v));" }
            if m.size == 8 { return "coi_w64(\(ea(m)), (\(v)).q[0]);" }
            return "coi_w32(\(ea(m)), (\(v)).u[0]);"
        default: return "/* bad vector destination */"
        }
    }

    func f32(_ o: Operand) -> String {
        switch o {
        case .reg(.xmm, let n): return "\(xmm(n)).f[0]"
        case .mem(let m): return "coi_rf32(\(ea(m)))"
        default: return "0.0f"
        }
    }

    func f64(_ o: Operand) -> String {
        switch o {
        case .reg(.xmm, let n): return "\(xmm(n)).d[0]"
        case .mem(let m): return "coi_rf64(\(ea(m)))"
        default: return "0.0"
        }
    }

    func q64(_ o: Operand) -> String {
        switch o {
        case .reg(.xmm, let n): return "\(xmm(n)).q[0]"
        case .reg(.mmx, let n): return "cpu->mm[\(n)]"
        case .mem(let m): return "coi_r64(\(ea(m)))"
        default: return "0ull"
        }
    }

    func immediate(_ i: Instruction) -> UInt32 {
        if case .imm(let v, _, _)? = i.operands.last { return v & 0xFF }
        return 0
    }

    /// Element-wise operation: r.F[k] = expr(a.F[k], b.F[k]) for every element of the destination width.
    func elementwise(_ i: Instruction, field: String, elementBytes: Int, _ expr: (String, String) -> String) {
        let dst = i.operands[0], src = i.operands[1]
        let width = isMMX(dst) ? 8 : 16
        let count = width / elementBytes
        line("{ coi_xmm a = \(vec(dst)), b = \(vec(src)), r = a; (void)b; for (int k = 0; k < \(count); k++) r.\(field)[k] = \(expr("a.\(field)[k]", "b.\(field)[k]")); \(vecStore(dst, "r")) }")
    }

    func scalarF(_ i: Instruction, _ expr: (String, String) -> String) {
        guard case .reg(.xmm, let n) = i.operands[0] else { return fail(i, "scalar destination") }
        let x = xmm(n)
        line("\(x).f[0] = \(expr("\(x).f[0]", f32(i.operands[1])));")
    }

    func scalarD(_ i: Instruction, _ expr: (String, String) -> String) {
        guard case .reg(.xmm, let n) = i.operands[0] else { return fail(i, "scalar destination") }
        let x = xmm(n)
        line("\(x).d[0] = \(expr("\(x).d[0]", f64(i.operands[1])));")
    }

    static func comparePredicate(_ p: UInt8, _ a: String, _ b: String) -> String {
        switch p & 7 {
        case 0: return "(\(a) == \(b))"
        case 1: return "(\(a) < \(b))"
        case 2: return "(\(a) <= \(b))"
        case 3: return "__builtin_isunordered(\(a), \(b))"
        case 4: return "!(\(a) == \(b))"
        case 5: return "!(\(a) < \(b))"
        case 6: return "!(\(a) <= \(b))"
        default: return "!__builtin_isunordered(\(a), \(b))"
        }
    }

    // MARK: Vector instructions

    func emitVector(_ i: Instruction) -> Bool {
        let ops = i.operands
        switch i.op {
        // moves
        case .movss:
            switch (ops[0], ops[1]) {
            case (.reg(.xmm, let d), .reg(.xmm, let s)): line("\(xmm(d)).u[0] = \(xmm(s)).u[0];")
            case (.reg(.xmm, let d), .mem(let m)): line("{ coi_xmm t = {{0}}; t.u[0] = coi_r32(\(ea(m))); \(xmm(d)) = t; }")
            case (.mem(let m), .reg(.xmm, let s)): line("coi_w32(\(ea(m)), \(xmm(s)).u[0]);")
            default: fail(i, "movss form")
            }
        case .movsd:
            switch (ops[0], ops[1]) {
            case (.reg(.xmm, let d), .reg(.xmm, let s)): line("\(xmm(d)).q[0] = \(xmm(s)).q[0];")
            case (.reg(.xmm, let d), .mem(let m)): line("{ coi_xmm t = {{0}}; t.q[0] = coi_r64(\(ea(m))); \(xmm(d)) = t; }")
            case (.mem(let m), .reg(.xmm, let s)): line("coi_w64(\(ea(m)), \(xmm(s)).q[0]);")
            default: fail(i, "movsd form")
            }
        case .movaps, .movups, .movapd, .movupd, .movdqa, .movdqu, .movntps, .movntdq:
            if isMMX(ops[0]) || isMMX(ops[1]) { return false }
            line(vecStore(ops[0], vec(ops[1])))
        case .movd:
            switch (ops[0], ops[1]) {
            case (.reg(.xmm, let d), _): line("{ coi_xmm t = {{0}}; t.u[0] = \(read(ops[1], 4)); \(xmm(d)) = t; }")
            case (.reg(.mmx, let d), _): line("cpu->mm[\(d)] = \(read(ops[1], 4));")
            case (_, .reg(.xmm, let s)): line(write(ops[0], 4, "\(xmm(s)).u[0]"))
            case (_, .reg(.mmx, let s)): line(write(ops[0], 4, "(uint32_t)cpu->mm[\(s)]"))
            default: fail(i, "movd form")
            }
        case .movq:
            switch (ops[0], ops[1]) {
            case (.reg(.xmm, let d), _): line("{ coi_xmm t = {{0}}; t.q[0] = \(q64(ops[1])); \(xmm(d)) = t; }")
            case (.reg(.mmx, let d), _): line("cpu->mm[\(d)] = \(q64(ops[1]));")
            case (.mem(let m), _): line("coi_w64(\(ea(m)), \(q64(ops[1])));")
            default: fail(i, "movq form")
            }
        case .movlps, .movlpd, .movhps, .movhpd:
            let lane = (i.op == .movlps || i.op == .movlpd) ? 0 : 1
            switch (ops[0], ops[1]) {
            case (.reg(.xmm, let d), .mem(let m)): line("\(xmm(d)).q[\(lane)] = coi_r64(\(ea(m)));")
            case (.mem(let m), .reg(.xmm, let s)): line("coi_w64(\(ea(m)), \(xmm(s)).q[\(lane)]);")
            default: fail(i, "movlps/movhps form")
            }
        case .movhlps:
            guard case .reg(.xmm, let d) = ops[0], case .reg(.xmm, let s) = ops[1] else { fail(i, "movhlps"); return true }
            line("\(xmm(d)).q[0] = \(xmm(s)).q[1];")
        case .movlhps:
            guard case .reg(.xmm, let d) = ops[0], case .reg(.xmm, let s) = ops[1] else { fail(i, "movlhps"); return true }
            line("\(xmm(d)).q[1] = \(xmm(s)).q[0];")
        case .movddup:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "movddup"); return true }
            line("{ uint64_t v = \(q64(ops[1])); \(xmm(d)).q[0] = v; \(xmm(d)).q[1] = v; }")
        case .movsldup, .movshdup:
            let o = i.op == .movsldup ? 0 : 1
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.u[0] = r.u[1] = s.u[\(o)]; r.u[2] = r.u[3] = s.u[\(o + 2)]; \(vecStore(ops[0], "r")) }")
        case .movmskps:
            guard case .reg(.xmm, let s) = ops[1] else { fail(i, "movmskps"); return true }
            let x = xmm(s)
            line(write(ops[0], 4, "((\(x).u[0] >> 31) | ((\(x).u[1] >> 31) << 1) | ((\(x).u[2] >> 31) << 2) | ((\(x).u[3] >> 31) << 3))"))
        case .movmskpd:
            guard case .reg(.xmm, let s) = ops[1] else { fail(i, "movmskpd"); return true }
            let x = xmm(s)
            line(write(ops[0], 4, "(uint32_t)((\(x).q[0] >> 63) | ((\(x).q[1] >> 63) << 1))"))
        case .pmovmskb:
            let count = isMMX(ops[1]) ? 8 : 16
            line("{ coi_xmm s = \(vec(ops[1])); uint32_t m = 0; for (int k = 0; k < \(count); k++) m |= (uint32_t)(s.b[k] >> 7) << k; \(write(ops[0], 4, "m")) }")
        case .movnti:
            line(write(ops[0], 4, read(ops[1], 4)))

        // scalar float arithmetic
        case .addss: scalarF(i) { "\($0) + \($1)" }
        case .subss: scalarF(i) { "\($0) - \($1)" }
        case .mulss: scalarF(i) { "\($0) * \($1)" }
        case .divss: scalarF(i) { "\($0) / \($1)" }
        case .minss: scalarF(i) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .maxss: scalarF(i) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .sqrtss: scalarF(i) { _, b in "sqrtf(\(b))" }
        case .rcpss: scalarF(i) { _, b in "1.0f / \(b)" }
        case .rsqrtss: scalarF(i) { _, b in "1.0f / sqrtf(\(b))" }
        case .addsd: scalarD(i) { "\($0) + \($1)" }
        case .subsd: scalarD(i) { "\($0) - \($1)" }
        case .mulsd: scalarD(i) { "\($0) * \($1)" }
        case .divsd: scalarD(i) { "\($0) / \($1)" }
        case .minsd: scalarD(i) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .maxsd: scalarD(i) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .sqrtsd: scalarD(i) { _, b in "sqrt(\(b))" }

        // packed float arithmetic
        case .addps: elementwise(i, field: "f", elementBytes: 4) { "\($0) + \($1)" }
        case .subps: elementwise(i, field: "f", elementBytes: 4) { "\($0) - \($1)" }
        case .mulps: elementwise(i, field: "f", elementBytes: 4) { "\($0) * \($1)" }
        case .divps: elementwise(i, field: "f", elementBytes: 4) { "\($0) / \($1)" }
        case .minps: elementwise(i, field: "f", elementBytes: 4) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .maxps: elementwise(i, field: "f", elementBytes: 4) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .sqrtps: elementwise(i, field: "f", elementBytes: 4) { _, b in "sqrtf(\(b))" }
        case .rcpps: elementwise(i, field: "f", elementBytes: 4) { _, b in "1.0f / \(b)" }
        case .rsqrtps: elementwise(i, field: "f", elementBytes: 4) { _, b in "1.0f / sqrtf(\(b))" }
        case .addpd: elementwise(i, field: "d", elementBytes: 8) { "\($0) + \($1)" }
        case .subpd: elementwise(i, field: "d", elementBytes: 8) { "\($0) - \($1)" }
        case .mulpd: elementwise(i, field: "d", elementBytes: 8) { "\($0) * \($1)" }
        case .divpd: elementwise(i, field: "d", elementBytes: 8) { "\($0) / \($1)" }
        case .minpd: elementwise(i, field: "d", elementBytes: 8) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .maxpd: elementwise(i, field: "d", elementBytes: 8) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .sqrtpd: elementwise(i, field: "d", elementBytes: 8) { _, b in "sqrt(\(b))" }
        case .andps, .andpd, .pand: elementwise(i, field: "q", elementBytes: 8) { "\($0) & \($1)" }
        case .andnps, .andnpd, .pandn: elementwise(i, field: "q", elementBytes: 8) { "~\($0) & \($1)" }
        case .orps, .orpd, .por: elementwise(i, field: "q", elementBytes: 8) { "\($0) | \($1)" }
        case .xorps, .xorpd, .pxor: elementwise(i, field: "q", elementBytes: 8) { "\($0) ^ \($1)" }
        case .haddps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.f[0] = a.f[0] + a.f[1]; r.f[1] = a.f[2] + a.f[3]; r.f[2] = b.f[0] + b.f[1]; r.f[3] = b.f[2] + b.f[3]; \(vecStore(ops[0], "r")) }")
        case .hsubps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.f[0] = a.f[0] - a.f[1]; r.f[1] = a.f[2] - a.f[3]; r.f[2] = b.f[0] - b.f[1]; r.f[3] = b.f[2] - b.f[3]; \(vecStore(ops[0], "r")) }")
        case .haddpd:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.d[0] = a.d[0] + a.d[1]; r.d[1] = b.d[0] + b.d[1]; \(vecStore(ops[0], "r")) }")
        case .hsubpd:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.d[0] = a.d[0] - a.d[1]; r.d[1] = b.d[0] - b.d[1]; \(vecStore(ops[0], "r")) }")
        case .addsubps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.f[0] = a.f[0] - b.f[0]; r.f[1] = a.f[1] + b.f[1]; r.f[2] = a.f[2] - b.f[2]; r.f[3] = a.f[3] + b.f[3]; \(vecStore(ops[0], "r")) }")
        case .addsubpd:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.d[0] = a.d[0] - b.d[0]; r.d[1] = a.d[1] + b.d[1]; \(vecStore(ops[0], "r")) }")
        case .cmpss:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cmpss"); return true }
            line("{ float b = \(f32(ops[1])); \(xmm(d)).u[0] = \(Self.comparePredicate(i.cond, "\(xmm(d)).f[0]", "b")) ? 0xFFFFFFFFu : 0u; }")
        case .cmpsd_sse:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cmpsd"); return true }
            line("{ double b = \(f64(ops[1])); \(xmm(d)).q[0] = \(Self.comparePredicate(i.cond, "\(xmm(d)).d[0]", "b")) ? ~0ull : 0ull; }")
        case .cmpps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; for (int k = 0; k < 4; k++) r.u[k] = \(Self.comparePredicate(i.cond, "a.f[k]", "b.f[k]")) ? 0xFFFFFFFFu : 0u; \(vecStore(ops[0], "r")) }")
        case .cmppd:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; for (int k = 0; k < 2; k++) r.q[k] = \(Self.comparePredicate(i.cond, "a.d[k]", "b.d[k]")) ? ~0ull : 0ull; \(vecStore(ops[0], "r")) }")
        case .ucomiss, .comiss:
            line("{ double a = \(f32(ops[0])), b = \(f32(ops[1])); (void)a; (void)b; \(finishSetter(i, kind: .fcmp, size: 4)) }")
        case .ucomisd, .comisd:
            line("{ double a = \(f64(ops[0])), b = \(f64(ops[1])); (void)a; (void)b; \(finishSetter(i, kind: .fcmp, size: 4)) }")

        // shuffles
        case .unpcklps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.u[0] = a.u[0]; r.u[1] = b.u[0]; r.u[2] = a.u[1]; r.u[3] = b.u[1]; \(vecStore(ops[0], "r")) }")
        case .unpckhps:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.u[0] = a.u[2]; r.u[1] = b.u[2]; r.u[2] = a.u[3]; r.u[3] = b.u[3]; \(vecStore(ops[0], "r")) }")
        case .unpcklpd, .punpcklqdq:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.q[0] = a.q[0]; r.q[1] = b.q[0]; \(vecStore(ops[0], "r")) }")
        case .unpckhpd, .punpckhqdq:
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.q[0] = a.q[1]; r.q[1] = b.q[1]; \(vecStore(ops[0], "r")) }")
        case .shufps:
            let m = immediate(i)
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.u[0] = a.u[\(m & 3)]; r.u[1] = a.u[\((m >> 2) & 3)]; r.u[2] = b.u[\((m >> 4) & 3)]; r.u[3] = b.u[\((m >> 6) & 3)]; \(vecStore(ops[0], "r")) }")
        case .shufpd:
            let m = immediate(i)
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; r.q[0] = a.q[\(m & 1)]; r.q[1] = b.q[\((m >> 1) & 1)]; \(vecStore(ops[0], "r")) }")
        case .pshufd:
            let m = immediate(i)
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.u[0] = s.u[\(m & 3)]; r.u[1] = s.u[\((m >> 2) & 3)]; r.u[2] = s.u[\((m >> 4) & 3)]; r.u[3] = s.u[\((m >> 6) & 3)]; \(vecStore(ops[0], "r")) }")
        case .pshuflw, .pshufhw, .pshufw:
            let m = immediate(i)
            let base = i.op == .pshufhw ? 4 : 0
            var text = "{ coi_xmm s = \(vec(ops[1])), r = s;"
            for k in 0 ..< 4 { text += " r.w[\(base + k)] = s.w[\(base + Int((m >> (2 * UInt32(k))) & 3))];" }
            line(text + " \(vecStore(ops[0], "r")) }")

        // conversions
        case .cvtsi2ss:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cvtsi2ss"); return true }
            line("\(xmm(d)).f[0] = (float)(int32_t)\(read(ops[1], 4));")
        case .cvtsi2sd:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cvtsi2sd"); return true }
            line("\(xmm(d)).d[0] = (double)(int32_t)\(read(ops[1], 4));")
        case .cvttss2si: line(write(ops[0], 4, "(uint32_t)coi_cvtt_f2i(\(f32(ops[1])))"))
        case .cvtss2si: line(write(ops[0], 4, "(uint32_t)coi_cvt_f2i(\(f32(ops[1])))"))
        case .cvttsd2si: line(write(ops[0], 4, "(uint32_t)coi_cvtt_f2i(\(f64(ops[1])))"))
        case .cvtsd2si: line(write(ops[0], 4, "(uint32_t)coi_cvt_f2i(\(f64(ops[1])))"))
        case .cvtss2sd:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cvtss2sd"); return true }
            line("\(xmm(d)).d[0] = (double)\(f32(ops[1]));")
        case .cvtsd2ss:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cvtsd2ss"); return true }
            line("\(xmm(d)).f[0] = (float)\(f64(ops[1]));")
        case .cvtps2pd:
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.d[0] = s.f[0]; r.d[1] = s.f[1]; \(vecStore(ops[0], "r")) }")
        case .cvtpd2ps:
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.f[0] = (float)s.d[0]; r.f[1] = (float)s.d[1]; \(vecStore(ops[0], "r")) }")
        case .cvtdq2ps:
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; for (int k = 0; k < 4; k++) r.f[k] = (float)s.i[k]; \(vecStore(ops[0], "r")) }")
        case .cvttps2dq, .cvtps2dq:
            let fn = i.op == .cvttps2dq ? "coi_cvtt_f2i" : "coi_cvt_f2i"
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; for (int k = 0; k < 4; k++) r.i[k] = \(fn)(s.f[k]); \(vecStore(ops[0], "r")) }")
        case .cvtdq2pd:
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.d[0] = s.i[0]; r.d[1] = s.i[1]; \(vecStore(ops[0], "r")) }")
        case .cvttpd2dq, .cvtpd2dq:
            let fn = i.op == .cvttpd2dq ? "coi_cvtt_f2i" : "coi_cvt_f2i"
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.i[0] = \(fn)(s.d[0]); r.i[1] = \(fn)(s.d[1]); \(vecStore(ops[0], "r")) }")
        case .cvtpi2ps:
            guard case .reg(.xmm, let d) = ops[0] else { fail(i, "cvtpi2ps"); return true }
            line("{ coi_xmm s = \(vec(ops[1])); \(xmm(d)).f[0] = (float)s.i[0]; \(xmm(d)).f[1] = (float)s.i[1]; }")
        case .cvtps2pi, .cvttps2pi:
            let fn = i.op == .cvttps2pi ? "coi_cvtt_f2i" : "coi_cvt_f2i"
            guard case .reg(.mmx, let d) = ops[0] else { fail(i, "cvtps2pi"); return true }
            line("{ coi_xmm s = \(vec(ops[1])), r = {{0}}; r.i[0] = \(fn)(s.f[0]); r.i[1] = \(fn)(s.f[1]); cpu->mm[\(d)] = r.q[0]; }")

        // integer SIMD
        case .punpcklbw, .punpcklwd, .punpckldq, .punpckhbw, .punpckhwd, .punpckhdq:
            let (field, size): (String, Int) = [.punpcklbw: ("b", 1), .punpckhbw: ("b", 1), .punpcklwd: ("w", 2),
                                                 .punpckhwd: ("w", 2), .punpckldq: ("u", 4), .punpckhdq: ("u", 4)][i.op]!
            let high = [.punpckhbw, .punpckhwd, .punpckhdq].contains(i.op)
            let count = (isMMX(ops[0]) ? 8 : 16) / size
            let offset = high ? count / 2 : 0
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(count / 2); k++) { r.\(field)[2 * k] = a.\(field)[\(offset) + k]; r.\(field)[2 * k + 1] = b.\(field)[\(offset) + k]; } \(vecStore(ops[0], "r")) }")
        case .packsswb, .packssdw, .packuswb:
            let half = isMMX(ops[0]) ? 4 : 8
            switch i.op {
            case .packsswb:
                line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(half); k++) { int v = a.sw[k]; r.sb[k] = (int8_t)(v < -128 ? -128 : v > 127 ? 127 : v); v = b.sw[k]; r.sb[\(half) + k] = (int8_t)(v < -128 ? -128 : v > 127 ? 127 : v); } \(vecStore(ops[0], "r")) }")
            case .packuswb:
                line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(half); k++) { int v = a.sw[k]; r.b[k] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); v = b.sw[k]; r.b[\(half) + k] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); } \(vecStore(ops[0], "r")) }")
            default:
                let q = half / 2
                line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(q); k++) { int32_t v = a.i[k]; r.sw[k] = (int16_t)(v < -32768 ? -32768 : v > 32767 ? 32767 : v); v = b.i[k]; r.sw[\(q) + k] = (int16_t)(v < -32768 ? -32768 : v > 32767 ? 32767 : v); } \(vecStore(ops[0], "r")) }")
            }
        case .pcmpeqb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)(\($0) == \($1) ? 0xFF : 0)" }
        case .pcmpeqw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)(\($0) == \($1) ? 0xFFFF : 0)" }
        case .pcmpeqd: elementwise(i, field: "u", elementBytes: 4) { "(\($0) == \($1) ? 0xFFFFFFFFu : 0u)" }
        case .pcmpgtb: elementwise(i, field: "sb", elementBytes: 1) { "(int8_t)(\($0) > \($1) ? -1 : 0)" }
        case .pcmpgtw: elementwise(i, field: "sw", elementBytes: 2) { "(int16_t)(\($0) > \($1) ? -1 : 0)" }
        case .pcmpgtd: elementwise(i, field: "i", elementBytes: 4) { "(\($0) > \($1) ? -1 : 0)" }
        case .paddb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)(\($0) + \($1))" }
        case .paddw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)(\($0) + \($1))" }
        case .paddd: elementwise(i, field: "u", elementBytes: 4) { "\($0) + \($1)" }
        case .paddq: elementwise(i, field: "q", elementBytes: 8) { "\($0) + \($1)" }
        case .psubb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)(\($0) - \($1))" }
        case .psubw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)(\($0) - \($1))" }
        case .psubd: elementwise(i, field: "u", elementBytes: 4) { "\($0) - \($1)" }
        case .psubq: elementwise(i, field: "q", elementBytes: 8) { "\($0) - \($1)" }
        case .paddsb: elementwise(i, field: "sb", elementBytes: 1) { "(int8_t)((\($0) + \($1)) < -128 ? -128 : (\($0) + \($1)) > 127 ? 127 : (\($0) + \($1)))" }
        case .paddsw: elementwise(i, field: "sw", elementBytes: 2) { "(int16_t)((\($0) + \($1)) < -32768 ? -32768 : (\($0) + \($1)) > 32767 ? 32767 : (\($0) + \($1)))" }
        case .psubsb: elementwise(i, field: "sb", elementBytes: 1) { "(int8_t)((\($0) - \($1)) < -128 ? -128 : (\($0) - \($1)) > 127 ? 127 : (\($0) - \($1)))" }
        case .psubsw: elementwise(i, field: "sw", elementBytes: 2) { "(int16_t)((\($0) - \($1)) < -32768 ? -32768 : (\($0) - \($1)) > 32767 ? 32767 : (\($0) - \($1)))" }
        case .paddusb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)((\($0) + \($1)) > 255 ? 255 : (\($0) + \($1)))" }
        case .paddusw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)((\($0) + \($1)) > 65535 ? 65535 : (\($0) + \($1)))" }
        case .psubusb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)(\($0) > \($1) ? \($0) - \($1) : 0)" }
        case .psubusw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)(\($0) > \($1) ? \($0) - \($1) : 0)" }
        case .pmullw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)((int32_t)(int16_t)\($0) * (int32_t)(int16_t)\($1))" }
        case .pmulhw: elementwise(i, field: "sw", elementBytes: 2) { "(int16_t)(((int32_t)\($0) * (int32_t)\($1)) >> 16)" }
        case .pmulhuw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)(((uint32_t)\($0) * (uint32_t)\($1)) >> 16)" }
        case .pavgb: elementwise(i, field: "b", elementBytes: 1) { "(uint8_t)((\($0) + \($1) + 1) >> 1)" }
        case .pavgw: elementwise(i, field: "w", elementBytes: 2) { "(uint16_t)((\($0) + \($1) + 1) >> 1)" }
        case .pminub: elementwise(i, field: "b", elementBytes: 1) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .pmaxub: elementwise(i, field: "b", elementBytes: 1) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .pminsw: elementwise(i, field: "sw", elementBytes: 2) { "(\($0) < \($1) ? \($0) : \($1))" }
        case .pmaxsw: elementwise(i, field: "sw", elementBytes: 2) { "(\($0) > \($1) ? \($0) : \($1))" }
        case .pmuludq:
            let lanes = isMMX(ops[0]) ? 1 : 2
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(lanes); k++) r.q[k] = (uint64_t)a.u[2 * k] * b.u[2 * k]; \(vecStore(ops[0], "r")) }")
        case .pmaddwd:
            let lanes = isMMX(ops[0]) ? 2 : 4
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = a; for (int k = 0; k < \(lanes); k++) r.i[k] = (int32_t)a.sw[2 * k] * b.sw[2 * k] + (int32_t)a.sw[2 * k + 1] * b.sw[2 * k + 1]; \(vecStore(ops[0], "r")) }")
        case .psadbw:
            let lanes = isMMX(ops[0]) ? 1 : 2
            line("{ coi_xmm a = \(vec(ops[0])), b = \(vec(ops[1])), r = {{0}}; for (int l = 0; l < \(lanes); l++) { uint32_t s = 0; for (int k = 0; k < 8; k++) { int d = (int)a.b[8 * l + k] - (int)b.b[8 * l + k]; s += (uint32_t)(d < 0 ? -d : d); } r.q[l] = s; } \(vecStore(ops[0], "r")) }")
        case .psrlw, .psrld, .psrlq, .psraw, .psrad, .psllw, .pslld, .psllq:
            let (field, bits): (String, Int)
            switch i.op {
            case .psrlw, .psllw: (field, bits) = ("w", 16)
            case .psraw: (field, bits) = ("sw", 16)
            case .psrld, .pslld: (field, bits) = ("u", 32)
            case .psrad: (field, bits) = ("i", 32)
            default: (field, bits) = ("q", 64)
            }
            let count: String
            if case .imm(let v, _, _) = ops[1] { count = "\(v & 0xFF)ull" } else { count = "(\(vec(ops[1]))).q[0]" }
            let elements = (isMMX(ops[0]) ? 8 : 16) / (bits / 8)
            let expr: String
            switch i.op {
            case .psraw, .psrad: expr = "a.\(field)[k] >> (n >= \(bits) ? \(bits - 1) : n)"
            case .psllw, .pslld, .psllq: expr = "n >= \(bits) ? 0 : a.\(field)[k] << n"
            default: expr = "n >= \(bits) ? 0 : a.\(field)[k] >> n"
            }
            line("{ coi_xmm a = \(vec(ops[0])), r = a; uint64_t n = \(count); for (int k = 0; k < \(elements); k++) r.\(field)[k] = \(expr); \(vecStore(ops[0], "r")) }")
        case .psrldq, .pslldq:
            let n = min(Int(immediate(i)), 16)
            let body = i.op == .psrldq
                ? "for (int k = 0; k < 16; k++) r.b[k] = k + \(n) < 16 ? a.b[k + \(n)] : 0;"
                : "for (int k = 0; k < 16; k++) r.b[k] = k >= \(n) ? a.b[k - \(n)] : 0;"
            line("{ coi_xmm a = \(vec(ops[0])), r = {{0}}; \(body) \(vecStore(ops[0], "r")) }")
        case .pinsrw:
            let lane = immediate(i) & (isMMX(ops[0]) ? 3 : 7)
            line("{ coi_xmm r = \(vec(ops[0])); r.w[\(lane)] = (uint16_t)\(read(ops[1], 2)); \(vecStore(ops[0], "r")) }")
        case .pextrw:
            let lane = immediate(i) & (isMMX(ops[1]) ? 3 : 7)
            line(write(ops[0], 4, "(uint32_t)(\(vec(ops[1]))).w[\(lane)]"))
        case .ldmxcsr: line("cpu->mxcsr = \(read(ops[0], 4));")
        case .stmxcsr: line(write(ops[0], 4, "cpu->mxcsr"))
        default:
            return false
        }
        return true
    }

    // MARK: x87

    func st(_ o: Operand) -> String {
        if case .reg(.st, let n) = o { return "COI_ST(\(n))" }
        return "COI_ST(0)"
    }

    func x87Memory(_ o: Operand) -> String {
        guard case .mem(let m) = o else { return "0.0" }
        switch m.size {
        case 4: return "(double)coi_rf32(\(ea(m)))"
        case 8: return "coi_rf64(\(ea(m)))"
        default: return "coi_rf80(\(ea(m)))"
        }
    }

    func x87Integer(_ o: Operand) -> String {
        guard case .mem(let m) = o else { return "0.0" }
        switch m.size {
        case 2: return "(double)(int16_t)coi_r16(\(ea(m)))"
        case 4: return "(double)(int32_t)coi_r32(\(ea(m)))"
        default: return "(double)(int64_t)coi_r64(\(ea(m)))"
        }
    }

    func storeInteger(_ o: Operand, controlWord: String) -> String {
        guard case .mem(let m) = o else { return "/* bad fist operand */" }
        switch m.size {
        case 2: return "coi_w16(\(ea(m)), (uint16_t)coi_fist16(COI_ST(0), \(controlWord)));"
        case 4: return "coi_w32(\(ea(m)), (uint32_t)coi_fist32(COI_ST(0), \(controlWord)));"
        default: return "coi_w64(\(ea(m)), (uint64_t)coi_fist64(COI_ST(0), \(controlWord)));"
        }
    }

    func emitX87(_ i: Instruction) -> Bool {
        let ops = i.operands
        let arithmetic: [Op: String] = [.fadd: "+", .fmul: "*", .fsub: "-", .fdiv: "/",
                                        .faddp: "+", .fmulp: "*", .fsubp: "-", .fdivp: "/",
                                        .fiadd: "+", .fimul: "*", .fisub: "-", .fidiv: "/"]
        let reversed: [Op: String] = [.fsubr: "-", .fdivr: "/", .fsubrp: "-", .fdivrp: "/", .fisubr: "-", .fidivr: "/"]
        switch i.op {
        case .fld:
            if case .mem = ops[0] { line("coi_fpush(cpu, \(x87Memory(ops[0])));") }
            else { line("{ double v = \(st(ops[0])); coi_fpush(cpu, v); }") }
        case .fst, .fstp:
            let pop = i.op == .fstp ? " coi_fpop(cpu);" : ""
            if case .mem(let m) = ops[0] {
                switch m.size {
                case 4: line("coi_wf32(\(ea(m)), (float)COI_ST(0));" + pop)
                case 8: line("coi_wf64(\(ea(m)), COI_ST(0));" + pop)
                default: line("coi_wf80(\(ea(m)), COI_ST(0));" + pop)
                }
            } else {
                line("\(st(ops[0])) = COI_ST(0);" + pop)
            }
        case .fild: line("coi_fpush(cpu, \(x87Integer(ops[0])));")
        case .fist: line(storeInteger(ops[0], controlWord: "cpu->fpu_cw"))
        case .fistp: line(storeInteger(ops[0], controlWord: "cpu->fpu_cw") + " coi_fpop(cpu);")
        case .fisttp: line(storeInteger(ops[0], controlWord: "(uint16_t)0x0C00") + " coi_fpop(cpu);")
        case .fld1: line("coi_fpush(cpu, 1.0);")
        case .fldz: line("coi_fpush(cpu, 0.0);")
        case .fldpi: line("coi_fpush(cpu, M_PI);")
        case .fldl2e: line("coi_fpush(cpu, M_LOG2E);")
        case .fldl2t: line("coi_fpush(cpu, 3.321928094887362347870319429489390175864831393);")
        case .fldlg2: line("coi_fpush(cpu, 0.301029995663981195213738894724493026768189881);")
        case .fldln2: line("coi_fpush(cpu, M_LN2);")
        case .fchs: line("COI_ST(0) = -COI_ST(0);")
        case .fabs: line("COI_ST(0) = fabs(COI_ST(0));")
        case .fsqrt: line("COI_ST(0) = sqrt(COI_ST(0));")
        case .fsin: line("COI_ST(0) = sin(COI_ST(0));")
        case .fcos: line("COI_ST(0) = cos(COI_ST(0));")
        case .frndint: line("COI_ST(0) = coi_fround(COI_ST(0), cpu->fpu_cw);")
        case .fscale: line("COI_ST(0) = ldexp(COI_ST(0), (int)trunc(COI_ST(1)));")
        case .fpatan: line("COI_ST(1) = atan2(COI_ST(1), COI_ST(0)); coi_fpop(cpu);")
        case .fyl2x: line("COI_ST(1) = COI_ST(1) * log2(COI_ST(0)); coi_fpop(cpu);")
        case .f2xm1: line("COI_ST(0) = exp2(COI_ST(0)) - 1.0;")
        case .fprem: line("COI_ST(0) = fmod(COI_ST(0), COI_ST(1));")
        case .fptan: line("COI_ST(0) = tan(COI_ST(0)); coi_fpush(cpu, 1.0);")
        case .fxch: line("{ double t = COI_ST(0); COI_ST(0) = \(st(ops[0])); \(st(ops[0])) = t; }")
        case .ffree, .fnop, .fdecstp, .fincstp: if i.op == .fdecstp { line("cpu->ftop = (cpu->ftop - 1) & 7;") } else if i.op == .fincstp { line("cpu->ftop = (cpu->ftop + 1) & 7;") }
        case .fninit: line("cpu->ftop = 0; cpu->fpu_cw = 0x037F; cpu->fpu_sw = 0;")
        case .fnclex: line("cpu->fpu_sw &= 0x7F00;")
        case .fldcw: line("cpu->fpu_cw = (uint16_t)\(read(ops[0], 2));")
        case .fnstcw: line(write(ops[0], 2, "cpu->fpu_cw"))
        case .fnstsw: line(write(ops[0], 2, "(uint32_t)((cpu->fpu_sw & ~0x3800u) | (cpu->ftop << 11))"))
        case let op where arithmetic[op] != nil || reversed[op] != nil:
            let isInteger = [.fiadd, .fimul, .fisub, .fidiv, .fisubr, .fidivr].contains(op)
            let pop = [.faddp, .fmulp, .fsubp, .fdivp, .fsubrp, .fdivrp].contains(op) ? " coi_fpop(cpu);" : ""
            if ops.count == 1 {
                let m = isInteger ? x87Integer(ops[0]) : x87Memory(ops[0])
                if let o = arithmetic[op] { line("COI_ST(0) = COI_ST(0) \(o) \(m);") }
                else { line("COI_ST(0) = \(m) \(reversed[op]!) COI_ST(0);") }
            } else {
                let d = st(ops[0]), s = st(ops[1])
                if let o = arithmetic[op] { line("\(d) = \(d) \(o) \(s);" + pop) }
                else { line("\(d) = \(s) \(reversed[op]!) \(d);" + pop) }
            }
        case .fcom, .fcomp, .fucom, .fucomp, .ficom, .ficomp:
            let pop = [.fcomp, .fucomp, .ficomp].contains(i.op) ? " coi_fpop(cpu);" : ""
            let other: String
            if let o = ops.first, case .mem = o { other = [.ficom, .ficomp].contains(i.op) ? x87Integer(o) : x87Memory(o) }
            else { other = ops.isEmpty ? "COI_ST(1)" : st(ops[ops.count - 1]) }
            line("coi_fcom(cpu, COI_ST(0), \(other));" + pop)
        case .fcompp, .fucompp:
            line("coi_fcom(cpu, COI_ST(0), COI_ST(1)); coi_fpop(cpu); coi_fpop(cpu);")
        case .fucomi, .fcomi, .fucomip, .fcomip:
            let pop = (i.op == .fucomip || i.op == .fcomip) ? " coi_fpop(cpu);" : ""
            line("{ double a = COI_ST(0), b = \(st(ops[1])); (void)a; (void)b; \(finishSetter(i, kind: .fcmp, size: 4)) }" + pop)
        case .fcmov:
            line("if (\(Self.bare(condition(i.cond, at: i)))) COI_ST(0) = \(st(ops[1]));")
        default:
            return false
        }
        return true
    }
}
