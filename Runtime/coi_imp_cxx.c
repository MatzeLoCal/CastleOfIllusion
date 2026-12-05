// coi_imp_cxx.c — the C++ runtime the game was linked against: GCC's libstdc++ (as shipped in
// /usr/lib/libstdc++.6.dylib on OS X 10.8), not libc++.
//
// Everything operates on the guest's own memory layouts:
//   std::string   copy-on-write: the object holds a char* to the data; a 12-byte _Rep header
//                 {length, capacity, refcount} precedes it. refcount < 0 = leaked, 0 = unshared.
//   _Rb_tree      node base {color (0 red, 1 black), parent, left, right}; the header node keeps
//                 root in parent, leftmost in left, rightmost in right.
//   std::list     node base {next, prev}.
// The algorithms are written from their documented behaviour (red-black trees as in CLRS, with the
// header bookkeeping std::map/set rely on).

#include "include/coi_abi.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

extern uint32_t coi_empty_string_rep;
extern uint32_t coi_class_type_info_vtable, coi_si_class_type_info_vtable, coi_vmi_class_type_info_vtable;

// ---------------------------------------------------------------------------------------------
// operator new / delete, guards, atexit

IMPORT(__Znwm) { uint32_t p = coi_malloc(A(0)); if (!p) coi_fatal(cpu, "operator new(%u) failed", A(0)); RET(p); }
IMPORT(__Znam) { uint32_t p = coi_malloc(A(0)); if (!p) coi_fatal(cpu, "operator new[](%u) failed", A(0)); RET(p); }
IMPORT(__ZnwmRKSt9nothrow_t) { RET(coi_malloc(A(0))); }
IMPORT(__ZnamRKSt9nothrow_t) { RET(coi_malloc(A(0))); }
IMPORT(__ZdlPv) { coi_free(A(0)); coi_return_void(cpu); }
IMPORT(__ZdaPv) { coi_free(A(0)); coi_return_void(cpu); }
IMPORT(__ZdlPvRKSt9nothrow_t) { coi_free(A(0)); coi_return_void(cpu); }
IMPORT(__ZdaPvRKSt9nothrow_t) { coi_free(A(0)); coi_return_void(cpu); }
IMPORT(__ZSt15set_new_handlerPFvvE) { RET(0); }

static pthread_mutex_t guard_lock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
IMPORT(___cxa_guard_acquire)
{
    uint32_t guard = A(0);
    if (__atomic_load_n((uint8_t *)coi_ptr(guard), __ATOMIC_ACQUIRE)) { RET(0); return; }
    pthread_mutex_lock(&guard_lock);
    if (coi_r8(guard)) { pthread_mutex_unlock(&guard_lock); RET(0); return; }
    RET(1); // the caller initialises, then calls __cxa_guard_release (lock held until then)
}
IMPORT(___cxa_guard_release)
{
    __atomic_store_n((uint8_t *)coi_ptr(A(0)), 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&guard_lock);
    coi_return_void(cpu);
}
IMPORT(___cxa_guard_abort) { pthread_mutex_unlock(&guard_lock); coi_return_void(cpu); }

