// coi_imp_system.c — Darwin system services the game's start-up touches: malloc zones (tcmalloc
// registers itself; the game's allocations go through the imported malloc / operator new, i.e. the
// guest heap), dyld image queries, sysctl, mmap for the guest, dlopen.

#include "include/coi_abi.h"

#include <errno.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

// ---------------------------------------------------------------------------------------------
// malloc zones: one dummy guest zone object stands in for the default zones.

static uint32_t dummy_zone(void)
{
    static uint32_t zone;
    if (!zone) zone = coi_calloc(1, 256);
    return zone;
}

IMPORT(_malloc_default_zone) { RET(dummy_zone()); }
IMPORT(_malloc_default_purgeable_zone) { RET(dummy_zone()); }
IMPORT(_malloc_zone_register) { coi_stub_note("malloc_zone_register"); coi_return_void(cpu); }
IMPORT(_malloc_zone_unregister) { coi_return_void(cpu); }
IMPORT(_malloc_zone_from_ptr) { RET(dummy_zone()); }

// ---------------------------------------------------------------------------------------------
// Guest mmap / munmap / sbrk / vm_allocate: memory comes from the guest page allocator.

IMPORT(_mmap)
{
    uint32_t length = A(1);
    int32_t flags = (int32_t)A(3), fd = (int32_t)A(4);
    uint32_t p = coi_page_alloc(length, 4096);
    if (!p) { coi_set_errno(ENOMEM); RET(0xFFFFFFFFu); return; }
    if (!(flags & MAP_ANON) && fd >= 0) {
        // File mapping: read the file contents into the guest pages.
        off_t offset = (off_t)(int64_t)coi_arg64(cpu, 5);
        pread(fd, coi_ptr(p), length, offset);
    }
    RET(p);
}
IMPORT(_munmap) { coi_page_free(A(0), A(1)); RET(0); }
IMPORT(_madvise) { RET(0); }
IMPORT(_msync) { RET(0); }
IMPORT(_mprotect) { RET(0); }
IMPORT(_sbrk)
{
    // tcmalloc probes sbrk; refusing makes it fall back to mmap.
    coi_set_errno(ENOMEM);
    RET(0xFFFFFFFFu);
}

// ---------------------------------------------------------------------------------------------
// dyld

IMPORT(__dyld_image_count) { RET(1); }
IMPORT(__dyld_get_image_header) { RET(A(0) == 0 ? 0x1000 : 0); }
IMPORT(__dyld_get_image_vmaddr_slide) { RET(0); }
IMPORT(__dyld_get_image_name)
{
    static uint32_t name;
    if (!name) name = coi_strdup_guest("/Applications/Castle of Illusion.app/Contents/MacOS/Castle of Illusion");
    RET(A(0) == 0 ? name : 0);
}
IMPORT(__NSGetExecutablePath)
{
    const char *path = "/Applications/Castle of Illusion.app/Contents/MacOS/Castle of Illusion";
    uint32_t size = coi_r32(A(1));
    if (strlen(path) + 1 > size) { coi_w32(A(1), (uint32_t)strlen(path) + 1); RET(-1); return; }
    strcpy(S(0), path);
    RET(0);
}
IMPORT(_dlopen) { coi_log("dlopen(\"%s\") refused", A(0) ? S(0) : "(null)"); RET(0); }
IMPORT(_dlsym) { coi_log("dlsym(\"%s\") refused", S(1)); RET(0); }
IMPORT(_dlclose) { RET(0); }
IMPORT(_dlerror) { RET(0); }

// ---------------------------------------------------------------------------------------------
// sysctl: answers for the few names games ask about (CPU count, memory size, OS version).

static int answer_sysctl(const char *name, uint32_t oldp, uint32_t oldlenp)
{
    uint32_t value32 = 0;
    uint64_t value64 = 0;
    const char *text = NULL;
    int is64 = 0;
    if (!strcmp(name, "hw.ncpu") || !strcmp(name, "hw.activecpu") || !strcmp(name, "hw.logicalcpu") || !strcmp(name, "hw.physicalcpu")) {
        value32 = 4;
    } else if (!strcmp(name, "hw.memsize")) {
        value64 = 4ull << 30; is64 = 1;
    } else if (!strcmp(name, "hw.physmem") || !strcmp(name, "hw.usermem")) {
        value32 = 0x7FFFFFFF;
    } else if (!strcmp(name, "hw.cpufrequency") || !strcmp(name, "hw.cpufrequency_max")) {
        value64 = 2400000000ull; is64 = 1;
    } else if (!strcmp(name, "hw.machine")) {
        text = "i386";
    } else if (!strcmp(name, "hw.model")) {
        text = "MacBookPro11,1";
    } else if (!strcmp(name, "kern.osrelease")) {
        text = "13.4.0";
    } else if (!strcmp(name, "kern.osversion")) {
        text = "13E28";
    } else if (!strcmp(name, "machdep.cpu.brand_string")) {
        text = "Intel(R) Core(TM) i5 CPU @ 2.40GHz";
    } else {
        coi_log("sysctl(%s) unknown", name);
        return -1;
    }
    uint32_t capacity = oldlenp ? coi_r32(oldlenp) : 0;
    if (text) {
        uint32_t n = (uint32_t)strlen(text) + 1;
        if (oldp && capacity >= n) strcpy(coi_str(oldp), text);
        if (oldlenp) coi_w32(oldlenp, n);
    } else if (is64) {
        if (oldp && capacity >= 8) coi_w64(oldp, value64);
        else if (oldp && capacity >= 4) coi_w32(oldp, (uint32_t)value64);
        if (oldlenp) coi_w32(oldlenp, capacity >= 8 || !oldp ? 8 : 4);
    } else {
        if (oldp && capacity >= 4) coi_w32(oldp, value32);
        if (oldlenp) coi_w32(oldlenp, 4);
    }
    return 0;
}

