// coi_win32.c — the Win32 API the game calls, implemented natively.
//
// The PC game talks to Windows; on the Mac, Feral emulated that API on top of Cocoa and
// CoreFoundation ("MacDoze"). The port replaces it at the Win32 level instead, so none of Feral's
// platform layer has to run. Feral compiled these functions as cdecl, so they only pop the return
// address. Structure layouts are the 32-bit Windows ones.

#include "include/coi_abi.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <sched.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define NATIVE(name) void n_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

#define INVALID_HANDLE 0xFFFFFFFFu
#define WAIT_OBJECT_0 0u
#define WAIT_TIMEOUT 0x102u
#define WAIT_FAILED 0xFFFFFFFFu
#define INFINITE_WAIT 0xFFFFFFFFu
#define ERROR_FILE_NOT_FOUND 2u
#define ERROR_MORE_DATA 234u
#define ERROR_DEVICE_NOT_CONNECTED 1167u

static _Thread_local uint32_t last_error;
NATIVE(_SetLastError) { last_error = A(0); coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// Handles

typedef enum { H_FREE = 0, H_EVENT, H_THREAD, H_FILE, H_REGKEY } handle_type;

typedef struct handle_entry {
    handle_type type;
    pthread_mutex_t lock;
    pthread_cond_t changed;
    int signaled, manual_reset;          // event; thread: signaled = finished
    pthread_t thread;
    coi_cpu *cpu;
    uint32_t start, parameter, exit_code;
    int started;
    int fd;                               // file
    char *path;                           // registry key
} handle_entry;

#define MAX_HANDLES 4096
static handle_entry handles[MAX_HANDLES];
static os_unfair_lock handle_lock = OS_UNFAIR_LOCK_INIT;

static uint32_t handle_value(uint32_t index) { return 0x100 + 4 * index; }
static handle_entry *handle_of(uint32_t value)
{
    if (value < 0x100 || (value - 0x100) % 4) return NULL;
    uint32_t index = (value - 0x100) / 4;
    if (index >= MAX_HANDLES || handles[index].type == H_FREE) return NULL;
    return &handles[index];
}

static uint32_t new_handle(handle_type type)
{
    os_unfair_lock_lock(&handle_lock);
    for (uint32_t k = 1; k < MAX_HANDLES; k++) {
        if (handles[k].type == H_FREE) {
            memset(&handles[k], 0, sizeof handles[k]);
            handles[k].type = type;
            pthread_mutex_init(&handles[k].lock, NULL);
            pthread_cond_init(&handles[k].changed, NULL);
            os_unfair_lock_unlock(&handle_lock);
            return k;
        }
    }
    os_unfair_lock_unlock(&handle_lock);
    coi_fatal(NULL, "out of Win32 handles");
}

// ---------------------------------------------------------------------------------------------
// Critical sections: a host recursive mutex index at offset 0, a tag at offset 4.

#define CS_TAG 0x53435343u
static pthread_mutex_t *sections[16384];
static uint32_t section_count = 1;

static pthread_mutex_t *section(uint32_t cs)
{
    if (coi_r32(cs + 4) != CS_TAG) {
        // Used without InitializeCriticalSection (zeroed memory): create it now.
        pthread_mutex_t *m = malloc(sizeof *m);
        pthread_mutexattr_t attr;
        pthread_mutexattr_init(&attr);
        pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(m, &attr);
        pthread_mutexattr_destroy(&attr);
        os_unfair_lock_lock(&handle_lock);
        if (coi_r32(cs + 4) == CS_TAG) {
            os_unfair_lock_unlock(&handle_lock);
            pthread_mutex_destroy(m);
            free(m);
        } else {
            uint32_t index = section_count++;
            if (index >= 16384) coi_fatal(NULL, "too many critical sections");
            sections[index] = m;
            coi_w32(cs, index);
            coi_w32(cs + 4, CS_TAG);
            os_unfair_lock_unlock(&handle_lock);
        }
    }
    return sections[coi_r32(cs)];
}

NATIVE(_InitializeCriticalSection) { coi_w32(A(0) + 4, 0); section(A(0)); coi_return_void(cpu); }
NATIVE(_EnterCriticalSection) { pthread_mutex_lock(section(A(0))); coi_return_void(cpu); }
NATIVE(_LeaveCriticalSection) { pthread_mutex_unlock(section(A(0))); coi_return_void(cpu); }
NATIVE(_DeleteCriticalSection) { coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// Events and waiting

static void create_event(coi_cpu *cpu)
{
    uint32_t index = new_handle(H_EVENT);
    handles[index].manual_reset = A(1) != 0;
    handles[index].signaled = A(2) != 0;
    RET(handle_value(index));
}
NATIVE(_CreateEventA) { create_event(cpu); }
NATIVE(_CreateEventW) { create_event(cpu); }

static int set_event(uint32_t value, int state)
{
    handle_entry *h = handle_of(value);
    if (!h || h->type != H_EVENT) return 0;
    pthread_mutex_lock(&h->lock);
    h->signaled = state;
    if (state) pthread_cond_broadcast(&h->changed);
    pthread_mutex_unlock(&h->lock);
    return 1;
}
NATIVE(_SetEvent) { RET(set_event(A(0), 1)); }
NATIVE(_ResetEvent) { RET(set_event(A(0), 0)); }

static uint32_t wait_for(uint32_t value, uint32_t milliseconds)
{
    handle_entry *h = handle_of(value);
    if (!h || (h->type != H_EVENT && h->type != H_THREAD)) return WAIT_FAILED;
    struct timespec deadline;
    if (milliseconds != INFINITE_WAIT) {
        clock_gettime(CLOCK_REALTIME, &deadline);
        deadline.tv_sec += milliseconds / 1000;
        deadline.tv_nsec += (long)(milliseconds % 1000) * 1000000L;
        if (deadline.tv_nsec >= 1000000000L) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000L; }
    }
    pthread_mutex_lock(&h->lock);
    while (!h->signaled) {
        if (milliseconds == 0) break;
        if (milliseconds == INFINITE_WAIT) pthread_cond_wait(&h->changed, &h->lock);
        else if (pthread_cond_timedwait(&h->changed, &h->lock, &deadline) == ETIMEDOUT) break;
    }
    int got = h->signaled;
    if (got && h->type == H_EVENT && !h->manual_reset) h->signaled = 0;
    pthread_mutex_unlock(&h->lock);
    return got ? WAIT_OBJECT_0 : WAIT_TIMEOUT;
}

NATIVE(_WaitForSingleObject) { RET(wait_for(A(0), A(1))); }

NATIVE(_CloseHandle)
{
    handle_entry *h = handle_of(A(0));
    if (!h) { RET(0); return; }
    if (h->type == H_FILE) close(h->fd);
    if (h->type == H_THREAD && !h->signaled) { RET(1); return; } // the thread still runs; keep its entry
    free(h->path);
    h->type = H_FREE;
    RET(1);
}

// ---------------------------------------------------------------------------------------------
// Threads

static void *win32_thread_main(void *context)
{
    handle_entry *h = context;
    coi_set_current_cpu(h->cpu);
    coi_register_current_thread(h->cpu, "Win32 thread");
    uint32_t parameter = h->parameter;
    uint32_t code = coi_invoke(h->cpu, h->start, 1, &parameter);
    pthread_mutex_lock(&h->lock);
    h->exit_code = code;
    h->signaled = 1;
    pthread_cond_broadcast(&h->changed);
    pthread_mutex_unlock(&h->lock);
    return NULL;
}

static void start_thread(handle_entry *h)
{
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 256u << 20);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0); // the input thread polls every 4 ms
    h->started = 1;
    pthread_create(&h->thread, &attr, win32_thread_main, h);
    pthread_attr_destroy(&attr);
}

