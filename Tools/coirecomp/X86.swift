import Foundation

// The x86-32 instruction model used by the recompiler. Operands are kept in Intel order
// (destination first); the AT&T printer reverses them to match objdump.

enum RegClass: UInt8 {
    case gp8, gp16, gp32, xmm, mmx, st, seg
}

struct MemOperand: Equatable {
    var base: UInt8?
    var index: UInt8?
    var scale: UInt8 = 1
    var disp: Int32 = 0
    /// 0 es, 1 cs, 2 ss, 3 ds, 4 fs, 5 gs
    var segment: UInt8?
    /// Bytes accessed (1, 2, 4, 8, 10, 16); 0 for lea and nop, which do not access memory.
    var size: UInt8
}

enum Operand: Equatable {
    case reg(RegClass, UInt8)
    case mem(MemOperand)
    /// Immediate, already extended to 32 bits. `size` is the encoded width; `signExtended` marks an
    /// imm8 sign-extended into a wider operation (objdump prints those as signed numbers).
    case imm(UInt32, size: UInt8, signExtended: Bool)
    /// Branch or call target.
    case rel(UInt32)

    var isMemory: Bool { if case .mem = self { return true } else { return false } }
    var memory: MemOperand? { if case .mem(let m) = self { return m } else { return nil } }
}

enum Op: String {
    // integer
    case add, or, adc, sbb, and, sub, xor, cmp, test
    case inc, dec, not, neg, mul, imul, div, idiv
    case mov, movzx, movsx, lea, push, pop, xchg, xadd, cmpxchg, cmpxchg8b
    case call, ret, jmp, jcc, setcc, cmovcc, loop, loope, loopne, jecxz
    case rol, ror, rcl, rcr, shl, shr, sar, shld, shrd
    case bt, bts, btr, btc, bsf, bsr, bswap
    case cdq, cwde, nop, pause, leave, enter, int3, intN, ud2, hlt, cpuid, rdtsc
    case pushf, popf, sahf, lahf, clc, stc, cmc, cld, std
    case movs, stos, cmps, scas, lods, xlat
    case pusha, popa
    case mfence, lfence, sfence, prefetch, ldmxcsr, stmxcsr, clflush, emms
    // SSE / SSE2 / SSE3 moves
    case movss, movsd, movaps, movapd, movups, movupd, movdqa, movdqu, movd, movq
    case movlps, movhps, movlpd, movhpd, movhlps, movlhps, movmskps, movmskpd, pmovmskb
    case movntps, movntdq, movnti, movddup, movsldup, movshdup
    // SSE arithmetic
    case addss, addsd, addps, addpd, subss, subsd, subps, subpd
    case mulss, mulsd, mulps, mulpd, divss, divsd, divps, divpd
    case minss, minsd, minps, minpd, maxss, maxsd, maxps, maxpd
    case sqrtss, sqrtsd, sqrtps, sqrtpd, rcpss, rcpps, rsqrtss, rsqrtps
    case andps, andpd, andnps, andnpd, orps, orpd, xorps, xorpd
    case haddps, haddpd, hsubps, hsubpd, addsubps, addsubpd
    case cmpss, cmpsd_sse, cmpps, cmppd
    case ucomiss, ucomisd, comiss, comisd
    case unpcklps, unpckhps, unpcklpd, unpckhpd, shufps, shufpd
    case pshufd, pshuflw, pshufhw, pshufw
    // SSE conversions
    case cvtsi2ss, cvtsi2sd, cvttss2si, cvttsd2si, cvtss2si, cvtsd2si
    case cvtss2sd, cvtsd2ss, cvtps2pd, cvtpd2ps, cvtdq2ps, cvtps2dq, cvttps2dq
    case cvtdq2pd, cvttpd2dq, cvtpd2dq, cvtpi2ps, cvtps2pi, cvttps2pi
    // SSE2 / MMX integer
    case punpcklbw, punpcklwd, punpckldq, punpcklqdq, punpckhbw, punpckhwd, punpckhdq, punpckhqdq
    case packsswb, packssdw, packuswb
    case pcmpgtb, pcmpgtw, pcmpgtd, pcmpeqb, pcmpeqw, pcmpeqd
    case paddb, paddw, paddd, paddq, psubb, psubw, psubd, psubq
    case paddsb, paddsw, paddusb, paddusw, psubsb, psubsw, psubusb, psubusw
    case pmullw, pmulhw, pmulhuw, pmuludq, pmaddwd, pavgb, pavgw, psadbw
    case pand, pandn, por, pxor, pminub, pmaxub, pminsw, pmaxsw
    case psrlw, psrld, psrlq, psraw, psrad, psllw, pslld, psllq, psrldq, pslldq
    case pinsrw, pextrw
    // x87
    case fld, fst, fstp, fild, fist, fistp, fisttp, fbld, fbstp
    case fadd, fmul, fcom, fcomp, fsub, fsubr, fdiv, fdivr
    case faddp, fmulp, fsubp, fsubrp, fdivp, fdivrp, fcompp, fucom, fucomp, fucompp
    case fiadd, fimul, ficom, ficomp, fisub, fisubr, fidiv, fidivr
    case fxch, fchs, fabs, ftst, fxam, fld1, fldl2t, fldl2e, fldpi, fldlg2, fldln2, fldz
    case f2xm1, fyl2x, fptan, fpatan, fxtract, fprem1, fdecstp, fincstp, fprem, fyl2xp1
    case fsqrt, fsincos, frndint, fscale, fsin, fcos, fnop, ffree
    case fucomi, fucomip, fcomi, fcomip, fcmov
    case fldcw, fnstcw, fnstsw, fldenv, fnstenv, frstor, fnsave, fnclex, fninit, wait
}

struct Instruction {
    let address: UInt32
    var length: UInt8 = 0
    var op: Op = .nop
    /// Condition code 0-15 for jcc/setcc/cmovcc/fcmov; predicate for cmpss/cmpps; prefetch hint.
    var cond: UInt8 = 0
    /// Main operand size in bytes for integer instructions (1, 2 or 4).
    var size: UInt8 = 4
    var operands: [Operand] = []
    var lock = false
    var rep = false
    var repne = false

    var end: UInt32 { address &+ UInt32(length) }

    /// Intel condition-code names, indexed by the low nibble of the opcode.
    static let conditionNames = ["o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g"]

    var directTarget: UInt32? {
        for operand in operands { if case .rel(let target) = operand { return target } }
        return nil
    }
}

struct DecodeError: Error, CustomStringConvertible {
    let address: UInt32
    let message: String
    var description: String { String(format: "0x%08X: %@", address, message) }
}
