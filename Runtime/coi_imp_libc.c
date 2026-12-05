// coi_imp_libc.c — libSystem imports: memory, strings, ctype, stdlib, math, time, misc.
//
// Each function has the generated name coi_imp_<symbol>; arguments are read from the guest stack
// (coi_arg) and guest pointers translated with coi_ptr/coi_str.

#include "include/coi_abi.h"

#include <ctype.h>
#include <errno.h>
#include <mach/mach_time.h>
#include <sched.h>
#include <stdlib.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define P(n) coi_ptr(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))
#define RETF(v) coi_return_double(cpu, (double)(v))

/// errno as the guest sees it (Darwin errno values are the same on both sides).
static _Thread_local uint32_t guest_errno_cell;

// ---------------------------------------------------------------------------------------------
// Memory

IMPORT(_malloc) { RET(coi_malloc(A(0))); }
IMPORT(_calloc) { RET(coi_calloc(A(0), A(1))); }
IMPORT(_realloc) { RET(coi_realloc(A(0), A(1))); }
IMPORT(_free) { coi_free(A(0)); coi_return_void(cpu); }
IMPORT(_valloc) { RET(coi_memalign(4096, A(0))); }
IMPORT(_malloc_size) { RET(coi_malloc_size(A(0))); }
IMPORT(_posix_memalign)
{
    uint32_t p = coi_memalign(A(1), A(2));
    if (p) coi_w32(A(0), p);
    RET(p ? 0 : ENOMEM);
}

IMPORT(_memcpy) { memmove(P(0), P(1), A(2)); RET(A(0)); }
IMPORT(___memcpy_chk) { memmove(P(0), P(1), A(2)); RET(A(0)); }
IMPORT(_memmove) { memmove(P(0), P(1), A(2)); RET(A(0)); }
IMPORT(___memmove_chk) { memmove(P(0), P(1), A(2)); RET(A(0)); }
IMPORT(_memset) { memset(P(0), (int)A(1), A(2)); RET(A(0)); }
IMPORT(___memset_chk) { memset(P(0), (int)A(1), A(2)); RET(A(0)); }
IMPORT(___bzero) { memset(P(0), 0, A(1)); coi_return_void(cpu); }
IMPORT(_bzero) { memset(P(0), 0, A(1)); coi_return_void(cpu); }
IMPORT(_memcmp) { RET(memcmp(P(0), P(1), A(2))); }
IMPORT(_memchr)
{
    void *r = memchr(P(0), (int)A(1), A(2));
    RET(coi_gaddr(r));
}
IMPORT(_memset_pattern16)
{
    uint8_t *d = P(0);
    const uint8_t *pattern = P(1);
    uint32_t n = A(2);
    for (uint32_t k = 0; k < n; k++) d[k] = pattern[k & 15];
    coi_return_void(cpu);
}

// ---------------------------------------------------------------------------------------------
// Strings

IMPORT(_strlen) { RET(strlen(S(0))); }
IMPORT(_strnlen) { RET(strnlen(S(0), A(1))); }
IMPORT(_strcmp) { RET(strcmp(S(0), S(1))); }
IMPORT(_strncmp) { RET(strncmp(S(0), S(1), A(2))); }
IMPORT(_strcasecmp) { RET(strcasecmp(S(0), S(1))); }
IMPORT(_strncasecmp) { RET(strncasecmp(S(0), S(1), A(2))); }
IMPORT(_strcpy) { strcpy(S(0), S(1)); RET(A(0)); }
IMPORT(___strcpy_chk) { strcpy(S(0), S(1)); RET(A(0)); }
IMPORT(_strncpy) { strncpy(S(0), S(1), A(2)); RET(A(0)); }
IMPORT(___strncpy_chk) { strncpy(S(0), S(1), A(2)); RET(A(0)); }
IMPORT(_strcat) { strcat(S(0), S(1)); RET(A(0)); }
IMPORT(___strcat_chk) { strcat(S(0), S(1)); RET(A(0)); }
IMPORT(_strncat) { strncat(S(0), S(1), A(2)); RET(A(0)); }
IMPORT(_strlcpy) { RET(strlcpy(S(0), S(1), A(2))); }
IMPORT(_strlcat) { RET(strlcat(S(0), S(1), A(2))); }
IMPORT(_strchr) { RET(coi_gaddr(strchr(S(0), (int)A(1)))); }
IMPORT(_strrchr) { RET(coi_gaddr(strrchr(S(0), (int)A(1)))); }
IMPORT(_strstr) { RET(coi_gaddr(strstr(S(0), S(1)))); }
IMPORT(_strnstr) { RET(coi_gaddr(strnstr(S(0), S(1), A(2)))); }
IMPORT(_strpbrk) { RET(coi_gaddr(strpbrk(S(0), S(1)))); }
IMPORT(_strspn) { RET(strspn(S(0), S(1))); }
IMPORT(_strcspn) { RET(strcspn(S(0), S(1))); }
IMPORT(_strdup) { RET(coi_strdup_guest(S(0))); }
IMPORT(_strerror)
{
    static _Thread_local uint32_t buffer;
    if (!buffer) buffer = coi_malloc(256);
    strlcpy(coi_str(buffer), strerror((int)A(0)), 256);
    RET(buffer);
}

