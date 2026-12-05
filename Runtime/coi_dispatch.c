// coi_dispatch.c — how translated code reaches other code, and what happens when it cannot.
//
// Indirect calls are resolved through the generated tables. Every failure is fatal and prints the
// guest call stack (the ebp chain, named by the Swift symbolizer), so a crash names the game
// function and its callers.

#include "include/coi_abi.h"

#include <dlfcn.h>
#include <execinfo.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>

// ---------------------------------------------------------------------------------------------
// Logging and fatal errors

void coi_log(const char *format, ...)
{
    char message[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof message, format, args);
    va_end(args);
    fprintf(stderr, "coi: %s\n", message);
}

void coi_log_text(const char *text)
{
    fprintf(stderr, "coi: %s\n", text);
}

void coi_print_backtrace(coi_cpu *cpu, uint32_t at)
{
    if (!cpu || !coi_guest_base) return;
    char name[512];
    if (at) {
        coi_symbolize(at, name, sizeof name);
        fprintf(stderr, "  at   0x%08X  %s\n", at, name);
    }
    // The return address of the innermost call is at [esp] when an import or native function failed.
    uint32_t top = coi_r32(cpu->esp);
    if (top >= 0x1000 && top < COI_ARENA_START) {
        coi_symbolize(top, name, sizeof name);
        fprintf(stderr, "  from 0x%08X  %s\n", top, name);
    }
    uint32_t ebp = cpu->ebp;
    for (int depth = 0; depth < 48 && ebp >= COI_ARENA_START && ebp < COI_ARENA_END + 0x10000000u; depth++) {
        uint32_t ret = coi_r32(ebp + 4);
        if (ret == COI_RETURN_MARKER || ret < 0x1000 || ret >= COI_ARENA_START) break;
        coi_symbolize(ret, name, sizeof name);
        fprintf(stderr, "  from 0x%08X  %s\n", ret, name);
        uint32_t next = coi_r32(ebp);
        if (next <= ebp) break;
        ebp = next;
    }
}

void coi_fatal(coi_cpu *cpu, const char *format, ...)
{
    char message[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof message, format, args);
    va_end(args);
    fprintf(stderr, "coi: FATAL: %s\n", message);
    if (cpu) {
        fprintf(stderr, "  eax=%08X ecx=%08X edx=%08X ebx=%08X esp=%08X ebp=%08X esi=%08X edi=%08X\n",
                cpu->eax, cpu->ecx, cpu->edx, cpu->ebx, cpu->esp, cpu->ebp, cpu->esi, cpu->edi);
        coi_print_backtrace(cpu, 0);
    }
    fflush(stderr);
    abort();
}

/// Prints the host call stack, naming translated functions (f_XXXXXXXX / n_...) by their guest symbol.
static void print_host_backtrace(void)
{
    void *frames[64];
    int count = backtrace(frames, 64);
    char name[512];
    for (int k = 0; k < count; k++) {
        Dl_info info;
        if (!dladdr(frames[k], &info) || !info.dli_sname) continue;
        const char *s = info.dli_sname;
        if (s[0] == 'f' && s[1] == '_') {
            uint32_t address = (uint32_t)strtoul(s + 2, NULL, 16);
            coi_symbolize(address, name, sizeof name);
            fprintf(stderr, "  host %-12s %s\n", s, name);
        } else if ((s[0] == 'n' && s[1] == '_') || !strncmp(s, "coi_", 4)) {
            fprintf(stderr, "  host %s\n", s);
        }
    }
}

static void fault_handler(int number, siginfo_t *info, void *context)
{
    (void)context;
    uintptr_t address = (uintptr_t)info->si_addr;
    uintptr_t base = (uintptr_t)coi_guest_base;
    if (base && address >= base && address < base + COI_GUEST_SPACE_SIZE) {
        fprintf(stderr, "coi: FATAL: %s at guest address 0x%08X\n", number == SIGBUS ? "bus error" : "segmentation fault",
                (uint32_t)(address - base));
    } else {
        fprintf(stderr, "coi: FATAL: %s at host address %p\n", number == SIGBUS ? "bus error" : "segmentation fault", info->si_addr);
    }
    print_host_backtrace();
    coi_cpu *cpu = coi_current_cpu();
    if (cpu) {
        fprintf(stderr, "  guest registers at the last call: eax=%08X ecx=%08X edx=%08X ebx=%08X esp=%08X ebp=%08X esi=%08X edi=%08X\n",
                cpu->eax, cpu->ecx, cpu->edx, cpu->ebx, cpu->esp, cpu->ebp, cpu->esi, cpu->edi);
        coi_print_backtrace(cpu, 0);
    }
    fflush(stderr);
    signal(number, SIG_DFL);
    raise(number);
}

