// coi_imp_pthread.c — POSIX threads for the guest.
//
// Guest synchronisation objects (i386 layouts: mutex 44 bytes, cond 28, attr 12/40) hold an index
// into host tables at offset 4, tagged at offset 8; statically initialised objects (only the
// signature set) are created on first use. A guest thread is a host thread with a large host stack,
// its own coi_cpu and its own guest stack.

#include "include/coi_abi.h"

#include <errno.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdlib.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

#define TAG_MUTEX 0x584D4F43u  // "COMX"
#define TAG_COND 0x44434F43u   // "COCD"
#define MAX_OBJECTS 65536

static pthread_mutex_t *mutexes[MAX_OBJECTS];
static pthread_cond_t *conds[MAX_OBJECTS];
static uint32_t mutex_count = 1, cond_count = 1;
static os_unfair_lock table_lock = OS_UNFAIR_LOCK_INIT;

static pthread_mutex_t *create_mutex(uint32_t guest, int type)
{
    pthread_mutex_t *m = malloc(sizeof *m);
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, type);
    pthread_mutex_init(m, &attr);
    pthread_mutexattr_destroy(&attr);
    os_unfair_lock_lock(&table_lock);
    if (coi_r32(guest + 8) == TAG_MUTEX) { // another thread got there first
        uint32_t index = coi_r32(guest + 4);
        os_unfair_lock_unlock(&table_lock);
        pthread_mutex_destroy(m);
        free(m);
        return mutexes[index];
    }
    uint32_t index = mutex_count++;
    if (index >= MAX_OBJECTS) coi_fatal(NULL, "too many guest mutexes");
    mutexes[index] = m;
    coi_w32(guest + 4, index);
    coi_w32(guest + 8, TAG_MUTEX);
    os_unfair_lock_unlock(&table_lock);
    return m;
}

static pthread_mutex_t *guest_mutex(uint32_t guest)
{
    if (coi_r32(guest + 8) == TAG_MUTEX) return mutexes[coi_r32(guest + 4)];
    uint32_t sig = coi_r32(guest);
    int type = sig == 0x32AAABA2u ? PTHREAD_MUTEX_RECURSIVE : sig == 0x32AAABA1u ? PTHREAD_MUTEX_ERRORCHECK : PTHREAD_MUTEX_DEFAULT;
    return create_mutex(guest, type);
}

static pthread_cond_t *guest_cond(uint32_t guest)
{
    if (coi_r32(guest + 8) == TAG_COND) return conds[coi_r32(guest + 4)];
    pthread_cond_t *c = malloc(sizeof *c);
    pthread_cond_init(c, NULL);
    os_unfair_lock_lock(&table_lock);
    if (coi_r32(guest + 8) == TAG_COND) {
        uint32_t index = coi_r32(guest + 4);
        os_unfair_lock_unlock(&table_lock);
        pthread_cond_destroy(c);
        free(c);
        return conds[index];
    }
    uint32_t index = cond_count++;
    if (index >= MAX_OBJECTS) coi_fatal(NULL, "too many guest condition variables");
    conds[index] = c;
    coi_w32(guest + 4, index);
    coi_w32(guest + 8, TAG_COND);
    os_unfair_lock_unlock(&table_lock);
    return c;
}

IMPORT(_pthread_mutexattr_init) { coi_w32(A(0), 0x4D545841u); coi_w32(A(0) + 4, PTHREAD_MUTEX_DEFAULT); RET(0); }
IMPORT(_pthread_mutexattr_destroy) { RET(0); }
IMPORT(_pthread_mutexattr_settype) { coi_w32(A(0) + 4, A(1)); RET(0); }
IMPORT(_pthread_mutex_init)
{
    int type = A(1) ? (int)coi_r32(A(1) + 4) : PTHREAD_MUTEX_DEFAULT;
    coi_w32(A(0), 0x4D555458u);
    coi_w32(A(0) + 8, 0);
    create_mutex(A(0), type);
    RET(0);
}
IMPORT(_pthread_mutex_destroy) { RET(0); }
IMPORT(_pthread_mutex_lock) { RET(pthread_mutex_lock(guest_mutex(A(0)))); }
IMPORT(_pthread_mutex_trylock) { RET(pthread_mutex_trylock(guest_mutex(A(0)))); }
IMPORT(_pthread_mutex_unlock) { RET(pthread_mutex_unlock(guest_mutex(A(0)))); }