static _Thread_local char *strtok_state;
IMPORT(_strtok)
{
    char *r = strtok_r(S(0), S(1), &strtok_state);
    RET(coi_gaddr(r));
}

IMPORT(_wcscmp)
{
    const int32_t *a = P(0), *b = P(1);
    while (*a && *a == *b) { a++; b++; }
    RET(*a < *b ? -1 : *a > *b ? 1 : 0);
}
IMPORT(_wcsncmp)
{
    const int32_t *a = P(0), *b = P(1);
    uint32_t n = A(2);
    for (; n; n--, a++, b++) {
        if (*a != *b) { RET(*a < *b ? -1 : 1); return; }
        if (!*a) break;
    }
    RET(0);
}
IMPORT(_wcslen)
{
    const int32_t *a = P(0);
    uint32_t n = 0;
    while (a[n]) n++;
    RET(n);
}

// ---------------------------------------------------------------------------------------------
// ctype (the guest's inline macros read __DefaultRuneLocale; these are the out-of-line paths)

IMPORT(___maskrune) { RET(A(0) < 256 ? (uint32_t)(_DefaultRuneLocale.__runetype[A(0)] & A(1)) : 0); }
IMPORT(___tolower) { RET(tolower((int)A(0))); }
IMPORT(___toupper) { RET(toupper((int)A(0))); }
IMPORT(_tolower) { RET(tolower((int)A(0))); }
IMPORT(_toupper) { RET(toupper((int)A(0))); }
IMPORT(_isalpha) { RET(isalpha((int)A(0))); }
IMPORT(_isdigit) { RET(isdigit((int)A(0))); }
IMPORT(_isspace) { RET(isspace((int)A(0))); }
IMPORT(_isalnum) { RET(isalnum((int)A(0))); }
IMPORT(_isupper) { RET(isupper((int)A(0))); }
IMPORT(_islower) { RET(islower((int)A(0))); }
IMPORT(_isprint) { RET(isprint((int)A(0))); }

// ---------------------------------------------------------------------------------------------
// stdlib

IMPORT(_atoi) { RET(atoi(S(0))); }
IMPORT(_atol) { RET(atol(S(0))); }
IMPORT(_atof) { RETF(atof(S(0))); }
IMPORT(_strtol)
{
    char *end = NULL;
    long v = strtol(S(0), A(1) ? &end : NULL, (int)A(2));
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    if (v > INT32_MAX) v = INT32_MAX;
    if (v < INT32_MIN) v = INT32_MIN;
    RET((int32_t)v);
}
IMPORT(_strtoul)
{
    char *end = NULL;
    unsigned long v = strtoul(S(0), A(1) ? &end : NULL, (int)A(2));
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    RET(v > UINT32_MAX ? UINT32_MAX : (uint32_t)v);
}
IMPORT(_strtoll)
{
    char *end = NULL;
    long long v = strtoll(S(0), A(1) ? &end : NULL, (int)A(2));
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    coi_return64(cpu, (uint64_t)v);
}
IMPORT(_strtoull)
{
    char *end = NULL;
    unsigned long long v = strtoull(S(0), A(1) ? &end : NULL, (int)A(2));
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    coi_return64(cpu, v);
}
IMPORT(_strtod)
{
    char *end = NULL;
    double v = strtod(S(0), A(1) ? &end : NULL);
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    RETF(v);
}
IMPORT(_strtof)
{
    char *end = NULL;
    float v = strtof(S(0), A(1) ? &end : NULL);
    if (A(1)) coi_w32(A(1), coi_gaddr(end));
    RETF(v);
}
IMPORT(_abs) { RET(abs((int32_t)A(0))); }
IMPORT(_labs) { RET(abs((int32_t)A(0))); }
IMPORT(_rand) { RET(rand()); }
IMPORT(_srand) { srand(A(0)); coi_return_void(cpu); }
IMPORT(_random) { RET((uint32_t)random() & 0x7FFFFFFF); }
IMPORT(_srandom) { srandom(A(0)); coi_return_void(cpu); }