void coi_install_fault_handler(void)
{
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = fault_handler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &action, NULL);
    sigaction(SIGBUS, &action, NULL);
}

static os_unfair_lock stub_lock = OS_UNFAIR_LOCK_INIT;
static const char *stub_seen[512];
static int stub_count;

void coi_stub_note(const char *name)
{
    os_unfair_lock_lock(&stub_lock);
    for (int k = 0; k < stub_count; k++) {
        if (stub_seen[k] == name) { os_unfair_lock_unlock(&stub_lock); return; }
    }
    if (stub_count < 512) stub_seen[stub_count++] = name;
    os_unfair_lock_unlock(&stub_lock);
    coi_log("stub: %s (first call)", name);
}

// ---------------------------------------------------------------------------------------------
// Threads' CPU state

static _Thread_local coi_cpu *current_cpu;

coi_cpu *coi_current_cpu(void) { return current_cpu; }
void coi_set_current_cpu(coi_cpu *cpu) { current_cpu = cpu; }

coi_cpu *coi_new_cpu(uint32_t stack_bytes)
{
    coi_cpu *cpu = calloc(1, sizeof *cpu);
    uint32_t stack = coi_page_alloc(stack_bytes, 4096);
    if (!cpu || !stack) {
        coi_fatal(NULL, "out of memory creating a guest thread (%u byte stack)", stack_bytes);
    }
    cpu->esp = (stack + stack_bytes - 64) & ~15u;
    cpu->fpu_cw = 0x037F;
    cpu->mxcsr = 0x1F80;
    cpu->eflags_rest = 0x00200202;
    return cpu;
}

uint32_t coi_invoke(coi_cpu *cpu, uint32_t function, uint32_t argc, const uint32_t *argv)
{
    uint32_t saved = cpu->esp;
    uint32_t esp = (saved - 16 - 4 * argc) & ~15u;   // esp % 16 == 0 at the call, as the ABI requires
    for (uint32_t k = 0; k < argc; k++) coi_w32(esp + 4 * k, argv[k]);
    esp -= 4;
    coi_w32(esp, COI_RETURN_MARKER);
    cpu->esp = esp;
    coi_call(cpu, function);
    cpu->esp = saved;
    return cpu->eax;
}

// ---------------------------------------------------------------------------------------------
// Native thunks

#define MAX_NATIVE_THUNKS 8192
static struct { coi_fn fn; const char *name; uint32_t user; } native_thunks[MAX_NATIVE_THUNKS];
static uint32_t native_thunk_count;
static _Thread_local uint32_t current_native;

uint32_t coi_register_native(coi_fn fn, const char *name, uint32_t user)
{
    uint32_t index = __atomic_fetch_add(&native_thunk_count, 1, __ATOMIC_RELAXED);
    if (index >= MAX_NATIVE_THUNKS) coi_fatal(NULL, "too many native thunks");
    native_thunks[index].fn = fn;
    native_thunks[index].name = strdup(name);
    native_thunks[index].user = user;
    return COI_NATIVE_THUNK_BASE + 16 * index;
}

uint32_t coi_native_user(void) { return native_thunks[current_native].user; }
const char *coi_native_name(void) { return native_thunks[current_native].name; }

// ---------------------------------------------------------------------------------------------
// Dispatch

static coi_fn coi_lookup(uint32_t target)
{
    uint32_t low = 0, high = coi_function_table_count;
    while (low < high) {
        uint32_t mid = low + (high - low) / 2;
        uint32_t address = coi_function_table[mid].address;
        if (address == target) return coi_function_table[mid].fn;
        if (address < target) low = mid + 1; else high = mid;
    }
    return NULL;
}

