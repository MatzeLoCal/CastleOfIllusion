// coi_dinput.c — DirectInput 8 for the game: the keyboard.
//
// The game polls the keyboard on its input thread (oz::Win32Input::CaptureInputFrame) with
// IDirectInputDevice8::GetDeviceState: 256 bytes indexed by DIK scan code, 0x80 = down. The app
// (GameView, Swift) writes that table from macOS key events through coi_input_set_key; scripted
// presses for headless runs use the same call. The mouse device answers "no movement". Game pads
// do not come through here but through XInputGetState (Swift, GameInput.swift).
//
// Every object is a guest wrapper {vptr, host index, kind, tag, device type} whose vtable
// GuestRuntime built from Feral's ImpDirectInput classes, each slot bound by method name to a
// handler here or to `coi_com_stub` (S_OK, noted once).

#include "include/coi_abi.h"

#include <os/lock.h>
#include <stdlib.h>

#define A(n) coi_arg(cpu, n)
#define RET(v) coi_return(cpu, (uint32_t)(v))
#define NATIVE(name) void n_##name(coi_cpu *cpu)

#define DI_OK 0u

enum { K_DINPUT, K_DINPUTDEVICE, K_COUNT };

static const char *class_names[K_COUNT] = { "ImpDirectInput8A", "ImpDirectInputDevice8A" };
static uint32_t vtables[K_COUNT];

uint32_t coi_com_class_count(void) { return K_COUNT; }
const char *coi_com_class_name(uint32_t kind) { return kind < K_COUNT ? class_names[kind] : NULL; }
void coi_com_set_vtable(uint32_t kind, uint32_t vptr) { if (kind < K_COUNT) vtables[kind] = vptr; }

#define OBJECT_TAG 0xD1E80B1Eu

// The keyboard as DirectInput reports it. Written by the main thread, read by the input thread:
// single bytes, so a torn read cannot happen.
static volatile uint8_t keyboard[256];

void coi_input_set_key(uint32_t dik, int down) { if (dik < 256) keyboard[dik] = down ? 0x80 : 0; }
void coi_input_clear_keys(void) { for (int k = 0; k < 256; k++) keyboard[k] = 0; }
int coi_input_key_down(uint32_t dik) { return dik < 256 && keyboard[dik] != 0; }

enum { DEVICE_OTHER, DEVICE_KEYBOARD, DEVICE_MOUSE };
static os_unfair_lock object_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t object_count = 1;

static uint32_t create(uint32_t kind)
{
    os_unfair_lock_lock(&object_lock);
    uint32_t index = object_count++;
    os_unfair_lock_unlock(&object_lock);
    uint32_t guest = coi_calloc(1, 20);
    coi_w32(guest, vtables[kind]);
    coi_w32(guest + 4, index);
    coi_w32(guest + 8, kind);
    coi_w32(guest + 12, OBJECT_TAG);
    if (!vtables[kind]) coi_log("DirectInput: class %s has no vtable", class_names[kind]);
    return guest;
}

NATIVE(_DirectInput8Create) { coi_w32(A(3), create(K_DINPUT)); RET(DI_OK); }

static void returns_void(coi_cpu *cpu) { coi_return_void(cpu); }
static void refcount_one(coi_cpu *cpu) { RET(1); }
static void query_self(coi_cpu *cpu) { if (A(2)) coi_w32(A(2), A(0)); RET(DI_OK); }
/// CreateDevice(this, REFGUID, device**, outer): GUID_SysKeyboard is {6F1D2B61-…}, GUID_SysMouse {6F1D2B60-…}.
static void di_create_device(coi_cpu *cpu)
{
    uint32_t device = create(K_DINPUTDEVICE);
    uint32_t first = A(1) ? coi_r32(A(1)) : 0;
    uint32_t type = first == 0x6F1D2B61u ? DEVICE_KEYBOARD : first == 0x6F1D2B60u ? DEVICE_MOUSE : DEVICE_OTHER;
    coi_w32(device + 16, type);
    coi_log("DirectInput: CreateDevice(%s)", type == DEVICE_KEYBOARD ? "keyboard" : type == DEVICE_MOUSE ? "mouse" : "other");
    coi_w32(A(2), device);
    RET(DI_OK);
}
/// GetDeviceState(this, size, data)
static void di_device_state(coi_cpu *cpu)
{
    uint32_t size = A(1), data = A(2);
    if (!data) { RET(DI_OK); return; }
    memset(coi_ptr(data), 0, size);
    if (coi_r32(A(0) + 16) == DEVICE_KEYBOARD) {
        uint8_t *out = coi_ptr(data);
        for (uint32_t k = 0; k < size && k < 256; k++) out[k] = keyboard[k];
    }
    RET(DI_OK);
}
static void di_device_data(coi_cpu *cpu) { if (A(3)) coi_w32(A(3), 0); RET(DI_OK); }

typedef struct { int kind; const char *method; coi_fn fn; } binding;
#define ANY -1
static const binding bindings[] = {
    { ANY, "AddRef", refcount_one }, { ANY, "Release", refcount_one }, { ANY, "QueryInterface", query_self },
    { K_DINPUT, "CreateDevice", di_create_device },
    { K_DINPUTDEVICE, "GetDeviceState", di_device_state }, { K_DINPUTDEVICE, "GetDeviceData", di_device_data },
};

/// "IndirectX::ImpDirectInputDevice8A::Acquire()" → "Acquire"
static void short_name(const char *full, char *out, size_t size)
{
    const char *paren = strchr(full, '(');
    const char *end = paren ? paren : full + strlen(full);
    const char *start = full;
    for (const char *p = full; p < end; p++) if (p[0] == ':' && p[1] == ':') start = p + 2;
    size_t n = (size_t)(end - start);
    if (n >= size) n = size - 1;
    memcpy(out, start, n);
    out[n] = 0;
}

coi_fn coi_com_handler(uint32_t kind, const char *method)
{
    char name[128];
    short_name(method, name, sizeof name);
    if (name[0] == '~') return returns_void;
    for (size_t k = 0; k < sizeof bindings / sizeof bindings[0]; k++) {
        if ((bindings[k].kind == ANY || bindings[k].kind == (int)kind) && !strcmp(bindings[k].method, name)) return bindings[k].fn;
    }
    return NULL;
}

void coi_com_stub(coi_cpu *cpu)
{
    coi_stub_note(coi_native_name());
    cpu->eax = DI_OK;
    cpu->esp += 4;
}