IMPORT(_getenv)
{
    // The game gets no host environment; a few lookups are expected to fail.
    (void)S(0);
    RET(0);
}
IMPORT(_setenv) { RET(0); }
IMPORT(_unsetenv) { RET(0); }
IMPORT(_getpid) { RET(getpid()); }
IMPORT(_getuid) { RET(getuid()); }
IMPORT(_getgid) { RET(getgid()); }
IMPORT(_getpagesize) { RET(4096); }
/// errno lives in a guest cell per thread (the guest dereferences the pointer).
uint32_t coi_errno_cell(void)
{
    if (!guest_errno_cell) guest_errno_cell = coi_calloc(1, 16);
    return guest_errno_cell;
}
void coi_set_errno(int value) { coi_w32(coi_errno_cell(), (uint32_t)value); }
IMPORT(___error) { RET(coi_errno_cell()); }

/// qsort and bsearch call back into guest code for comparisons.
typedef struct sort_context { coi_cpu *cpu; uint32_t compare; } sort_context;
static int sort_compare(void *context, const void *a, const void *b)
{
    sort_context *c = context;
    uint32_t args[2] = { coi_gaddr(a), coi_gaddr(b) };
    return (int32_t)coi_invoke(c->cpu, c->compare, 2, args);
}
IMPORT(_qsort)
{
    sort_context c = { cpu, A(3) };
    uint32_t base = A(0), count = A(1), width = A(2);
    uint32_t saved_esp = cpu->esp;
    cpu->esp -= 64; // keep our own arguments safe below the callbacks' frames
    qsort_r(coi_ptr(base), count, width, &c, sort_compare);
    cpu->esp = saved_esp;
    coi_return_void(cpu);
}

IMPORT(_abort) { coi_fatal(cpu, "the game called abort()"); }
IMPORT(___stack_chk_fail) { coi_fatal(cpu, "stack protector: guest stack corrupted"); }
IMPORT(___assert_rtn)
{
    coi_fatal(cpu, "assertion failed: %s (%s:%d, %s)", S(3), S(1), (int)A(2), S(0));
}
IMPORT(_exit)
{
    coi_log("the game called exit(%d)", (int)A(0));
    fflush(stdout);
    fflush(stderr);
    exit((int)A(0));
}

// ---------------------------------------------------------------------------------------------
// 64-bit integer helpers (compiler runtime)

IMPORT(___udivdi3) { coi_return64(cpu, coi_arg64(cpu, 2) ? coi_arg64(cpu, 0) / coi_arg64(cpu, 2) : 0); }
IMPORT(___umoddi3) { coi_return64(cpu, coi_arg64(cpu, 2) ? coi_arg64(cpu, 0) % coi_arg64(cpu, 2) : 0); }
IMPORT(___divdi3)
{
    int64_t d = (int64_t)coi_arg64(cpu, 2);
    coi_return64(cpu, d ? (uint64_t)((int64_t)coi_arg64(cpu, 0) / d) : 0);
}
IMPORT(___moddi3)
{
    int64_t d = (int64_t)coi_arg64(cpu, 2);
    coi_return64(cpu, d ? (uint64_t)((int64_t)coi_arg64(cpu, 0) % d) : 0);
}
IMPORT(___fixunsdfdi) { coi_return64(cpu, (uint64_t)coi_argd(cpu, 0)); }
IMPORT(___fixunssfdi) { coi_return64(cpu, (uint64_t)coi_argf(cpu, 0)); }