NATIVE(_CreateThread)
{
    uint32_t stack = A(1) ? A(1) : (1u << 20);
    if (stack < (1u << 20)) stack = 1u << 20;
    uint32_t index = new_handle(H_THREAD);
    handle_entry *h = &handles[index];
    h->cpu = coi_new_cpu(stack);
    h->start = A(2);
    h->parameter = A(3);
    if (A(5)) coi_w32(A(5), 0x1000 + index);
    coi_log("CreateThread: start 0x%08X, parameter 0x%08X%s", h->start, h->parameter, (A(4) & 4) ? " (suspended)" : "");
    if (!(A(4) & 4)) start_thread(h); // CREATE_SUSPENDED
    RET(handle_value(index));
}
NATIVE(_ResumeThread)
{
    handle_entry *h = handle_of(A(0));
    if (h && h->type == H_THREAD && !h->started) { start_thread(h); RET(1); return; }
    RET(0);
}
static _Thread_local uint32_t thread_id;
static uint32_t next_thread_id = 0x2000;
NATIVE(_GetCurrentThreadId)
{
    if (!thread_id) thread_id = __atomic_add_fetch(&next_thread_id, 1, __ATOMIC_RELAXED);
    RET(thread_id);
}
NATIVE(_SetThreadPriority) { RET(1); }
NATIVE(_SetThreadIdealProcessor) { RET(0); }
NATIVE(_SetThreadExecutionState) { RET(0x80000000u); }
static uint64_t nanoseconds(void);