IMPORT(_pthread_cond_init) { coi_w32(A(0), 0x434F4E44u); coi_w32(A(0) + 8, 0); guest_cond(A(0)); RET(0); }
IMPORT(_pthread_cond_destroy) { RET(0); }
IMPORT(_pthread_cond_signal) { RET(pthread_cond_signal(guest_cond(A(0)))); }
IMPORT(_pthread_cond_broadcast) { RET(pthread_cond_broadcast(guest_cond(A(0)))); }
IMPORT(_pthread_cond_wait) { RET(pthread_cond_wait(guest_cond(A(0)), guest_mutex(A(1)))); }
IMPORT(_pthread_cond_timedwait)
{
    struct timespec ts = { (time_t)coi_r32(A(2)), (long)coi_r32(A(2) + 4) };
    RET(pthread_cond_timedwait(guest_cond(A(0)), guest_mutex(A(1)), &ts));
}

// Keys: guest values live in host thread-specific storage.
IMPORT(_pthread_key_create)
{
    pthread_key_t key;
    int r = pthread_key_create(&key, NULL);
    if (r == 0) coi_w32(A(0), (uint32_t)key);
    RET(r);
}
IMPORT(_pthread_key_delete) { RET(pthread_key_delete((pthread_key_t)A(0))); }
IMPORT(_pthread_getspecific) { RET((uint32_t)(uintptr_t)pthread_getspecific((pthread_key_t)A(0))); }
IMPORT(_pthread_setspecific) { RET(pthread_setspecific((pthread_key_t)A(0), (void *)(uintptr_t)A(1))); }

static pthread_mutex_t once_lock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
IMPORT(_pthread_once)
{
    uint32_t control = A(0);
    if (__atomic_load_n((uint32_t *)coi_ptr(control + 4), __ATOMIC_ACQUIRE) == 0x4F4E4345u) { RET(0); return; }
    pthread_mutex_lock(&once_lock);
    if (coi_r32(control + 4) != 0x4F4E4345u) {
        coi_invoke(cpu, A(1), 0, NULL);
        __atomic_store_n((uint32_t *)coi_ptr(control + 4), 0x4F4E4345u, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&once_lock);
    RET(0);
}

// ---------------------------------------------------------------------------------------------
// Threads

#define MAX_THREADS 1024
typedef struct guest_thread {
    pthread_t host;
    coi_cpu *cpu;
    uint32_t start, arg, result;
    char name[64];
} guest_thread;
static guest_thread threads[MAX_THREADS];
static uint32_t thread_count = 1; // handle 0 is invalid
static _Thread_local uint32_t current_handle;

/// Registers the calling host thread as a guest thread (for the threads the runtime starts itself).
uint32_t coi_register_current_thread(coi_cpu *cpu, const char *name)
{
    os_unfair_lock_lock(&table_lock);
    uint32_t handle = thread_count++;
    os_unfair_lock_unlock(&table_lock);
    threads[handle].host = pthread_self();
    threads[handle].cpu = cpu;
    strlcpy(threads[handle].name, name, sizeof threads[handle].name);
    current_handle = handle;
    return handle;
}

static void *thread_main(void *context)
{
    uint32_t handle = (uint32_t)(uintptr_t)context;
    guest_thread *t = &threads[handle];
    current_handle = handle;
    coi_set_current_cpu(t->cpu);
    uint32_t arg = t->arg;
    t->result = coi_invoke(t->cpu, t->start, 1, &arg);
    return NULL;
}

IMPORT(_pthread_attr_init) { memset(coi_ptr(A(0)), 0, 40); coi_w32(A(0), 0x54484154u); RET(0); }
IMPORT(_pthread_attr_destroy) { RET(0); }
IMPORT(_pthread_attr_setstacksize) { coi_w32(A(0) + 4, A(1)); RET(0); }
IMPORT(_pthread_attr_setdetachstate) { coi_w32(A(0) + 8, A(1)); RET(0); }
IMPORT(_pthread_attr_setschedparam) { RET(0); }
IMPORT(_pthread_attr_setschedpolicy) { RET(0); }

IMPORT(_pthread_create)
{
    uint32_t stack = A(1) && coi_r32(A(1) + 4) ? coi_r32(A(1) + 4) : (8u << 20);
    if (stack < (1u << 20)) stack = 1u << 20;
    os_unfair_lock_lock(&table_lock);
    uint32_t handle = thread_count++;
    os_unfair_lock_unlock(&table_lock);
    if (handle >= MAX_THREADS) coi_fatal(cpu, "too many guest threads");
    guest_thread *t = &threads[handle];
    t->cpu = coi_new_cpu(stack);
    t->start = A(2);
    t->arg = A(3);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 256u << 20);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);   // FMOD's stream and decode threads
    int r = pthread_create(&t->host, &attr, thread_main, (void *)(uintptr_t)handle);
    pthread_attr_destroy(&attr);
    if (r == 0 && A(1) && coi_r32(A(1) + 8) == PTHREAD_CREATE_DETACHED) pthread_detach(t->host);
    if (r == 0) coi_w32(A(0), handle);
    coi_log("guest thread %u started at 0x%08X", handle, t->start);
    RET(r);
}

