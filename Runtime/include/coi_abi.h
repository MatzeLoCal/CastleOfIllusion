// coi_abi.h — what native replacements of imports and game functions need.
//
// A native function has the generated signature `void name(coi_cpu *cpu)`. On entry the guest stack
// holds the return address at cpu->esp and the cdecl arguments above it. The function returns by
// setting eax (edx, st(0)) and popping the return address; the caller removes the arguments.

#ifndef COI_ABI_H
#define COI_ABI_H

#include "coi_cpu.h"
#include <stdarg.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------------------------
// Arguments and results

static inline uint32_t coi_arg(const coi_cpu *cpu, uint32_t n) { return coi_r32(cpu->esp + 4 + 4 * n); }
static inline uint64_t coi_arg64(const coi_cpu *cpu, uint32_t n) { return coi_r64(cpu->esp + 4 + 4 * n); }
static inline float coi_argf(const coi_cpu *cpu, uint32_t n) { return coi_rf32(cpu->esp + 4 + 4 * n); }
static inline double coi_argd(const coi_cpu *cpu, uint32_t n) { return coi_rf64(cpu->esp + 4 + 4 * n); }

static inline void coi_return(coi_cpu *cpu, uint32_t value) { cpu->eax = value; cpu->esp += 4; }
static inline void coi_return64(coi_cpu *cpu, uint64_t value)
{
    cpu->eax = (uint32_t)value;
    cpu->edx = (uint32_t)(value >> 32);
    cpu->esp += 4;
}
/// float and double results are returned in st(0) on i386 Darwin.
static inline void coi_return_double(coi_cpu *cpu, double value) { coi_fpush(cpu, value); cpu->esp += 4; }
static inline void coi_return_void(coi_cpu *cpu) { cpu->esp += 4; }

// ---------------------------------------------------------------------------------------------
// Guest and host pointers

static inline void *coi_ptr(uint32_t address) { return address ? (void *)(coi_guest_base + address) : NULL; }
static inline char *coi_str(uint32_t address) { return address ? (char *)(coi_guest_base + address) : NULL; }
static inline uint32_t coi_gaddr(const void *host)
{
    return host ? (uint32_t)((const uint8_t *)host - coi_guest_base) : 0;
}

// ---------------------------------------------------------------------------------------------
// Guest heap (coi_heap.c). Everything is inside the guest arena and zero when handed out by the
// page allocator. malloc blocks are 16-byte aligned, like Darwin's.

void coi_heap_init(void);
uint32_t coi_page_alloc(uint32_t bytes, uint32_t alignment);
void coi_page_free(uint32_t address, uint32_t bytes);
uint32_t coi_malloc(uint32_t size);
uint32_t coi_calloc(uint32_t count, uint32_t size);
uint32_t coi_realloc(uint32_t address, uint32_t size);
uint32_t coi_memalign(uint32_t alignment, uint32_t size);
void coi_free(uint32_t address);
uint32_t coi_malloc_size(uint32_t address);
/// A guest copy of a host string (malloc'd in the guest heap).
uint32_t coi_strdup_guest(const char *host);

// ---------------------------------------------------------------------------------------------
// Calling guest code from native code and threads

/// Calls guest `function` with cdecl arguments on the current guest stack (16-byte aligned, as the
/// i386 Darwin ABI requires) and returns eax. The stack pointer is restored afterwards.
uint32_t coi_invoke(coi_cpu *cpu, uint32_t function, uint32_t argc, const uint32_t *argv);

/// Gives a native function a guest address (for vtables and callbacks). `user` is available to
/// the function through coi_native_user() while it runs.
uint32_t coi_register_native(coi_fn fn, const char *name, uint32_t user);
uint32_t coi_native_user(void);
const char *coi_native_name(void);

/// The guest CPU of the calling host thread (set when a guest thread starts).
coi_cpu *coi_current_cpu(void);
void coi_set_current_cpu(coi_cpu *cpu);
/// A fresh CPU state with its own guest stack of `stack_bytes` (malloc'd on the host).
coi_cpu *coi_new_cpu(uint32_t stack_bytes);
/// Registers the calling host thread as a guest thread (pthread_self handle); returns the handle.
uint32_t coi_register_current_thread(coi_cpu *cpu, const char *name);

// ---------------------------------------------------------------------------------------------
// Configuration from the Swift side

/// Directory the game's relative paths resolve against (the original bundle's Resources), and the
/// writable directory for everything the game creates.
void coi_set_paths(const char *resources, const char *writable);
/// Guest addresses of data imports native code needs to recognise.
void coi_set_data_imports(uint32_t stdin_variable, uint32_t stdout_variable, uint32_t stderr_variable,
                          uint32_t empty_string_rep, uint32_t class_type_info_vtable,
                          uint32_t si_class_type_info_vtable, uint32_t vmi_class_type_info_vtable);
