// coi_cpu.h — the emulated i386 register state and the helpers the generated C uses.
//
// Every translated function has the signature `void f_XXXXXXXX(coi_cpu *cpu)`. Inside a function the
// general registers live in C locals; they are written back to `cpu` before each call and re-read
// after it (the x86 calling convention passes arguments on the guest stack, but internal functions
// may also pass them in registers). The x87 stack always lives in `cpu`, because floats are returned
// in st(0).

#ifndef COI_CPU_H
#define COI_CPU_H

#include "coi_runtime.h"
#include <math.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef union coi_xmm {
    float f[4];
    double d[2];
    uint8_t b[16];
    int8_t sb[16];
    uint16_t w[8];
    int16_t sw[8];
    uint32_t u[4];
    int32_t i[4];
    uint64_t q[2];
    int64_t sq[2];
} coi_xmm;

typedef struct coi_cpu {
    uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi;
    uint32_t df;          ///< direction flag, 0 or 1
    uint32_t eflags_rest; ///< EFLAGS bits other than the arithmetic flags, as last set by popf (ID-bit probes)
    uint32_t ftop;        ///< x87 stack top, 0..7
    double st[8];         ///< x87 registers by physical slot (kept in double precision)
    uint16_t fpu_cw;      ///< x87 control word (rounding control in bits 10-11)
    uint16_t fpu_sw;      ///< x87 status word (condition bits C0 C2 C3 from fcom)
    uint32_t mxcsr;
    coi_xmm xmm[8];
    uint64_t mm[8];       ///< MMX registers (separate from st[]; the game never relies on the aliasing)
    void *host;           ///< per-thread runtime data
} coi_cpu;

typedef void (*coi_fn)(coi_cpu *cpu);

#define COI_UNUSED __attribute__((unused))

/// One entry of the generated function table (sorted by address): translated functions and the
/// native replacements, so that indirect calls can find them.
typedef struct coi_function_entry {
    uint32_t address;
    coi_fn fn;
} coi_function_entry;

/// One entry of the generated import table, indexed like the loader's import thunks.
typedef struct coi_import_entry {
    const char *name;
    const char *library;
    coi_fn fn;
} coi_import_entry;

extern const coi_function_entry coi_function_table[];
extern const uint32_t coi_function_table_count;
extern const coi_import_entry coi_import_table[];
extern const uint32_t coi_import_table_count;

// ---------------------------------------------------------------------------------------------
// Provided by the runtime (native code). The generated code only calls these.

/// Calls the guest function at `target` (a translated function, a native replacement or an import
/// thunk). The return address is already on the guest stack.
void coi_call(coi_cpu *cpu, uint32_t target);
/// A jump to `target` that leaves the current function [from, to): a tail call.
void coi_tail_jump(coi_cpu *cpu, uint32_t target, uint32_t from, uint32_t to);
/// A switch jump whose target is not one of the table's entries.
void coi_bad_jump(coi_cpu *cpu, uint32_t target, uint32_t at);
/// Execution ran past the last byte of a function (after a call that never returns).
void coi_fell_off(coi_cpu *cpu, uint32_t at);
/// int3, ud2, hlt and other traps.
void coi_trap(coi_cpu *cpu, uint32_t at);
/// div/idiv by zero or with an overflowing quotient.
void coi_divide_error(coi_cpu *cpu, uint32_t at);
/// cpuid: reads eax/ecx from cpu, writes eax/ebx/ecx/edx.
void coi_cpuid(coi_cpu *cpu);
uint64_t coi_rdtsc(void);
/// An instruction the generator could not translate (reported at generation time as well).
void coi_untranslated(coi_cpu *cpu, uint32_t at);
/// Default bodies of imports and native replacements that are not implemented yet.
void coi_missing_import(coi_cpu *cpu, uint32_t index);
void coi_missing_native(coi_cpu *cpu, uint32_t address, const char *name);