IMPORT(_pthread_self) { RET(current_handle); }
IMPORT(_pthread_equal) { RET(A(0) == A(1)); }
IMPORT(_pthread_main_np) { RET(current_handle == 1); }
IMPORT(_pthread_detach) { if (A(0) < MAX_THREADS) pthread_detach(threads[A(0)].host); RET(0); }
IMPORT(_pthread_join)
{
    uint32_t handle = A(0);
    if (handle == 0 || handle >= MAX_THREADS) { RET(ESRCH); return; }
    int r = pthread_join(threads[handle].host, NULL);
    if (r == 0 && A(1)) coi_w32(A(1), threads[handle].result);
    RET(r);
}
IMPORT(_pthread_setname_np)
{
    if (current_handle) strlcpy(threads[current_handle].name, S(0), sizeof threads[current_handle].name);
    pthread_setname_np(S(0));
    RET(0);
}
IMPORT(_pthread_getname_np)
{
    uint32_t handle = A(0);
    strlcpy(S(1), handle < MAX_THREADS ? threads[handle].name : "", A(2));
    RET(0);
}
IMPORT(_pthread_mach_thread_np) { RET(0x1000 + A(0)); }
IMPORT(_pthread_setschedparam) { RET(0); }
IMPORT(_pthread_getschedparam) { if (A(1)) coi_w32(A(1), 1); if (A(2)) coi_w32(A(2), 31); RET(0); }
IMPORT(_sched_get_priority_min) { RET(15); }
IMPORT(_sched_get_priority_max) { RET(47); }
IMPORT(_pthread_cancel) { coi_stub_note("pthread_cancel"); RET(0); }
IMPORT(_mach_thread_self) { RET(0x1000 + current_handle); }
IMPORT(_mach_port_deallocate) { RET(0); }

// Mach semaphores (semaphore_create(task, &sem, policy, value)).
#include <dispatch/dispatch.h>
static dispatch_semaphore_t semaphores[4096];
static uint32_t semaphore_count = 1;
IMPORT(_semaphore_create)
{
    os_unfair_lock_lock(&table_lock);
    uint32_t index = semaphore_count++;
    os_unfair_lock_unlock(&table_lock);
    semaphores[index] = dispatch_semaphore_create((long)(int32_t)A(3));
    coi_w32(A(1), index);
    RET(0);
}
IMPORT(_semaphore_destroy) { RET(0); }
IMPORT(_semaphore_signal) { dispatch_semaphore_signal(semaphores[A(0) & 4095]); RET(0); }
IMPORT(_semaphore_wait) { dispatch_semaphore_wait(semaphores[A(0) & 4095], DISPATCH_TIME_FOREVER); RET(0); }