// ---------------------------------------------------------------------------------------------
// Math (float results go through st(0))

IMPORT(_sinf) { RETF(sinf(coi_argf(cpu, 0))); }
IMPORT(_cosf) { RETF(cosf(coi_argf(cpu, 0))); }
IMPORT(_tanf) { RETF(tanf(coi_argf(cpu, 0))); }
IMPORT(_asinf) { RETF(asinf(coi_argf(cpu, 0))); }
IMPORT(_acosf) { RETF(acosf(coi_argf(cpu, 0))); }
IMPORT(_atanf) { RETF(atanf(coi_argf(cpu, 0))); }
IMPORT(_atan2f) { RETF(atan2f(coi_argf(cpu, 0), coi_argf(cpu, 1))); }
IMPORT(_sqrtf) { RETF(sqrtf(coi_argf(cpu, 0))); }
IMPORT(_powf) { RETF(powf(coi_argf(cpu, 0), coi_argf(cpu, 1))); }
IMPORT(_expf) { RETF(expf(coi_argf(cpu, 0))); }
IMPORT(_logf) { RETF(logf(coi_argf(cpu, 0))); }
IMPORT(_log10f) { RETF(log10f(coi_argf(cpu, 0))); }
IMPORT(_fmodf) { RETF(fmodf(coi_argf(cpu, 0), coi_argf(cpu, 1))); }
IMPORT(_floorf) { RETF(floorf(coi_argf(cpu, 0))); }
IMPORT(_ceilf) { RETF(ceilf(coi_argf(cpu, 0))); }
IMPORT(_roundf) { RETF(roundf(coi_argf(cpu, 0))); }
IMPORT(_rintf) { RETF(rintf(coi_argf(cpu, 0))); }
IMPORT(_fabsf) { RETF(fabsf(coi_argf(cpu, 0))); }
IMPORT(_lrintf) { RET((int32_t)lrintf(coi_argf(cpu, 0))); }
IMPORT(_sin) { RETF(sin(coi_argd(cpu, 0))); }
IMPORT(_cos) { RETF(cos(coi_argd(cpu, 0))); }
IMPORT(_tan) { RETF(tan(coi_argd(cpu, 0))); }
IMPORT(_asin) { RETF(asin(coi_argd(cpu, 0))); }
IMPORT(_acos) { RETF(acos(coi_argd(cpu, 0))); }
IMPORT(_atan) { RETF(atan(coi_argd(cpu, 0))); }
IMPORT(_atan2) { RETF(atan2(coi_argd(cpu, 0), coi_argd(cpu, 2))); }
IMPORT(_sqrt) { RETF(sqrt(coi_argd(cpu, 0))); }
IMPORT(_pow) { RETF(pow(coi_argd(cpu, 0), coi_argd(cpu, 2))); }
IMPORT(_exp) { RETF(exp(coi_argd(cpu, 0))); }
IMPORT(_log) { RETF(log(coi_argd(cpu, 0))); }
IMPORT(_log10) { RETF(log10(coi_argd(cpu, 0))); }
IMPORT(_fmod) { RETF(fmod(coi_argd(cpu, 0), coi_argd(cpu, 2))); }
IMPORT(_floor) { RETF(floor(coi_argd(cpu, 0))); }
IMPORT(_ceil) { RETF(ceil(coi_argd(cpu, 0))); }
IMPORT(_round) { RETF(round(coi_argd(cpu, 0))); }
IMPORT(_ldexp) { RETF(ldexp(coi_argd(cpu, 0), (int32_t)A(2))); }
IMPORT(_modf)
{
    double whole;
    double frac = modf(coi_argd(cpu, 0), &whole);
    if (A(2)) coi_wf64(A(2), whole);
    RETF(frac);
}
IMPORT(___isnanf) { RET(isnan(coi_argf(cpu, 0))); }
IMPORT(___isnand) { RET(isnan(coi_argd(cpu, 0))); }
IMPORT(___isinff) { RET(isinf(coi_argf(cpu, 0))); }
IMPORT(___isinfd) { RET(isinf(coi_argd(cpu, 0))); }
IMPORT(___isfinitef) { RET(isfinite(coi_argf(cpu, 0))); }
IMPORT(___isfinited) { RET(isfinite(coi_argd(cpu, 0))); }