// ---------------------------------------------------------------------------------------------
// Flag helpers

static inline uint32_t coi_parity(uint32_t r) { return (__builtin_popcount(r & 0xFFu) & 1u) ^ 1u; }

// ---------------------------------------------------------------------------------------------
// Conversions with x86 results for NaN and out-of-range values (the "integer indefinite" value)

static inline int32_t coi_cvtt_f2i(double v)
{
    if (!(v > -2147483649.0 && v < 2147483648.0)) return INT32_MIN;
    return (int32_t)v;
}

static inline int32_t coi_cvt_f2i(double v) // round to nearest even (default MXCSR / x87 mode)
{
    double r = nearbyint(v);
    if (!(r >= -2147483648.0 && r <= 2147483647.0)) return INT32_MIN;
    return (int32_t)r;
}

/// x87 rounding by control word bits 10-11: 0 nearest, 1 down, 2 up, 3 toward zero.
static inline double coi_fround(double v, uint16_t cw)
{
    switch ((cw >> 10) & 3) {
    case 0: return nearbyint(v);
    case 1: return floor(v);
    case 2: return ceil(v);
    default: return trunc(v);
    }
}

static inline int64_t coi_fist64(double v, uint16_t cw)
{
    double r = coi_fround(v, cw);
    if (!(r >= -9223372036854775808.0 && r < 9223372036854775808.0)) return INT64_MIN;
    return (int64_t)r;
}

static inline int32_t coi_fist32(double v, uint16_t cw)
{
    double r = coi_fround(v, cw);
    if (!(r >= -2147483648.0 && r <= 2147483647.0)) return INT32_MIN;
    return (int32_t)r;
}

static inline int16_t coi_fist16(double v, uint16_t cw)
{
    double r = coi_fround(v, cw);
    if (!(r >= -32768.0 && r <= 32767.0)) return INT16_MIN;
    return (int16_t)r;
}

// ---------------------------------------------------------------------------------------------
// Guest float access

static inline float coi_rf32(uint32_t a) { float v; memcpy(&v, coi_guest_base + a, 4); return v; }
static inline double coi_rf64(uint32_t a) { double v; memcpy(&v, coi_guest_base + a, 8); return v; }
static inline void coi_wf32(uint32_t a, float v) { memcpy(coi_guest_base + a, &v, 4); }
static inline void coi_wf64(uint32_t a, double v) { memcpy(coi_guest_base + a, &v, 8); }
static inline coi_xmm coi_rx(uint32_t a) { coi_xmm v; memcpy(&v, coi_guest_base + a, 16); return v; }
static inline coi_xmm coi_rx64(uint32_t a) { coi_xmm v = {{0}}; memcpy(&v, coi_guest_base + a, 8); return v; }
static inline coi_xmm coi_rx32(uint32_t a) { coi_xmm v = {{0}}; memcpy(&v, coi_guest_base + a, 4); return v; }
static inline coi_xmm coi_rx32v(uint32_t value) { coi_xmm v = {{0}}; v.u[0] = value; return v; }
static inline coi_xmm coi_mm64(uint64_t value) { coi_xmm v = {{0}}; v.q[0] = value; return v; }
static inline void coi_wx(uint32_t a, coi_xmm v) { memcpy(coi_guest_base + a, &v, 16); }

/// 80-bit extended precision (fldt/fstpt) to and from double.
static inline double coi_rf80(uint32_t a)
{
    uint64_t mantissa = coi_r64(a);
    uint16_t se = coi_r16(a + 8);
    int sign = se >> 15;
    int exponent = se & 0x7FFF;
    double v;
    if (exponent == 0 && mantissa == 0) v = 0.0;
    else if (exponent == 0x7FFF) v = (mantissa << 1) ? NAN : INFINITY;
    else v = ldexp((double)mantissa, exponent - 16383 - 63);
    return sign ? -v : v;
}