IMPORT(_sysctlbyname) { RET(answer_sysctl(S(0), A(1), A(2))); }
IMPORT(_sysctl)
{
    // MIB form: translate the common pairs to names.
    uint32_t mib = A(0), count = A(1);
    int32_t a = count > 0 ? (int32_t)coi_r32(mib) : -1, b = count > 1 ? (int32_t)coi_r32(mib + 4) : -1;
    const char *name = NULL;
    if (a == CTL_HW && b == HW_NCPU) name = "hw.ncpu";
    else if (a == CTL_HW && b == HW_MEMSIZE) name = "hw.memsize";
    else if (a == CTL_HW && b == HW_PHYSMEM) name = "hw.physmem";
    else if (a == CTL_HW && b == HW_MACHINE) name = "hw.machine";
    else if (a == CTL_HW && b == HW_MODEL) name = "hw.model";
    else if (a == CTL_KERN && b == KERN_OSRELEASE) name = "kern.osrelease";
    else if (a == CTL_KERN && b == KERN_OSVERSION) name = "kern.osversion";
    if (!name) { coi_log("sysctl mib {%d, %d} unknown", a, b); RET(-1); return; }
    RET(answer_sysctl(name, A(2), A(3)));
}

// ---------------------------------------------------------------------------------------------
// Section lookup in the guest's own Mach-O header (mapped at 0x1000, the start of __TEXT).

static uint32_t find_section(uint32_t header, const char *segment, const char *section, uint32_t *size)
{
    if (coi_r32(header) != 0xFEEDFACEu) return 0;
    uint32_t count = coi_r32(header + 16), command = header + 28;
    for (uint32_t k = 0; k < count; k++) {
        uint32_t type = coi_r32(command), length = coi_r32(command + 4);
        if (type == 1 /* LC_SEGMENT */ && !strncmp(coi_str(command + 8), segment, 16)) {
            uint32_t sections = coi_r32(command + 48);
            for (uint32_t s = 0; s < sections; s++) {
                uint32_t entry = command + 56 + 68 * s;
                if (!strncmp(coi_str(entry), section, 16)) {
                    *size = coi_r32(entry + 36);
                    return coi_r32(entry + 32);
                }
            }
        }
        command += length;
    }
    return 0;
}

IMPORT(_getsectdatafromheader)
{
    uint32_t size = 0;
    uint32_t address = find_section(A(0) ? A(0) : 0x1000, S(1), S(2), &size);
    if (A(3)) coi_w32(A(3), size);
    RET(address);
}
IMPORT(_getsectdatafromheader_64) { if (A(3)) coi_w32(A(3), 0); RET(0); }
IMPORT(_getsectdata)
{
    uint32_t size = 0;
    uint32_t address = find_section(0x1000, S(0), S(1), &size);
    if (A(2)) coi_w32(A(2), size);
    RET(address);
}

// ---------------------------------------------------------------------------------------------
// Carbon File Manager: Feral's start-up asks for well-known folders; the port has no FSRefs, so
// the answer is "not found" (fnfErr), which Carbon code is written to handle.

IMPORT(_FSFindFolder)
{
    coi_log("FSFindFolder(domain %d, type '%c%c%c%c') -> fnfErr", (int16_t)A(0),
            (char)(A(1) >> 24), (char)(A(1) >> 16), (char)(A(1) >> 8), (char)A(1));
    memset(coi_ptr(A(3)), 0, 80);
    RET(-43);
}

// ---------------------------------------------------------------------------------------------
// OpenAL (Feral's COpenAL wrapper probes it at start-up): no device and no extensions. The game's
// audio goes through FMOD, whose output the port replaces separately.

IMPORT(_alcIsExtensionPresent) { RET(0); }
IMPORT(_alIsExtensionPresent) { RET(0); }
IMPORT(_alcOpenDevice) { RET(0); }
IMPORT(_alcGetString) { RET(0); }
IMPORT(_alGetString) { RET(0); }
IMPORT(_alGetError) { RET(0); }
IMPORT(_alcGetError) { RET(0); }
IMPORT(_alcGetProcAddress) { RET(0); }
IMPORT(_alGetProcAddress) { RET(0); }
IMPORT(_alGetEnumValue) { RET(0); }
IMPORT(_alcGetEnumValue) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Thread-local variables: the binary's __thread_vars descriptors {thunk, key, offset} are called
// with the descriptor in eax and return the variable's address in eax (all other registers kept).
// Each guest thread gets one zeroed block (the binary has 4 bytes of __thread_bss).

static _Thread_local uint32_t tlv_block;
IMPORT(__tlv_bootstrap)
{
    if (!tlv_block) tlv_block = coi_calloc(1, 256);
    uint32_t descriptor = cpu->eax;
    cpu->eax = tlv_block + coi_r32(descriptor + 8);
    cpu->esp += 4;
}