// ---------------------------------------------------------------------------------------------
// Time

IMPORT(_mach_absolute_time) { coi_return64(cpu, mach_absolute_time()); }
IMPORT(_mach_timebase_info)
{
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    coi_w32(A(0), info.numer);
    coi_w32(A(0) + 4, info.denom);
    RET(0);
}
IMPORT(_time)
{
    uint32_t t = (uint32_t)time(NULL);
    if (A(0)) coi_w32(A(0), t);
    RET(t);
}
IMPORT(_gettimeofday)
{
    struct timeval tv;
    gettimeofday(&tv, NULL);
    if (A(0)) { coi_w32(A(0), (uint32_t)tv.tv_sec); coi_w32(A(0) + 4, (uint32_t)tv.tv_usec); }
    RET(0);
}
IMPORT(_clock) { RET((uint32_t)clock()); }
IMPORT(_usleep) { if (A(0) >= 1000 && A(0) % 1000 == 0) coi_precise_sleep(A(0) / 1000); else usleep(A(0)); RET(0); }
IMPORT(_usleep_UNIX2003) { if (A(0) >= 1000 && A(0) % 1000 == 0) coi_precise_sleep(A(0) / 1000); else usleep(A(0)); RET(0); }
IMPORT(_nanosleep)
{
    struct timespec ts = { (time_t)coi_r32(A(0)), (long)coi_r32(A(0) + 4) };
    nanosleep(&ts, NULL);
    RET(0);
}
IMPORT(_sched_yield) { sched_yield(); RET(0); }

/// struct tm is all ints except tm_gmtoff (long) and tm_zone (char*): 4 bytes each on i386.
static void write_tm(uint32_t address, const struct tm *t)
{
    int32_t fields[9] = { t->tm_sec, t->tm_min, t->tm_hour, t->tm_mday, t->tm_mon, t->tm_year, t->tm_wday, t->tm_yday, t->tm_isdst };
    for (int k = 0; k < 9; k++) coi_w32(address + 4 * (uint32_t)k, (uint32_t)fields[k]);
    coi_w32(address + 36, (uint32_t)t->tm_gmtoff);
    coi_w32(address + 40, 0);
}
IMPORT(_localtime_r)
{
    time_t t = (time_t)(int32_t)coi_r32(A(0));
    struct tm out;
    localtime_r(&t, &out);
    write_tm(A(1), &out);
    RET(A(1));
}
IMPORT(_localtime)
{
    static _Thread_local uint32_t buffer;
    if (!buffer) buffer = coi_calloc(1, 64);
    time_t t = (time_t)(int32_t)coi_r32(A(0));
    struct tm out;
    localtime_r(&t, &out);
    write_tm(buffer, &out);
    RET(buffer);
}

// ---------------------------------------------------------------------------------------------
// Atomics (OSAtomic*): the guest's 32-bit cells are host memory too.