void coi_call(coi_cpu *cpu, uint32_t target)
{
    if (target >= COI_IMPORT_THUNK_BASE) {
        uint32_t index = (target - COI_IMPORT_THUNK_BASE) / COI_IMPORT_THUNK_STRIDE;
        if (index < coi_import_table_count) {
            coi_import_table[index].fn(cpu);
            return;
        }
    }
    if (target >= COI_NATIVE_THUNK_BASE && target < COI_IMPORT_THUNK_BASE) {
        uint32_t index = (target - COI_NATIVE_THUNK_BASE) / 16;
        if (index < native_thunk_count) {
            uint32_t saved = current_native;
            current_native = index;
            native_thunks[index].fn(cpu);
            current_native = saved;
            return;
        }
    }
    coi_fn fn = coi_lookup(target);
    if (!fn) coi_fatal(cpu, "call to 0x%08X, which is not the start of a function", target);
    fn(cpu);
}

void coi_tail_jump(coi_cpu *cpu, uint32_t target, uint32_t from, uint32_t to)
{
    if (target >= from && target < to) {
        coi_fatal(cpu, "indirect jump to 0x%08X inside its own function 0x%08X-0x%08X (an unrecognised switch table)",
                  target, from, to);
    }
    coi_call(cpu, target);
}

void coi_bad_jump(coi_cpu *cpu, uint32_t target, uint32_t at)
{
    coi_print_backtrace(cpu, at);
    coi_fatal(cpu, "switch at 0x%08X jumped to 0x%08X, which is not in its table", at, target);
}

void coi_fell_off(coi_cpu *cpu, uint32_t at)
{
    coi_print_backtrace(cpu, at);
    coi_fatal(cpu, "execution ran past the end of a function at 0x%08X (a call that should not return)", at);
}

void coi_trap(coi_cpu *cpu, uint32_t at)
{
    coi_print_backtrace(cpu, at);
    coi_fatal(cpu, "trap instruction at 0x%08X", at);
}

void coi_divide_error(coi_cpu *cpu, uint32_t at)
{
    coi_print_backtrace(cpu, at);
    coi_fatal(cpu, "division by zero or overflow at 0x%08X", at);
}

void coi_untranslated(coi_cpu *cpu, uint32_t at)
{
    coi_fatal(cpu, "untranslated instruction at 0x%08X", at);
}

/// While the static initializers run, missing imports and natives return 0 instead of aborting:
/// Feral's own start-up probes Carbon and Cocoa services the port does not provide.
int coi_lenient_missing = 0;
static uint32_t lenient_count;

static int lenient(coi_cpu *cpu, const char *what, const char *name)
{
    if (!coi_lenient_missing) return 0;
    char caller[256];
    coi_symbolize(coi_r32(cpu->esp), caller, sizeof caller);
    if (lenient_count++ < 400) coi_log("lenient: %s %s returned 0 (called from %s)", what, name, caller);
    cpu->eax = 0;
    cpu->edx = 0;
    cpu->esp += 4;
    return 1;
}

void coi_missing_import(coi_cpu *cpu, uint32_t index)
{
    if (lenient(cpu, "import", index < coi_import_table_count ? coi_import_table[index].name : "?")) return;
    coi_fatal(cpu, "import %s (%s) has no native implementation yet",
              index < coi_import_table_count ? coi_import_table[index].name : "?",
              index < coi_import_table_count ? coi_import_table[index].library : "?");
}

void coi_missing_native(coi_cpu *cpu, uint32_t address, const char *name)
{
    if (lenient(cpu, "native", name)) return;
    coi_fatal(cpu, "native replacement for 0x%08X %s is not written yet", address, name);
}

void coi_cpuid(coi_cpu *cpu)
{
    // A plain Intel Core 2 class CPU: MMX, SSE, SSE2, SSE3, SSSE3, CMOV, TSC, CX8, FXSR.
    switch (cpu->eax) {
    case 0:
        cpu->eax = 1;
        cpu->ebx = 0x756E6547; // "Genu"
        cpu->edx = 0x49656E69; // "ineI"
        cpu->ecx = 0x6C65746E; // "ntel"
        break;
    case 1:
        cpu->eax = 0x000006F6;
        cpu->ebx = 0x00010800;
        cpu->ecx = (1u << 0) | (1u << 9);
        cpu->edx = (1u << 4) | (1u << 8) | (1u << 15) | (1u << 23) | (1u << 24) | (1u << 25) | (1u << 26);
        break;
    default:
        cpu->eax = cpu->ebx = cpu->ecx = cpu->edx = 0;
        break;
    }
}

uint64_t coi_rdtsc(void)
{
    return mach_absolute_time();
}
