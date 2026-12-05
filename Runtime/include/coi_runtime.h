// coi_runtime.h — the layout shared by Swift and the C that the recompiler generates.
//
// The original game is 32-bit. All of its memory (the mapped binary, its heap and its stacks)
// lives in one 4 GiB region of this 64-bit process: guest address A is the host byte
// coi_guest_base + A. Guest accesses go through these inline functions, and on arm64 each compiles
// to a single load or store with the base in a register (`ldr wN, [xBase, wAddr, uxtw]`).

#ifndef COI_RUNTIME_H
#define COI_RUNTIME_H

#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Size of the guest address space: the full 32-bit range.
#define COI_GUEST_SPACE_SIZE (1ull << 32)

/// First guest address of the import thunks. Each import of the original binary gets its own
/// address here, so a call to it can be recognised and routed to a native replacement.
#define COI_IMPORT_THUNK_BASE 0xFFF00000u
#define COI_IMPORT_THUNK_STRIDE 16u

/// The guest arena: heap, mmap'd memory and thread stacks. The image ends below it (0xD69000).
#define COI_ARENA_START 0x01000000u
#define COI_ARENA_END 0xE0000000u

/// Guest addresses of native functions registered at run time (coi_register_native), e.g. the
/// methods of the fake Steam interfaces' vtables.
#define COI_NATIVE_THUNK_BASE 0xFFE00000u

/// Return address pushed when native code calls into guest code (coi_invoke).
#define COI_RETURN_MARKER 0xFFFFFFF0u

/// Base of the guest address space. Set once by the loader before any guest access.
extern uint8_t *coi_guest_base;

static inline uint8_t coi_r8(uint32_t a) { return coi_guest_base[a]; }
static inline uint16_t coi_r16(uint32_t a) { uint16_t v; memcpy(&v, coi_guest_base + a, 2); return v; }
static inline uint32_t coi_r32(uint32_t a) { uint32_t v; memcpy(&v, coi_guest_base + a, 4); return v; }
static inline uint64_t coi_r64(uint32_t a) { uint64_t v; memcpy(&v, coi_guest_base + a, 8); return v; }

static inline void coi_w8(uint32_t a, uint8_t v) { coi_guest_base[a] = v; }
static inline void coi_w16(uint32_t a, uint16_t v) { memcpy(coi_guest_base + a, &v, 2); }
static inline void coi_w32(uint32_t a, uint32_t v) { memcpy(coi_guest_base + a, &v, 4); }
static inline void coi_w64(uint32_t a, uint64_t v) { memcpy(coi_guest_base + a, &v, 8); }

/// The VM protection (VM_PROT_READ = 1, WRITE = 2, EXECUTE = 4) of the host page holding
/// `address`, or -1 when the address is not mapped. Used by the loader self-test.
int coi_query_protection(const void *address);

#ifdef __cplusplus
}
#endif

#endif // COI_RUNTIME_H