IMPORT(___cxa_atexit) { RET(0); }  // destructors at exit are not run
IMPORT(_atexit) { RET(0); }
IMPORT(___cxa_pure_virtual) { coi_fatal(cpu, "pure virtual function called"); }
IMPORT(__ZNSt8ios_base4InitC1Ev) { coi_return_void(cpu); }
IMPORT(__ZNSt8ios_base4InitD1Ev) { coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// Exceptions: not supported yet; every path names what was thrown.

/// The host's demangler, looked up at run time (libc++abi is loaded by the Swift runtime).
static char *host_demangle(const char *mangled, int *status)
{
    typedef char *(*demangle_fn)(const char *, char *, size_t *, int *);
    static demangle_fn fn;
    if (!fn) fn = (demangle_fn)dlsym(RTLD_DEFAULT, "__cxa_demangle");
    if (!fn) { *status = -1; return NULL; }
    return fn(mangled, NULL, NULL, status);
}

static const char *type_name(uint32_t typeinfo, char *buffer, size_t size)
{
    if (!typeinfo) return "?";
    const char *mangled = coi_str(coi_r32(typeinfo + 4));
    int status = 0;
    char *d = host_demangle(mangled, &status);
    strlcpy(buffer, d && status == 0 ? d : mangled, size);
    free(d);
    return buffer;
}

IMPORT(___cxa_allocate_exception) { RET(coi_calloc(1, A(0) + 64) + 64); }
IMPORT(___cxa_free_exception) { coi_free(A(0) - 64); coi_return_void(cpu); }
IMPORT(___cxa_throw)
{
    char name[256];
    coi_fatal(cpu, "C++ exception thrown: %s (exceptions are not supported yet)", type_name(A(1), name, sizeof name));
}
IMPORT(___cxa_rethrow) { coi_fatal(cpu, "C++ exception rethrown (not supported yet)"); }
IMPORT(___cxa_begin_catch) { coi_fatal(cpu, "C++ catch entered (exceptions are not supported yet)"); }
IMPORT(___cxa_end_catch) { coi_fatal(cpu, "C++ catch left (exceptions are not supported yet)"); }
IMPORT(__Unwind_Resume) { coi_fatal(cpu, "C++ unwinding resumed (exceptions are not supported yet)"); }
IMPORT(__ZSt9terminatev) { coi_fatal(cpu, "std::terminate called"); }
IMPORT(__ZSt17__throw_bad_allocv) { coi_fatal(cpu, "std::bad_alloc"); }
IMPORT(__ZSt20__throw_length_errorPKc) { coi_fatal(cpu, "std::length_error: %s", S(0)); }
IMPORT(__ZSt20__throw_out_of_rangePKc) { coi_fatal(cpu, "std::out_of_range: %s", S(0)); }
IMPORT(__ZSt19__throw_logic_errorPKc) { coi_fatal(cpu, "std::logic_error: %s", S(0)); }

IMPORT(___cxa_demangle)
{
    int status = 0;
    char *d = host_demangle(S(0), &status);
    if (A(3)) coi_w32(A(3), (uint32_t)status);
    if (!d) { RET(0); return; }
    uint32_t out = coi_strdup_guest(d);
    if (A(2)) coi_w32(A(2), (uint32_t)strlen(d) + 1);
    free(d);
    if (A(1)) coi_free(A(1));
    RET(out);
}

// ---------------------------------------------------------------------------------------------
// dynamic_cast over the guest's Itanium-ABI typeinfo objects

/// Finds `target` in the base graph of `type` for the subobject at `object`. Returns the address of
/// the target subobject, or 0.
static uint32_t find_base(uint32_t object, uint32_t type, uint32_t target, int depth)
{
    if (depth > 64) return 0;
    if (type == target) return object;
    uint32_t kind = coi_r32(type);
    if (kind == coi_si_class_type_info_vtable + 8) {
        return find_base(object, coi_r32(type + 8), target, depth + 1);
    }
    if (kind == coi_vmi_class_type_info_vtable + 8) {
        uint32_t count = coi_r32(type + 12);
        for (uint32_t k = 0; k < count; k++) {
            uint32_t base_type = coi_r32(type + 16 + 8 * k);
            int32_t offset_flags = (int32_t)coi_r32(type + 20 + 8 * k);
            if (!(offset_flags & 2)) continue; // not public
            int32_t offset = offset_flags >> 8;
            uint32_t sub;
            if (offset_flags & 1) { // virtual base: the offset is read from the vtable
                uint32_t vtable = coi_r32(object);
                sub = object + coi_r32(vtable + (uint32_t)offset);
            } else {
                sub = object + (uint32_t)offset;
            }
            uint32_t found = find_base(sub, base_type, target, depth + 1);
            if (found) return found;
        }
    }
    return 0;
}

IMPORT(___dynamic_cast)
{
    uint32_t object = A(0), target = A(2);
    if (!object) { RET(0); return; }
    uint32_t vtable = coi_r32(object);
    int32_t offset_to_top = (int32_t)coi_r32(vtable - 8);
    uint32_t whole = object + (uint32_t)offset_to_top;
    uint32_t dynamic_type = coi_r32(vtable - 4);
    RET(find_base(whole, dynamic_type, target, 0));
}

// ---------------------------------------------------------------------------------------------
// std::string (copy-on-write)

#define NPOS 0xFFFFFFFFu
#define REP 12u
#define MAX_SIZE 0x3FFFFFFCu

static uint32_t rep_of(uint32_t data) { return data - REP; }
static uint32_t str_data(uint32_t self) { return coi_r32(self); }
static uint32_t str_size(uint32_t self) { return coi_r32(rep_of(str_data(self))); }
static uint32_t str_capacity(uint32_t self) { return coi_r32(rep_of(str_data(self)) + 4); }
static int32_t *refcount(uint32_t rep) { return (int32_t *)coi_ptr(rep + 8); }
static int is_empty_rep(uint32_t rep) { return rep == coi_empty_string_rep; }
static int is_shared(uint32_t rep) { return *refcount(rep) > 0; }
static int is_leaked(uint32_t rep) { return *refcount(rep) < 0; }

static uint32_t rep_create(coi_cpu *cpu, uint32_t capacity, uint32_t old_capacity)
{
    if (capacity > MAX_SIZE) coi_fatal(cpu, "basic_string::_S_create: length_error");
    if (capacity > old_capacity && capacity < 2 * old_capacity) capacity = 2 * old_capacity;
    uint32_t size = capacity + 1 + REP;
    uint32_t adjusted = size + 16;
    if (adjusted > 4096 && capacity > old_capacity) {
        capacity += 4096 - adjusted % 4096;
        if (capacity > MAX_SIZE) capacity = MAX_SIZE;
        size = capacity + 1 + REP;
    }
    uint32_t rep = coi_malloc(size);
    if (!rep) coi_fatal(cpu, "out of guest memory for a string of %u bytes", capacity);
    coi_w32(rep + 4, capacity);
    *refcount(rep) = 0;
    return rep;
}

static void rep_set_length(uint32_t rep, uint32_t n)
{
    if (is_empty_rep(rep)) return;
    *refcount(rep) = 0;
    coi_w32(rep, n);
    coi_w8(rep + REP + n, 0);
}

static void rep_dispose(uint32_t rep)
{
    if (is_empty_rep(rep)) return;
    if (__atomic_fetch_add(refcount(rep), -1, __ATOMIC_ACQ_REL) <= 0) coi_free(rep);
}

static uint32_t rep_clone(coi_cpu *cpu, uint32_t rep, uint32_t extra)
{
    uint32_t length = coi_r32(rep);
    uint32_t r = rep_create(cpu, length + extra, coi_r32(rep + 4));
    if (length) memcpy(coi_ptr(r + REP), coi_ptr(rep + REP), length);
    rep_set_length(r, length);
    return r + REP;
}

static uint32_t rep_grab(coi_cpu *cpu, uint32_t rep)
{
    if (is_leaked(rep)) return rep_clone(cpu, rep, 0);
    if (!is_empty_rep(rep)) __atomic_fetch_add(refcount(rep), 1, __ATOMIC_ACQ_REL);
    return rep + REP;
}

static uint32_t construct(coi_cpu *cpu, const char *s, uint32_t n)
{
    if (n == 0) return coi_empty_string_rep + REP;
    char *copy = malloc(n); // the source may move when the heap grows; copy first
    memcpy(copy, s, n);
    uint32_t r = rep_create(cpu, n, 0);
    memcpy(coi_ptr(r + REP), copy, n);
    free(copy);
    rep_set_length(r, n);
    return r + REP;
}

static void mutate(coi_cpu *cpu, uint32_t self, uint32_t pos, uint32_t len1, uint32_t len2)
{
    uint32_t data = str_data(self), rep = rep_of(data);
    uint32_t old_size = coi_r32(rep);
    uint32_t new_size = old_size + len2 - len1;
    uint32_t how_much = old_size - pos - len1;
    if (new_size > coi_r32(rep + 4) || is_shared(rep)) {
        uint32_t r = rep_create(cpu, new_size, coi_r32(rep + 4));
        if (pos) memcpy(coi_ptr(r + REP), coi_ptr(data), pos);
        if (how_much) memcpy(coi_ptr(r + REP + pos + len2), coi_ptr(data + pos + len1), how_much);
        rep_dispose(rep);
        coi_w32(self, r + REP);
        rep = r;
    } else if (how_much && len1 != len2) {
        memmove(coi_ptr(data + pos + len2), coi_ptr(data + pos + len1), how_much);
    }
    rep_set_length(rep, new_size);
}

static void replace_safe(coi_cpu *cpu, uint32_t self, uint32_t pos, uint32_t n1, const char *s, uint32_t n2)
{
    char *copy = n2 ? malloc(n2) : NULL;
    if (n2) memcpy(copy, s, n2);
    mutate(cpu, self, pos, n1, n2);
    if (n2) memcpy(coi_ptr(str_data(self) + pos), copy, n2);
    free(copy);
}

static void reserve(coi_cpu *cpu, uint32_t self, uint32_t res)
{
    uint32_t rep = rep_of(str_data(self));
    if (res != coi_r32(rep + 4) || is_shared(rep)) {
        uint32_t size = coi_r32(rep);
        if (res < size) res = size;
        uint32_t fresh = rep_clone(cpu, rep, res - size);
        rep_dispose(rep);
        coi_w32(self, fresh);
    }
}

static void append(coi_cpu *cpu, uint32_t self, const char *s, uint32_t n)
{
    if (!n) return;
    char *copy = malloc(n);
    memcpy(copy, s, n);
    uint32_t size = str_size(self);
    uint32_t len = size + n;
    if (len > str_capacity(self) || is_shared(rep_of(str_data(self)))) reserve(cpu, self, len);
    memcpy(coi_ptr(str_data(self) + size), copy, n);
    free(copy);
    rep_set_length(rep_of(str_data(self)), len);
}

// _Rep::_M_destroy(const allocator&) — this = rep
IMPORT(__ZNSs4_Rep10_M_destroyERKSaIcE) { coi_free(A(0)); coi_return_void(cpu); }
// _Rep::_S_create(size_type capacity, size_type old_capacity, const allocator&) — static
IMPORT(__ZNSs4_Rep9_S_createEmmRKSaIcE) { RET(rep_create(cpu, A(0), A(1))); }
// basic_string(const basic_string&)
IMPORT(__ZNSsC1ERKSs) { coi_w32(A(0), rep_grab(cpu, rep_of(str_data(A(1))))); coi_return_void(cpu); }
IMPORT(__ZNSsC2ERKSs) { coi_w32(A(0), rep_grab(cpu, rep_of(str_data(A(1))))); coi_return_void(cpu); }
// basic_string(const char*, const allocator&)
static void construct_cstring(coi_cpu *cpu)
{
    const char *s = S(1);
    if (!s) coi_fatal(cpu, "basic_string::basic_string from a null pointer");
    coi_w32(A(0), construct(cpu, s, (uint32_t)strlen(s)));
    coi_return_void(cpu);
}
IMPORT(__ZNSsC1EPKcRKSaIcE) { construct_cstring(cpu); }
IMPORT(__ZNSsC2EPKcRKSaIcE) { construct_cstring(cpu); }
// basic_string(const char*, size_type, const allocator&)
IMPORT(__ZNSsC1EPKcmRKSaIcE) { coi_w32(A(0), construct(cpu, S(1), A(2))); coi_return_void(cpu); }
IMPORT(__ZNSsC2EPKcmRKSaIcE) { coi_w32(A(0), construct(cpu, S(1), A(2))); coi_return_void(cpu); }
// basic_string(const basic_string&, size_type pos, size_type n)
IMPORT(__ZNSsC1ERKSsmm)
{
    uint32_t other = A(1), pos = A(2), n = A(3);
    uint32_t size = str_size(other);
    if (pos > size) coi_fatal(cpu, "basic_string::basic_string: out_of_range");
    if (n > size - pos) n = size - pos;
    coi_w32(A(0), construct(cpu, coi_str(str_data(other) + pos), n));
    coi_return_void(cpu);
}
// assign(const basic_string&)
IMPORT(__ZNSs6assignERKSs)
{
    uint32_t self = A(0), other = A(1);
    uint32_t rep = rep_of(str_data(self)), other_rep = rep_of(str_data(other));
    if (rep != other_rep) {
        uint32_t tmp = rep_grab(cpu, other_rep);
        rep_dispose(rep);
        coi_w32(self, tmp);
    }
    RET(self);
}
// assign(const char*, size_type)
IMPORT(__ZNSs6assignEPKcm) { replace_safe(cpu, A(0), 0, str_size(A(0)), S(1), A(2)); RET(A(0)); }
// append(const char*, size_type)
IMPORT(__ZNSs6appendEPKcm) { append(cpu, A(0), S(1), A(2)); RET(A(0)); }
// append(const basic_string&)
IMPORT(__ZNSs6appendERKSs) { append(cpu, A(0), coi_str(str_data(A(1))), str_size(A(1))); RET(A(0)); }
// append(size_type n, char c)
IMPORT(__ZNSs6appendEmc)
{
    uint32_t self = A(0), n = A(1);
    char c = (char)A(2);
    if (n) {
        uint32_t size = str_size(self), len = size + n;
        if (len > str_capacity(self) || is_shared(rep_of(str_data(self)))) reserve(cpu, self, len);
        memset(coi_ptr(str_data(self) + size), c, n);
        rep_set_length(rep_of(str_data(self)), len);
    }
    RET(self);
}
IMPORT(__ZNSs7reserveEm) { reserve(cpu, A(0), A(1)); coi_return_void(cpu); }
IMPORT(__ZNSs12_M_leak_hardEv)
{
    uint32_t self = A(0), rep = rep_of(str_data(self));
    if (!is_empty_rep(rep)) {
        if (is_shared(rep)) mutate(cpu, self, 0, 0, 0);
        *refcount(rep_of(str_data(self))) = -1;
    }
    coi_return_void(cpu);
}
IMPORT(__ZNSs9_M_mutateEmmm) { mutate(cpu, A(0), A(1), A(2), A(3)); coi_return_void(cpu); }
// replace(size_type pos, size_type n1, const char* s, size_type n2)
IMPORT(__ZNSs7replaceEmmPKcm)
{
    uint32_t self = A(0), pos = A(1), n1 = A(2), n2 = A(4);
    uint32_t size = str_size(self);
    if (pos > size) coi_fatal(cpu, "basic_string::replace: out_of_range");
    if (n1 > size - pos) n1 = size - pos;
    replace_safe(cpu, self, pos, n1, S(3), n2);
    RET(self);
}
// resize(size_type n, char c)
IMPORT(__ZNSs6resizeEmc)
{
    uint32_t self = A(0), n = A(1), size = str_size(self);
    if (size < n) {
        uint32_t extra = n - size;
        if (n > str_capacity(self) || is_shared(rep_of(str_data(self)))) reserve(cpu, self, n);
        memset(coi_ptr(str_data(self) + size), (char)A(2), extra);
        rep_set_length(rep_of(str_data(self)), n);
    } else if (n < size) {
        mutate(cpu, self, n, size - n, 0);
    }
    coi_return_void(cpu);
}
// int compare(const char*) const
IMPORT(__ZNKSs7compareEPKc)
{
    uint32_t self = A(0);
    const char *s = S(1);
    uint32_t size = str_size(self), other = (uint32_t)strlen(s);
    uint32_t len = size < other ? size : other;
    int r = memcmp(coi_ptr(str_data(self)), s, len);
    if (!r) r = (int)size - (int)other;
    RET(r);
}
// size_type find(char, size_type) const
IMPORT(__ZNKSs4findEcm)
{
    uint32_t self = A(0), pos = A(2), size = str_size(self);
    uint32_t result = NPOS;
    if (pos < size) {
        const char *data = coi_str(str_data(self));
        const char *p = memchr(data + pos, (char)A(1), size - pos);
        if (p) result = (uint32_t)(p - data);
    }
    RET(result);
}
// size_type find(const char*, size_type pos, size_type n) const
IMPORT(__ZNKSs4findEPKcmm)
{
    uint32_t self = A(0), pos = A(2), n = A(3), size = str_size(self);
    const char *s = S(1), *data = coi_str(str_data(self));
    if (n == 0) { RET(pos <= size ? pos : NPOS); return; }
    if (n <= size) {
        for (; pos <= size - n; pos++) {
            if (data[pos] == s[0] && memcmp(data + pos + 1, s + 1, n - 1) == 0) { RET(pos); return; }
        }
    }
    RET(NPOS);
}
// size_type find_first_of(const char*, size_type pos, size_type n) const
IMPORT(__ZNKSs13find_first_ofEPKcmm)
{
    uint32_t self = A(0), pos = A(2), n = A(3), size = str_size(self);
    const char *s = S(1), *data = coi_str(str_data(self));
    for (; n && pos < size; pos++) {
        if (memchr(s, data[pos], n)) { RET(pos); return; }
    }
    RET(NPOS);
}

// ---------------------------------------------------------------------------------------------
// _Rb_tree

#define RED 0u
#define BLACK 1u
#define COLOR(x) (x + 0)
#define PARENT(x) (x + 4)
#define LEFT(x) (x + 8)
#define RIGHT(x) (x + 12)
static uint32_t rd(uint32_t a) { return coi_r32(a); }
static void wr(uint32_t a, uint32_t v) { coi_w32(a, v); }

static uint32_t tree_increment(uint32_t x)
{
    if (rd(RIGHT(x))) {
        x = rd(RIGHT(x));
        while (rd(LEFT(x))) x = rd(LEFT(x));
    } else {
        uint32_t y = rd(PARENT(x));
        while (x == rd(RIGHT(y))) { x = y; y = rd(PARENT(y)); }
        if (rd(RIGHT(x)) != y) x = y;
    }
    return x;
}

static uint32_t tree_decrement(uint32_t x)
{
    if (rd(COLOR(x)) == RED && rd(PARENT(rd(PARENT(x)))) == x) {
        x = rd(RIGHT(x)); // the header: decrementing end() gives the rightmost node
    } else if (rd(LEFT(x))) {
        uint32_t y = rd(LEFT(x));
        while (rd(RIGHT(y))) y = rd(RIGHT(y));
        x = y;
    } else {
        uint32_t y = rd(PARENT(x));
        while (x == rd(LEFT(y))) { x = y; y = rd(PARENT(y)); }
        x = y;
    }
    return x;
}

/// Rotations; `root` is the address of the header's parent field.
static void rotate_left(uint32_t x, uint32_t root)
{
    uint32_t y = rd(RIGHT(x));
    wr(RIGHT(x), rd(LEFT(y)));
    if (rd(LEFT(y))) wr(PARENT(rd(LEFT(y))), x);
    wr(PARENT(y), rd(PARENT(x)));
    if (x == rd(root)) wr(root, y);
    else if (x == rd(LEFT(rd(PARENT(x))))) wr(LEFT(rd(PARENT(x))), y);
    else wr(RIGHT(rd(PARENT(x))), y);
    wr(LEFT(y), x);
    wr(PARENT(x), y);
}

static void rotate_right(uint32_t x, uint32_t root)
{
    uint32_t y = rd(LEFT(x));
    wr(LEFT(x), rd(RIGHT(y)));
    if (rd(RIGHT(y))) wr(PARENT(rd(RIGHT(y))), x);
    wr(PARENT(y), rd(PARENT(x)));
    if (x == rd(root)) wr(root, y);
    else if (x == rd(RIGHT(rd(PARENT(x))))) wr(RIGHT(rd(PARENT(x))), y);
    else wr(LEFT(rd(PARENT(x))), y);
    wr(RIGHT(y), x);
    wr(PARENT(x), y);
}

IMPORT(__ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base) { RET(tree_increment(A(0))); }
IMPORT(__ZSt18_Rb_tree_incrementPKSt18_Rb_tree_node_base) { RET(tree_increment(A(0))); }
IMPORT(__ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base) { RET(tree_decrement(A(0))); }
IMPORT(__ZSt18_Rb_tree_decrementPKSt18_Rb_tree_node_base) { RET(tree_decrement(A(0))); }

// void _Rb_tree_insert_and_rebalance(bool insert_left, node* x, node* p, node& header)
IMPORT(__ZSt29_Rb_tree_insert_and_rebalancebPSt18_Rb_tree_node_baseS0_RS_)
{
    int insert_left = (uint8_t)A(0) != 0;
    uint32_t x = A(1), p = A(2), header = A(3);
    uint32_t root = PARENT(header);
    wr(PARENT(x), p);
    wr(LEFT(x), 0);
    wr(RIGHT(x), 0);
    wr(COLOR(x), RED);
    if (insert_left) {
        wr(LEFT(p), x);
        if (p == header) { wr(PARENT(header), x); wr(RIGHT(header), x); }
        else if (p == rd(LEFT(header))) wr(LEFT(header), x);
    } else {
        wr(RIGHT(p), x);
        if (p == rd(RIGHT(header))) wr(RIGHT(header), x);
    }
    while (x != rd(root) && rd(COLOR(rd(PARENT(x)))) == RED) {
        uint32_t xp = rd(PARENT(x)), xpp = rd(PARENT(xp));
        if (xp == rd(LEFT(xpp))) {
            uint32_t y = rd(RIGHT(xpp));
            if (y && rd(COLOR(y)) == RED) {
                wr(COLOR(xp), BLACK); wr(COLOR(y), BLACK); wr(COLOR(xpp), RED);
                x = xpp;
            } else {
                if (x == rd(RIGHT(xp))) { x = xp; rotate_left(x, root); xp = rd(PARENT(x)); }
                wr(COLOR(xp), BLACK); wr(COLOR(xpp), RED);
                rotate_right(xpp, root);
            }
        } else {
            uint32_t y = rd(LEFT(xpp));
            if (y && rd(COLOR(y)) == RED) {
                wr(COLOR(xp), BLACK); wr(COLOR(y), BLACK); wr(COLOR(xpp), RED);
                x = xpp;
            } else {
                if (x == rd(LEFT(xp))) { x = xp; rotate_right(x, root); xp = rd(PARENT(x)); }
                wr(COLOR(xp), BLACK); wr(COLOR(xpp), RED);
                rotate_left(xpp, root);
            }
        }
    }
    wr(COLOR(rd(root)), BLACK);
    coi_return_void(cpu);
}

// node* _Rb_tree_rebalance_for_erase(node* z, node& header): unlinks z and returns it.
IMPORT(__ZSt28_Rb_tree_rebalance_for_erasePSt18_Rb_tree_node_baseRS_)
{
    uint32_t z = A(0), header = A(1);
    uint32_t root = PARENT(header), leftmost = LEFT(header), rightmost = RIGHT(header);
    uint32_t y = z, x = 0, x_parent = 0;
    if (!rd(LEFT(y))) x = rd(RIGHT(y));
    else if (!rd(RIGHT(y))) x = rd(LEFT(y));
    else {
        y = rd(RIGHT(y));
        while (rd(LEFT(y))) y = rd(LEFT(y));
        x = rd(RIGHT(y));
    }
    if (y != z) {
        // y (z's successor) takes z's place.
        wr(PARENT(rd(LEFT(z))), y);
        wr(LEFT(y), rd(LEFT(z)));
        if (y != rd(RIGHT(z))) {
            x_parent = rd(PARENT(y));
            if (x) wr(PARENT(x), rd(PARENT(y)));
            wr(LEFT(rd(PARENT(y))), x);
            wr(RIGHT(y), rd(RIGHT(z)));
            wr(PARENT(rd(RIGHT(z))), y);
        } else {
            x_parent = y;
        }
        if (rd(root) == z) wr(root, y);
        else if (rd(LEFT(rd(PARENT(z)))) == z) wr(LEFT(rd(PARENT(z))), y);
        else wr(RIGHT(rd(PARENT(z))), y);
        wr(PARENT(y), rd(PARENT(z)));
        uint32_t c = rd(COLOR(y)); wr(COLOR(y), rd(COLOR(z))); wr(COLOR(z), c);
        y = z;
    } else {
        x_parent = rd(PARENT(y));
        if (x) wr(PARENT(x), rd(PARENT(y)));
        if (rd(root) == z) wr(root, x);
        else if (rd(LEFT(rd(PARENT(z)))) == z) wr(LEFT(rd(PARENT(z))), x);
        else wr(RIGHT(rd(PARENT(z))), x);
        if (rd(leftmost) == z) {
            if (!rd(RIGHT(z))) wr(leftmost, rd(PARENT(z)));
            else { uint32_t m = x; while (rd(LEFT(m))) m = rd(LEFT(m)); wr(leftmost, m); }
        }
        if (rd(rightmost) == z) {
            if (!rd(LEFT(z))) wr(rightmost, rd(PARENT(z)));
            else { uint32_t m = x; while (rd(RIGHT(m))) m = rd(RIGHT(m)); wr(rightmost, m); }
        }
    }
    if (rd(COLOR(y)) != RED) {
        while (x != rd(root) && (!x || rd(COLOR(x)) == BLACK)) {
            if (x == rd(LEFT(x_parent))) {
                uint32_t w = rd(RIGHT(x_parent));
                if (rd(COLOR(w)) == RED) {
                    wr(COLOR(w), BLACK); wr(COLOR(x_parent), RED);
                    rotate_left(x_parent, root);
                    w = rd(RIGHT(x_parent));
                }
                if ((!rd(LEFT(w)) || rd(COLOR(rd(LEFT(w)))) == BLACK) && (!rd(RIGHT(w)) || rd(COLOR(rd(RIGHT(w)))) == BLACK)) {
                    wr(COLOR(w), RED);
                    x = x_parent;
                    x_parent = rd(PARENT(x_parent));
                } else {
                    if (!rd(RIGHT(w)) || rd(COLOR(rd(RIGHT(w)))) == BLACK) {
                        wr(COLOR(rd(LEFT(w))), BLACK); wr(COLOR(w), RED);
                        rotate_right(w, root);
                        w = rd(RIGHT(x_parent));
                    }
                    wr(COLOR(w), rd(COLOR(x_parent))); wr(COLOR(x_parent), BLACK);
                    if (rd(RIGHT(w))) wr(COLOR(rd(RIGHT(w))), BLACK);
                    rotate_left(x_parent, root);
                    break;
                }
            } else {
                uint32_t w = rd(LEFT(x_parent));
                if (rd(COLOR(w)) == RED) {
                    wr(COLOR(w), BLACK); wr(COLOR(x_parent), RED);
                    rotate_right(x_parent, root);
                    w = rd(LEFT(x_parent));
                }
                if ((!rd(RIGHT(w)) || rd(COLOR(rd(RIGHT(w)))) == BLACK) && (!rd(LEFT(w)) || rd(COLOR(rd(LEFT(w)))) == BLACK)) {
                    wr(COLOR(w), RED);
                    x = x_parent;
                    x_parent = rd(PARENT(x_parent));
                } else {
                    if (!rd(LEFT(w)) || rd(COLOR(rd(LEFT(w)))) == BLACK) {
                        wr(COLOR(rd(RIGHT(w))), BLACK); wr(COLOR(w), RED);
                        rotate_left(w, root);
                        w = rd(LEFT(x_parent));
                    }
                    wr(COLOR(w), rd(COLOR(x_parent))); wr(COLOR(x_parent), BLACK);
                    if (rd(LEFT(w))) wr(COLOR(rd(LEFT(w))), BLACK);
                    rotate_right(x_parent, root);
                    break;
                }
            }
        }
        if (x) wr(COLOR(x), BLACK);
    }
    RET(y);
}

// ---------------------------------------------------------------------------------------------
// std::list node base {next, prev}

#define NEXT(x) (x + 0)
#define PREV(x) (x + 4)

IMPORT(__ZNSt15_List_node_base4hookEPS_)
{
    uint32_t self = A(0), position = A(1);
    wr(NEXT(self), position);
    wr(PREV(self), rd(PREV(position)));
    wr(NEXT(rd(PREV(position))), self);
    wr(PREV(position), self);
    coi_return_void(cpu);
}
IMPORT(__ZNSt15_List_node_base6unhookEv)
{
    uint32_t self = A(0), next = rd(NEXT(self)), prev = rd(PREV(self));
    wr(NEXT(prev), next);
    wr(PREV(next), prev);
    coi_return_void(cpu);
}
IMPORT(__ZNSt15_List_node_base8transferEPS_S0_)
{
    uint32_t self = A(0), first = A(1), last = A(2);
    if (self != last) {
        wr(NEXT(rd(PREV(last))), self);
        wr(NEXT(rd(PREV(first))), last);
        wr(NEXT(rd(PREV(self))), first);
        uint32_t tmp = rd(PREV(self));
        wr(PREV(self), rd(PREV(last)));
        wr(PREV(last), rd(PREV(first)));
        wr(PREV(first), tmp);
    }
    coi_return_void(cpu);
}
IMPORT(__ZNSt15_List_node_base4swapERS_S0_)
{
    uint32_t x = A(0), y = A(1);
    if (rd(NEXT(x)) != x) {
        if (rd(NEXT(y)) != y) {
            uint32_t t = rd(NEXT(x)); wr(NEXT(x), rd(NEXT(y))); wr(NEXT(y), t);
            t = rd(PREV(x)); wr(PREV(x), rd(PREV(y))); wr(PREV(y), t);
            wr(PREV(rd(NEXT(x))), x); wr(NEXT(rd(PREV(x))), x);
            wr(PREV(rd(NEXT(y))), y); wr(NEXT(rd(PREV(y))), y);
        } else {
            wr(NEXT(y), rd(NEXT(x))); wr(PREV(y), rd(PREV(x)));
            wr(PREV(rd(NEXT(y))), y); wr(NEXT(rd(PREV(y))), y);
            wr(NEXT(x), x); wr(PREV(x), x);
        }
    } else if (rd(NEXT(y)) != y) {
        wr(NEXT(x), rd(NEXT(y))); wr(PREV(x), rd(PREV(y)));
        wr(PREV(rd(NEXT(x))), x); wr(NEXT(rd(PREV(x))), x);
        wr(NEXT(y), y); wr(PREV(y), y);
    }
    coi_return_void(cpu);
}