/// Sleeps `ms` milliseconds and wakes on time. Measured on this macOS: an ordinary timed wait
/// (usleep, nanosleep, mach_wait_until, at any QoS) wakes 2.5–2.9 ms late, which made the game's
/// 17 ms frame limiter run at 52 fps. A thread under the time-constraint (real-time) policy wakes
/// within 0.03 ms, so the thread takes that policy for the wait only (a 4 µs switch each way) and
/// runs the game at its normal priority.
void coi_precise_sleep(uint32_t ms)
{
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    if (ms == 0) { sched_yield(); return; }
    uint64_t start = mach_absolute_time();
    uint64_t ticks = (uint64_t)ms * 1000000ull * timebase.denom / timebase.numer;
    mach_port_t thread = pthread_mach_thread_np(pthread_self());
    int realtime = 0;
    if (ms <= 50) {
        thread_time_constraint_policy_data_t policy = {
            (uint32_t)ticks, (uint32_t)(1000000ull * timebase.denom / timebase.numer), (uint32_t)ticks, 1 };
        realtime = thread_policy_set(thread, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy,
                                     THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
    }
    mach_wait_until(start + ticks);
    if (realtime) {
        thread_standard_policy_data_t standard = { 0 };
        thread_policy_set(thread, THREAD_STANDARD_POLICY, (thread_policy_t)&standard, THREAD_STANDARD_POLICY_COUNT);
    }
}

/// MacDoze::Sleep(milliseconds): the game's frame limiter, woken on time (coi_precise_sleep).
NATIVE(__ZN7MacDoze5SleepEm)
{
    coi_precise_sleep(A(0));
    coi_return_void(cpu);
}
NATIVE(__ZN7MacDoze16GetCurrentThreadEv) { RET(0xFFFFFFFEu); }
NATIVE(__ZN7MacDoze17GetCurrentProcessEv) { RET(0xFFFFFFFFu); }

// ---------------------------------------------------------------------------------------------
// Time and system information

static uint64_t nanoseconds(void)
{
    static mach_timebase_info_data_t info;
    if (!info.denom) mach_timebase_info(&info);
    return mach_absolute_time() * info.numer / info.denom;
}

NATIVE(_QueryPerformanceFrequency) { coi_w64(A(0), 1000000000ull); RET(1); }
NATIVE(_QueryPerformanceCounter) { coi_w64(A(0), nanoseconds()); RET(1); }
NATIVE(_GetTickCount) { RET((uint32_t)(nanoseconds() / 1000000ull)); }
NATIVE(_GetLocalTime)
{
    time_t now = time(NULL);
    struct tm t;
    localtime_r(&now, &t);
    uint16_t fields[8] = { (uint16_t)(t.tm_year + 1900), (uint16_t)(t.tm_mon + 1), (uint16_t)t.tm_wday, (uint16_t)t.tm_mday,
                           (uint16_t)t.tm_hour, (uint16_t)t.tm_min, (uint16_t)t.tm_sec, 0 };
    for (int k = 0; k < 8; k++) coi_w16(A(0) + 2 * (uint32_t)k, fields[k]);
    coi_return_void(cpu);
}
NATIVE(_GetSystemInfo)
{
    uint32_t p = A(0);
    memset(coi_ptr(p), 0, 36);
    coi_w16(p + 0, 0);           // PROCESSOR_ARCHITECTURE_INTEL
    coi_w32(p + 4, 4096);        // page size
    coi_w32(p + 8, 0x00010000);  // minimum application address
    coi_w32(p + 12, 0x7FFEFFFF); // maximum application address
    coi_w32(p + 16, 0xF);        // active processor mask
    coi_w32(p + 20, 4);          // number of processors
    coi_w32(p + 24, 586);        // PROCESSOR_INTEL_PENTIUM
    coi_w32(p + 28, 65536);      // allocation granularity
    coi_w16(p + 32, 6);
    coi_w16(p + 34, 0x0F06);
    coi_return_void(cpu);
}
NATIVE(_GetCommandLineA)
{
    static uint32_t line;
    if (!line) line = coi_strdup_guest("");
    RET(line);
}
NATIVE(_GetUserDefaultLangID) { RET(0x0409); }
NATIVE(_GetModuleHandleA) { RET(0x00400000); }
NATIVE(_LoadLibraryA) { coi_log("LoadLibraryA(\"%s\") refused", S(0)); RET(0); }
NATIVE(_SymGetOptions) { RET(0); }
NATIVE(_SymSetOptions) { RET(0); }
NATIVE(_SymInitialize) { RET(1); }
NATIVE(_MessageBoxW) { coi_log("MessageBoxW shown (answered OK)"); RET(1); }
NATIVE(_RunningOnValgrind) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Window and messages: one window that never receives messages yet.

#define WINDOW 0x00010010u
static uint32_t window_procedure;
static int32_t window_width = 1280, window_height = 720;

NATIVE(_RegisterClassExA) { window_procedure = coi_r32(A(0) + 8); RET(0xC001); }
NATIVE(_CreateWindowExA)
{
    int32_t w = (int32_t)A(6), h = (int32_t)A(7);
    if (w > 0 && w < 16384) window_width = w;
    if (h > 0 && h < 16384) window_height = h;
    coi_log("CreateWindowExA(\"%s\", %dx%d)", A(2) ? S(2) : "", window_width, window_height);
    RET(WINDOW);
}
NATIVE(_DestroyWindow) { RET(1); }
NATIVE(_UpdateWindow) { RET(1); }
NATIVE(__ZN7MacDoze10ShowWindowEPNS_6HWND__Ei) { RET(1); }
NATIVE(__ZN7MacDoze15IsWindowVisibleEPNS_6HWND__E) { RET(1); }
NATIVE(_IsWindow) { RET(A(0) == WINDOW); }
NATIVE(_IsIconic) { RET(0); }
NATIVE(_GetDesktopWindow) { RET(0x00010001u); }
NATIVE(_GetActiveWindow) { RET(WINDOW); }
NATIVE(_GetFocus) { RET(WINDOW); }
NATIVE(_SetFocus) { RET(WINDOW); }
NATIVE(_SetActiveWindow) { RET(WINDOW); }
static void write_rect(uint32_t p, int32_t l, int32_t t, int32_t r, int32_t b)
{
    coi_w32(p, (uint32_t)l); coi_w32(p + 4, (uint32_t)t); coi_w32(p + 8, (uint32_t)r); coi_w32(p + 12, (uint32_t)b);
}
NATIVE(_GetClientRect) { write_rect(A(1), 0, 0, window_width, window_height); RET(1); }
NATIVE(_GetWindowRect) { write_rect(A(1), 0, 0, window_width, window_height); RET(1); }
NATIVE(_SetWindowPos)
{
    if ((int32_t)A(4) > 0) window_width = (int32_t)A(4);
    if ((int32_t)A(5) > 0) window_height = (int32_t)A(5);
    RET(1);
}
NATIVE(_ClientToScreen) { RET(1); }
NATIVE(_GetCursorPos) { coi_w32(A(0), 0); coi_w32(A(0) + 4, 0); RET(1); }
NATIVE(_SetCursorPos) { RET(1); }
NATIVE(__ZN7MacDoze10ShowCursorEi) { RET(A(0) ? 1 : 0); }
NATIVE(__ZN7MacDoze9SetCursorEPNS_9HCURSOR__E) { RET(0); }
NATIVE(_LoadIconA) { RET(0x00020001u); }
NATIVE(_xGetSystemMetrics)
{
    int32_t width = 1920, height = 1080;
    coi_display_native_size(&width, &height);
    switch (A(0)) {
    case 0: RET(width); break;   // SM_CXSCREEN: the main display in pixels
    case 1: RET(height); break;  // SM_CYSCREEN
    default: RET(0); break;      // borders and captions: the game sizes its window by the client area
    }
}
NATIVE(_PeekMessageA) { RET(0); }
NATIVE(_GetMessageA) { coi_log("GetMessageA: no message queue yet, answering WM_QUIT"); memset(coi_ptr(A(0)), 0, 28); coi_w32(A(0) + 4, 0x12); RET(0); }
NATIVE(_TranslateMessage) { RET(0); }
NATIVE(_DispatchMessageA) { RET(0); }
NATIVE(_DefWindowProcA) { RET(0); }
NATIVE(_PostMessageA) { RET(1); }
NATIVE(_SendMessageA) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Input: the keyboard table (coi_dinput.c) by Windows virtual key; XInput is in Swift (GameInput).

/// The DIK scan codes a virtual key stands for (left and right variants of modifiers).
static int virtual_key_down(uint32_t vk)
{
    static const uint8_t letters[26] = { 0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
                                         0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C };
    static const uint8_t digits[10] = { 0x0B, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A };
    if (vk >= 'A' && vk <= 'Z') return coi_input_key_down(letters[vk - 'A']);
    if (vk >= '0' && vk <= '9') return coi_input_key_down(digits[vk - '0']);
    switch (vk) {
    case 0x08: return coi_input_key_down(0x0E);                                   // VK_BACK
    case 0x09: return coi_input_key_down(0x0F);                                   // VK_TAB
    case 0x0D: return coi_input_key_down(0x1C) || coi_input_key_down(0x9C);       // VK_RETURN
    case 0x10: case 0xA0: case 0xA1: return coi_input_key_down(0x2A) || coi_input_key_down(0x36); // VK_SHIFT
    case 0x11: case 0xA2: case 0xA3: return coi_input_key_down(0x1D) || coi_input_key_down(0x9D); // VK_CONTROL
    case 0x12: case 0xA4: case 0xA5: return coi_input_key_down(0x38) || coi_input_key_down(0xB8); // VK_MENU
    case 0x1B: return coi_input_key_down(0x01);                                   // VK_ESCAPE
    case 0x20: return coi_input_key_down(0x39);                                   // VK_SPACE
    case 0x25: return coi_input_key_down(0xCB);                                   // VK_LEFT
    case 0x26: return coi_input_key_down(0xC8);                                   // VK_UP
    case 0x27: return coi_input_key_down(0xCD);                                   // VK_RIGHT
    case 0x28: return coi_input_key_down(0xD0);                                   // VK_DOWN
    default: return 0;
    }
}
NATIVE(_GetKeyState) { RET(virtual_key_down(A(0)) ? 0xFFFF8000u : 0); }
NATIVE(_IdxXInputInit) { coi_return_void(cpu); }
NATIVE(__ZN18CGamePadController20GetGamePadControllerEv)
{
    static uint32_t object;
    if (!object) object = coi_calloc(1, 4096);
    RET(object);
}
NATIVE(__ZN18CGamePadController20GetDeviceTypeForSlotEm) { RET(0); }
NATIVE(__ZN17CProcessUtilities27BlockWhileApplicationPausedEv) { coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// Files

NATIVE(_CreateFileA)
{
    const char *name = S(0);
    uint32_t access = A(1), disposition = A(4);
    int writing = (access & 0x40000000u) != 0; // GENERIC_WRITE
    int flags = writing ? ((access & 0x80000000u) ? O_RDWR : O_WRONLY) : O_RDONLY;
    switch (disposition) {
    case 1: flags |= O_CREAT | O_EXCL; break;   // CREATE_NEW
    case 2: flags |= O_CREAT | O_TRUNC; break;  // CREATE_ALWAYS
    case 4: flags |= O_CREAT; break;            // OPEN_ALWAYS
    case 5: flags |= O_TRUNC; break;            // TRUNCATE_EXISTING
    default: break;                             // OPEN_EXISTING
    }
    char host[1200];
    coi_host_path(name, host, sizeof host, writing);
    int fd = open(host, flags, 0644);
    coi_log("CreateFileA(\"%s\") -> %s%s", name, host, fd < 0 ? " FAILED" : "");
    if (fd < 0) { last_error = ERROR_FILE_NOT_FOUND; RET(INVALID_HANDLE); return; }
    uint32_t index = new_handle(H_FILE);
    handles[index].fd = fd;
    RET(handle_value(index));
}
NATIVE(_ReadFile)
{
    handle_entry *h = handle_of(A(0));
    if (!h || h->type != H_FILE) { RET(0); return; }
    off_t at = lseek(h->fd, 0, SEEK_CUR);
    ssize_t n = read(h->fd, coi_ptr(A(1)), A(2));
    if (A(3)) coi_w32(A(3), n > 0 ? (uint32_t)n : 0);
    static uint32_t logged;
    if (logged < 12) {
        logged++;
        coi_log("ReadFile(handle 0x%X): %u bytes at offset %lld -> %zd", A(0), A(2), (long long)at, n);
    }
    RET(n >= 0);
}
NATIVE(_WriteFile)
{
    handle_entry *h = handle_of(A(0));
    if (!h || h->type != H_FILE) { RET(0); return; }
    ssize_t n = write(h->fd, coi_ptr(A(1)), A(2));
    if (A(3)) coi_w32(A(3), n > 0 ? (uint32_t)n : 0);
    RET(n >= 0);
}
NATIVE(_SetFilePointer)
{
    handle_entry *h = handle_of(A(0));
    if (!h || h->type != H_FILE) { RET(0xFFFFFFFFu); return; }
    int64_t distance = (int32_t)A(1);
    if (A(2)) distance = (int64_t)(((uint64_t)coi_r32(A(2)) << 32) | A(1));
    off_t position = lseek(h->fd, distance, (int)A(3));
    if (A(2)) coi_w32(A(2), (uint32_t)((uint64_t)position >> 32));
    RET((uint32_t)position);
}
NATIVE(_SetFilePointerEx)
{
    handle_entry *h = handle_of(A(0));
    if (!h || h->type != H_FILE) { RET(0); return; }
    off_t position = lseek(h->fd, (off_t)(int64_t)coi_arg64(cpu, 1), (int)A(4));
    if (A(3)) coi_w64(A(3), (uint64_t)position);
    RET(position >= 0);
}
NATIVE(_FlushFileBuffers)
{
    handle_entry *h = handle_of(A(0));
    if (h && h->type == H_FILE) fsync(h->fd);
    RET(1);
}

// ---------------------------------------------------------------------------------------------
// Registry: values persist in <writable>/registry.txt as "key<TAB>name<TAB>type<TAB>hexdata".

typedef struct reg_value { char *key; uint32_t type; uint8_t *data; uint32_t size; struct reg_value *next; } reg_value;
static reg_value *registry;
static int registry_loaded;
static pthread_mutex_t registry_lock = PTHREAD_MUTEX_INITIALIZER;
static char registry_file[1200];

static void registry_load(void)
{
    if (registry_loaded) return;
    registry_loaded = 1;
    char probe[1200];
    coi_host_path("registry.txt", probe, sizeof probe, 1);
    strlcpy(registry_file, probe, sizeof registry_file);
    FILE *f = fopen(registry_file, "r");
    if (!f) return;
    char line[8192];
    while (fgets(line, sizeof line, f)) {
        // "path<TAB>name<TAB>type<TAB>hex": the value's key is "path<TAB>name", and the name may be
        // empty (a key's default value), so split field by field instead of with strtok.
        line[strcspn(line, "\n")] = 0;
        char *cursor = line;
        char *path = strsep(&cursor, "\t"), *name = strsep(&cursor, "\t"), *type = strsep(&cursor, "\t"), *hex = cursor;
        if (!path || !name || !type || !*type) continue;
        reg_value *v = calloc(1, sizeof *v);
        char key[1200];
        snprintf(key, sizeof key, "%s\t%s", path, name);
        v->key = strdup(key);
        v->type = (uint32_t)strtoul(type, NULL, 10);
        size_t n = hex ? strlen(hex) / 2 : 0;
        v->data = malloc(n ? n : 1);
        for (size_t k = 0; k < n; k++) { unsigned b; sscanf(hex + 2 * k, "%2x", &b); v->data[k] = (uint8_t)b; }
        v->size = (uint32_t)n;
        v->next = registry;
        registry = v;
    }
    fclose(f);
}

static void registry_save(void)
{
    FILE *f = fopen(registry_file, "w");
    if (!f) return;
    for (reg_value *v = registry; v; v = v->next) {
        fprintf(f, "%s\t%u\t", v->key, v->type);
        for (uint32_t k = 0; k < v->size; k++) fprintf(f, "%02x", v->data[k]);
        fputc('\n', f);
    }
    fclose(f);
}

static const char *root_name(uint32_t hkey)
{
    switch (hkey) {
    case 0x80000000u: return "HKCR";
    case 0x80000001u: return "HKCU";
    case 0x80000002u: return "HKLM";
    case 0x80000003u: return "HKU";
    default: return NULL;
    }
}

static void key_path(uint32_t hkey, const char *sub, char *out, size_t size)
{
    const char *root = root_name(hkey);
    handle_entry *h = root ? NULL : handle_of(hkey);
    snprintf(out, size, "%s%s%s", root ? root : (h && h->path ? h->path : "?"), sub && *sub ? "\\" : "", sub ? sub : "");
}

static void open_key(coi_cpu *cpu, uint32_t hkey, const char *sub, uint32_t result)
{
    char path[1024];
    key_path(hkey, sub, path, sizeof path);
    uint32_t index = new_handle(H_REGKEY);
    handles[index].path = strdup(path);
    if (result) coi_w32(result, handle_value(index));
    RET(0);
}

NATIVE(_RegOpenKeyExA) { open_key(cpu, A(0), S(1), A(4)); }
NATIVE(_RegCreateKeyExA) { if (A(8)) coi_w32(A(8), 2); open_key(cpu, A(0), S(1), A(7)); }
NATIVE(_RegCloseKey)
{
    handle_entry *h = handle_of(A(0));
    if (h && h->type == H_REGKEY) { free(h->path); h->path = NULL; h->type = H_FREE; }
    RET(0);
}
NATIVE(_RegQueryValueExA)
{
    char full[1200];
    key_path(A(0), NULL, full, sizeof full);
    strlcat(full, "\t", sizeof full);
    strlcat(full, A(1) ? S(1) : "", sizeof full);
    pthread_mutex_lock(&registry_lock);
    registry_load();
    reg_value *found = NULL;
    for (reg_value *v = registry; v; v = v->next) {
        char k[1200];
        snprintf(k, sizeof k, "%s", v->key);
        if (!strcasecmp(k, full)) { found = v; break; }
    }
    uint32_t r = ERROR_FILE_NOT_FOUND;
    if (found) {
        if (A(3)) coi_w32(A(3), found->type);
        uint32_t capacity = A(5) ? coi_r32(A(5)) : 0;
        r = 0;
        if (A(4)) {
            if (capacity >= found->size) memcpy(coi_ptr(A(4)), found->data, found->size);
            else r = ERROR_MORE_DATA;
        }
        if (A(5)) coi_w32(A(5), found->size);
    }
    pthread_mutex_unlock(&registry_lock);
    RET(r);
}
NATIVE(_RegSetValueExA)
{
    char full[1200];
    key_path(A(0), NULL, full, sizeof full);
    strlcat(full, "\t", sizeof full);
    strlcat(full, A(1) ? S(1) : "", sizeof full);
    pthread_mutex_lock(&registry_lock);
    registry_load();
    reg_value *v = NULL;
    for (reg_value *e = registry; e; e = e->next) if (!strcasecmp(e->key, full)) { v = e; break; }
    if (!v) { v = calloc(1, sizeof *v); v->key = strdup(full); v->next = registry; registry = v; }
    free(v->data);
    v->type = A(3);
    v->size = A(5);
    v->data = malloc(v->size ? v->size : 1);
    memcpy(v->data, coi_ptr(A(4)), v->size);
    registry_save();
    pthread_mutex_unlock(&registry_lock);
    RET(0);
}

// ---------------------------------------------------------------------------------------------
// Network: absent.

NATIVE(_WSAGetLastError) { RET(10050); } // WSAENETDOWN
NATIVE(_WSACleanup) { RET(0); }
NATIVE(_macdoze_socket) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_setsockopt) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_connect) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_accept) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_send) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_sendto) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_recv) { RET(0xFFFFFFFFu); }
NATIVE(_macdoze_recvfrom) { RET(0xFFFFFFFFu); }
// Steam: see coi_steam.c

// ---------------------------------------------------------------------------------------------
// Wide strings: the game was written for Windows' 2-byte WCHAR; on the Mac wchar_t is 4 bytes, so
// Feral converts wide literals at start-up. The copy is allocated in the guest heap and kept.

NATIVE(__ZN7MacDoze29MacDozeGet2ByteFor4ByteStringEPKw)
{
    uint32_t source = A(0);
    if (!source) { RET(0); return; }
    uint32_t length = 0;
    while (coi_r32(source + 4 * length)) length++;
    uint32_t out = coi_malloc(2 * (2 * length + 1));
    uint32_t n = 0;
    for (uint32_t k = 0; k < length; k++) {
        uint32_t c = coi_r32(source + 4 * k);
        if (c >= 0x10000) { // UTF-16 surrogate pair
            c -= 0x10000;
            coi_w16(out + 2 * n++, (uint16_t)(0xD800 | (c >> 10)));
            coi_w16(out + 2 * n++, (uint16_t)(0xDC00 | (c & 0x3FF)));
        } else {
            coi_w16(out + 2 * n++, (uint16_t)c);
        }
    }
    coi_w16(out + 2 * n, 0);
    RET(out);
}