/// Address of the data object standing in for __CFConstantStringClassReference.
void coi_set_cf_constant_class(uint32_t address);
/// A new guest CFStringRef (+1) wrapping a host string.
uint32_t coi_cf_string(const char *utf8);
/// The original bundle's Resources directory.
const char *coi_resources_dir(void);
/// Maps a guest path to a host path: backslashes become slashes, relative paths resolve against the
/// Resources directory, and paths being created resolve against the writable directory.
void coi_host_path(const char *guest, char *host, size_t size, int for_writing);

// ---------------------------------------------------------------------------------------------
// Diagnostics

void coi_log(const char *format, ...) __attribute__((format(printf, 1, 2)));
/// The same for callers that cannot pass C varargs (Swift).
void coi_log_text(const char *text);
/// Prints the message and the guest call stack, then aborts.
void coi_fatal(coi_cpu *cpu, const char *format, ...) __attribute__((format(printf, 2, 3), noreturn));
/// Writes the guest call stack (ebp chain) of `cpu` to stderr. `at` is the current guest address
/// if known (0 otherwise).
void coi_print_backtrace(coi_cpu *cpu, uint32_t at);
/// Function name for a guest address (implemented in Swift).
void coi_symbolize(uint32_t address, char *buffer, uint32_t size);
/// The calling thread's guest errno cell, and a setter for it.
uint32_t coi_errno_cell(void);
void coi_set_errno(int value);
/// Formats like printf with the arguments taken from guest memory at `args` (a guest va_list).
int coi_format(char *out, size_t size, const char *format, uint32_t args);
/// Set while the static initializers run: missing imports/natives then return 0 (logged once).
extern int coi_lenient_missing;
/// Fake Steam: the object for interface `kind`, the handler for a method name, the default stub.
void coi_steam_set_interface(uint32_t kind, uint32_t object);
coi_fn coi_steam_handler(const char *method);
void coi_steam_stub(coi_cpu *cpu);
/// Direct3D 9 / D3DX / DirectInput stand-in: the classes, their vtables, handler lookup, the stub.
uint32_t coi_com_class_count(void);
const char *coi_com_class_name(uint32_t kind);
void coi_com_set_vtable(uint32_t kind, uint32_t vptr);
coi_fn coi_com_handler(uint32_t kind, const char *method);
void coi_com_stub(coi_cpu *cpu);
/// Stand-in for Feral's CMacGame application object.
void coi_set_mac_game(uint32_t object);
coi_fn coi_feral_handler(const char *method);
void coi_feral_stub(coi_cpu *cpu);
/// Guest addresses of Feral helpers native code calls: CString(const char*, long),
/// CString::GetUTF8() const, NData::SetData(int, const void*, bool).
void coi_set_feral_helpers(uint32_t cstring_ctor, uint32_t cstring_utf8, uint32_t ndata_set_data);
void coi_set_cstring_destructor(uint32_t cstring_dtor);
/// Reports guest memory faults (SIGSEGV/SIGBUS) with the guest address and call stack.
void coi_install_fault_handler(void);
/// Logs the first call of each import that is only stubbed.
void coi_stub_note(const char *name);

/// Sleeps `ms` milliseconds and wakes on time (real-time policy for the wait; coi_win32.c).
void coi_precise_sleep(uint32_t ms);

// Input (coi_dinput.c): the keyboard table DirectInput reports, by DIK scan code.
void coi_input_set_key(uint32_t dik, int down);
void coi_input_clear_keys(void);
int coi_input_key_down(uint32_t dik);

// Hooked game functions (coirecomp TranslationSet.hooks): calls go to the native hook, which runs
// the translated original through these (generated in coi_gen_tables.c).
void coi_hook_SendTriggerMessage_original(coi_cpu *cpu);
void coi_hook_CameraSet_original(coi_cpu *cpu);
void coi_hook_PlayerUpdate_original(coi_cpu *cpu);
void coi_hook_SkinnedMeshDraw_original(coi_cpu *cpu);

// Display settings (Swift, Runtime/Display/DisplayOptions.swift): what Feral's CMacGame kept.
/// The saved width, height and antialiasing; returns 1 for full screen.
int32_t coi_display_get(int32_t *width, int32_t *height, int32_t *antialias);
void coi_display_save_mode(int32_t width, int32_t height, int32_t antialias);
void coi_display_set_fullscreen(int32_t on);
/// The main display's size in pixels.
void coi_display_native_size(int32_t *width, int32_t *height);

#ifdef __cplusplus
}
#endif

#endif // COI_ABI_H