static inline void coi_wf80(uint32_t a, double v)
{
    uint16_t se = signbit(v) ? 0x8000 : 0;
    double m = fabs(v);
    uint64_t mantissa = 0;
    if (isnan(v)) { se |= 0x7FFF; mantissa = 0xC000000000000000ull; }
    else if (isinf(v)) { se |= 0x7FFF; mantissa = 0x8000000000000000ull; }
    else if (m != 0.0) {
        int e;
        double f = frexp(m, &e);            // m = f * 2^e, f in [0.5, 1)
        mantissa = (uint64_t)ldexp(f, 64);  // top bit set
        se |= (uint16_t)(e - 1 + 16383);
    }
    coi_w64(a, mantissa);
    coi_w16(a + 8, se);
}

// ---------------------------------------------------------------------------------------------
// x87 stack

#define COI_ST(i) (cpu->st[(cpu->ftop + (i)) & 7])
static inline void coi_fpush(coi_cpu *cpu, double v) { cpu->ftop = (cpu->ftop - 1) & 7; cpu->st[cpu->ftop] = v; }
static inline void coi_fpop(coi_cpu *cpu) { cpu->ftop = (cpu->ftop + 1) & 7; }

/// fcom/fucom: sets C0 (bit 8), C2 (bit 10), C3 (bit 14) of the status word.
static inline void coi_fcom(coi_cpu *cpu, double a, double b)
{
    uint16_t c = 0;
    if (isunordered(a, b)) c = 0x4500;
    else if (a < b) c = 0x0100;
    else if (a == b) c = 0x4000;
    cpu->fpu_sw = (uint16_t)((cpu->fpu_sw & ~0x4500) | c);
}

// ---------------------------------------------------------------------------------------------
// String instructions (inlined so the register locals stay in registers)

static inline void coi_movs(uint32_t *esi, uint32_t *edi, uint32_t size, uint32_t df)
{
    memcpy(coi_guest_base + *edi, coi_guest_base + *esi, size);
    uint32_t step = df ? (uint32_t)-size : size;
    *esi += step;
    *edi += step;
}

static inline void coi_rep_movs(uint32_t *esi, uint32_t *edi, uint32_t *ecx, uint32_t size, uint32_t df)
{
    if (!df && *ecx) {
        uint32_t bytes = *ecx * size;
        uint32_t s = *esi, d = *edi;
        if (d <= s || d >= s + bytes) {
            memmove(coi_guest_base + d, coi_guest_base + s, bytes);
        } else {
            for (uint32_t i = 0; i < bytes; i++) coi_guest_base[d + i] = coi_guest_base[s + i];
        }
        *esi += bytes;
        *edi += bytes;
        *ecx = 0;
        return;
    }
    while (*ecx) { coi_movs(esi, edi, size, df); (*ecx)--; }
}

static inline void coi_stos(uint32_t *edi, uint32_t value, uint32_t size, uint32_t df)
{
    if (size == 1) coi_w8(*edi, (uint8_t)value);
    else if (size == 2) coi_w16(*edi, (uint16_t)value);
    else coi_w32(*edi, value);
    *edi += df ? (uint32_t)-size : size;
}

static inline void coi_rep_stos(uint32_t *edi, uint32_t *ecx, uint32_t value, uint32_t size, uint32_t df)
{
    if (!df && size == 1 && *ecx) {
        memset(coi_guest_base + *edi, (int)(uint8_t)value, *ecx);
        *edi += *ecx;
        *ecx = 0;
        return;
    }
    while (*ecx) { coi_stos(edi, value, size, df); (*ecx)--; }
}

static inline uint32_t coi_rmem(uint32_t a, uint32_t size)
{
    return size == 1 ? coi_r8(a) : size == 2 ? coi_r16(a) : coi_r32(a);
}

#ifdef __cplusplus
}
#endif

#endif // COI_CPU_H