IMPORT(_OSMemoryBarrier) { __atomic_thread_fence(__ATOMIC_SEQ_CST); coi_return_void(cpu); }
IMPORT(_OSAtomicAdd32) { RET(__atomic_add_fetch((int32_t *)P(1), (int32_t)A(0), __ATOMIC_SEQ_CST)); }
IMPORT(_OSAtomicAdd32Barrier) { RET(__atomic_add_fetch((int32_t *)P(1), (int32_t)A(0), __ATOMIC_SEQ_CST)); }
IMPORT(_OSAtomicIncrement32Barrier) { RET(__atomic_add_fetch((int32_t *)P(0), 1, __ATOMIC_SEQ_CST)); }
IMPORT(_OSAtomicDecrement32Barrier) { RET(__atomic_sub_fetch((int32_t *)P(0), 1, __ATOMIC_SEQ_CST)); }
IMPORT(_OSAtomicAdd64)
{
    coi_return64(cpu, (uint64_t)__atomic_add_fetch((int64_t *)P(2), (int64_t)coi_arg64(cpu, 0), __ATOMIC_SEQ_CST));
}
static uint32_t cas32(coi_cpu *cpu)
{
    int32_t expected = (int32_t)A(0);
    return __atomic_compare_exchange_n((int32_t *)P(2), &expected, (int32_t)A(1), 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}
IMPORT(_OSAtomicCompareAndSwap32Barrier) { RET(cas32(cpu)); }
IMPORT(_OSAtomicCompareAndSwap32) { RET(cas32(cpu)); }
IMPORT(_OSAtomicCompareAndSwapInt) { RET(cas32(cpu)); }
IMPORT(_OSAtomicCompareAndSwapIntBarrier) { RET(cas32(cpu)); }
IMPORT(_OSAtomicCompareAndSwapPtrBarrier) { RET(cas32(cpu)); }
IMPORT(_OSSpinLockLock)
{
    int32_t *lock = P(0);
    int32_t expected = 0;
    while (!__atomic_compare_exchange_n(lock, &expected, 1, 1, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
        expected = 0;
        sched_yield();
    }
    coi_return_void(cpu);
}
IMPORT(_OSSpinLockUnlock) { __atomic_store_n((int32_t *)P(0), 0, __ATOMIC_RELEASE); coi_return_void(cpu); }
IMPORT(_OSSpinLockTry)
{
    int32_t expected = 0;
    RET(__atomic_compare_exchange_n((int32_t *)P(0), &expected, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED));
}

// More of libm (double arguments take two stack slots).
#define D(n) coi_argd(cpu, n)
#define F(n) coi_argf(cpu, n)
IMPORT(_exp2) { RETF(exp2(D(0))); }
IMPORT(_exp2f) { RETF(exp2f(F(0))); }
IMPORT(_log2) { RETF(log2(D(0))); }
IMPORT(_log2f) { RETF(log2f(F(0))); }
IMPORT(_cbrt) { RETF(cbrt(D(0))); }
IMPORT(_cbrtf) { RETF(cbrtf(F(0))); }
IMPORT(_hypot) { RETF(hypot(D(0), D(2))); }
IMPORT(_hypotf) { RETF(hypotf(F(0), F(1))); }
IMPORT(_sinh) { RETF(sinh(D(0))); }
IMPORT(_cosh) { RETF(cosh(D(0))); }
IMPORT(_tanh) { RETF(tanh(D(0))); }
IMPORT(_sinhf) { RETF(sinhf(F(0))); }
IMPORT(_coshf) { RETF(coshf(F(0))); }
IMPORT(_tanhf) { RETF(tanhf(F(0))); }
IMPORT(_expm1) { RETF(expm1(D(0))); }
IMPORT(_log1p) { RETF(log1p(D(0))); }
IMPORT(_fabs) { RETF(fabs(D(0))); }
IMPORT(_trunc) { RETF(trunc(D(0))); }
IMPORT(_truncf) { RETF(truncf(F(0))); }
IMPORT(_rint) { RETF(rint(D(0))); }
IMPORT(_nearbyint) { RETF(nearbyint(D(0))); }
IMPORT(_copysign) { RETF(copysign(D(0), D(2))); }
IMPORT(_copysignf) { RETF(copysignf(F(0), F(1))); }
IMPORT(_ldexpf) { RETF(ldexpf(F(0), (int32_t)A(1))); }
IMPORT(_fmin) { RETF(fmin(D(0), D(2))); }
IMPORT(_fmax) { RETF(fmax(D(0), D(2))); }
IMPORT(_fminf) { RETF(fminf(F(0), F(1))); }
IMPORT(_fmaxf) { RETF(fmaxf(F(0), F(1))); }
IMPORT(_lround) { RET((int32_t)lround(D(0))); }
IMPORT(_lroundf) { RET((int32_t)lroundf(F(0))); }
IMPORT(_lrint) { RET((int32_t)lrint(D(0))); }
IMPORT(_frexp)
{
    int e = 0;
    double m = frexp(D(0), &e);
    if (A(2)) coi_w32(A(2), (uint32_t)e);
    RETF(m);
}
IMPORT(_frexpf)
{
    int e = 0;
    float m = frexpf(F(0), &e);
    if (A(1)) coi_w32(A(1), (uint32_t)e);
    RETF(m);
}
IMPORT(_modff)
{
    float whole;
    float frac = modff(F(0), &whole);
    if (A(1)) coi_wf32(A(1), whole);
    RETF(frac);
}
